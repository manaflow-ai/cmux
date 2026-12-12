use super::*;

use tokio::io::AsyncWriteExt;

use super::super::{CarrierAnswer, Tickets, Timings};

/// A platform that lists no machines.
struct NoPeers;

#[async_trait::async_trait]
impl Tickets for NoPeers {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no peers here".into())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("no connect here".into())
    }
}

#[derive(Clone, Default)]
struct Lines(Arc<Mutex<Vec<u8>>>);

impl Lines {
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.0.lock().unwrap_or_else(|e| e.into_inner())).into_owned()
    }
}

impl std::io::Write for Lines {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Fire 62, 2026-12-06: acpmux's direct port (*:47791) was open to the internet on four hosts;
/// the Noise handshake refused every stranger, but the log said only `peer=Tcp`, never from
/// where. Each refused or timed-out direct connection's line now names its source address.
#[tokio::test(flavor = "current_thread")]
async fn a_refused_or_silent_direct_connection_logs_its_source_address() {
    let lines = Lines::default();
    let writer = lines.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("info"))
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .with_writer(move || writer.clone())
        .finish();
    let _logs = tracing::subscriber::set_default(subscriber);

    let timings = Timings { handshake: Duration::from_millis(300), ..Timings::default() };
    let carrier = HubCarrier::new(Arc::new(NoPeers), [7u8; 32], timings);
    let websocket: SocketAddr = "127.0.0.1:1".parse().unwrap_or_else(|_| unreachable!());
    let incoming = Arc::new(Incoming { carrier: carrier.clone(), websocket });
    carrier.direct.set_incoming(&incoming);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let at = listener.local_addr().expect("listening address");
    let serving = carrier.serve_direct(listener);

    // An HTTP probe, as a scanner sends: refused on its first frame ("GET " read as a length).
    let mut probe = tokio::net::TcpStream::connect(at).await.expect("connect");
    let probe_from = probe.local_addr().expect("probe address");
    probe.write_all(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n").await.expect("probe");
    // A connection that sends nothing: dropped at the handshake bound.
    let silent = tokio::net::TcpStream::connect(at).await.expect("connect");
    let silent_from = silent.local_addr().expect("silent address");

    let (mut refused, mut dropped) = (false, false);
    let deadline = Instant::now() + Duration::from_secs(20);
    let log = loop {
        let log = lines.text();
        for line in log.lines() {
            if line.contains("a circuit was refused") && line.contains(&probe_from.to_string()) {
                refused = true;
            }
            if line.contains("handshake took over") && line.contains(&silent_from.to_string()) {
                dropped = true;
            }
        }
        if refused && dropped {
            break log;
        }
        assert!(
            Instant::now() < deadline,
            "no line names {probe_from} refused and {silent_from} dropped:\n{log}"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    assert!(!log.contains("was admitted"), "a stranger was admitted:\n{log}");
    drop((probe, silent));
    serving.abort();
}

#[test]
fn only_private_and_loopback_addresses_take_the_direct_path() {
    for yes in [
        "10.138.0.38",
        "172.16.0.1",
        "192.168.1.2",
        "127.0.0.1",
        "::1",
        "fd00::1",
        "::ffff:10.0.0.1",
    ] {
        assert!(private_address(yes.parse().unwrap()), "{yes}");
    }
    for no in ["8.8.8.8", "100.127.178.43", "fd7a:115c:a1e0::1", "2600::1", "::ffff:1.1.1.1"] {
        assert!(!private_address(no.parse().unwrap()), "{no}");
    }
}

#[test]
fn the_ipv4_lookup_returns_ipv4_addresses_on_the_asked_port() {
    let found = lookup_v4("localhost", 47791).unwrap();
    assert!(!found.is_empty());
    assert!(found.iter().all(|a| a.is_ipv4() && a.port() == 47791), "{found:?}");
    assert!(lookup_v4("127.0.0.1", 9).unwrap().contains(&"127.0.0.1:9".parse().unwrap()));
    assert!(lookup_v4("bad\0name", 9).is_err());
}

#[test]
fn the_direct_address_is_the_first_private_non_loopback_one() {
    let all = ["127.0.0.1:1", "100.64.0.2:1", "10.138.0.105:1", "10.138.0.7:1"]
        .map(|a| a.parse::<SocketAddr>().unwrap());
    assert_eq!(first_direct(all), Some("10.138.0.105:1".parse().unwrap()));
    assert_eq!(first_direct(["127.0.0.1:1".parse::<SocketAddr>().unwrap()]), None);
}

#[tokio::test]
async fn a_numeric_private_name_resolves_by_the_ipv4_fallback() {
    assert_eq!(
        resolve_v4("10.138.0.105", 47791).await,
        Some("10.138.0.105:47791".parse().unwrap())
    );
    assert_eq!(resolve_v4("127.0.0.1", 47791).await, None);
}

#[test]
fn a_miss_holds_a_machine_off_the_direct_path() {
    let direct = Direct::default();
    assert!(!direct.held_off("k"));
    direct.miss("k");
    assert!(direct.held_off("k"));
    assert!(!direct.held_off("other"));
}
