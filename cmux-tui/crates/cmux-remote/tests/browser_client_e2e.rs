//! The wasm browser client (`cmux-remote-web`) through the daemon's real `mux-control` service to a
//! session daemon's socket, as a hosted page reaches the sidebar and terminals (RFD 0083).

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::crypto::{NetworkPeer, ServiceAuthority, StaticIdentity};
use cmux_remote::daemon::{InboundLink, RemoteDaemon};
use cmux_remote::grant::{GrantAdmission, GrantPresentation, GrantVerifier, grant_device_id};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::link::{FrameLink, LinkError};
use cmux_remote::services::DaemonServices;
use cmux_remote::session::SessionLimits;
use cmux_remote::workspace::WorkspaceService;
use cmux_remote_protocol::{Service, SessionId};
use cmux_remote_web::{RemoteWebClient, RemoteWebConfig};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tokio::sync::{Mutex, mpsc};

const WITHIN: Duration = Duration::from_secs(20);

struct Admit(Vec<Service>);

impl GrantVerifier for Admit {
    fn verify(&self, presented: GrantPresentation<'_>) -> Result<GrantAdmission, String> {
        Ok(GrantAdmission {
            device_id: grant_device_id("user_browser", presented.noise_key),
            authority: ServiceAuthority::from_services(self.0.clone()),
        })
    }

    fn seal(&self, _link_group: [u8; 32]) {}
}

struct PageLink {
    out: mpsc::UnboundedSender<Bytes>,
    inc: Mutex<mpsc::UnboundedReceiver<Bytes>>,
}

#[async_trait]
impl FrameLink for PageLink {
    fn description(&self) -> &str {
        "browser page"
    }

    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        self.out.send(frame).map_err(|_| LinkError::Closed)
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        Ok(self.inc.lock().await.recv().await)
    }

    async fn close(&self) -> Result<(), LinkError> {
        self.inc.lock().await.close();
        Ok(())
    }
}

/// Send `line` as a page with a grant for `services` and give the daemon's first line, or why the
/// stream closed. The session daemon answers each line with its length and a large body.
async fn ask(services: Vec<Service>, line: String) -> Result<Vec<u8>, String> {
    let state = tempfile::tempdir().unwrap();
    let socket = state.path().join("mux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    tokio::task::spawn_local(async move {
        let Ok((stream, _)) = listener.accept().await else { return };
        let (reader, mut writer) = stream.into_split();
        let mut lines = BufReader::new(reader).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let answer =
                format!(r#"{{"id":1,"got":{},"body":"{}"}}"#, line.len(), "y".repeat(300_000));
            if writer.write_all(format!("{answer}\n").as_bytes()).await.is_err() {
                return;
            }
        }
    });

    let auth = AuthDatabase::load_or_create(state.path(), "browser-e2e", false).unwrap();
    auth.set_grant_verifier(Arc::new(Admit(services))).unwrap();
    let daemon_key = auth.identity().public_key();
    let (daemon, accepted) = RemoteDaemon::new(auth, SessionLimits::default());
    tokio::task::spawn_local(
        DaemonServices::new(WorkspaceService::new(), Some(socket)).run(accepted),
    );
    let (page_out, daemon_in) = mpsc::unbounded_channel();
    let (daemon_out, mut page_in) = mpsc::unbounded_channel();
    let link = PageLink { out: daemon_out, inc: Mutex::new(daemon_in) };
    // `daemon` stays until the answer is in: its sessions end with it.
    let accepting = daemon.clone();
    tokio::task::spawn_local(async move {
        let _ = accepting.accept(InboundLink::network(Box::new(link), NetworkPeer::Relay)).await;
    });

    let key = StaticIdentity::generate().unwrap();
    let mut config =
        RemoteWebConfig::new(*key.private_key(), daemon_key, SessionId([6; 16]), "browser-e2e");
    config.grant = Some("signed".into());
    let mut client = RemoteWebClient::from_config(config).unwrap();
    client.start().unwrap();
    let mut asked = false;
    loop {
        while let Some(message) = client.next_outbound() {
            page_out.send(Bytes::from(message)).unwrap();
        }
        if let Some(answer) = client.next_control() {
            return Ok(answer);
        }
        if let Some(reason) = client.control_closed() {
            return Err(reason.to_owned());
        }
        let message = tokio::time::timeout(WITHIN, page_in.recv()).await.unwrap().unwrap();
        client.receive(&message).unwrap();
        if !asked && client.open_control().is_ok() {
            client.send_control(line.as_bytes()).unwrap();
            asked = true;
        }
    }
}

#[tokio::test]
async fn a_page_talks_to_the_session_daemon_through_the_real_service() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let line = format!(r#"{{"id":1,"cmd":"send","text":"{}"}}"#, "x".repeat(200_000));
            let answer = ask(vec![Service::MuxControl], line.clone()).await.unwrap();
            let answer: serde_json::Value = serde_json::from_slice(&answer).unwrap();
            assert_eq!(answer["got"], line.len());
            assert_eq!(answer["body"].as_str().unwrap().len(), 300_000);
        })
        .await;
}

/// A grant that shares only the chats opens no terminal: the daemon decides, not the page.
#[tokio::test]
async fn a_page_whose_grant_has_no_terminals_is_refused_by_the_daemon() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let refused = ask(vec![Service::Acpmux], r#"{"id":1,"cmd":"identify"}"#.into()).await;
            assert!(refused.is_err(), "{refused:?}");
        })
        .await;
}
