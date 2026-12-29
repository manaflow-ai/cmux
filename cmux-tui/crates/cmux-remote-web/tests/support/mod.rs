//! The daemon a browser reaches: `cmux-remote`'s own `RemoteDaemon`, grant admission and service
//! multiplexer. Only what answers the two services is a stand-in, an echo.
#![allow(dead_code, reason = "the interop tests and the ws_daemon example each use a part")]

use std::sync::Arc;

use bytes::Bytes;
use cmux_remote::crypto::ServiceAuthority;
use cmux_remote::daemon::{RemoteDaemon, ServerConnection};
use cmux_remote::grant::{GrantAdmission, GrantPresentation, GrantVerifier, grant_device_id};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::service::{EndpointRole, ServiceMultiplexer, ServiceStream};
use cmux_remote::session::SessionLimits;
use cmux_remote_protocol::{Lane, Service, ServiceControl};
use tokio::sync::mpsc;

/// The one grant this daemon takes.
pub const GRANT: &str = "a-signed-grant";

struct OneGrant {
    refuse: Option<String>,
}

impl GrantVerifier for OneGrant {
    fn verify(&self, presented: GrantPresentation<'_>) -> Result<GrantAdmission, String> {
        if let Some(reason) = &self.refuse {
            return Err(reason.clone());
        }
        if presented.token != GRANT {
            return Err("another grant".into());
        }
        Ok(GrantAdmission {
            device_id: grant_device_id("user_browser", presented.noise_key),
            authority: ServiceAuthority::from_services([Service::MuxControl, Service::Acpmux]),
        })
    }

    fn seal(&self, _link_group: [u8; 32]) {}
}

pub struct TestDaemon {
    pub daemon: Arc<RemoteDaemon>,
    pub accepted: mpsc::Receiver<Arc<ServerConnection>>,
    /// Its Noise public key.
    pub key: [u8; 32],
    _state: tempfile::TempDir,
}

pub fn daemon(refuse: Option<String>) -> TestDaemon {
    let state = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(state.path(), "browser-test", false).unwrap();
    auth.set_grant_verifier(Arc::new(OneGrant { refuse })).unwrap();
    let key = auth.identity().public_key();
    let (daemon, accepted) = RemoteDaemon::new(auth, SessionLimits::default());
    TestDaemon { daemon, accepted, key, _state: state }
}

/// Answer every stream of `client` until it ends.
pub async fn serve(client: Arc<ServerConnection>) {
    let multiplexer = ServiceMultiplexer::new(client, EndpointRole::Daemon);
    while let Ok(Some(incoming)) = multiplexer.accept().await {
        tokio::spawn(async move {
            match incoming.service {
                Service::MuxControl => echo_control(incoming.stream).await,
                Service::Acpmux => answer_acpmux(incoming.stream).await,
                other => {
                    let _ =
                        incoming.stream.reject("unsupported".into(), format!("{other:?}")).await;
                }
            }
        });
    }
}

fn opened(service: Service) -> Bytes {
    Bytes::from(serde_json::to_vec(&ServiceControl::Opened { service }).unwrap())
}

/// Sends each packet back on the bulk lane, so a line returns as it was cut.
async fn echo_control(stream: ServiceStream) {
    for lane in [Lane::Interactive, Lane::Control, Lane::Bulk] {
        if stream.send_on(lane, opened(Service::MuxControl)).await.is_err() {
            return;
        }
    }
    while let Ok(Some(chunk)) = stream.receive().await {
        if stream.send_on(Lane::Bulk, chunk.payload).await.is_err() {
            return;
        }
    }
}

/// Answers each JSON-RPC line with the request's id and text.
async fn answer_acpmux(stream: ServiceStream) {
    if stream.send(opened(Service::Acpmux)).await.is_err() {
        return;
    }
    let mut pending = Vec::new();
    while let Ok(Some(chunk)) = stream.receive().await {
        pending.extend_from_slice(&chunk.payload);
        while let Some(end) = pending.iter().position(|byte| *byte == b'\n') {
            let line = pending.drain(..=end).collect::<Vec<_>>();
            let request = String::from_utf8_lossy(&line).trim_end().to_owned();
            let id = serde_json::from_str::<serde_json::Value>(&request)
                .ok()
                .and_then(|request| request.get("id").cloned())
                .unwrap_or_default();
            let answer =
                serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {"echo": request}});
            if stream.send(Bytes::from(format!("{answer}\n"))).await.is_err() {
                return;
            }
        }
    }
}
