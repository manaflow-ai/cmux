//! `ACPMUX_HUB_MUX=1` end to end: a daemon and a client on a real relay, every relay socket a
//! stream on one mux socket per side; and a relay that predates the mux (404) still carries them
//! on sockets of their own. Its own test binary: the flag is process-wide.

use std::time::Duration;

use bytes::Bytes;
use cmux_relay::{Relay, RelayConfig};
use cmux_remote::connection::{ClientConnection, ClientConnectionConfig, ReconnectPolicy};
use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::observability::ConnectionState;
use cmux_remote::provider::{
    ConnectRequest, RelayClientConfig, RelayDaemonConfig, RelayProvider, TransportProvider,
    register_relay_daemon,
};
use cmux_remote::session::SessionLimits;
use cmux_remote_protocol::{FrameFlags, Lane, LanePolicy, SessionId};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt, copy_bidirectional};
use tokio::net::{TcpListener, TcpStream};
use url::Url;
use zeroize::Zeroizing;

fn mux_on() {
    // SAFETY: set once, before any thread of this binary reads the environment.
    unsafe { std::env::set_var("ACPMUX_HUB_MUX", "1") };
}

/// A front for `upstream` that answers the mux upgrade 404, as a relay from before the mux does.
async fn pre_mux_front(upstream: std::net::SocketAddr) -> std::net::SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut downstream, _)) = listener.accept().await else { return };
            tokio::spawn(async move {
                let mut head = vec![0_u8; 64];
                let mut read = 0;
                while !head[..read].contains(&b'\n') && read < head.len() {
                    match downstream.read(&mut head[read..]).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => read += n,
                    }
                }
                if head[..read].starts_with(b"GET /v1/relay/mux ") {
                    let _ = downstream
                        .write_all(b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n")
                        .await;
                    return;
                }
                let Ok(mut upstream) = TcpStream::connect(upstream).await else { return };
                if upstream.write_all(&head[..read]).await.is_err() {
                    return;
                }
                let _ = copy_bidirectional(&mut downstream, &mut upstream).await;
            });
        }
    });
    address
}

/// A daemon registered through `front` and a client connected through it; a keystroke each way.
async fn cross(front: std::net::SocketAddr, slot: &str) {
    let state = tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(state.path(), "relay-mux-test", false).unwrap();
    let (daemon, mut accepted) =
        cmux_remote::daemon::RemoteDaemon::new(auth.clone(), SessionLimits::default());
    let endpoint = Url::parse(&format!("relay+ws://{front}")).unwrap();
    let registration = register_relay_daemon(
        daemon,
        RelayDaemonConfig {
            endpoint: endpoint.clone(),
            slot: slot.into(),
            ticket: "open-daemon-ticket".into(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(5),
        },
    )
    .await
    .unwrap();
    let invitation = auth.create_invitation(Duration::from_secs(60), vec![]).await.unwrap();
    let approver = tokio::spawn({
        let auth = auth.clone();
        async move {
            let pending = auth.wait_for_pending(Duration::from_secs(5)).await.unwrap();
            auth.approve(&pending[0].invitation_id).await.unwrap();
        }
    });
    let provider = RelayProvider::new(RelayClientConfig {
        slot: slot.into(),
        ticket: "open-client-ticket".into(),
        maximum_frame_bytes: 65_535,
        control_timeout: Duration::from_secs(5),
    })
    .unwrap();
    let session = SessionId([7; 16]);
    let group = provider
        .connect(ConnectRequest {
            endpoint,
            session,
            lane_policy: LanePolicy::Auto,
            routing: Default::default(),
        })
        .await
        .unwrap();
    let client = ClientConnection::connect(
        group,
        ClientConnectionConfig {
            identity: StaticIdentity::generate().unwrap(),
            expected_daemon: Some(auth.identity().public_key()),
            auth: ClientAuthMode::Invitation {
                id: invitation.id,
                secret: Zeroizing::new(invitation.secret_bytes().unwrap()),
            },
            device_name: "relay-mux-client".into(),
            session,
            lane_policy: LanePolicy::Auto,
            limits: SessionLimits::default(),
            reconnect: ReconnectPolicy { maximum_attempts: Some(3), ..ReconnectPolicy::default() },
        },
    )
    .await
    .unwrap();
    approver.await.unwrap();
    let server =
        tokio::time::timeout(Duration::from_secs(5), accepted.recv()).await.unwrap().unwrap();
    assert_eq!(client.snapshot().await.state, ConnectionState::Connected);
    assert_eq!(client.snapshot().await.physical_link_count, 3);

    client
        .send(Lane::Interactive, 1, Bytes::from_static(b"keystroke"), FrameFlags::empty())
        .await
        .unwrap();
    assert_eq!(server.receive().await.unwrap().unwrap().payload, b"keystroke".as_slice());
    let bulk = Bytes::from(vec![9_u8; 60_000]);
    for sequence in 2..40 {
        server.send(Lane::Bulk, sequence, bulk.clone(), FrameFlags::empty()).await.unwrap();
    }
    for _ in 2..40 {
        assert_eq!(client.receive().await.unwrap().unwrap().payload.len(), bulk.len());
    }
    client.close().await.unwrap();
    registration.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn relay_sockets_share_one_mux_socket_and_a_pre_mux_relay_still_carries_them() {
    mux_on();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let relay = Relay::new(RelayConfig { allow_open: true, ..RelayConfig::default() }).unwrap();
    let (listener, router) = relay.server_parts(listener);
    let relay_task = tokio::spawn(async move {
        axum::serve(listener, router).await.unwrap();
    });

    // A relay with the mux: one socket carries the daemon's and the client's connections.
    tokio::time::timeout(Duration::from_secs(30), async {
        let health = tokio::spawn({
            let relay = relay.clone();
            async move {
                let mut most = (0, 0);
                loop {
                    let now = relay.health().await;
                    most = (most.0.max(now.mux_sockets), most.1.max(now.mux_streams));
                    if most.1 > 2 {
                        return most;
                    }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }
        });
        cross(address, "slot-mux").await;
        let (sockets, streams) = health.await.unwrap();
        assert_eq!(sockets, 1, "every relay connection of this process shares one mux socket");
        assert!(streams > 2, "the controls and lanes rode it as streams: {streams}");
    })
    .await
    .unwrap();

    // A relay from before the mux: the upgrade is refused 404 and sockets of their own carry it.
    let front = pre_mux_front(address).await;
    let before = relay.health().await.mux_sockets;
    tokio::time::timeout(Duration::from_secs(30), cross(front, "slot-pre-mux")).await.unwrap();
    assert!(relay.health().await.mux_sockets <= before, "no mux socket through the pre-mux front");
    relay_task.abort();
}
