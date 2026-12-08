//! RFD 0142 M3: a PoP upgrade under load, with and without the handoff.
//!
//! Eight phones run the echo test (a 512-byte ping every 5 ms each, so
//! 1600 datagrams a second through the PoP each way), half to a plain Mac and
//! half to a hop/1 Mac. One second in, the PoP restarts:
//!
//! - BEFORE (no handoff): the old process ends and a new one binds the same
//!   port with no allocations, today's upgrade.
//! - AFTER (handoff): a successor takes the sockets and every allocation's
//!   leg state over the handoff socket and the old process exits.
//!
//! Each prints one `m3-handoff {json}` line: pings sent and lost, the worst
//! ping RTT (the gap a ping caught in the restart saw), and the restart time.

#![cfg(unix)]

use std::net::SocketAddr;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use cmux_hop_relay::bench::{
    MacConfig, Path, PhoneRun, TEST_ECHO, mac_serve, phone_handshake, phone_run,
};
use cmux_hop_relay::server::{Pop, PopConfig};
use serde_json::{Value, json};
use tokio::net::UdpSocket;

const SESSIONS: usize = 8;

async fn udp() -> UdpSocket {
    UdpSocket::bind("127.0.0.1:0").await.unwrap()
}

fn config(bind: SocketAddr, handoff: Option<PathBuf>) -> PopConfig {
    let mut config = PopConfig::lab(bind);
    config.handoff_socket = handoff;
    config
}

/// Runs the sessions across one restart; returns the summary line's JSON.
async fn restart_under_load(handoff: bool) -> Value {
    let dir = cmux_unix_socket::short_test_dir("hopm3");
    let path = dir.path().join("handoff.sock");
    let socket = handoff.then(|| path.clone());
    let old = Pop::bind(config("127.0.0.1:0".parse().unwrap(), socket.clone())).await.unwrap();
    let addr = old.local_addr().unwrap();
    let old_task = tokio::spawn(old.run());

    let mut macs = Vec::new();
    let mut phones = Vec::new();
    for i in 0..SESSIONS {
        let ticket = format!("m3-{handoff}-{i}");
        let (mut phone, relayed) = Path::bind(udp().await, addr, ticket.as_bytes()).await.unwrap();
        let mut mac = if i % 2 == 0 {
            Path::plain(udp().await, relayed)
        } else {
            Path::hop(udp().await, relayed)
        };
        let cfg = MacConfig { fps: 60, frame_bytes: 900, bulk_bytes: 1200, ..Default::default() };
        macs.push(tokio::spawn(async move { mac_serve(&mut mac, &cfg).await }));
        phone_handshake(&mut phone, Duration::from_secs(10)).await.unwrap();
        phones.push(phone);
    }
    let runs: Vec<_> = phones
        .into_iter()
        .map(|mut phone| {
            tokio::spawn(async move {
                let run = PhoneRun {
                    test: TEST_ECHO,
                    duration: Duration::from_secs(3),
                    interval: Duration::from_millis(5),
                    ping_bytes: 512,
                };
                phone_run(&mut phone, &run).await
            })
        })
        .collect();

    tokio::time::sleep(Duration::from_secs(1)).await;
    let restart = Instant::now();
    let rebound = if handoff {
        let new = Pop::take_over(config(addr, socket), &path).await.unwrap();
        let restart_ms = restart.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(new.local_addr().unwrap(), addr);
        tokio::spawn(new.run());
        // The old PoP returns once everything is sent.
        tokio::time::timeout(Duration::from_secs(5), old_task).await.unwrap().unwrap().unwrap();
        Some(restart_ms)
    } else {
        old_task.abort();
        let _ = old_task.await;
        let mut bound = None;
        while bound.is_none() && restart.elapsed() < Duration::from_secs(2) {
            match Pop::bind(config(addr, None)).await {
                Ok(new) => {
                    tokio::spawn(new.run());
                    bound = Some(restart.elapsed().as_secs_f64() * 1000.0);
                }
                Err(_) => tokio::time::sleep(Duration::from_millis(5)).await,
            }
        }
        bound
    };

    let mut results = Vec::new();
    for run in runs {
        results.push(run.await.unwrap());
    }
    for mac in macs {
        mac.abort();
    }
    let sum = |key: &str| results.iter().map(|r| r[key].as_u64().unwrap()).sum::<u64>();
    let worst = |key: &str| {
        results.iter().filter_map(|r| r["rtt_ms"][key].as_f64()).fold(0.0_f64, f64::max)
    };
    json!({
        "mode": if handoff { "handoff" } else { "restart" },
        "sessions": SESSIONS,
        "sent": sum("sent"),
        "lost": sum("lost"),
        "app_resends": sum("app_resends"),
        "rtt_ms_max": worst("max"),
        "rtt_ms_p99_worst": worst("p99"),
        "restart_ms": rebound,
        "phone_leg_0": results[0]["leg"],
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_upgrade_with_the_handoff_loses_no_datagram_under_load() {
    let before = restart_under_load(false).await;
    println!("m3-handoff {before}");
    let after = restart_under_load(true).await;
    println!("m3-handoff {after}");
    // BEFORE: the new PoP knows none of the sessions, so every ping from the
    // restart on goes unanswered.
    assert!(before["lost"].as_u64().unwrap() > 1_000, "{before}");
    // AFTER: every ping is answered, and the one caught in the restart waits
    // for the handoff, not for an app resend.
    assert!(after["sent"].as_u64().unwrap() > 4_000, "{after}");
    assert_eq!(after["lost"], 0, "{after}");
    assert!(after["rtt_ms_max"].as_f64().unwrap() < 250.0, "{after}");
}
