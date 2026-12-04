//! The PoP answers STUN binding requests on its control port with the
//! sender's address (RFD 0223 regional broker), beside hop/1 BIND.

use std::time::Duration;

use cmux_hop_relay::server::{Pop, PopConfig};
use cmux_hop_relay::wire;
use cmux_transport::stun::{binding_request, parse_binding_success};
use tokio::net::UdpSocket;
use tokio::time::timeout;

async fn pop() -> std::net::SocketAddr {
    let pop = Pop::bind(PopConfig::lab("127.0.0.1:0".parse().unwrap())).await.unwrap();
    let addr = pop.local_addr().unwrap();
    tokio::spawn(pop.run());
    addr
}

async fn ask(socket: &UdpSocket, pop: std::net::SocketAddr, datagram: &[u8]) -> Vec<u8> {
    socket.send_to(datagram, pop).await.unwrap();
    let mut buf = vec![0_u8; 1500];
    let (n, from) =
        timeout(Duration::from_secs(5), socket.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(from, pop);
    buf.truncate(n);
    buf
}

#[tokio::test]
async fn a_binding_request_learns_the_senders_address() {
    let pop = pop().await;
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let transaction = [7_u8; 12];
    let answer = ask(&socket, pop, &binding_request(transaction)).await;
    assert_eq!(parse_binding_success(&answer, &transaction), Ok(socket.local_addr().unwrap()));
}

#[tokio::test]
async fn the_same_socket_still_binds_an_allocation_after_asking() {
    let pop = pop().await;
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let transaction = [9_u8; 12];
    let answer = ask(&socket, pop, &binding_request(transaction)).await;
    assert!(parse_binding_success(&answer, &transaction).is_ok());
    let bound = ask(&socket, pop, &wire::encode_bind(b"lab-ticket")).await;
    assert!(wire::decode_bind_ok(&bound).is_some(), "BIND after STUN: {bound:?}");
    // And asking again once the socket holds an allocation is still answered,
    // not forwarded into it.
    let again = ask(&socket, pop, &binding_request([3; 12])).await;
    assert_eq!(parse_binding_success(&again, &[3; 12]), Ok(socket.local_addr().unwrap()));
}

#[tokio::test]
async fn a_binding_success_sent_to_the_pop_gets_no_answer() {
    let pop = pop().await;
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let success = cmux_transport::stun::binding_success([1; 12], socket.local_addr().unwrap());
    socket.send_to(&success, pop).await.unwrap();
    let mut buf = [0_u8; 64];
    assert!(timeout(Duration::from_millis(300), socket.recv_from(&mut buf)).await.is_err());
}
