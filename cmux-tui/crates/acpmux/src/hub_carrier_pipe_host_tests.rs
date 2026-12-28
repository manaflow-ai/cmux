use super::*;
use cmux_remote::resume_hold::{HANDSHAKE_LEN, Held, hold};
use std::sync::Mutex as StdMutex;
use std::sync::atomic::AtomicBool;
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
/// Only once the pipe is open: a pipe whose first transport breaks before that was never held, and
/// its failure is the caller's to report (`resume_hold::hold`).
struct Daemons {
    socket: PathBuf,
    header: Header,
    hops: StdMutex<Vec<JoinHandle<()>>>,
    open: AtomicBool,
    /// The connections of an open pipe that `restart` ended while they still carried it.
    cuts: AtomicUsize,
}

impl Daemons {
    fn connect(self: &Arc<Self>) -> impl Future<Output = Result<DuplexStream, String>> + use<> {
        let daemons = self.clone();
        async move {
            let (near, mut far) = tokio::io::duplex(32 * 1024);
            let mut conn = super::connect(&daemons.socket, &daemons.header).await?;
            let serving = daemons.clone();
            let hop = tokio::spawn(async move {
                // The dialer's handshake, then the host's answer: with that answer in the near
                // stream's buffer the pipe is open, whatever becomes of this hop.
                let mut said = [0u8; HANDSHAKE_LEN];
                if far.read_exact(&mut said).await.is_err()
                    || conn.write_all(&said).await.is_err()
                    || conn.read_exact(&mut said).await.is_err()
                    || far.write_all(&said).await.is_err()
                {
                    return;
                }
                serving.open.store(true, Ordering::SeqCst);
                bridge(far, conn).await;
            });
            daemons.hops.lock().unwrap().push(hop);
            Ok(near)
        }
    }

    fn restart(&self) {
        if !self.open.load(Ordering::SeqCst) {
            return;
        }
        if let Some(hop) = self.hops.lock().unwrap().last()
            && !hop.is_finished()
        {
            hop.abort();
            self.cuts.fetch_add(1, Ordering::SeqCst);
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
        open: AtomicBool::new(false),
        cuts: AtomicUsize::new(0),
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
        open: AtomicBool::new(false),
        cuts: AtomicUsize::new(0),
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
            open: AtomicBool::new(false),
            cuts: AtomicUsize::new(0),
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
            // Updates from before the pipes open until each has lost a connection it was using.
            while all_daemons.iter().any(|d| d.cuts.load(Ordering::SeqCst) == 0) {
                for daemons in &all_daemons {
                    daemons.restart();
                }
                tokio::task::yield_now().await;
            }
            for i in 0..UPDATES {
                for daemons in &all_daemons {
                    daemons.restart();
                }
                tokio::time::sleep(Duration::from_millis(3 + (i % 5) * 4)).await;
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
    tokio::time::timeout(BOUND, updates).await.expect("a call was never cut while open").unwrap();
    let mut got = broker_task.await.unwrap();
    got.sort();
    requests.sort();
    assert_eq!(got, requests, "the broker lost or doubled request bytes");
    assert_eq!(connections.load(Ordering::SeqCst), CALLS, "a call reached the broker twice");
    let hops: usize = all_daemons.iter().map(|d| d.hops.lock().unwrap().len()).sum();
    eprintln!("{CALLS} calls rode {hops} daemon hops through {UPDATES} updates");
    for (n, daemons) in all_daemons.iter().enumerate() {
        let (cuts, hops) =
            (daemons.cuts.load(Ordering::SeqCst), daemons.hops.lock().unwrap().len());
        assert!(cuts > 0 && hops > 1, "call {n} lost {cuts} open connections and used {hops}");
    }
    serving.abort();
}

/// How the dialing daemon goes in [`a_dialed_pipe_lives_through_its_dialing_daemon_restarting`].
#[derive(Debug, Clone, Copy)]
enum Stop {
    /// An update's SIGTERM: the listener is handed to the next daemon (RFD 0082), so a connect
    /// in the gap waits in its queue.
    Term,
    /// SIGKILL: the socket is gone (a connect is refused) until the next daemon binds it again.
    Kill,
}

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: u64) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 33) % n
    }
}

/// The dialing machine's daemon: on its socket it answers `_acpmux/remote.circuit` with a
/// stream to the far machine's pipe host, as `serve_pipe` answers it with a circuit. A stop ends
/// every task of the daemon at once (its first transport, its circuits, its accept loop).
struct NearDaemon {
    socket: PathBuf,
    far: Arc<Daemons>,
    listener: StdMutex<Option<Arc<UnixListener>>>,
    tasks: StdMutex<Vec<JoinHandle<()>>>,
    circuits: AtomicUsize,
}

impl NearDaemon {
    fn up(self: &Arc<Self>) {
        let listener = {
            let mut slot = self.listener.lock().unwrap();
            if slot.is_none() {
                let _ = std::fs::remove_file(&self.socket);
                *slot = Some(Arc::new(UnixListener::bind(&self.socket).unwrap()));
            }
            slot.clone().unwrap()
        };
        let daemon = self.clone();
        let accepting = tokio::spawn(async move {
            while let Ok((conn, _)) = listener.accept().await {
                let serving = daemon.clone();
                let task = tokio::spawn(async move { serving.circuit(conn).await });
                daemon.tasks.lock().unwrap().push(task);
            }
        });
        self.tasks.lock().unwrap().push(accepting);
    }

    async fn circuit(&self, conn: UnixStream) {
        let mut conn = BufReader::new(conn);
        let mut line = Vec::new();
        if conn.read_until(b'\n', &mut line).await.is_err() {
            return;
        }
        let Ok(request) = serde_json::from_slice::<serde_json::Value>(&line) else {
            return;
        };
        if request["method"] != "_acpmux/remote.circuit" {
            let refused =
                b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"no\"}}\n";
            let _ = conn.get_mut().write_all(refused).await;
            return;
        }
        let Ok(mut circuit) = self.far.connect().await else {
            return;
        };
        self.circuits.fetch_add(1, Ordering::SeqCst);
        let reply = serde_json::json!({"jsonrpc": "2.0", "id": request["id"], "result": {}});
        let mut reply = serde_json::to_vec(&reply).unwrap();
        reply.push(b'\n');
        if conn.get_mut().write_all(&reply).await.is_err() {
            return;
        }
        let _ = tokio::io::copy_bidirectional(&mut conn, &mut circuit).await;
    }

    fn stop(&self, stop: Stop) {
        for task in self.tasks.lock().unwrap().drain(..) {
            task.abort();
        }
        if let Stop::Kill = stop {
            self.listener.lock().unwrap().take();
        }
    }

    /// The daemon's hand-off of a held pipe it dialed (`cmux_tui_service::serve_pipe`): its first
    /// circuit, and the client's connection to the dial host with the bytes it already read, then
    /// the circuit bridged to the host as the pipe's first transport.
    async fn hand(
        self: &Arc<Self>,
        host: &Path,
        cli: std::os::unix::net::UnixStream,
        port: u16,
        pending: &[u8],
    ) {
        let first = self.far.connect().await.unwrap();
        let params = serde_json::json!({"daemonId": "far", "port": port});
        let dial = Dial::new(self.socket.clone(), params);
        let (host, pending) = (host.to_owned(), pending.to_vec());
        let hop = tokio::spawn(async move {
            let _ = hold_dialed_on(&host, cli, pending, dial, first, BOUND).await;
        });
        self.tasks.lock().unwrap().push(hop);
    }
}

/// Read `read` to its end, counting what arrived in `at`.
async fn read_counting<R: AsyncRead + Unpin>(mut read: R, at: &AtomicUsize) -> Vec<u8> {
    let mut got = Vec::new();
    let mut buf = vec![0u8; 16 * 1024];
    while let Ok(n) = read.read(&mut buf).await {
        if n == 0 {
            break;
        }
        got.extend_from_slice(&buf[..n]);
        at.fetch_add(n, Ordering::SeqCst);
    }
    got
}

/// One seed: an ssh-shaped exchange over a pipe the near daemon dialed and handed to its dial
/// host, while that daemon is stopped (SIGTERM or SIGKILL) 1 to 3 times mid-transfer and, now
/// and then, the far daemon's hop with it. Err: the pipe was cut, lost or doubled a byte.
async fn dial_seed(seed: u64) -> Result<(), String> {
    let mut rng = Rng(seed ^ 0x9e37_79b9_7f4a_7c15);
    let to_far = pattern(2 * seed + 100, (64 + rng.below(192)) as usize * 1024);
    let to_near = pattern(2 * seed + 101, (32 + rng.below(96)) as usize * 1024);
    let pending = 1 + rng.below(2048) as usize;
    // The far machine's sshd: one connection, a whole exchange.
    let sshd = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = sshd.local_addr().unwrap();
    let at_sshd = Arc::new(AtomicUsize::new(0));
    let sshd_task = {
        let (to_near, at_sshd) = (to_near.clone(), at_sshd.clone());
        tokio::spawn(async move {
            let (conn, _) = sshd.accept().await.unwrap();
            let (read, mut write) = conn.into_split();
            let writing = async {
                for piece in to_near.chunks(3_001) {
                    if write.write_all(piece).await.is_err() {
                        break;
                    }
                }
                let _ = write.shutdown().await;
            };
            let got = tokio::join!(writing, read_counting(read, &at_sshd)).1;
            let again = tokio::time::timeout(Duration::from_millis(200), sshd.accept()).await;
            (got, again.is_ok())
        })
    };
    let (_far_dir, far_socket, far_serving) = host(IDLE_EXIT);
    let far = Arc::new(Daemons {
        socket: far_socket,
        header: header("near", target),
        hops: StdMutex::new(Vec::new()),
        open: AtomicBool::new(false),
        cuts: AtomicUsize::new(0),
    });
    // This machine: its dial host and its daemon.
    let near_dir = tempfile::tempdir().unwrap();
    let dial_host = near_dir.path().join("pipe-host-dial.sock");
    let listener = bind(&dial_host).unwrap().expect("a fresh socket");
    let near_serving = tokio::spawn(serve(listener, Parking::new(RESUME_GRACE), IDLE_EXIT));
    let near = Arc::new(NearDaemon {
        socket: near_dir.path().join("acpmux.sock"),
        far: far.clone(),
        listener: StdMutex::new(None),
        tasks: StdMutex::new(Vec::new()),
        circuits: AtomicUsize::new(0),
    });
    near.up();
    // The client (ssh's ProxyCommand) on the daemon's `remote.pipe` socket.
    let (app, cli) = std::os::unix::net::UnixStream::pair().unwrap();
    near.hand(&dial_host, cli, target.port(), &to_far[..pending]).await;
    app.set_nonblocking(true).unwrap();
    let (app_read, mut app_write) = UnixStream::from_std(app).unwrap().into_split();
    let client_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (stopped, all_stopped) = tokio::sync::oneshot::channel::<()>();
    let client = async {
        let writing = async {
            let (body, last) = to_far[pending..].split_at(to_far.len() - pending - 1);
            for piece in body.chunks(4_093) {
                if app_write.write_all(piece).await.is_err() {
                    return;
                }
            }
            let _ = all_stopped.await;
            let _ = app_write.write_all(last).await;
            let _ = app_write.shutdown().await;
        };
        let at_client = AtomicUsize::new(0);
        let got = tokio::join!(writing, read_counting(app_read, &at_client)).1;
        client_done.store(true, Ordering::SeqCst);
        got
    };
    let stops = 1 + rng.below(3) as usize;
    let mut plan = Vec::new();
    for _ in 0..stops {
        let stop = if rng.below(2) == 0 { Stop::Term } else { Stop::Kill };
        let gap = match stop {
            Stop::Term => rng.below(30),
            Stop::Kill => 20 + rng.below(300),
        };
        plan.push((stop, Duration::from_millis(gap), rng.below(3) == 0));
    }
    let faults = async {
        let share = to_far.len() / (stops + 1);
        for (i, (stop, gap, far_too)) in plan.iter().enumerate() {
            // Each stop lands mid-transfer, on the transport the last one's redial opened.
            // A stop with no redial before it lands on a daemon holding no transport: it would
            // cut nothing, so wait for the redial of the one before.
            while (at_sshd.load(Ordering::SeqCst) < (i + 1) * share
                || near.circuits.load(Ordering::SeqCst) < i)
                && !client_done.load(Ordering::SeqCst)
            {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            if client_done.load(Ordering::SeqCst) {
                break;
            }
            near.stop(*stop);
            if *far_too {
                far.restart();
            }
            tokio::time::sleep(*gap).await;
            near.up();
        }
        let _ = stopped.send(());
    };
    let ran = tokio::time::timeout(BOUND, async { tokio::join!(client, faults).0 }).await;
    let checked = async {
        let near_got = ran.map_err(|_| format!("the pipe hung ({plan:?})"))?;
        if near_got != to_near {
            return Err(format!(
                "the client got {} of {} bytes back, the pipe was cut ({plan:?})",
                near_got.len(),
                to_near.len()
            ));
        }
        let (far_got, again) = tokio::time::timeout(BOUND, sshd_task)
            .await
            .map_err(|_| format!("sshd never got the end ({plan:?})"))?
            .map_err(|e| e.to_string())?;
        if far_got != to_far {
            return Err(format!("sshd got {} of {} bytes ({plan:?})", far_got.len(), to_far.len()));
        }
        if again {
            return Err("the far host dialed sshd again: the pipe broke".into());
        }
        let circuits = near.circuits.load(Ordering::SeqCst);
        if circuits < stops {
            return Err(format!("{circuits} redials for {stops} stops ({plan:?})"));
        }
        Ok(())
    }
    .await;
    near.stop(Stop::Kill);
    far_serving.abort();
    near_serving.abort();
    checked
}

/// The dial side (design `carrier-circuit-host.md`, "Next slice: the dial side"): a held pipe
/// lives through the daemon that dialed it restarting, by SIGTERM (an update) or SIGKILL, again
/// and again, across 200 seeds (`PIPE_HOST_DIAL_SEEDS`): 0 pipes cut, 0 bytes lost or doubled.
/// Before, the daemon held the client's connection, and its restart cut it. Leo, 2026-12-13:
/// "please dont make things hang".
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dialed_pipe_lives_through_its_dialing_daemon_restarting() {
    let seeds: u64 =
        std::env::var("PIPE_HOST_DIAL_SEEDS").ok().and_then(|v| v.parse().ok()).unwrap_or(200);
    let mut cut = Vec::new();
    let mut seed = 0;
    while seed < seeds && cut.len() < 3 {
        let batch: Vec<_> =
            (seed..(seed + 8).min(seeds)).map(|s| (s, tokio::spawn(dial_seed(s)))).collect();
        for (s, run) in batch {
            if let Err(why) = run.await.unwrap() {
                cut.push(format!("seed {s}: {why}"));
            }
        }
        seed += 8;
    }
    eprintln!("dial side: {seed} seeds, {} cut", cut.len());
    assert!(cut.is_empty(), "held pipes cut by their dialing daemon's restart: {}", cut.join("; "));
}

/// The client's connection is whole when the dial host is slow to take it. On macOS a socket that
/// is only in flight (its sender closed its copy, the host has not read the header yet) is taken
/// for garbage when any other unix socket closes, and flushed: the host then read the client's end
/// after the pending bytes, so an ssh session lost what its client had sent, or hung.
///
/// The loss this guards can fail this test only on macOS: Linux keeps an in-flight socket whole,
/// so a pass there says nothing about it. Run it on a Mac after a change to the hand-over.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_handed_client_is_whole_though_other_sockets_close_before_the_host_takes_it() {
    use std::io::{Read as _, Write as _};
    use std::os::unix::net::UnixStream as Client;
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("pipe-host-dial.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let (mut app, cli) = Client::pair().unwrap();
    // Set now: macOS refuses it on a socket whose other end is closed.
    app.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    app.write_all(b"sent before the host took it").unwrap();
    let dial = Dial::new(dir.path().join("acpmux.sock"), serde_json::json!({}));
    let (first, mut far) = tokio::io::duplex(1024);
    let daemon = tokio::spawn(async move {
        let _ = hold_dialed_on(&socket, cli, b"pending".to_vec(), dial, first, BOUND).await;
    });
    let hello = [7u8; HANDSHAKE_LEN];
    let host = tokio::task::spawn_blocking(move || {
        let (mut conn, _) = listener.accept().unwrap();
        // The header waits in the socket's buffer meanwhile.
        for _ in 0..200 {
            drop(Client::pair().unwrap());
            std::thread::sleep(Duration::from_millis(1));
        }
        let (_, cli) = read_header_blocking(&conn).unwrap();
        let mut pending = [0u8; 7];
        conn.read_exact(&mut pending).unwrap();
        assert_eq!(&pending, b"pending");
        // As the hold does once it has the client: the pipe's handshake.
        conn.write_all(&hello).unwrap();
        let mut cli = Client::from(cli.expect("the client's connection"));
        cli.set_nonblocking(false).unwrap();
        cli.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut got = vec![0u8; 28];
        let read = cli.read_exact(&mut got).map(|()| got);
        (conn, cli, read)
    });
    let mut said = [0u8; HANDSHAKE_LEN];
    tokio::time::timeout(BOUND, far.read_exact(&mut said)).await.expect("no handshake").unwrap();
    assert_eq!(said, hello, "the circuit carries the host's first bytes");
    let (conn, cli, read) = host.await.unwrap();
    let read = read.expect("the client's bytes were lost in the hand-over");
    assert_eq!(read, b"sent before the host took it");
    // Only the host holds the client now: its close is the client's end.
    drop(cli);
    assert_eq!(app.read(&mut [0u8; 1]).expect("the daemon still held the client"), 0);
    drop(conn);
    tokio::time::timeout(BOUND, daemon).await.expect("the daemon's half hung").unwrap();
}

/// A client handed to a dial host that `host` plays, given `wait` to take it. After `host` has the
/// connection to the daemon: the daemon's half ends, and the circuit and the client read the end.
async fn untaken_client(
    wait: Duration,
    pending: Vec<u8>,
    host: impl FnOnce(std::os::unix::net::UnixStream),
) {
    use std::io::Read as _;
    let ends = Duration::from_secs(5);
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("pipe-host-dial.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let (mut app, cli) = std::os::unix::net::UnixStream::pair().unwrap();
    app.set_read_timeout(Some(ends)).unwrap();
    let dial = Dial::new(dir.path().join("acpmux.sock"), serde_json::json!({}));
    let (first, mut far) = tokio::io::duplex(1024);
    let daemon = tokio::spawn(async move {
        let _ = hold_dialed_on(&socket, cli, pending, dial, first, wait).await;
    });
    let (conn, _) = tokio::task::spawn_blocking(move || listener.accept()).await.unwrap().unwrap();
    host(conn);
    tokio::time::timeout(ends, daemon).await.expect("the daemon's half hung").unwrap();
    let far_end = tokio::time::timeout(ends, far.read(&mut [0u8; 1])).await;
    assert_eq!(far_end.expect("the circuit was kept").unwrap(), 0);
    let app_end = tokio::task::spawn_blocking(move || app.read(&mut [0u8; 1])).await.unwrap();
    assert_eq!(app_end.expect("the client was kept"), 0);
}

/// A dial host that hangs before the pipe's handshake keeps nothing open past the wait: not the
/// client, whose descriptor it never read, nor the circuit, nor the connection to it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_that_hangs_before_its_handshake_keeps_no_client() {
    use std::io::Read as _;
    let mut hung = None;
    untaken_client(Duration::from_millis(200), b"pending".to_vec(), |conn| hung = Some(conn)).await;
    let mut conn = hung.unwrap();
    conn.set_nonblocking(true).unwrap();
    let mut left = Vec::new();
    conn.read_to_end(&mut left).expect("the daemon kept its connection to the host");
    assert!(left.ends_with(b"\npending"));
}

/// A dial host that hangs while the pending bytes still go to it (more than the socket holds) keeps
/// no client either, though a copy of the client waits unread in its socket.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_that_hangs_in_the_pending_bytes_keeps_no_client() {
    let mut hung = None;
    untaken_client(Duration::from_millis(200), vec![7; 4 << 20], |conn| hung = Some(conn)).await;
    drop(hung);
}

/// A dial host that dies with the client, before the pipe's handshake, ends the pipe at once: the
/// wait is far longer than this test.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_that_dies_before_its_handshake_ends_the_pipe_at_once() {
    untaken_client(Duration::from_secs(600), b"pending".to_vec(), |conn| {
        let (_, cli) = read_header_blocking(&conn).unwrap();
        assert!(cli.is_some(), "the host had the client");
    })
    .await;
}

/// A daemon at `socket` that lists `ids` (None: it knows no `initialize`) and serves a circuit only
/// if `serves`; the methods it was asked, in order.
fn listing_daemon(
    socket: &Path,
    ids: Option<&'static [&'static str]>,
    serves: bool,
) -> Arc<StdMutex<Vec<String>>> {
    let listener = UnixListener::bind(socket).unwrap();
    let asked = Arc::new(StdMutex::new(Vec::new()));
    let seen = asked.clone();
    tokio::spawn(async move {
        while let Ok((conn, _)) = listener.accept().await {
            let mut conn = BufReader::new(conn);
            let mut line = String::new();
            conn.read_line(&mut line).await.unwrap();
            let request: serde_json::Value = serde_json::from_str(&line).unwrap();
            let method = request["method"].as_str().unwrap().to_owned();
            let result = match (method.as_str(), ids) {
                ("initialize", Some(ids)) => {
                    Some(serde_json::json!({"_meta": {"acpmux": {"capabilities": ids}}}))
                }
                ("_acpmux/remote.circuit", _) if serves => Some(serde_json::json!({})),
                _ => None,
            };
            seen.lock().unwrap().push(method);
            let reply = match result {
                Some(result) => serde_json::json!({"jsonrpc": "2.0", "id": 1, "result": result}),
                None => serde_json::json!({
                    "jsonrpc": "2.0", "id": 1, "error": {"code": -32601, "message": "no"},
                }),
            };
            conn.get_mut().write_all(format!("{reply}\n").as_bytes()).await.unwrap();
        }
    });
    asked
}

/// The dial host asks for a circuit only where the daemon announces it, still gets one from the
/// daemons that serve it without the id (#85974 up to `remote-circuit-v1`), and asks a daemon that
/// says nothing, as it always did.
#[tokio::test]
async fn a_circuit_is_asked_only_of_a_daemon_that_serves_them() {
    const CIRCUIT: &str = "_acpmux/remote.circuit";
    let cases: [(&str, Option<&'static [&'static str]>, bool, Result<(), &str>); 5] = [
        ("announced", Some(&["acpmux-v1", "remote-pipe-v1", "remote-circuit-v1"]), true, Ok(())),
        ("serves it unannounced", Some(&["acpmux-v1", "remote-pipe-v1"]), true, Ok(())),
        ("no list", None, true, Ok(())),
        (
            "older than the method",
            Some(&["acpmux-v1", "remote-pipe-v1"]),
            false,
            Err("the daemon refused the circuit: no"),
        ),
        ("no carrier", Some(&["acpmux-v1"]), true, Err("the daemon does not serve circuits")),
    ];
    for (name, ids, serves, want) in cases {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("d.sock");
        let asked = listing_daemon(&socket, ids, serves);
        let circuits = Circuits::new(Dial::new(socket, serde_json::json!({})));
        let got = circuits.next().await.map(|_| ());
        assert_eq!(got, want.map_err(str::to_owned), "{name}");
        let circuits = asked.lock().unwrap().iter().filter(|m| *m == CIRCUIT).count();
        assert_eq!(circuits, usize::from(name != "no carrier"), "{name}");
    }
}

/// A break waits for no answer from a daemon that already said it serves circuits; one that said
/// no is asked again, for it may have been updated since.
#[tokio::test]
async fn a_known_yes_is_not_asked_again_and_a_no_is() {
    const CIRCUIT: &str = "_acpmux/remote.circuit";
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("yes.sock");
    let asked = listing_daemon(&socket, Some(&["remote-circuit-v1"]), true);
    let circuits = Circuits::new(Dial::new(socket, serde_json::json!({})));
    assert_eq!(circuits.learn().await, Some(true));
    for _ in 0..2 {
        circuits.next().await.unwrap();
    }
    assert_eq!(*asked.lock().unwrap(), ["initialize", CIRCUIT, CIRCUIT]);

    let socket = dir.path().join("no.sock");
    listing_daemon(&socket, Some(&["acpmux-v1"]), false);
    let circuits = Circuits::new(Dial::new(socket.clone(), serde_json::json!({})));
    assert_eq!(circuits.learn().await, Some(false));
    std::fs::remove_file(&socket).unwrap();
    listing_daemon(&socket, Some(&["remote-circuit-v1"]), true);
    circuits.next().await.unwrap();
}

/// Many dialed pipes sharing the pipe host's cache against the same daemon socket send only one
/// `initialize` handshake (both sequentially and concurrently), eliminating per-pipe `initialize`
/// storms.
#[tokio::test]
async fn shared_circuit_cache_coalesces_and_reuses_initialize_across_pipes() {
    const CIRCUIT: &str = "_acpmux/remote.circuit";
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("shared.sock");
    let asked = listing_daemon(&socket, Some(&["acpmux-v1", "remote-circuit-v1"]), true);
    let cache = Arc::new(CircuitSupportCache::default());

    // Burst of concurrent pipes learning at startup coalesces to one `initialize`.
    let mut joins = Vec::new();
    for _ in 0..8 {
        let c =
            Circuits::with_cache(Dial::new(socket.clone(), serde_json::json!({})), cache.clone());
        joins.push(tokio::spawn(async move { c.learn().await }));
    }
    for j in joins {
        assert_eq!(j.await.unwrap(), Some(true));
    }
    // Subsequent pipes reuse the cached yes with zero additional `initialize` RPCs.
    for _ in 0..10 {
        let c =
            Circuits::with_cache(Dial::new(socket.clone(), serde_json::json!({})), cache.clone());
        assert!(c.is_known_yes());
        assert_eq!(c.learn().await, Some(true));
        c.next().await.unwrap();
    }
    let init_count = asked.lock().unwrap().iter().filter(|m| *m == "initialize").count();
    let circuit_count = asked.lock().unwrap().iter().filter(|m| *m == CIRCUIT).count();
    assert_eq!(init_count, 1, "expected 1 initialize across 18 pipes, got {init_count}");
    assert_eq!(circuit_count, 10);
}

/// When the daemon socket is replaced on disk (or a circuit dial fails), the shared cache re-probes
/// `initialize` on the new daemon instead of serving a stale positive entry.
#[tokio::test]
async fn shared_circuit_cache_reprobes_after_socket_replace_or_circuit_error() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("swap.sock");
    let asked_old = listing_daemon(&socket, Some(&["remote-circuit-v1"]), true);
    let cache = Arc::new(CircuitSupportCache::default());
    let first =
        Circuits::with_cache(Dial::new(socket.clone(), serde_json::json!({})), cache.clone());
    assert_eq!(first.learn().await, Some(true));
    assert_eq!(*asked_old.lock().unwrap(), ["initialize"]);

    // Invalidate on circuit refusal (e.g., exec-handover to a build without remote.circuit).
    let refusal_dir = tempfile::tempdir().unwrap();
    let refusal_sock = refusal_dir.path().join("refuse.sock");
    let asked_refuse = listing_daemon(&refusal_sock, Some(&["remote-pipe-v1"]), false);
    let refusing =
        Circuits::with_cache(Dial::new(refusal_sock.clone(), serde_json::json!({})), cache.clone());
    assert_eq!(refusing.learn().await, Some(true));
    assert!(refusing.is_known_yes());
    assert!(refusing.next().await.is_err());
    assert!(!refusing.is_known_yes(), "a refused circuit must invalidate the cached yes");
    assert_eq!(*asked_refuse.lock().unwrap(), ["initialize", "_acpmux/remote.circuit"]);

    // Replacing the socket file on disk invalidates the cached SocketId automatically.
    std::fs::remove_file(&socket).unwrap();
    tokio::time::sleep(Duration::from_millis(5)).await;
    let asked_new = listing_daemon(&socket, Some(&["acpmux-v1"]), false);
    let after_swap =
        Circuits::with_cache(Dial::new(socket.clone(), serde_json::json!({})), cache.clone());
    let err = after_swap.next().await.expect_err("new daemon without carrier must be refused");
    assert_eq!(err, "the daemon does not serve circuits");
    assert_eq!(*asked_new.lock().unwrap(), ["initialize"]);
}
