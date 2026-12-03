//! The abuse limits on real nftables (root only, `#[ignore]`): run it with
//! `scripts/cmux-vmd/abuse-limits-test.sh`, which gives it a private network and mount namespace,
//! so nothing on the host changes.
//!
//! One slot is built with `net::setup`, exactly as a machine's, and traffic leaves from inside its
//! namespace (as a guest's does after the namespace's SNAT) through the host's forward chain to a
//! "sink" namespace on 198.51.100.0/24 standing in for the internet. Each limit is measured off and
//! then on, so the test shows the limit, not the topology, is what stops the traffic.
#![cfg(target_os = "linux")]

use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cmux_vmd::net::{self, Egress, Limits, Slot};

const SINK: &str = "198.51.100.2";

fn sh(cmd: &str) {
    let st = std::process::Command::new("sh").args(["-c", cmd]).status().unwrap();
    assert!(st.success(), "failed: {cmd}");
}

/// Run `f` on a thread inside network namespace `ns`.
fn in_netns<T: Send + 'static>(ns: &str, f: impl FnOnce() -> T + Send + 'static) -> T {
    let path = format!("/run/netns/{ns}");
    std::thread::spawn(move || {
        enter(&path);
        f()
    })
    .join()
    .unwrap()
}

fn enter(path: &str) {
    let fd = std::fs::File::open(path).unwrap();
    // SAFETY: setns on an open namespace fd moves only this thread.
    assert_eq!(unsafe { libc::setns(fd.as_raw_fd(), libc::CLONE_NEWNET) }, 0, "setns {path}");
}

#[derive(Debug, Clone)]
struct Conn {
    port: u16,
    peer: IpAddr,
    bytes: usize,
    first: Option<Instant>,
    last: Option<Instant>,
}

type Log = Arc<Mutex<Vec<Conn>>>;

/// Listeners on 80 and 25 in the sink namespace that read everything and log each connection.
fn start_sink(log: &Log) {
    for port in [80u16, 25] {
        let log = Arc::clone(log);
        std::thread::spawn(move || {
            enter("/run/netns/sink");
            let l = TcpListener::bind((SINK, port)).unwrap();
            for s in l.incoming() {
                let Ok(mut s) = s else { continue };
                // Logged here, on accept, so the connect's caller can read it at once.
                let Ok(peer) = s.peer_addr() else { continue };
                let i = {
                    let mut g = log.lock().unwrap_or_else(|p| p.into_inner());
                    g.push(Conn { port, peer: peer.ip(), bytes: 0, first: None, last: None });
                    g.len() - 1
                };
                let log = Arc::clone(&log);
                std::thread::spawn(move || {
                    let mut buf = vec![0u8; 64 * 1024];
                    while let Ok(n) = s.read(&mut buf) {
                        if n == 0 {
                            break;
                        }
                        let mut g = log.lock().unwrap_or_else(|p| p.into_inner());
                        let c = &mut g[i];
                        let now = Instant::now();
                        c.first.get_or_insert(now);
                        c.last = Some(now);
                        c.bytes += n;
                    }
                });
            }
        });
    }
    // Listeners up before the first connect.
    std::thread::sleep(Duration::from_millis(200));
}

fn sink(port: u16) -> SocketAddr {
    format!("{SINK}:{port}").parse().unwrap()
}

/// Try `n` connections at once from the slot; how many got through.
fn burst_connects(ns: &str, n: usize) -> usize {
    in_netns(ns, move || {
        let threads: Vec<_> = (0..n)
            .map(|_| {
                std::thread::spawn(|| {
                    TcpStream::connect_timeout(&sink(80), Duration::from_millis(700)).is_ok()
                })
            })
            .collect();
        threads.into_iter().map(|t| t.join().unwrap()).filter(|ok| *ok).count()
    })
}

/// Send as fast as possible for `secs`; the sink's bytes per second on that connection.
fn throughput(ns: &str, log: &Log, secs: u64) -> f64 {
    let before = seen(log);
    in_netns(ns, move || {
        let mut s = TcpStream::connect_timeout(&sink(80), Duration::from_secs(2)).unwrap();
        s.set_write_timeout(Some(Duration::from_millis(500))).unwrap();
        let chunk = vec![7u8; 64 * 1024];
        let end = Instant::now() + Duration::from_secs(secs);
        while Instant::now() < end {
            let _ = s.write(&chunk);
        }
    });
    std::thread::sleep(Duration::from_millis(300));
    let g = log.lock().unwrap_or_else(|p| p.into_inner());
    // The connection that carried data: a burst's late accepts (no bytes) can land after `before`.
    let c = g[before..]
        .iter()
        .filter(|c| c.port == 80)
        .max_by_key(|c| c.bytes)
        .expect("the sink saw the connection");
    let (Some(first), Some(last)) = (c.first, c.last) else {
        panic!("the sink read no bytes on the throughput connection: {c:?}")
    };
    let span = last.duration_since(first).as_secs_f64().max(0.001);
    c.bytes as f64 / span
}

/// The source address of the newest connection the sink accepted after `seen_before` (waits up
/// to 2 s: the client's connect can return before the sink's accept loop has run).
fn last_peer(log: &Log, seen_before: usize) -> IpAddr {
    let end = Instant::now() + Duration::from_secs(2);
    loop {
        {
            let g = log.lock().unwrap_or_else(|p| p.into_inner());
            if g.len() > seen_before {
                return g[g.len() - 1].peer;
            }
        }
        assert!(Instant::now() < end, "the sink logged no new connection");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Whether the host (this namespace) can open a connection to `addr` inside the slot.
fn front_door(addr: &SocketAddr) -> bool {
    TcpStream::connect_timeout(addr, Duration::from_millis(700)).is_ok()
}

fn seen(log: &Log) -> usize {
    log.lock().unwrap_or_else(|p| p.into_inner()).len()
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "root only: run scripts/cmux-vmd/abuse-limits-test.sh"]
async fn abuse_limits_hold_on_real_nftables() {
    assert_eq!(unsafe { libc::geteuid() }, 0, "run as root, in the script's private namespaces");
    // The uplink: the host side of a veth to the sink, which routes the pool back to us.
    sh("ip link set lo up \
        && ip netns add sink \
        && ip link add up0 type veth peer name sk0 \
        && ip link set sk0 netns sink \
        && ip addr add 198.51.100.1/24 dev up0 && ip link set up0 up \
        && ip -n sink link set lo up \
        && ip -n sink addr add 198.51.100.2/24 dev sk0 && ip -n sink link set sk0 up \
        && ip -n sink route add 203.0.113.0/24 via 198.51.100.1");
    let log: Log = Arc::default();
    start_sink(&log);

    let slot = Slot { n: 5 };
    let ns = slot.netns();
    let mut report = Vec::new();

    // --- Off: the default limits nothing. ---
    net::init_host(false, &Limits::default()).await.unwrap();
    net::setup(&slot, &Egress::Internet).await.unwrap();
    let n = seen(&log);
    let smtp_ok =
        in_netns(&ns, || TcpStream::connect_timeout(&sink(25), Duration::from_secs(1)).is_ok());
    assert!(smtp_ok, "tcp/25 reaches the sink with no limits");
    assert_eq!(last_peer(&log, n).to_string(), "198.51.100.1", "masquerade to the host's address");
    let conns_off = burst_connects(&ns, 100);
    assert_eq!(conns_off, 100, "every connection gets through with no rate limit");
    let bw_off = throughput(&ns, &log, 2);
    report.push(format!(
        "off: tcp/25 open, {conns_off}/100 burst connects, {:.1} MB/s",
        bw_off / 1e6
    ));

    // --- On. ---
    let limits = Limits {
        block_smtp: true,
        new_conns_per_sec: 10,
        egress_mbit: 8,
        egress_pool: vec!["203.0.113.7".parse().unwrap(), "203.0.113.8".parse().unwrap()],
    };
    net::init_host(false, &limits).await.unwrap();
    net::apply_egress(&slot, &Egress::Internet).await.unwrap();

    let smtp_ok =
        in_netns(&ns, || TcpStream::connect_timeout(&sink(25), Duration::from_secs(1)).is_ok());
    assert!(!smtp_ok, "tcp/25 is dropped");
    let c = net::abuse_counters().await.unwrap()[&5];
    assert!(c.smtp_packets >= 1, "the drop is counted: {c:?}");

    let n = seen(&log);
    let web_ok =
        in_netns(&ns, || TcpStream::connect_timeout(&sink(80), Duration::from_secs(1)).is_ok());
    assert!(web_ok, "other ports still pass");
    let want_ip = limits.egress_ip(&slot).unwrap();
    assert_eq!(last_peer(&log, n), IpAddr::V4(want_ip), "the slot leaves through its pool address");

    // Let the bucket refill, then 100 at once: the burst (20) and about a second's rate pass.
    std::thread::sleep(Duration::from_secs(3));
    let conns_on = burst_connects(&ns, 100);
    assert!((10..=35).contains(&conns_on), "{conns_on}/100 got through a 10/s, burst 20 limit");
    let c = net::abuse_counters().await.unwrap()[&5];
    assert!(c.rate_packets >= 60, "the refused connects are counted: {c:?}");

    std::thread::sleep(Duration::from_secs(2));
    let bw_on = throughput(&ns, &log, 4);
    // 8 Mbit/s is 1 MB/s; the one-second burst lets a 4 s run average up to ~1.25 MB/s.
    assert!(bw_on < 1.6e6, "capped to 8 Mbit/s: {:.2} MB/s", bw_on / 1e6);
    assert!(bw_on > 0.5e6, "the cap still passes traffic: {:.2} MB/s", bw_on / 1e6);
    assert!(bw_off > 5.0 * bw_on, "off ({bw_off}) is far above on ({bw_on})");
    let c = net::abuse_counters().await.unwrap()[&5];
    assert!(c.bw_packets > 0, "over-cap packets are counted: {c:?}");
    report.push(format!(
        "on: tcp/25 dropped ({} counted), {conns_on}/100 burst connects ({} refused, counted), \
         {:.2} MB/s under an 8 Mbit/s cap, source {want_ip}",
        c.smtp_packets,
        c.rate_packets,
        bw_on / 1e6
    ));

    // --- Quarantine: an established flow stops, new ones fail; release restores. ---
    // The front door: the host connects to a listener on the machine's address (host output,
    // not forward), as ingress does.
    let front: SocketAddr = format!("{}:8080", slot.ns_ip()).parse().unwrap();
    let ns3 = ns.clone();
    std::thread::spawn(move || {
        enter(&format!("/run/netns/{ns3}"));
        let l = TcpListener::bind(front).unwrap();
        for s in l.incoming() {
            drop(s);
        }
    });
    std::thread::sleep(Duration::from_millis(200));
    assert!(front_door(&front), "the host reaches the machine before quarantine");
    std::thread::sleep(Duration::from_secs(3));
    let before = seen(&log);
    let (tx, rx) = std::sync::mpsc::channel::<()>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let ns2 = ns.clone();
    let writer = std::thread::spawn(move || {
        enter(&format!("/run/netns/{ns2}"));
        let mut s = TcpStream::connect_timeout(&sink(80), Duration::from_secs(2)).unwrap();
        s.write_all(b"before").unwrap();
        tx.send(()).unwrap();
        done_rx.recv().unwrap();
        s.set_write_timeout(Some(Duration::from_millis(200))).unwrap();
        let _ = s.write_all(b"after-quarantine");
    });
    rx.recv().unwrap();
    std::thread::sleep(Duration::from_millis(300));
    let seen_before = log.lock().unwrap_or_else(|p| p.into_inner())[before].bytes;
    assert_eq!(seen_before, 6);
    net::quarantine(&slot).await.unwrap();
    done_tx.send(()).unwrap();
    writer.join().unwrap();
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(
        log.lock().unwrap_or_else(|p| p.into_inner())[before].bytes,
        6,
        "nothing passes an established flow"
    );
    assert_eq!(burst_connects(&ns, 3), 0, "no new connection while quarantined");
    assert!(!front_door(&front), "the host cannot reach a quarantined machine (front door)");
    net::release(&slot).await.unwrap();
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(burst_connects(&ns, 3), 3, "release restores egress");
    assert!(front_door(&front), "release restores the front door");
    report.push(
        "quarantine: established flow cut, 0/3 new, host->machine refused; release: 3/3, host->machine ok"
            .into(),
    );

    // --- Allow-list: only the listed CIDRs. ---
    net::apply_egress(&slot, &Egress::Allow { cidrs: vec!["198.51.100.2/32".into()] })
        .await
        .unwrap();
    assert_eq!(burst_connects(&ns, 3), 3, "a listed address passes");
    net::apply_egress(&slot, &Egress::Allow { cidrs: vec!["192.0.2.1/32".into()] }).await.unwrap();
    assert_eq!(burst_connects(&ns, 3), 0, "an unlisted one does not");
    report.push("allow-list: listed 3/3, unlisted 0/3".into());

    // --- Teardown leaves no counters behind. ---
    net::teardown(&slot).await.unwrap();
    assert!(!net::abuse_counters().await.unwrap().contains_key(&5));

    for line in &report {
        println!("abuse-limits: {line}");
    }
}
