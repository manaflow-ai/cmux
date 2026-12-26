//! The browser client against the real daemon (`support`): a wire change on either side fails here.
#![cfg(not(target_arch = "wasm32"))]

mod support;

use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::crypto::{NetworkPeer, StaticIdentity};
use cmux_remote::daemon::InboundLink;
use cmux_remote::link::{FrameLink, LinkError};
use cmux_remote_protocol::SessionId;
use cmux_remote_web::{ClientState, RemoteWebClient, RemoteWebConfig};
use support::{GRANT, TestDaemon, daemon, serve};
use tokio::sync::{Mutex, mpsc};

const SESSION: SessionId = SessionId([5; 16]);
const SOON: Duration = Duration::from_secs(20);

struct ChannelLink {
    out: mpsc::UnboundedSender<Bytes>,
    inc: Mutex<mpsc::UnboundedReceiver<Bytes>>,
}

#[async_trait]
impl FrameLink for ChannelLink {
    fn description(&self) -> &str {
        "browser channel"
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

/// The page's end of one socket.
struct Socket {
    out: mpsc::UnboundedSender<Bytes>,
    inc: mpsc::UnboundedReceiver<Bytes>,
}

fn dial(daemon: &TestDaemon) -> Socket {
    let (page_out, daemon_in) = mpsc::unbounded_channel();
    let (daemon_out, page_in) = mpsc::unbounded_channel();
    let link = ChannelLink { out: daemon_out, inc: Mutex::new(daemon_in) };
    let daemon = daemon.daemon.clone();
    tokio::spawn(async move {
        let _ = daemon.accept(InboundLink::network(Box::new(link), NetworkPeer::Relay)).await;
    });
    Socket { out: page_out, inc: page_in }
}

impl Socket {
    fn flush(&self, client: &mut RemoteWebClient) {
        while let Some(message) = client.next_outbound() {
            let _ = self.out.send(Bytes::from(message));
        }
    }

    /// One message in, and what it caused out, as the page's `onmessage` does.
    async fn turn(&mut self, client: &mut RemoteWebClient) -> Result<(), String> {
        let message = tokio::time::timeout(SOON, self.inc.recv())
            .await
            .expect("the daemon answers")
            .ok_or("the daemon closed the socket")?;
        client.receive(&message).map_err(|error| error.to_string())?;
        self.flush(client);
        Ok(())
    }

    async fn until<T>(
        &mut self,
        client: &mut RemoteWebClient,
        mut ready: impl FnMut(&mut RemoteWebClient) -> Option<T>,
    ) -> T {
        loop {
            if let Some(value) = ready(client) {
                return value;
            }
            self.turn(client).await.expect("the session goes on");
        }
    }

    async fn establish(&mut self, client: &mut RemoteWebClient) -> Result<(), String> {
        self.flush(client);
        while client.state() != ClientState::Established {
            self.turn(client).await?;
        }
        Ok(())
    }
}

fn browser(daemon_key: [u8; 32], grant: &str) -> RemoteWebClient {
    let key = StaticIdentity::generate().unwrap();
    let mut config = RemoteWebConfig::new(*key.private_key(), daemon_key, SESSION, "browser-tab");
    config.grant = Some(grant.into());
    let mut client = RemoteWebClient::from_config(config).unwrap();
    client.start().unwrap();
    client
}

async fn connected() -> (TestDaemon, RemoteWebClient, Socket) {
    let mut daemon = daemon(None);
    let mut client = browser(daemon.key, GRANT);
    let mut socket = dial(&daemon);
    socket.establish(&mut client).await.unwrap();
    let accepted = tokio::time::timeout(SOON, daemon.accepted.recv()).await.unwrap().unwrap();
    tokio::spawn(serve(accepted));
    (daemon, client, socket)
}

fn numbered(id: u32) -> Vec<u8> {
    format!(r#"{{"id":{id}}}"#).into_bytes()
}

#[tokio::test]
async fn control_lines_cross_the_real_daemon_both_ways() {
    let (_daemon, mut client, mut socket) = connected().await;
    client.open_control().unwrap();
    // Given before the daemon answered the open, so held until it does.
    client.send_control(&numbered(1)).unwrap();
    socket.flush(&mut client);
    assert_eq!(socket.until(&mut client, RemoteWebClient::next_control).await, numbered(1));

    // A line of many packets, then more frames than one window holds.
    let long = format!(r#"{{"id":2,"text":"{}"}}"#, "x".repeat(9 * 1024 * 1024));
    client.send_control(long.as_bytes()).unwrap();
    for id in 0..3_000 {
        client.send_control(&numbered(id)).unwrap();
    }
    socket.flush(&mut client);
    let line = socket.until(&mut client, RemoteWebClient::next_control).await;
    assert!(line == long.as_bytes(), "the long line came back changed");
    for id in 0..3_000 {
        assert_eq!(socket.until(&mut client, RemoteWebClient::next_control).await, numbered(id));
    }
}

#[tokio::test]
async fn acpmux_and_control_share_one_socket_and_keep_their_own_lines() {
    let (_daemon, mut client, mut socket) = connected().await;
    client.open_control().unwrap();
    client.open_acpmux().unwrap();
    client.send_acpmux(br#"{"jsonrpc":"2.0","id":7,"method":"initialize"}"#).unwrap();
    client.send_control(&numbered(8)).unwrap();
    socket.flush(&mut client);
    let event = socket.until(&mut client, RemoteWebClient::next_event).await;
    let event: serde_json::Value = serde_json::from_slice(&event).unwrap();
    assert_eq!(event["id"], 7);
    assert_eq!(socket.until(&mut client, RemoteWebClient::next_control).await, numbered(8));
}

/// A phone changes network: the socket dies with lines on it, both ways.
#[tokio::test]
async fn a_dropped_socket_loses_and_repeats_nothing() {
    let (daemon, mut client, mut socket) = connected().await;
    client.open_control().unwrap();
    client.open_acpmux().unwrap();
    client.send_control(&numbered(0)).unwrap();
    socket.flush(&mut client);
    socket.until(&mut client, RemoteWebClient::next_control).await;

    for round in 0..3_u32 {
        let first = round * 100 + 1;
        // Sent on a socket the daemon may or may not have read before it died.
        for id in first..first + 50 {
            client.send_control(&numbered(id)).unwrap();
        }
        socket.flush(&mut client);
        drop(socket);
        // Sent while there is no socket.
        client.begin_reconnect().unwrap();
        for id in first + 50..first + 100 {
            client.send_control(&numbered(id)).unwrap();
        }
        // The first new socket dies in its handshake; the second one works.
        dial(&daemon).flush(&mut client);
        client.begin_reconnect().unwrap();
        socket = dial(&daemon);
        socket.establish(&mut client).await.unwrap();
        for id in first..first + 100 {
            assert_eq!(
                socket.until(&mut client, RemoteWebClient::next_control).await,
                numbered(id)
            );
        }
    }
    assert_eq!(client.control_closed(), None);
    // A chat stream does not outlive its connection; it opens again.
    assert!(client.acpmux_closed().is_some());
    client.open_acpmux().unwrap();
    client.send_acpmux(&numbered(9)).unwrap();
    socket.flush(&mut client);
    socket.until(&mut client, RemoteWebClient::next_event).await;
}

#[tokio::test]
async fn the_daemon_answers_a_heartbeat_and_forgets_a_closed_session() {
    let (daemon, mut client, mut socket) = connected().await;
    client.send_heartbeat().unwrap();
    socket.flush(&mut client);
    socket.until(&mut client, |client| (client.heartbeats() == 1).then_some(())).await;

    client.close().unwrap();
    socket.flush(&mut client);
    while tokio::time::timeout(SOON, socket.inc.recv()).await.unwrap().is_some() {}
    client.begin_reconnect().unwrap();
    let error = dial(&daemon).establish(&mut client).await.expect_err("the session is gone");
    assert!(error.contains("session-unavailable"), "{error}");
}

/// The relay between the page and the machine answers with its own key.
#[tokio::test]
async fn another_machines_key_is_refused_before_the_grant_is_sent() {
    let real = daemon(None);
    let mut impostor = daemon(None);
    let mut client = browser(real.key, GRANT);
    let error = dial(&impostor).establish(&mut client).await.expect_err("the key is pinned");
    assert!(error.contains("pinned"), "{error}");
    assert_eq!(client.state(), ClientState::Closed);
    assert!(client.next_outbound().is_none(), "nothing more leaves");
    assert!(impostor.accepted.try_recv().is_err());
}

#[tokio::test]
async fn a_refused_browser_hears_the_daemons_reason() {
    let mut refusing = daemon(Some("device revoked".into()));
    let mut client = browser(refusing.key, GRANT);
    let error = dial(&refusing).establish(&mut client).await.expect_err("a refused browser fails");
    assert!(error.contains("device revoked"), "{error}");
    assert!(refusing.accepted.try_recv().is_err());

    let mut strict = daemon(None);
    let mut client = browser(strict.key, "forged");
    dial(&strict).establish(&mut client).await.expect_err("a forged grant fails");
    assert!(strict.accepted.try_recv().is_err());
}
