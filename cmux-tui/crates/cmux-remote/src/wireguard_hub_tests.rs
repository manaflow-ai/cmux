use super::*;
use cmux_wg::testing::loopback_pair;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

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
            serve_connection(net, server, None, HUB_CONNECT_TIMEOUT).await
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
    let released = finished.as_ref().is_ok_and(|result| matches!(result, Ok(Ok(()))));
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
        async move { serve_connection(net, server, None, Duration::from_millis(300)).await }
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
    assert!(matches!(served.await, Ok(Ok(()))));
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
