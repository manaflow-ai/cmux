use super::*;
use cmux_remote::resume_hold::{Held, hold};
use std::sync::Mutex as StdMutex;
use tokio::io::DuplexStream;
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

const BOUND: Duration = Duration::from_secs(30);

fn pattern(seed: u64, len: usize) -> Vec<u8> {
    let mut x = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
    (0..len)
        .map(|_| {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (x >> 33) as u8
        })
        .collect()
}

/// Write `send` in pieces, end the writes, return what was read.
async fn exchange<S: AsyncRead + AsyncWrite + Unpin>(io: S, send: Vec<u8>) -> Vec<u8> {
    let (mut read, mut write) = tokio::io::split(io);
    let writing = async {
        for piece in send.chunks(5_003) {
            write.write_all(piece).await.unwrap();
        }
        write.shutdown().await.unwrap();
    };
    let reading = async {
        let mut got = Vec::new();
        read.read_to_end(&mut got).await.unwrap();
        got
    };
    tokio::join!(writing, reading).1
}

/// A pipe host on a socket in a fresh directory.
fn host(idle: Duration) -> (tempfile::TempDir, PathBuf, JoinHandle<Option<PathBuf>>) {
    let dir = tempfile::tempdir().unwrap();
    let socket = socket_path(dir.path());
    let listener = bind(&socket).unwrap().expect("a fresh socket was taken");
    let serving = tokio::spawn(serve(listener, Parking::new(RESUME_GRACE), idle));
    (dir, socket, serving)
}

/// The daemons between the dialer and the host: each connect is one daemon's hop (the stream
/// it serves, bridged to the host), and `restart` ends the newest one as a daemon's exit does.
struct Daemons {
    socket: PathBuf,
    header: Header,
    hops: StdMutex<Vec<JoinHandle<()>>>,
}

impl Daemons {
    fn connect(self: &Arc<Self>) -> impl Future<Output = Result<DuplexStream, String>> + use<> {
        let daemons = self.clone();
        async move {
            let (near, far) = tokio::io::duplex(32 * 1024);
            let conn = super::connect(&daemons.socket, &daemons.header).await?;
            let hop = tokio::spawn(bridge(far, conn));
            daemons.hops.lock().unwrap().push(hop);
            Ok(near)
        }
    }

    fn restart(&self) {
        if let Some(hop) = self.hops.lock().unwrap().last() {
            hop.abort();
        }
    }
}

#[tokio::test]
async fn a_held_pipe_lives_through_its_far_daemon_restarting() {
    // The far machine's sshd: one connection, a whole exchange.
    let sshd = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = sshd.local_addr().unwrap();
    let to_far = pattern(11, 6 << 20);
    let to_near = pattern(12, 1 << 20);
    let far_got = {
        let to_near = to_near.clone();
        tokio::spawn(async move {
            let (conn, _) = sshd.accept().await.unwrap();
            let got = exchange(conn, to_near).await;
            // Only one connection: a resume never dials sshd again.
            let again = tokio::time::timeout(Duration::from_millis(200), sshd.accept()).await;
            assert!(again.is_err(), "the host dialed sshd again for a resumed pipe");
            got
        })
    };
    let (_dir, socket, serving) = host(IDLE_EXIT);
    let daemons = Arc::new(Daemons {
        socket,
        header: header("dialer", target),
        hops: StdMutex::new(Vec::new()),
    });
    let (near_app, near_local) = tokio::io::duplex(8 * 1024);
    let near_got = tokio::spawn(exchange(near_app, to_far.clone()));
    let restarts = {
        let daemons = daemons.clone();
        tokio::spawn(async move {
            for i in 0..5u64 {
                tokio::time::sleep(Duration::from_millis(5 + 9 * i)).await;
                daemons.restart();
            }
        })
    };
    let held = tokio::time::timeout(BOUND, hold(near_local, || daemons.connect(), RESUME_GRACE))
        .await
        .expect("the held pipe did not end");
    assert_eq!(held, Held::Finished);
    restarts.await.unwrap();
    assert_eq!(near_got.await.unwrap(), to_near, "the dialer lost or doubled bytes");
    assert_eq!(far_got.await.unwrap(), to_far, "sshd lost or doubled bytes");
    assert!(daemons.hops.lock().unwrap().len() > 1, "no restart landed inside the transfer");
    serving.abort();
}

#[tokio::test]
async fn the_host_refuses_a_target_off_this_machine() {
    let (_dir, socket, serving) = host(IDLE_EXIT);
    let target: std::net::SocketAddr = "192.0.2.1:22".parse().unwrap();
    let mut conn = super::connect(&socket, &header("dialer", target)).await.unwrap();
    let mut got = Vec::new();
    let read = tokio::time::timeout(BOUND, conn.read_to_end(&mut got)).await.unwrap();
    assert!(read.is_ok_and(|n| n == 0), "the host answered a stream to {target}");
    serving.abort();
}

#[tokio::test]
async fn the_host_refuses_a_stream_without_a_header() {
    let (_dir, socket, serving) = host(IDLE_EXIT);
    let mut conn = UnixStream::connect(&socket).await.unwrap();
    conn.write_all(&[b'x'; HEADER_BYTES + 1]).await.unwrap();
    let mut got = Vec::new();
    let read = tokio::time::timeout(BOUND, conn.read_to_end(&mut got)).await.unwrap();
    assert!(read.is_err() || got.is_empty(), "the host answered a stream with no header");
    serving.abort();
}

/// Echo one message through a held pipe's app end.
async fn ping(app: &mut DuplexStream, msg: &[u8]) {
    app.write_all(msg).await.unwrap();
    let mut got = vec![0u8; msg.len()];
    tokio::time::timeout(BOUND, app.read_exact(&mut got)).await.expect("no echo in time").unwrap();
    assert_eq!(got, msg, "the echo lost or changed bytes");
}

/// A held pipe through `socket` to `target`, on daemons of its own.
fn held_pipe(
    socket: &Path,
    target: std::net::SocketAddr,
) -> (DuplexStream, Arc<Daemons>, JoinHandle<Held>) {
    let daemons = Arc::new(Daemons {
        socket: socket.to_owned(),
        header: header("dialer", target),
        hops: StdMutex::new(Vec::new()),
    });
    let (app, local) = tokio::io::duplex(8 * 1024);
    let held = {
        let daemons = daemons.clone();
        tokio::spawn(async move { hold(local, || daemons.connect(), RESUME_GRACE).await })
    };
    (app, daemons, held)
}

/// 2026-12-14: an update replaced acpmux under a busy pipe host; the host kept the old
/// build, kept the socket (so no host on the new build could start) and one of two streams
/// through it ended. Now the dial after the update finds the binary replaced: the old host
/// gives up the socket and drains, the next dial starts a host on the new build, a pipe the
/// old host holds still resumes through the new one, and the old host ends once it is empty.
#[tokio::test]
async fn a_host_whose_binary_was_replaced_hands_over_and_drains() {
    // sshd: echoes every connection.
    let sshd = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = sshd.local_addr().unwrap();
    let sshd_task = tokio::spawn(async move {
        loop {
            let (mut conn, _) = sshd.accept().await.unwrap();
            tokio::spawn(async move {
                let (mut read, mut write) = conn.split();
                let _ = tokio::io::copy(&mut read, &mut write).await;
            });
        }
    });
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("acpmux");
    std::fs::write(&exe, b"build one").unwrap();
    let socket = socket_path(dir.path());
    let old = tokio::spawn(serve_watching(
        bind(&socket).unwrap().expect("a fresh socket"),
        Parking::new(RESUME_GRACE),
        IDLE_EXIT,
        Some(ExeWatch::new(exe.clone())),
    ));

    // Stream one, on the old build.
    let (mut one, one_daemons, one_held) = held_pipe(&socket, target);
    ping(&mut one, b"one before the update").await;

    // The update: a new build renamed over the old one, as self-update installs it.
    let staged = dir.path().join("acpmux.new");
    std::fs::write(&staged, b"build two, a longer file").unwrap();
    std::fs::rename(&staged, &exe).unwrap();

    // Stream two: the first dial after the update.
    let (mut two, _two_daemons, two_held) = held_pipe(&socket, target);
    ping(&mut two, b"two after the update").await;

    // The old build gave up the socket: the next dial starts a host on the new build.
    let fresh = bind(&socket)
        .unwrap()
        .expect("the old build kept the socket after its binary was replaced");
    let fresh_parking = Parking::new(RESUME_GRACE);
    let fresh_host = tokio::spawn(serve_watching(
        fresh,
        fresh_parking.clone(),
        IDLE_EXIT,
        Some(ExeWatch::new(exe.clone())),
    ));
    let (mut three, _three_daemons, three_held) = held_pipe(&socket, target);
    ping(&mut three, b"three on the new build").await;
    assert_eq!(fresh_parking.len(), 1, "a new stream did not land on the new build's host");

    // Stream one's daemon restarts: its resume reaches the new host, which hands it to the old.
    one_daemons.restart();
    ping(&mut one, b"one after its daemon restarted").await;
    ping(&mut two, b"two still up").await;
    assert_eq!(fresh_parking.len(), 1, "the new host took a pipe the old one holds");

    // Both streams the old build held finish whole; then it ends.
    for (name, mut app, held) in [("one", one, one_held), ("two", two, two_held)] {
        app.shutdown().await.unwrap();
        let mut rest = Vec::new();
        tokio::time::timeout(BOUND, app.read_to_end(&mut rest)).await.unwrap().unwrap();
        let held = tokio::time::timeout(BOUND, held).await.expect("a pipe hung").unwrap();
        assert_eq!(held, Held::Finished, "stream {name} was cut");
    }
    let ended = tokio::time::timeout(BOUND, old).await.expect("the old build did not drain");
    let ended = ended.unwrap().expect("the old host's socket path");
    assert_ne!(ended, socket, "the old host ended on the live socket path");
    assert!(socket.exists(), "the new build's socket went with the old host");
    drop(three);
    let _ = tokio::time::timeout(BOUND, three_held).await;
    fresh_host.abort();
    sshd_task.abort();
}

#[tokio::test]
async fn an_idle_host_ends() {
    let (_dir, _socket, serving) = host(Duration::from_millis(50));
    tokio::time::timeout(BOUND, serving).await.expect("an idle host stayed").unwrap();
}

#[tokio::test]
async fn a_second_host_leaves_a_live_one_and_replaces_a_stale_socket() {
    let (_dir, socket, serving) = host(IDLE_EXIT);
    assert!(bind(&socket).unwrap().is_none(), "a second host took a live host's socket");
    serving.abort();
    let _ = serving.await;
    // The aborted host's listener is gone; its file stays, and a new host takes it over.
    assert!(socket.exists());
    assert!(bind(&socket).unwrap().is_some(), "a stale socket kept a new host out");
}

/// The broker host's acpmux updating, again and again, under load: `CALLS` broker calls in
/// flight at once, each a 1 MiB request and a 2 MiB answer through the broker socket, while the
/// daemon hop each call rides is ended `UPDATES` times (each end is an update's exit: the hop's
/// stream breaks mid-call). Every call ends with every byte both ways, and the broker saw one
/// connection per call: no call was cut and none was sent twice.
#[tokio::test]
async fn held_broker_calls_live_through_repeated_updates_under_load() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    const CALLS: usize = 8;
    const UPDATES: u64 = 20;
    let dir = tempfile::tempdir().unwrap();
    // The broker: per connection, read the request to its end, then answer its own pattern.
    let broker_socket = dir.path().join("broker.sock");
    let broker = tokio::net::UnixListener::bind(&broker_socket).unwrap();
    let connections = Arc::new(AtomicUsize::new(0));
    let broker_task = {
        let connections = connections.clone();
        tokio::spawn(async move {
            let mut got = Vec::new();
            let mut tasks = Vec::new();
            for _ in 0..CALLS {
                let (conn, _) = broker.accept().await.unwrap();
                connections.fetch_add(1, Ordering::SeqCst);
                tasks.push(tokio::spawn(async move {
                    let (mut read, mut write) = conn.into_split();
                    let mut request = Vec::new();
                    read.read_to_end(&mut request).await.unwrap();
                    let line = request.split(|b| *b == b'\n').next().unwrap().to_vec();
                    let v: serde_json::Value = serde_json::from_slice(&line).unwrap();
                    let n = v["n"].as_u64().unwrap();
                    for piece in pattern(1000 + n, 2 << 20).chunks(7_001) {
                        write.write_all(piece).await.unwrap();
                    }
                    write.shutdown().await.unwrap();
                    request
                }));
            }
            for task in tasks {
                got.push(task.await.unwrap());
            }
            got
        })
    };
    let (_host_dir, socket, serving) = host(IDLE_EXIT);
    let mut calls = Vec::new();
    let mut all_daemons = Vec::new();
    for n in 0..CALLS as u64 {
        let daemons = Arc::new(Daemons {
            socket: socket.clone(),
            header: broker_header("held-broker-under-load", &broker_socket),
            hops: StdMutex::new(Vec::new()),
        });
        all_daemons.push(daemons.clone());
        let mut request =
            format!("{{\"op\":\"call\",\"tool\":\"get\",\"lane\":\"l{n}\",\"n\":{n}}}\n")
                .into_bytes();
        request.extend(pattern(n, 1 << 20));
        let (app, local) = tokio::io::duplex(8 * 1024);
        let answer = tokio::spawn(exchange(app, request.clone()));
        let held =
            tokio::spawn(async move { hold(local, || daemons.connect(), RESUME_GRACE).await });
        calls.push((n, request, answer, held));
    }
    let updates = {
        let all_daemons = all_daemons.clone();
        tokio::spawn(async move {
            for i in 0..UPDATES {
                tokio::time::sleep(Duration::from_millis(3 + (i % 5) * 4)).await;
                for daemons in &all_daemons {
                    daemons.restart();
                }
            }
        })
    };
    let mut requests = Vec::new();
    for (n, request, answer, held) in calls {
        let held = tokio::time::timeout(BOUND * 2, held).await.expect("a held call hung").unwrap();
        assert_eq!(held, Held::Finished, "call {n} was cut");
        let answer = answer.await.unwrap();
        assert_eq!(answer, pattern(1000 + n, 2 << 20), "call {n}'s answer lost or doubled bytes");
        requests.push(request);
    }
    updates.await.unwrap();
    let mut got = broker_task.await.unwrap();
    got.sort();
    requests.sort();
    assert_eq!(got, requests, "the broker lost or doubled request bytes");
    assert_eq!(connections.load(Ordering::SeqCst), CALLS, "a call reached the broker twice");
    let hops: usize = all_daemons.iter().map(|d| d.hops.lock().unwrap().len()).sum();
    eprintln!("{CALLS} calls rode {hops} daemon hops through {UPDATES} updates");
    assert!(hops > CALLS, "no update landed inside a call");
    serving.abort();
}
