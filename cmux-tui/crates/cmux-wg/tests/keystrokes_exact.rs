//! Every keystroke reaches the far end exactly once, in order, when the
//! underlay sends datagrams twice (Leo, 2026-11-29: "THE TERMINAL THING" /
//! "THE TYPING THE BEHAVIOUR ETC").
//!
//! The phone's link copies each Input-class datagram onto a second live path
//! (cmux#67158, RFD 0229 Next 2) and replays recent datagrams after a route
//! change. Both rely on WireGuard's replay window (and the tunnel's TCP) to
//! drop the copy. This gate sends every datagram twice, the copy right after
//! it or one datagram late (reordered), and fails if the Mac's side reads a
//! key twice, misses one or reads them out of order. The clock is Tokio's
//! paused clock.

use std::io;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;

use cmux_transport::PathId;
use cmux_wg::testing::config_pair;
use cmux_wg::testing::sim::{LinkProfile, SimNet};
use cmux_wg::{Origin, Received, SocketPath, Underlay, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const CLIENT: &str = "192.0.2.120:51820";
const SERVER: &str = "192.0.2.121:51820";
const KEYS: usize = 2000;

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

/// Sends each datagram twice: at once (`late: false`) or after the next one
/// (`late: true`, so the copy arrives out of order).
struct Doubling<U> {
    inner: U,
    late: bool,
    held: Option<Vec<u8>>,
    copies: &'static AtomicU64,
}

impl<U: Underlay> Doubling<U> {
    fn outgoing(&mut self, datagram: &[u8], send: impl Fn(&mut U, &[u8])) {
        send(&mut self.inner, datagram);
        if self.late {
            if let Some(previous) = self.held.replace(datagram.to_vec()) {
                send(&mut self.inner, &previous);
                self.copies.fetch_add(1, Ordering::Relaxed);
            }
        } else {
            send(&mut self.inner, datagram);
            self.copies.fetch_add(1, Ordering::Relaxed);
        }
    }
}

impl<U: Underlay> Underlay for Doubling<U> {
    fn send(&mut self, datagram: &[u8]) {
        self.outgoing(datagram, |inner, bytes| inner.send(bytes));
    }
    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.outgoing(datagram, |inner, bytes| inner.send_on(path, bytes));
    }
    fn flush(&mut self) {
        self.inner.flush();
    }
    fn backlogged(&self) -> bool {
        self.inner.backlogged()
    }
    fn poll_flush(&mut self, cx: &mut Context<'_>) -> Poll<()> {
        self.inner.poll_flush(cx)
    }
    fn poll_recv(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
        self.inner.poll_recv(cx, buffer)
    }
    fn authenticated(&mut self, origin: Origin) {
        self.inner.authenticated(origin);
    }
    fn has_peer(&self) -> bool {
        self.inner.has_peer()
    }
    fn peer_hint(&self) -> Option<SocketAddr> {
        self.inner.peer_hint()
    }
}

/// Types `KEYS` keys one at a time and returns what the server read and what
/// came back as echo, plus how many datagram copies went out.
async fn type_keys(late: bool) -> (Vec<u8>, Vec<u8>, u64) {
    static COPIES: AtomicU64 = AtomicU64::new(0);
    COPIES.store(0, Ordering::Relaxed);
    let sim = SimNet::new();
    sim.set_link(
        addr(CLIENT),
        addr(SERVER),
        LinkProfile { latency: Duration::from_millis(20), ..Default::default() },
    );
    let configs = config_pair(addr(SERVER));
    let doubling = |inner| Doubling { inner, late, held: None, copies: &COPIES };
    let server = WgNet::start_with_underlay(
        configs.server,
        doubling(SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None)),
    )
    .unwrap();
    let mut listener = server.listen(7000).await.unwrap();
    let (got_tx, got_rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let mut stream = listener.accept().await.expect("accept");
        let mut got = Vec::new();
        let mut buffer = [0u8; 4096];
        while got.len() < KEYS {
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    got.extend_from_slice(&buffer[..n]);
                    stream.write_all(&buffer[..n]).await.expect("echo");
                }
            }
        }
        // Anything past the last key would be a doubled one.
        if let Ok(Ok(n)) =
            tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buffer)).await
        {
            got.extend_from_slice(&buffer[..n]);
        }
        let _ = got_tx.send(got);
        let _ = stream.shutdown().await;
    });
    let client = WgNet::start_with_underlay(
        configs.client,
        doubling(SocketPath::new(sim.bind(addr(CLIENT)).unwrap(), Some(addr(SERVER)))),
    )
    .unwrap();
    let stream = client.connect(SocketAddr::new(configs.server_v4, 7000)).await.unwrap();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut echo = Vec::new();
    let mut buffer = [0u8; 4096];
    for key in 0..KEYS {
        writer.write_all(&[(key % 251) as u8]).await.unwrap();
        tokio::time::sleep(Duration::from_millis(15)).await;
        while let Ok(Ok(n)) = tokio::time::timeout(Duration::ZERO, reader.read(&mut buffer)).await {
            if n == 0 {
                break;
            }
            echo.extend_from_slice(&buffer[..n]);
        }
    }
    while echo.len() < KEYS {
        match tokio::time::timeout(Duration::from_secs(10), reader.read(&mut buffer)).await {
            Ok(Ok(n)) if n > 0 => echo.extend_from_slice(&buffer[..n]),
            _ => break,
        }
    }
    let got = got_rx.await.expect("server result");
    client.shutdown().await;
    server.shutdown().await;
    (got, echo, COPIES.load(Ordering::Relaxed))
}

fn expected() -> Vec<u8> {
    (0..KEYS).map(|key| (key % 251) as u8).collect()
}

#[tokio::test(start_paused = true)]
async fn every_key_arrives_once_when_each_datagram_goes_twice() {
    let (got, echo, copies) = type_keys(false).await;
    eprintln!(
        "KEYS_EXACT copy=at-once keys={KEYS} server_read={} echo={} copies={copies}",
        got.len(),
        echo.len()
    );
    assert!(copies as usize >= KEYS, "the underlay doubled every datagram: {copies}");
    assert_eq!(got, expected(), "the server read each key once, in order");
    assert_eq!(echo, expected(), "the echo came back once, in order");
}

#[tokio::test(start_paused = true)]
async fn every_key_arrives_once_when_each_copy_arrives_late() {
    let (got, echo, copies) = type_keys(true).await;
    eprintln!(
        "KEYS_EXACT copy=late keys={KEYS} server_read={} echo={} copies={copies}",
        got.len(),
        echo.len()
    );
    assert!(copies as usize >= KEYS, "the underlay doubled every datagram: {copies}");
    assert_eq!(got, expected(), "the server read each key once, in order");
    assert_eq!(echo, expected(), "the echo came back once, in order");
}
