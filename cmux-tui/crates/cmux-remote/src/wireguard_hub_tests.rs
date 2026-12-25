use super::*;
use cmux_wg::testing::loopback_pair;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const SHORT: HubTiming = HubTiming {
    connect: Duration::from_millis(300),
    driver_answer: Duration::from_millis(300),
    driver_confirm: Duration::from_millis(300),
};

#[tokio::test]
async fn cancelled_hub_dial_releases_its_connection_permit() {
    let pair = loopback_pair().await.unwrap();
    // Keep the peer's UDP socket bound but do not start a peer: the TCP
    // connect cannot finish and must be cancelled by the SOCKS client EOF.
    let net = Arc::new(WgNet::start(pair.client, pair.client_socket).await.unwrap());
    let permits = Arc::new(Semaphore::new(1));
    let (mut client, server) = UnixStream::pair().unwrap();
    let mut served = tokio::spawn({
        let net = Arc::clone(&net);
        let permits = Arc::clone(&permits);
        async move {
            let _permit = permits.acquire_owned().await.unwrap();
            serve_connection(&net, server, None, TIMING).await
        }
    });
    client.write_all(&[5, 1, 0]).await.unwrap();
    let mut greeting = [0; 2];
    client.read_exact(&mut greeting).await.unwrap();
    assert_eq!(greeting, [5, 0]);
    assert_eq!(permits.available_permits(), 0);
    let mut request = vec![5, 1, 0, 4];
    let std::net::IpAddr::V6(remote) = pair.server_v6 else {
        panic!("fixture must provide an IPv6 address");
    };
    request.extend_from_slice(&remote.octets());
    request.extend_from_slice(&1337u16.to_be_bytes());
    client.write_all(&request).await.unwrap();
    drop(client);

    let finished = tokio::time::timeout(Duration::from_secs(1), &mut served).await;
    let released =
        finished.as_ref().is_ok_and(|result| matches!(result, Ok(Ok(Served::Unfinished))));
    if finished.is_err() {
        served.abort();
        let _ = served.await;
    }
    let available = permits.available_permits();
    Arc::try_unwrap(net).unwrap().shutdown().await;
    assert!(released, "SOCKS EOF must release the slot before the 60-second TCP timeout");
    assert_eq!(available, 1);
}

/// A connect the VM never answers, with no WireGuard session to it (the peer
/// is not running), ends at the hub's own bound with `host unreachable`, the
/// reply `cmux wg dial` reads as "no WireGuard handshake with the VM", before
/// ssh's 10 s `ConnectTimeout` would cut it as a banner timeout.
#[tokio::test]
async fn an_unanswered_connect_without_a_handshake_is_host_unreachable_at_the_hubs_bound() {
    let pair = loopback_pair().await.unwrap();
    let net = Arc::new(WgNet::start(pair.client, pair.client_socket).await.unwrap());
    let (mut client, server) = UnixStream::pair().unwrap();
    let served = tokio::spawn({
        let net = Arc::clone(&net);
        async move { serve_connection(&net, server, None, SHORT).await }
    });
    client.write_all(&[5, 1, 0]).await.unwrap();
    let mut greeting = [0; 2];
    client.read_exact(&mut greeting).await.unwrap();
    let mut request = vec![5, 1, 0, 4];
    let std::net::IpAddr::V6(remote) = pair.server_v6 else {
        panic!("fixture must provide an IPv6 address");
    };
    request.extend_from_slice(&remote.octets());
    request.extend_from_slice(&22u16.to_be_bytes());
    client.write_all(&request).await.unwrap();

    let mut head = [0; 2];
    tokio::time::timeout(Duration::from_secs(5), client.read_exact(&mut head))
        .await
        .expect("the hub answered within its bound, not the 60 s TCP timeout")
        .unwrap();
    assert_eq!(head, [5, REPLY_HOST_UNREACHABLE]);
    assert!(matches!(served.await, Ok(Ok(Served::Unfinished))));
    Arc::try_unwrap(net).unwrap().shutdown().await;
}

#[test]
fn a_timed_out_connect_names_whether_the_tunnel_had_a_session() {
    assert_eq!(connect_timeout_reply(None), REPLY_HOST_UNREACHABLE);
    assert_eq!(connect_timeout_reply(Some(Duration::from_secs(181))), REPLY_HOST_UNREACHABLE);
    assert_eq!(connect_timeout_reply(Some(Duration::from_secs(3))), REPLY_TTL_EXPIRED);
    assert!(HUB_CONNECT_TIMEOUT < Duration::from_secs(10), "under ssh's ConnectTimeout");
}

#[test]
fn the_hub_s_two_timeout_replies_say_which_hop_failed() {
    assert_eq!(
        socks::hub_reply_reason(REPLY_HOST_UNREACHABLE),
        Some("no WireGuard handshake with the VM")
    );
    assert_eq!(
        socks::hub_reply_reason(REPLY_TTL_EXPIRED),
        Some("TCP connect timed out after the WireGuard handshake")
    );
    assert_eq!(socks::hub_reply_reason(REPLY_CONNECTION_REFUSED), None);
}

/// How the carrier under test takes the driver out at its first datagram, the handshake.
enum Fault {
    /// Blocks the driver's thread until the test ends (its sender is dropped).
    Stuck(std::sync::mpsc::Receiver<()>),
    /// Panics, which ends the driver.
    Gone,
}

impl cmux_wg::Underlay for Fault {
    fn send(&mut self, _datagram: &[u8]) {
        match self {
            Self::Stuck(until) => drop(until.recv()),
            Self::Gone => panic!("the test ends the driver"),
        }
    }

    fn poll_recv(
        &mut self,
        _cx: &mut std::task::Context<'_>,
        _buffer: &mut [u8],
    ) -> std::task::Poll<io::Result<cmux_wg::Received>> {
        std::task::Poll::Pending
    }

    fn has_peer(&self) -> bool {
        true
    }
}

/// Greets the hub and asks for a connect through the tunnel; the reply code.
async fn connect_reply(path: &Path, remote: std::net::IpAddr) -> u8 {
    let mut client = UnixStream::connect(path).await.unwrap();
    client.write_all(&[5, 1, 0]).await.unwrap();
    let mut greeting = [0; 2];
    client.read_exact(&mut greeting).await.unwrap();
    assert_eq!(greeting, [5, 0], "the hub still takes clients");
    let std::net::IpAddr::V6(remote) = remote else {
        panic!("fixture must provide an IPv6 address");
    };
    let mut request = vec![5, 1, 0, 4];
    request.extend_from_slice(&remote.octets());
    request.extend_from_slice(&22u16.to_be_bytes());
    client.write_all(&request).await.unwrap();
    let mut head = [0; 2];
    tokio::time::timeout(Duration::from_secs(5), client.read_exact(&mut head))
        .await
        .expect("the connect hung")
        .unwrap();
    head[1]
}

/// #86948: the hub answers the greeting and every connect through it hangs. The client gets its
/// answer in time, and the hub ends, so that a new one takes its place.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_whose_tunnel_driver_is_stuck_or_gone_answers_and_ends() {
    let (release, until) = std::sync::mpsc::channel();
    for (fault, reply) in
        [(Fault::Stuck(until), REPLY_HOST_UNREACHABLE), (Fault::Gone, REPLY_GENERAL_FAILURE)]
    {
        let pair = loopback_pair().await.unwrap();
        let net = Arc::new(WgNet::start_with_underlay(pair.client, fault).unwrap());
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("wg.sock");
        let mut hub = serve_with(net, path.clone(), None, SHORT).await.unwrap();

        assert_eq!(connect_reply(&path, pair.server_v6).await, reply);
        let why = tokio::time::timeout(Duration::from_secs(5), hub.ended())
            .await
            .expect("the hub stayed, and no connect through it can ever finish");
        assert!(matches!(why, HubError::Tunnel), "{why}");
        drop(hub);
        assert!(!path.exists(), "a new hub finds the socket free");
    }
    drop(release);
}

/// The client that gives up before the hub's own bound (ssh does) finds the stuck tunnel too.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_client_that_leaves_a_stuck_tunnel_early_ends_the_hub_too() {
    let (release, until) = std::sync::mpsc::channel();
    let pair = loopback_pair().await.unwrap();
    let net = Arc::new(WgNet::start_with_underlay(pair.client, Fault::Stuck(until)).unwrap());
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("wg.sock");
    let timing = HubTiming { connect: Duration::from_secs(60), ..SHORT };
    let mut hub = serve_with(net, path.clone(), None, timing).await.unwrap();
    let remote = pair.server_v6;
    let left = tokio::time::timeout(Duration::from_millis(200), connect_reply(&path, remote)).await;
    assert!(left.is_err(), "nothing answers this connect");
    let why = tokio::time::timeout(Duration::from_secs(5), hub.ended()).await;
    assert!(matches!(why, Ok(HubError::Tunnel)), "{why:?}");
    drop(release);
}

/// No session is no reason to end: this Mac is offline or the peer is away, and the tunnel comes
/// back by itself.
#[tokio::test]
async fn a_hub_whose_peer_is_away_stays() {
    let pair = loopback_pair().await.unwrap();
    let net = Arc::new(WgNet::start(pair.client, pair.client_socket).await.unwrap());
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("wg.sock");
    let mut hub = serve_with(net, path.clone(), None, SHORT).await.unwrap();
    for _ in 0..3 {
        assert_eq!(connect_reply(&path, pair.server_v6).await, REPLY_HOST_UNREACHABLE);
    }
    let ended = tokio::time::timeout(SHORT.driver_confirm * 3, hub.ended()).await;
    assert!(ended.is_err(), "the hub ended: {ended:?}");
    hub.shutdown().await.unwrap();
}
