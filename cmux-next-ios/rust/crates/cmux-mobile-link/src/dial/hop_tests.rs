use super::*;
use crate::api::IceServer;

/// Ignore control traffic (e.g. the leg's periodic PING).
async fn next(socket: &UdpSocket, kind: u8) -> (HopMsg, SocketAddr) {
    tokio::time::timeout(Duration::from_secs(3), async {
        let mut buf = [0; 2048];
        loop {
            let (n, from) = socket.recv_from(&mut buf).await.unwrap();
            if n >= 2 && buf[1] == kind {
                return (HopMsg::decode(&buf[..n]).unwrap(), from);
            }
        }
    })
    .await
    .expect("hop message arrived")
}

#[tokio::test]
async fn rebind_preserves_port_and_sequence_and_latest_requires_explicit_tag() {
    use cmux_transport::hop::{StreamTag, TYPE_BIND, TYPE_DATA};
    let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    let relayed: SocketAddr = "127.0.0.1:52013".parse().unwrap();
    let reply = HopMsg::BindOk { addr: relayed, lifetime_s: 60 }.encode().unwrap();
    let options = DialOptions {
        ice_servers: vec![IceServer::hop(format!("hop://{addr}"), "ticket")],
        ..Default::default()
    };
    let allocation = tokio::spawn(async move { allocate(&options).await });
    let (request, first) = next(&server, TYPE_BIND).await;
    assert_eq!(request, HopMsg::Bind { ticket: b"ticket".to_vec() });
    // Lose the first BIND_OK. The allocation retries with the same identity.
    assert_eq!(next(&server, TYPE_BIND).await, (request.clone(), first));
    server.send_to(&reply, first).await.unwrap();
    let carrier = allocation.await.unwrap().unwrap();
    assert_eq!(carrier.relayed, relayed);
    let mut data = vec![0; 64];
    data[0] = 4;
    assert!(carrier.sender.send(&data, SendClass::Input));
    let (before, source) = next(&server, TYPE_DATA).await;
    assert_eq!(source, first);
    let HopMsg::Data { seq, records } = before else { unreachable!() };
    assert_eq!(records, vec![Record::new(HopClass::Input, data.clone())]);
    let (changed, reply_port) = oneshot::channel();
    carrier.rebind(changed);
    let (again, second) = next(&server, TYPE_BIND).await;
    assert_eq!(again, request);
    assert_ne!(first, second);
    server.send_to(&reply, second).await.unwrap();
    assert!(!carrier.sender.send_latest(8, 9, &data[..2]));
    assert!(carrier.sender.send_latest(8, 9, &data));
    let (after, source) = next(&server, TYPE_DATA).await;
    assert_eq!(source, second);
    let HopMsg::Data { seq: next_seq, records } = after else { unreachable!() };
    assert!(reply_port.await.is_err(), "a live allocation keeps its port");
    assert_eq!(next_seq, seq.wrapping_add(1));
    assert_eq!(
        records,
        vec![Record { class: HopClass::Interactive, tag: Some(StreamTag { key: 8, seq: 9 }), bytes: data }]
    );
    let (changed, reply_port) = oneshot::channel();
    carrier.rebind(changed);
    let (_, third) = next(&server, TYPE_BIND).await;
    let replacement: SocketAddr = "127.0.0.1:52321".parse().unwrap();
    let fresh = HopMsg::BindOk { addr: replacement, lifetime_s: 60 }.encode().unwrap();
    server.send_to(&fresh, third).await.unwrap();
    assert_eq!(reply_port.await.unwrap(), Rebind::NewAddress(replacement));

    let (changed, result) = oneshot::channel();
    carrier.rebind(changed);
    let (_, fourth) = next(&server, TYPE_BIND).await;
    server.send_to(&HopMsg::Error { code: 1 }.encode().unwrap(), fourth).await.unwrap();
    assert_eq!(result.await.unwrap(), Rebind::TicketRefused);
}
