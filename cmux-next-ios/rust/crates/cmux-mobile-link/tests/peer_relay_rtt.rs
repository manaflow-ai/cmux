//! RFD 0142 T-d: the relay round trip for a pair far from the PoP, before
//! (through the PoP) and after (through a same-user peer the dial picks),
//! under duress: bulk flows share the relay with the measured pings.
//!
//! Loopback UDP with shaped legs: the relay delays each datagram by half of
//! each end's round trip to it, so a ping crosses both legs each way. The
//! leg times are the scenario's (a phone and a Mac in one metro, the nearest
//! PoP a region away, a Cloud VM in the metro); the forwarding, scheduling
//! and load are real. Prints `peer-relay-rtt` lines with p50 and p95.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use cmux_mobile_link::peer_relay::{PeerCandidate, PeerRelayOffer, RelayChoice, choose_on};
use tokio::net::UdpSocket;

const PINGS: usize = 40;
const BULK_FLOWS: usize = 4;
const BULK_BYTES: usize = 1200;
/// Phone and Mac to the nearest PoP (a region away), round trip ms.
const POP_A_MS: u32 = 62;
const POP_B_MS: u32 = 58;
/// Phone and Mac to the user's Cloud VM in the same metro, round trip ms.
const PEER_A_MS: u32 = 14;
const PEER_B_MS: u32 = 6;

/// A relay on loopback: whatever arrives from `a` goes to `b` and back, each
/// way after `(a_ms + b_ms) / 2`; anything from another source is a bulk
/// flow, forwarded to `sink` after the same delay.
async fn relay(
    a_ms: u32,
    b_ms: u32,
    stop: Arc<AtomicBool>,
) -> (SocketAddr, tokio::sync::oneshot::Sender<(SocketAddr, SocketAddr, SocketAddr)>) {
    let sock = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
    let addr = sock.local_addr().unwrap();
    let (tx, rx) = tokio::sync::oneshot::channel::<(SocketAddr, SocketAddr, SocketAddr)>();
    let one_way = Duration::from_micros(u64::from(a_ms + b_ms) * 500);
    tokio::spawn(async move {
        let (a, b, sink) = rx.await.unwrap();
        let mut buf = vec![0u8; 2048];
        while !stop.load(Ordering::Relaxed) {
            let Ok(Ok((n, from))) =
                tokio::time::timeout(Duration::from_millis(50), sock.recv_from(&mut buf)).await
            else {
                continue;
            };
            let to = if from == a {
                b
            } else if from == b {
                a
            } else {
                sink
            };
            let data = buf[..n].to_vec();
            let sock = sock.clone();
            tokio::spawn(async move {
                tokio::time::sleep(one_way).await;
                let _ = sock.send_to(&data, to).await;
            });
        }
    });
    (addr, tx)
}

async fn measure(label: &str, a_ms: u32, b_ms: u32) -> (u128, u128) {
    let stop = Arc::new(AtomicBool::new(false));
    let (relay_addr, wire) = relay(a_ms, b_ms, stop.clone()).await;
    let phone = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mac = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
    let sink = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    wire.send((phone.local_addr().unwrap(), mac.local_addr().unwrap(), sink.local_addr().unwrap())).unwrap();

    // The Mac echoes.
    {
        let mac = mac.clone();
        let stop = stop.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 64];
            while !stop.load(Ordering::Relaxed) {
                if let Ok(Ok((n, from))) =
                    tokio::time::timeout(Duration::from_millis(50), mac.recv_from(&mut buf)).await
                {
                    let _ = mac.send_to(&buf[..n], from).await;
                }
            }
        });
    }
    // Duress: bulk flows through the same relay, as fast as they go.
    for _ in 0..BULK_FLOWS {
        let stop = stop.clone();
        tokio::spawn(async move {
            let bulk = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let data = vec![0xabu8; BULK_BYTES];
            while !stop.load(Ordering::Relaxed) {
                let _ = bulk.send_to(&data, relay_addr).await;
                tokio::time::sleep(Duration::from_micros(200)).await;
            }
        });
    }
    tokio::spawn(async move {
        let mut buf = vec![0u8; 2048];
        loop {
            if sink.recv_from(&mut buf).await.is_err() {
                break;
            }
        }
    });
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut rtts = Vec::with_capacity(PINGS);
    let mut buf = [0u8; 64];
    for i in 0..PINGS {
        let seq = (i as u32).to_be_bytes();
        let start = Instant::now();
        phone.send_to(&seq, relay_addr).await.unwrap();
        loop {
            let (n, _) = tokio::time::timeout(Duration::from_secs(2), phone.recv_from(&mut buf))
                .await
                .expect("a ping came back")
                .unwrap();
            if buf[..n] == seq {
                break;
            }
        }
        rtts.push(start.elapsed().as_millis());
    }
    stop.store(true, Ordering::Relaxed);
    rtts.sort_unstable();
    let p50 = rtts[PINGS / 2];
    let p95 = rtts[(PINGS * 95).div_ceil(100) - 1];
    println!(
        "peer-relay-rtt {label} legs={a_ms}+{b_ms}ms bulk={BULK_FLOWS} n={PINGS} p50={p50}ms p95={p95}ms"
    );
    (p50, p95)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_far_from_pop_pair_relays_through_its_peer() {
    let vm = PeerRelayOffer {
        device_id: "cloud-vm".into(),
        user_id: "u1".into(),
        url: "https://cloud-vm.example/v1/relay".into(),
        at_ms: 1_800_000_000_000,
        ..Default::default()
    };
    let candidates = [PeerCandidate { offer: &vm, a_ms: PEER_A_MS, b_ms: PEER_B_MS }];
    let choice = choose_on("u1", "phone", "mac", POP_A_MS, POP_B_MS, &candidates, vm.at_ms);
    assert!(matches!(&choice, RelayChoice::Peer { device_id, .. } if device_id == "cloud-vm"));

    let (_, pop_p95) = measure("before(pop)", POP_A_MS, POP_B_MS).await;
    let (_, peer_p95) = measure("after(peer)", PEER_A_MS, PEER_B_MS).await;
    assert!(peer_p95 < pop_p95, "the peer path is shorter under the same load: {peer_p95} vs {pop_p95}");
}
