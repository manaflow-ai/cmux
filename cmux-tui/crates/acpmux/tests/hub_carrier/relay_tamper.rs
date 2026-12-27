//! A relay that replays or reorders the records of a stream: the stream ends at the first one.

use super::*;

/// What the tampering relay does to the next record A sends once armed.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Tamper {
    /// Sends the record twice.
    Duplicate,
    /// Holds the record and sends it after the one that follows.
    Reorder,
}

/// A relay in the middle that replays or reorders A's ciphertext: a TCP proxy that parses the
/// WebSocket frames A's circuit sends the relay and, once armed, duplicates or swaps whole
/// binary frames verbatim (each is one Noise record on a `relay+ws` circuit).
struct TamperProxy {
    port: u16,
    armed: Arc<std::sync::Mutex<Option<Tamper>>>,
    met: Arc<std::sync::Mutex<Vec<(Tamper, Path)>>>,
}

/// Which of A's connections carried the stream.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Path {
    /// The one that joined the circuit the relay allocated.
    Joined,
    /// The one that asked for it (`connect`): B had a parked socket, so it is the circuit itself.
    Direct,
}

impl TamperProxy {
    async fn start(target: SocketAddr) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let armed = Arc::new(std::sync::Mutex::new(None));
        let met = Arc::new(std::sync::Mutex::new(Vec::new()));
        let (shared, seen) = (armed.clone(), met.clone());
        tokio::spawn(async move {
            while let Ok((inbound, _)) = listener.accept().await {
                let Ok(outbound) = tokio::net::TcpStream::connect(target).await else { continue };
                let (armed, met) = (shared.clone(), seen.clone());
                tokio::spawn(async move {
                    let (mut ir, mut iw) = inbound.into_split();
                    let (or, mut ow) = outbound.into_split();
                    let mut or = or;
                    let up = tamper_upstream(&mut ir, &mut ow, &armed, &met);
                    let down = tokio::io::copy(&mut or, &mut iw);
                    tokio::select! {
                        _ = up => {}
                        _ = down => {}
                    }
                });
            }
        });
        Self { port, armed, met }
    }

    fn arm(&self, tamper: Tamper) {
        *self.armed.lock().unwrap() = Some(tamper);
    }

    /// The tamperings that met a record, and on which path.
    fn met(&self) -> Vec<(Tamper, Path)> {
        self.met.lock().unwrap().clone()
    }
}

/// One whole WebSocket frame a client sent: its opcode, its unmasked payload and its bytes.
fn next_frame(buf: &[u8]) -> Option<(u8, Vec<u8>, usize)> {
    if buf.len() < 2 {
        return None;
    }
    let opcode = buf[0] & 0x0f;
    let masked = buf[1] & 0x80 != 0;
    let (len, mut at) = match buf[1] & 0x7f {
        126 if buf.len() >= 4 => (u16::from_be_bytes([buf[2], buf[3]]) as usize, 4),
        127 if buf.len() >= 10 => (u64::from_be_bytes(buf[2..10].try_into().unwrap()) as usize, 10),
        126 | 127 => return None,
        n => (n as usize, 2),
    };
    let mask = if masked {
        let key: [u8; 4] = buf.get(at..at + 4)?.try_into().unwrap();
        at += 4;
        Some(key)
    } else {
        None
    };
    let payload = buf.get(at..at + len)?;
    let payload = match mask {
        Some(key) => payload.iter().enumerate().map(|(i, b)| b ^ key[i % 4]).collect(),
        None => payload.to_vec(),
    };
    Some((opcode, payload, at + len))
}

async fn tamper_upstream(
    from: &mut tokio::net::tcp::OwnedReadHalf,
    to: &mut tokio::net::tcp::OwnedWriteHalf,
    armed: &std::sync::Mutex<Option<Tamper>>,
    met: &std::sync::Mutex<Vec<(Tamper, Path)>>,
) {
    let mut buf = Vec::new();
    let mut chunk = vec![0u8; 16 * 1024];
    // Before the HTTP upgrade completes the bytes pass as they are.
    let mut upgraded = false;
    // Only A's circuit is tampered: the connection that joins a circuit as its client, or the one
    // that asks for it (`connect`), which carries the stream itself when B has a parked join.
    let mut dialer: Option<Option<Path>> = None;
    let mut held: Option<Vec<u8>> = None;
    loop {
        let n = match from.read(&mut chunk).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        if !upgraded {
            let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
            if to.write_all(&buf[..end + 4]).await.is_err() {
                return;
            }
            buf.drain(..end + 4);
            upgraded = true;
        }
        while let Some((opcode, payload, size)) = next_frame(&buf) {
            let frame: Vec<u8> = buf.drain(..size).collect();
            if opcode == 1 && dialer.is_none() {
                let control = String::from_utf8_lossy(&payload);
                dialer = Some(if control.contains("\"connect\"") {
                    Some(Path::Direct)
                } else if control.contains("\"join\"") && control.contains("\"client\"") {
                    Some(Path::Joined)
                } else {
                    None
                });
            }
            let mut out = vec![frame.clone()];
            if opcode == 2
                && let Some(Some(path)) = dialer
            {
                if let Some(first) = held.take() {
                    out = vec![frame.clone(), first];
                    met.lock().unwrap().push((Tamper::Reorder, path));
                } else {
                    let tamper = armed.lock().unwrap().take();
                    if tamper == Some(Tamper::Duplicate) {
                        met.lock().unwrap().push((Tamper::Duplicate, path));
                    }
                    match tamper {
                        Some(Tamper::Duplicate) => out = vec![frame.clone(), frame.clone()],
                        Some(Tamper::Reorder) => {
                            held = Some(frame.clone());
                            out = vec![];
                        }
                        None => {}
                    }
                }
            }
            for frame in out {
                if to.write_all(&frame).await.is_err() {
                    return;
                }
            }
        }
    }
}

/// A relay replaying or reordering A's records ends the stream at B's first check, and what A
/// sent reaches B's service at most once (the stateless Noise transport's receive nonce must
/// be the next one, `SecureLink::receive`).
///
/// A's first stream mostly joins a circuit, its later ones run on their own `connect`: each
/// tampering meets both.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_replayed_or_reordered_record_closes_the_stream() {
    let _ = HERMETIC;
    let (duplicate, reorder) = ((Tamper::Duplicate, 1), (Tamper::Reorder, 2));
    let mut met = Vec::new();
    // Which path a pair's first stream takes is a race with B's parked sockets, so fresh pairs
    // run until each tampering met both. Every one of them must close its stream.
    for _ in 0..12 {
        met.extend(tampered_streams([duplicate, reorder, duplicate]).await);
        met.extend(tampered_streams([reorder, duplicate, reorder]).await);
        if MET.iter().all(|want| met.contains(want)) {
            break;
        }
    }
    println!("tampered: {met:?}");
    for want in MET {
        assert!(met.contains(want), "never met {want:?}: {met:?}");
    }
}

/// What the relay test has to have met.
const MET: &[(Tamper, Path)] = &[
    (Tamper::Duplicate, Path::Joined),
    (Tamper::Duplicate, Path::Direct),
    (Tamper::Reorder, Path::Joined),
    (Tamper::Reorder, Path::Direct),
];

async fn tampered_streams(rounds: [(Tamper, usize); 3]) -> Vec<(Tamper, Path)> {
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let proxy = TamperProxy::start(relay_address).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);

    // B's service: answers an `upgrade` line, then counts every request line it runs.
    let service = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let service_address = service.local_addr().unwrap();
    let ran: Arc<std::sync::Mutex<Vec<String>>> = Arc::default();
    let log = ran.clone();
    tokio::spawn(async move {
        while let Ok((conn, _)) = service.accept().await {
            let log = log.clone();
            tokio::spawn(async move {
                let (read, mut write) = conn.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if line == "upgrade" {
                        let _ = write.write_all(b"switched\n").await;
                    } else {
                        log.lock().unwrap().push(line);
                    }
                }
            });
        }
    });

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let _serving = carrier_b.serve(service_address);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    // A plain circuit, one Noise record per line: on a kept circuit (where acpmux dials go since
    // #52580) the next record A sends may be a PING or WINDOW record, not the request.
    carrier_a.acpmux_streams(false);

    for (round, (tamper, sent)) in rounds.into_iter().enumerate() {
        ran.lock().unwrap().clear();
        // B registers in the background: dial until it answers.
        let mut stream = None;
        for _ in 0..40 {
            if let Ok(s) = carrier_a.dial(&public(&key_b)).await {
                stream = Some(s);
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        let stream = stream.expect("A never reached B over the relay");
        let (read, mut write) = tokio::io::split(stream);
        let mut lines = tokio::io::BufReader::new(read).lines();
        write.write_all(b"upgrade\n").await.unwrap();
        let switched = tokio::time::timeout(Duration::from_secs(10), lines.next_line()).await;
        assert_eq!(switched.unwrap().unwrap().as_deref(), Some("switched"), "{tamper:?}");

        proxy.arm(tamper);
        for n in 0..sent {
            // Separate writes, apart in time, so each line is its own record.
            let _ = write.write_all(format!("request {n}\n").as_bytes()).await;
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
        // Else nothing was replayed or reordered, and the rest proves nothing.
        let met = proxy.met();
        assert_eq!(met.len(), round + 1, "{tamper:?}: the relay never met A's records: {met:?}");
        // The stream ends: B closed the link at the bad record.
        let end = tokio::time::timeout(Duration::from_secs(10), lines.next_line())
            .await
            .unwrap_or_else(|_| panic!("{tamper:?}: the stream stayed open"));
        assert!(!matches!(end, Ok(Some(_))), "{tamper:?}: {end:?}");
        tokio::time::sleep(Duration::from_millis(200)).await;
        let ran = ran.lock().unwrap().clone();
        match tamper {
            Tamper::Duplicate => assert_eq!(ran, vec!["request 0"], "the request ran twice"),
            // B refuses the record that arrived first, `request 1`: nothing ran out of order.
            Tamper::Reorder => assert!(ran.is_empty(), "a reordered request ran: {ran:?}"),
        }
    }
    proxy.met()
}
