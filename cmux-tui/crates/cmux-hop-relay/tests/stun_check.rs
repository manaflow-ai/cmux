//! `stun-check` against a live PoP: what a deploy reads back before its name
//! goes into `CLOUD_POP_STUN` (RFD 0223 regional broker).

use std::time::Duration;

use cmux_hop_relay::server::{Pop, PopConfig};
use cmux_hop_relay::stun_check::{Try, check};

#[tokio::test]
async fn every_try_is_answered_with_this_sockets_address() {
    let pop = Pop::bind(PopConfig::lab("127.0.0.1:0".parse().unwrap())).await.unwrap();
    let addr = pop.local_addr().unwrap();
    tokio::spawn(pop.run());
    let report = check(&addr.to_string(), 4, Duration::from_secs(5)).await.unwrap();
    assert_eq!(report.answered(), 4, "{report:?}");
    let reflexive = report.reflexive().unwrap();
    assert!(reflexive.ip().is_loopback() || reflexive.ip().is_unspecified(), "{reflexive}");
    assert!(report.rtt_ms_quantile(0.5).unwrap() <= report.rtt_ms_quantile(0.95).unwrap());
    let json = report.json();
    assert_eq!(json["answered"], 4);
    assert_eq!(json["target"], addr.to_string());
}

#[tokio::test]
async fn a_silent_port_times_out_every_try() {
    // A bound socket that never answers: nothing listening as a PoP.
    let silent = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = silent.local_addr().unwrap();
    let report = check(&addr.to_string(), 2, Duration::from_millis(150)).await.unwrap();
    assert_eq!(report.tries, vec![Try::TimedOut, Try::TimedOut]);
    assert_eq!(report.answered(), 0);
    assert_eq!(report.rtt_ms_quantile(0.5), None);
    assert!(report.json()["reflexive"].is_null());
}

#[tokio::test]
async fn behind_nat_relayed_ports_bind_locally_and_report_the_public_ip() {
    // A cloud VM behind 1:1 NAT: the public address is not on the box, so a
    // relayed port bound on it would fail; bind locally, report the public one.
    let public: std::net::IpAddr = "203.0.113.7".parse().unwrap();
    let mut config = PopConfig::lab("127.0.0.1:0".parse().unwrap());
    config.public_ip = public;
    config.relay_bind_ip = Some("127.0.0.1".parse().unwrap());
    let pop = Pop::bind(config).await.unwrap();
    let addr = pop.local_addr().unwrap();
    tokio::spawn(pop.run());
    let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    socket.send_to(&cmux_hop_relay::wire::encode_bind(b"lab-ticket"), addr).await.unwrap();
    let mut buf = vec![0_u8; 1500];
    let (n, _) = tokio::time::timeout(Duration::from_secs(5), socket.recv_from(&mut buf))
        .await
        .unwrap()
        .unwrap();
    let (relayed, _) =
        cmux_hop_relay::wire::decode_bind_ok(&buf[..n]).expect("BIND_OK, not an error");
    assert_eq!(relayed.ip(), public);
    assert_ne!(relayed.port(), 0);
}
