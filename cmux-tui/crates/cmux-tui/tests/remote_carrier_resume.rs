//! Remote Spaces step 1 (plans/cmux-next/remote-spaces-DESIGN.md sections 4.2 and 4.8): over the
//! SSH carrier, a terminal and forwarded connections survive the death of the carrier.
//!
//! Real processes end to end. `cmux-tui remote connect ssh://...` is the Mac app's link, with the
//! app's flags. Its `ssh` is a stand-in: a relay process (`carrier.py`, written below) that runs
//! the remote command on this machine, which is the host's real `cmux-tui remote-link --stdio`
//! (the host's sidecar and mux daemon), and carries its stdio with a one-way delay and a rate
//! limit, as netem would without root. No sshd runs: the relay is the ssh client process, and
//! killing it ends the carrier the way an ssh death does (the host side reads EOF).
//!
//! The test is the app on the link's local socket: a terminal (`run`, `attach-surface`, `send`)
//! and the browser's forward (`loopback-forward-v1` with the Mac's 256 KiB receive window and
//! its credit). A streaming HTTP download and a WebSocket echo run to servers on the host's
//! loopback. Mid-download every link relay is killed by its recorded PID: `remote connect`
//! redials and the session resumes.
//!
//! An agent chat runs on the host too, as the app shows one: a chat tab of the host's store whose
//! acpmux runs the repo's mock agent (`acpmux/tests/fake_agent.py`), attached with
//! `agent-session-attach` on its own connection; its turn streams a word every 50 ms across the
//! kill.
//!
//! Checked: the download's bytes arrive exactly once (length and SHA-256), every WebSocket echo
//! arrives once and in order, keys typed during the break echo once, and the chat's live records
//! equal the host's log (same seqs, in order, each word of the turn once). Measured: bytes on the
//! carrier per payload byte, throughput, key-to-echo latency during the download (p50, p95), the
//! longest pause in the download across the kill, the time from the new carrier to a usable
//! terminal, and the time a silent carrier (relay stopped, not killed) takes to be replaced: on
//! its own, with a key typed, with only a chat message sent, and with only a forwarded download
//! started.
//!
//! The gate: `cargo test -p cmux-tui --test it -- remote_carrier_resume::survives --nocapture`
//! (an 8 MiB download at 10 ms round trip, full lanes). A mixed pair, one end with
//! `link-probe-v1` or `tunnel-resume-v1` turned off as an older peer has neither, keeps the old
//! rules: `remote_carrier_resume::a_mixed_pair` (70 ms, single lane). The measurement matrix is ignored in the
//! normal run: `CMUX_CARRIER_RTTS_MS=5,70,250 CMUX_CARRIER_LANES=single,auto
//! CMUX_CARRIER_DOWNLOAD_MB=50 cargo test --release -p cmux-tui --test it --
//! remote_carrier_resume::matrix --ignored --nocapture`.
#![cfg(unix)]

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

const WAIT: Duration = Duration::from_secs(90);
/// The Mac's `LoopbackForwardClient.receiveWindow`.
const MAC_WINDOW: usize = 256 * 1024;
const LOOPBACK_CAPABILITY: &str = "loopback-forward-v1";
/// The repo's mock ACP agent (`acpmux/tests/fake_agent.py`).
const FAKE_AGENT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../acpmux/tests/fake_agent.py");
/// RFC 6455's sample key and its accept value: the client always sends this key.
const WS_KEY: &str = "dGhlIHNhbXBsZSBub25jZQ==";
const WS_ACCEPT: &str = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";

fn b64() -> &'static base64::engine::GeneralPurpose {
    &base64::engine::general_purpose::STANDARD
}

fn wall_ms() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs_f64() * 1000.0
}

// ----------------------------------------------------------------- carrier --

/// The stand-in ssh: runs the command after the destination with `sh -c` and relays stdio both
/// ways through a link of `CARRIER_ONE_WAY_MS` delay and `CARRIER_RATE` bytes per second, whose
/// queue (send buffer and bytes in flight) holds at most `CARRIER_QUEUE` bytes. Each run appends
/// `<pid> <kind> <wall ms>` to `CARRIER_PID_LOG` and keeps `<log>.<pid>` at its byte counts.
const CARRIER_PY: &str = r#"
import os, sys, subprocess, threading, time, collections
args = sys.argv[1:]
if '--' not in args:
    sys.exit(255)
remote = ' '.join(args[args.index('--') + 2:])
log = os.environ.get('CARRIER_PID_LOG')
kind = 'link' if 'remote-link' in remote else 'other'
if log:
    with open(log, 'a') as f:
        f.write('%d %s %.3f\n' % (os.getpid(), kind, time.time() * 1000.0))
one_way = float(os.environ.get('CARRIER_ONE_WAY_MS', '0')) / 1000.0
rate = float(os.environ.get('CARRIER_RATE', '0'))
cap = int(os.environ.get('CARRIER_QUEUE', str(4 << 20)))
# The host's own switches (`CARRIER_HOST_ENV`, space-separated NAME=VALUE): a mixed pair.
env = dict(os.environ)
for item in os.environ.get('CARRIER_HOST_ENV', '').split():
    name, _, value = item.partition('=')
    env[name] = value
child = subprocess.Popen(['/bin/sh', '-c', remote], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
counts = {'down': 0, 'up': 0}
lock = threading.Lock()
# Fixed-width counts rewritten in place, so a reader never sees a truncated file.
counts_fd = os.open('%s.%d' % (log, os.getpid()), os.O_RDWR | os.O_CREAT, 0o600) if log and kind == 'link' else None
def note(direction, n):
    with lock:
        counts[direction] += n
        if counts_fd is not None:
            os.pwrite(counts_fd, b'%020d %020d\n' % (counts['down'], counts['up']), 0)
def write_all(fd, data):
    while data:
        n = os.write(fd, data)
        data = data[n:]
def pump(src, dst, direction):
    cond = threading.Condition()
    queue = collections.deque()
    state = {'bytes': 0, 'eof': False}
    def reader():
        while True:
            try:
                data = os.read(src, 65536)
            except OSError:
                data = b''
            with cond:
                if not data:
                    state['eof'] = True
                    cond.notify_all()
                    return
                while state['bytes'] >= cap:
                    cond.wait()
                queue.append((time.monotonic(), data))
                state['bytes'] += len(data)
                cond.notify_all()
    threading.Thread(target=reader, daemon=True).start()
    free = time.monotonic()
    while True:
        with cond:
            while not queue and not state['eof']:
                cond.wait()
            if not queue:
                break
            entered, data = queue.popleft()
        start = max(entered, free)
        free = start + (len(data) / rate if rate > 0 else 0.0)
        wait = free + one_way - time.monotonic()
        if wait > 0:
            time.sleep(wait)
        try:
            write_all(dst, data)
        except OSError:
            break
        note(direction, len(data))
        with cond:
            state['bytes'] -= len(data)
            cond.notify_all()
    try:
        os.close(dst)
    except OSError:
        pass
up = threading.Thread(target=pump, args=(0, child.stdin.fileno(), 'up'), daemon=True)
up.start()
pump(child.stdout.fileno(), 1, 'down')
note('down', 0)
child.wait()
"#;

#[derive(Debug, Clone, Copy)]
struct Link {
    rtt_ms: u64,
    /// Bytes per second, each way.
    rate: u64,
    /// Queue bytes beyond one bandwidth-delay product (`CMUX_CARRIER_QUEUE_EXTRA_KB`).
    extra: u64,
}

impl Link {
    fn queue(self) -> u64 {
        // A send buffer of one bandwidth-delay product plus 256 KiB by default, as TCP
        // autotuning keeps.
        self.rate * self.rtt_ms / 1000 + self.extra
    }
}

#[derive(Debug, Clone)]
struct Relay {
    pid: i32,
    kind: String,
    started_ms: f64,
}

// ------------------------------------------------------------------ remote --

/// Which forward path the session uses: `New` lets both ends negotiate `tunnel-resume-v1`
/// (forwards on their own tunnel streams); `Old` turns it off on both (forwards as base64
/// lines on mux-control), the baseline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    Old,
    New,
}

impl Mode {
    fn name(self) -> &'static str {
        match self {
            Self::Old => "old",
            Self::New => "new",
        }
    }
}

/// One end's switches: `link-probe-v1` and `tunnel-resume-v1`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Side {
    probe: bool,
    tunnel: bool,
}

impl Side {
    fn env(self) -> [(&'static str, &'static str); 2] {
        let on = |on: bool| if on { "1" } else { "0" };
        [("CMUX_REMOTE_LINK_PROBE", on(self.probe)), ("CMUX_REMOTE_TUNNEL_RESUME", on(self.tunnel))]
    }
}

/// The client's and the host's switches. Both ends the same is what `Mode` says; a mixed pair
/// stands in for an older peer on one end.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Ends {
    client: Side,
    host: Side,
}

impl Ends {
    fn both(mode: Mode) -> Self {
        let side = Side { probe: true, tunnel: mode == Mode::New };
        Self { client: side, host: side }
    }

    /// What the pair negotiates: each capability only when both ends have it.
    fn negotiated(self) -> Side {
        Side {
            probe: self.client.probe && self.host.probe,
            tunnel: self.client.tunnel && self.host.tunnel,
        }
    }

    fn name(self) -> String {
        let bit = |on: bool| if on { 1 } else { 0 };
        format!(
            "probe=c{}/h{} tunnel=c{}/h{}",
            bit(self.client.probe),
            bit(self.host.probe),
            bit(self.client.tunnel),
            bit(self.host.tunnel)
        )
    }
}

struct Remote {
    dir: PathBuf,
    session: String,
    connect: Child,
    socket: PathBuf,
    pid_log: PathBuf,
}

impl Remote {
    fn start(name: &str, lanes: &str, link: Link, ends: Ends) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let key = format!(
            "{}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_micros() % 1_000_000
        );
        let dir = PathBuf::from("/tmp").join(format!("cmux-crr-{key}"));
        for sub in ["", "home", "client", "host", "bin", "acpmux", "work"] {
            let path = dir.join(sub);
            fs::create_dir_all(&path).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        // The host's acpmux runs the repo's mock agent as its one harness; a start from
        // another machine needs a mode that asks first, which "normal" is here.
        let config = json!({
            "harnesses": {"fake": {"argv": ["python3", FAKE_AGENT], "family": "fake"}},
            "defaultHarness": "fake",
            "webAskingModes": {"fake": ["normal"]},
        });
        fs::write(dir.join("acpmux/config.json"), config.to_string()).unwrap();
        fs::set_permissions(dir.join("acpmux/config.json"), fs::Permissions::from_mode(0o600))
            .unwrap();
        let ssh = dir.join("bin/carrier.py");
        fs::write(&ssh, format!("#!/usr/bin/env python3\n{CARRIER_PY}")).unwrap();
        fs::set_permissions(&ssh, fs::Permissions::from_mode(0o755)).unwrap();
        let socket = dir.join("link.sock");
        let pid_log = dir.join("carrier.log");
        let session = format!("crr-{name}-{key}");
        let home = dir.join("home");
        let log = fs::File::create(dir.join("connect.log")).unwrap();
        let mut connect = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
            .args(["remote", "connect", "ssh://carrier-host", "--session", &session])
            .args(["--headless", "--json", "--lanes", lanes, "--no-install"])
            .arg("--ssh-binary")
            .arg(&ssh)
            .args(["--remote-binary", env!("CARGO_BIN_EXE_cmux-tui")])
            .arg("--state-dir")
            .arg(dir.join("client"))
            .arg("--remote-state-dir")
            .arg(dir.join("host"))
            .arg("--local-socket")
            .arg(&socket)
            .args(["--connect-timeout-seconds", "30"])
            // The stand-in cannot be a control master: every run dials on its own.
            .args(["--ssh-arg", "-oControlPath=none"])
            .env("HOME", &home)
            .env("XDG_STATE_HOME", home.join("state"))
            .env("XDG_CONFIG_HOME", home.join("config"))
            .env_remove("XDG_RUNTIME_DIR")
            .env("CMUX_TUI_STATE_DIR", dir.join("default-state"))
            .env("CMUX_TUI_CONFIG", dir.join("config.json"))
            .env("CMUX_TUI_SHELL_INTEGRATION", "none")
            .env("SHELL", "/bin/sh")
            .env_remove("CMUX_REMOTE_STATE_DIR")
            .env_remove("CMUX_TUI_SOCKET")
            .env_remove("CMUX_MUX_SOCKET")
            .env("ACPMUX_HOME", dir.join("acpmux"))
            .env_remove("ACPMUX_SOCKET")
            .env_remove("CMUX_AGENT_START_HOST")
            .env_remove("CMUX_VM_ID")
            .envs(ends.client.env())
            .env(
                "CARRIER_HOST_ENV",
                ends.host.env().map(|(name, value)| format!("{name}={value}")).join(" "),
            )
            .env("CARRIER_PID_LOG", &pid_log)
            // The carrier's `tracing` lines at `info`, so its log shows each carrier change.
            .env("CMUX_REMOTE_LOG", "info")
            .env("CARRIER_ONE_WAY_MS", (link.rtt_ms as f64 / 2.0).to_string())
            .env("CARRIER_RATE", link.rate.to_string())
            .env("CARRIER_QUEUE", link.queue().to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(log.try_clone().unwrap())
            .spawn()
            .unwrap();
        // With `--json`, the first `connection-snapshot` says the session is up and names the
        // local socket the app talks to; every line also goes to the log.
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let stdout = connect.stdout.take().unwrap();
        std::thread::spawn(move || {
            let mut log = log;
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let _ = writeln!(log, "{line}");
                let Ok(event) = serde_json::from_str::<Value>(&line) else { continue };
                if event["event"] == "connection-snapshot"
                    && let Some(path) = event["local_socket"].as_str()
                {
                    let _ = ready_tx.send(PathBuf::from(path));
                }
            }
        });
        let Ok(socket) = ready_rx.recv_timeout(WAIT) else {
            let log = fs::read_to_string(dir.join("connect.log")).unwrap_or_default();
            let relays = fs::read_to_string(&pid_log).unwrap_or_default();
            panic!("remote connect never connected:\n{log}\nrelays:\n{relays}");
        };
        Self { dir, session, connect, socket, pid_log }
    }

    fn relays(&self) -> Vec<Relay> {
        fs::read_to_string(&self.pid_log)
            .unwrap_or_default()
            .lines()
            .filter_map(|line| {
                let mut words = line.split(' ');
                Some(Relay {
                    pid: words.next()?.parse().ok()?,
                    kind: words.next()?.to_owned(),
                    started_ms: words.next()?.parse().ok()?,
                })
            })
            .collect()
    }

    fn live_links(&self) -> Vec<Relay> {
        self.relays()
            .into_iter()
            .filter(|relay| relay.kind == "link")
            // SAFETY: signal 0 only asks whether the recorded pid exists.
            .filter(|relay| unsafe { libc::kill(relay.pid, 0) } == 0)
            .collect()
    }

    /// The person trusts the chat folder: `acp.trust.set` on the host's acpmux socket.
    fn trust_work_folder(&self) {
        let stream = UnixStream::connect(self.dir.join("acpmux/acpmux.sock")).unwrap();
        stream.set_read_timeout(Some(WAIT)).unwrap();
        let mut reader = BufReader::new(stream);
        let request = json!({"jsonrpc": "2.0", "id": 7, "method": "acp.trust.set",
            "params": {"cwd": self.dir.join("work"), "level": "trusted"}});
        writeln!(reader.get_mut(), "{request}").unwrap();
        loop {
            let mut line = String::new();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0, "acpmux closed the connection");
            let message: Value = serde_json::from_str(&line).unwrap();
            if message["id"] == 7 {
                assert!(message.get("error").is_none(), "acp.trust.set: {message}");
                return;
            }
        }
    }

    /// Bytes the link relays carried down (host to client) and up, so far.
    fn carried(&self) -> (u64, u64) {
        let mut totals = (0, 0);
        for relay in self.relays().iter().filter(|relay| relay.kind == "link") {
            let path = PathBuf::from(format!("{}.{}", self.pid_log.display(), relay.pid));
            let text = fs::read_to_string(path).unwrap_or_default();
            let mut words = text.split_whitespace().map(|word| word.parse::<u64>().unwrap_or(0));
            totals.0 += words.next().unwrap_or(0);
            totals.1 += words.next().unwrap_or(0);
        }
        totals
    }

    /// Sends `signal` to every live link relay, by its recorded pid; returns them.
    fn signal_links(&self, signal: i32) -> Vec<Relay> {
        let links = self.live_links();
        for relay in &links {
            // SAFETY: the pid is a relay this test's `remote connect` started and recorded.
            unsafe { libc::kill(relay.pid, signal) };
        }
        links
    }

    /// Waits for a link relay started after `after_ms` (wall clock); its start time.
    fn new_link_after(&self, after_ms: f64, limit: Duration) -> Option<f64> {
        let deadline = Instant::now() + limit;
        loop {
            if let Some(relay) =
                self.relays().into_iter().find(|r| r.kind == "link" && r.started_ms > after_ms)
            {
                return Some(relay.started_ms);
            }
            if Instant::now() > deadline {
                return None;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        let home = self.dir.join("home");
        command
            .env("HOME", &home)
            .env("XDG_STATE_HOME", home.join("state"))
            .env("XDG_CONFIG_HOME", home.join("config"))
            .env("CMUX_TUI_STATE_DIR", self.dir.join("default-state"))
            .env("CMUX_TUI_CONFIG", self.dir.join("config.json"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        command
    }
}

impl Drop for Remote {
    fn drop(&mut self) {
        let _ = self.connect.kill();
        let _ = self.connect.wait();
        self.signal_links(libc::SIGKILL);
        let _ = self
            .command()
            .args(["remote", "stop", "--session", &self.session, "--state-dir"])
            .arg(self.dir.join("host"))
            .status();
        let mut pending = vec![self.dir.join("host")];
        while let Some(directory) = pending.pop() {
            for entry in fs::read_dir(&directory).into_iter().flatten().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    pending.push(path);
                } else if path.file_name().is_some_and(|name| name == "mux.sock") {
                    let _ = self
                        .command()
                        .args(["server", "stop", "--json", "--session", &self.session, "--socket"])
                        .arg(&path)
                        .status();
                }
            }
        }
        if std::env::var_os("CMUX_CARRIER_KEEP").is_none() {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }
}

// ------------------------------------------------------------------ client --

#[derive(Default)]
struct LoopbackInbox {
    data: VecDeque<(Instant, Vec<u8>)>,
    credit: usize,
    eof: bool,
    closed: Option<String>,
}

#[derive(Default)]
struct Inbox {
    replies: HashMap<u64, Value>,
    streams: HashMap<u64, LoopbackInbox>,
    outputs: Vec<(Instant, Vec<u8>)>,
    /// `agent-session-*` events, in arrival order.
    chat: Vec<Value>,
    closed: bool,
}

/// One app connection on the link's local socket; a reader thread files every line.
struct Conn {
    stream: Mutex<UnixStream>,
    inbox: Arc<(Mutex<Inbox>, Condvar)>,
    next_id: AtomicU64,
}

impl Conn {
    fn connect(socket: &Path) -> Arc<Self> {
        let stream = UnixStream::connect(socket).unwrap();
        let inbox = Arc::new((Mutex::new(Inbox::default()), Condvar::new()));
        let reader = stream.try_clone().unwrap();
        let shared = inbox.clone();
        std::thread::spawn(move || read_lines(reader, shared));
        Arc::new(Self { stream: Mutex::new(stream), inbox, next_id: AtomicU64::new(1) })
    }

    fn submit(&self, mut body: Value) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        body["id"] = json!(id);
        self.line(&body);
        id
    }

    fn line(&self, body: &Value) {
        let text = format!("{body}\n");
        self.stream.lock().unwrap().write_all(text.as_bytes()).unwrap();
    }

    fn wait<T>(
        &self,
        limit: Duration,
        mut ready: impl FnMut(&mut Inbox) -> Option<T>,
    ) -> Option<T> {
        let (lock, cond) = &*self.inbox;
        let deadline = Instant::now() + limit;
        let mut inbox = lock.lock().unwrap();
        loop {
            if let Some(value) = ready(&mut inbox) {
                return Some(value);
            }
            let now = Instant::now();
            if inbox.closed || now >= deadline {
                return None;
            }
            inbox = cond.wait_timeout(inbox, deadline - now).unwrap().0;
        }
    }

    /// The whole reply, success or not.
    fn call(&self, body: Value) -> Value {
        let shown = body.to_string();
        let id = self.submit(body);
        self.wait(WAIT, |inbox| inbox.replies.remove(&id))
            .unwrap_or_else(|| panic!("no reply to {shown}"))
    }

    fn request(&self, body: Value) -> Value {
        let shown = body.to_string();
        let id = self.submit(body);
        let reply = self
            .wait(WAIT, |inbox| inbox.replies.remove(&id))
            .unwrap_or_else(|| panic!("no reply to {shown}"));
        assert_eq!(reply["ok"], true, "{shown} failed: {reply}");
        reply["data"].clone()
    }

    fn output_count(&self) -> usize {
        self.inbox.0.lock().unwrap().outputs.len()
    }

    /// When an output at index `from` or later holds `needle`.
    fn output_with(&self, from: usize, needle: &[u8], limit: Duration) -> Option<Instant> {
        self.wait(limit, |inbox| {
            inbox.outputs[from.min(inbox.outputs.len())..]
                .iter()
                .find(|(_, bytes)| contains(bytes, needle))
                .map(|(at, _)| *at)
        })
    }

    fn outputs_since(&self, from: usize) -> Vec<u8> {
        let inbox = self.inbox.0.lock().unwrap();
        inbox.outputs[from.min(inbox.outputs.len())..]
            .iter()
            .flat_map(|(_, bytes)| bytes.clone())
            .collect()
    }
}

fn read_lines(stream: UnixStream, inbox: Arc<(Mutex<Inbox>, Condvar)>) {
    let mut reader = BufReader::with_capacity(1 << 20, stream);
    let mut line = Vec::new();
    loop {
        line.clear();
        let n = reader.read_until(b'\n', &mut line).unwrap_or(0);
        let now = Instant::now();
        let (lock, cond) = &*inbox;
        if n == 0 {
            lock.lock().unwrap().closed = true;
            cond.notify_all();
            return;
        }
        let Ok(value) = serde_json::from_slice::<Value>(&line) else { continue };
        let mut got = lock.lock().unwrap();
        let stream = value["stream"].as_u64().unwrap_or(0);
        match value["event"].as_str() {
            Some("output") => {
                let data = value["data"].as_str().and_then(|d| b64().decode(d).ok());
                got.outputs.push((now, data.unwrap_or_default()));
            }
            Some("loopback-data") => {
                let data = b64().decode(value["data"].as_str().unwrap_or("")).unwrap();
                got.streams.entry(stream).or_default().data.push_back((now, data));
            }
            Some("loopback-credit") => {
                got.streams.entry(stream).or_default().credit +=
                    value["bytes"].as_u64().unwrap_or(0) as usize;
            }
            Some("loopback-eof") => got.streams.entry(stream).or_default().eof = true,
            Some("loopback-closed") => {
                let error = value["error"].as_str().unwrap_or("").to_owned();
                got.streams.entry(stream).or_default().closed = Some(error);
            }
            Some(name) if name.starts_with("agent-session-") => got.chat.push(value),
            Some(_) => {}
            None => {
                if let Some(id) = value["id"].as_u64() {
                    got.replies.insert(id, value);
                }
            }
        }
        drop(got);
        cond.notify_all();
    }
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|window| window == needle)
}

fn count(haystack: &[u8], needle: &[u8]) -> usize {
    haystack.windows(needle.len()).filter(|window| *window == needle).count()
}

/// One forwarded connection, as the Mac's `LoopbackStream` keeps it.
struct Forward {
    conn: Arc<Conn>,
    id: u64,
    send_credit: usize,
    to_grant: usize,
    /// The open reply said the forward rides its own tunnel stream.
    tunnel: bool,
}

impl Forward {
    fn open(conn: &Arc<Conn>, id: u64, port: u16) -> Self {
        let opened = conn.request(json!({
            "cmd": "loopback-open", "stream": id, "host": "127.0.0.1", "port": port,
            "window": MAC_WINDOW,
        }));
        let send_credit = opened["window"].as_u64().unwrap() as usize;
        let tunnel = opened["tunnel"] == true;
        Self { conn: conn.clone(), id, send_credit, to_grant: 0, tunnel }
    }

    fn write(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            let id = self.id;
            let granted = self
                .conn
                .wait(WAIT, |inbox| {
                    let stream = inbox.streams.entry(id).or_default();
                    let credit = std::mem::take(&mut stream.credit);
                    (credit > 0 || self.send_credit > 0).then_some(credit)
                })
                .expect("no send credit");
            self.send_credit += granted;
            let take = bytes.len().min(self.send_credit).min(64 * 1024);
            self.conn.line(&json!({
                "cmd": "loopback-data", "stream": id, "data": b64().encode(&bytes[..take]),
            }));
            self.send_credit -= take;
            bytes = &bytes[take..];
        }
    }

    /// The next received chunks (credit returned as the Mac returns it); `None` at EOF or close.
    fn read(&mut self, limit: Duration) -> Result<Vec<(Instant, Vec<u8>)>, String> {
        let id = self.id;
        let got = self.conn.wait(limit, |inbox| {
            let stream = inbox.streams.entry(id).or_default();
            if !stream.data.is_empty() {
                return Some(Ok(stream.data.drain(..).collect::<Vec<_>>()));
            }
            if let Some(error) = &stream.closed
                && !error.is_empty()
            {
                return Some(Err(format!("closed: {error}")));
            }
            if stream.eof || stream.closed.is_some() {
                return Some(Ok(Vec::new()));
            }
            None
        });
        let chunks = got.unwrap_or_else(|| Err(format!("nothing in {limit:?}")))?;
        self.to_grant += chunks.iter().map(|(_, bytes)| bytes.len()).sum::<usize>();
        if self.to_grant > 0 {
            self.conn
                .line(&json!({"cmd": "loopback-credit", "stream": id, "bytes": self.to_grant}));
            self.to_grant = 0;
        }
        Ok(chunks)
    }
}

// ----------------------------------------------------------------- targets --

/// The download's bytes: a fixed xorshift stream, so the receiver knows what it must get.
fn payload_chunk(state: &mut u64, out: &mut [u8]) {
    for word in out.chunks_mut(8) {
        *state ^= *state << 13;
        *state ^= *state >> 7;
        *state ^= *state << 17;
        let bytes = state.to_le_bytes();
        word.copy_from_slice(&bytes[..word.len()]);
    }
}

fn expected_digest(total: usize) -> [u8; 32] {
    let mut state = 0x9e37_79b9_7f4a_7c15_u64;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0_u8; 64 * 1024];
    let mut left = total;
    while left > 0 {
        let take = left.min(buffer.len());
        payload_chunk(&mut state, &mut buffer[..take]);
        hasher.update(&buffer[..take]);
        left -= take;
    }
    hasher.finalize().into()
}

fn read_head(socket: &mut TcpStream) -> String {
    let mut head = Vec::new();
    let mut byte = [0_u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if socket.read(&mut byte).unwrap_or(0) == 0 {
            break;
        }
        head.push(byte[0]);
    }
    String::from_utf8_lossy(&head).into_owned()
}

/// `GET /bytes/N`: N payload bytes, streamed, then close.
fn http_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for socket in listener.incoming().flatten() {
            std::thread::spawn(move || {
                let mut socket = socket;
                let head = read_head(&mut socket);
                let total: usize = head
                    .split_whitespace()
                    .nth(1)
                    .and_then(|path| path.strip_prefix("/bytes/"))
                    .and_then(|n| n.parse().ok())
                    .unwrap_or(0);
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {total}\r\nConnection: close\r\n\r\n"
                );
                if socket.write_all(header.as_bytes()).is_err() {
                    return;
                }
                let mut state = 0x9e37_79b9_7f4a_7c15_u64;
                let mut buffer = vec![0_u8; 64 * 1024];
                let mut left = total;
                while left > 0 {
                    let take = left.min(buffer.len());
                    payload_chunk(&mut state, &mut buffer[..take]);
                    if socket.write_all(&buffer[..take]).is_err() {
                        return;
                    }
                    left -= take;
                }
            });
        }
    });
    port
}

/// A WebSocket echo server: the upgrade, then each binary frame back unmasked.
fn websocket_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for socket in listener.incoming().flatten() {
            std::thread::spawn(move || {
                let mut socket = socket;
                let head = read_head(&mut socket);
                assert!(head.contains(WS_KEY), "unexpected upgrade: {head}");
                let reply = format!(
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\
                     Connection: Upgrade\r\nSec-WebSocket-Accept: {WS_ACCEPT}\r\n\r\n"
                );
                socket.write_all(reply.as_bytes()).unwrap();
                loop {
                    let mut header = [0_u8; 6];
                    if socket.read_exact(&mut header).is_err() {
                        return;
                    }
                    let length = usize::from(header[1] & 0x7f);
                    let mut payload = vec![0_u8; length];
                    if socket.read_exact(&mut payload).is_err() {
                        return;
                    }
                    for (index, byte) in payload.iter_mut().enumerate() {
                        *byte ^= header[2 + index % 4];
                    }
                    let mut frame = vec![0x82, length as u8];
                    frame.extend_from_slice(&payload);
                    if socket.write_all(&frame).is_err() {
                        return;
                    }
                }
            });
        }
    });
    port
}

// ---------------------------------------------------------------- scenario --

#[derive(Debug, Default)]
struct Report {
    mode: String,
    /// Each end's switches (`Ends::name`).
    ends: String,
    lanes: String,
    rtt_ms: u64,
    download_bytes: usize,
    outcome: String,
    /// The download's open reply said it rides its own tunnel stream.
    tunnel: bool,
    received_bytes: usize,
    digest_ok: bool,
    seconds: f64,
    mib_per_s: f64,
    carrier_down_per_payload: f64,
    echo_idle_p50_ms: f64,
    echo_p50_ms: f64,
    echo_p95_ms: f64,
    echo_samples: usize,
    pause_ms: f64,
    killed: usize,
    break_keys_echoed: usize,
    usable_after_return_ms: f64,
    websocket_ok: bool,
    websocket_messages: usize,
    chat_ok: bool,
    chat_ticks: usize,
    chat_ticks_at_kill: usize,
    chat_detail: String,
    silent_detect_ms: f64,
    /// A silent carrier with a key typed at once: the new link's start after the key.
    silent_typed_ms: f64,
    /// That key's echoes after the new link (1: delivered once).
    silent_typed_echoed: usize,
    /// A silent carrier with only a chat message sent at once: the new link's start after it.
    silent_chat_ms: f64,
    /// That message's request was answered after the new link.
    silent_chat_answered: bool,
    /// A silent carrier with only a forwarded download started at once.
    silent_download_ms: f64,
    /// That download's bytes arrived once, in order (length and SHA-256).
    silent_download_ok: bool,
    /// Carrier changes the carrier's client log (`--state-dir`) took as its own lines.
    carrier_log_moves: usize,
    /// A carrier log line also reached the carrier's stdout or stderr.
    carrier_log_on_stdio: bool,
}

impl Report {
    fn line(&self) -> String {
        format!(
            "mode={} ({}) lanes={} rtt={}ms bytes={} outcome={} tunnel={} received={} digest_ok={} \
             {:.2}s {:.2}MiB/s wire_down/payload={:.3} echo_idle_p50={:.1}ms echo_p50={:.1}ms \
             echo_p95={:.1}ms (n={}) pause={:.0}ms killed={} break_keys_echoed={} \
             usable_after_return={:.0}ms websocket_ok={} ({}) chat_ok={} ticks={} \
             (at kill {}) silent_detect={:.0}ms silent_typed={:.0}ms (echoed {}) \
             silent_chat={:.0}ms (answered {}) silent_download={:.0}ms (ok {}) \
             carrier_log_moves={} carrier_log_on_stdio={}{}",
            self.mode,
            self.ends,
            self.lanes,
            self.rtt_ms,
            self.download_bytes,
            self.outcome,
            self.tunnel,
            self.received_bytes,
            self.digest_ok,
            self.seconds,
            self.mib_per_s,
            self.carrier_down_per_payload,
            self.echo_idle_p50_ms,
            self.echo_p50_ms,
            self.echo_p95_ms,
            self.echo_samples,
            self.pause_ms,
            self.killed,
            self.break_keys_echoed,
            self.usable_after_return_ms,
            self.websocket_ok,
            self.websocket_messages,
            self.chat_ok,
            self.chat_ticks,
            self.chat_ticks_at_kill,
            self.silent_detect_ms,
            self.silent_typed_ms,
            self.silent_typed_echoed,
            self.silent_chat_ms,
            self.silent_chat_answered,
            self.silent_download_ms,
            self.silent_download_ok,
            self.carrier_log_moves,
            self.carrier_log_on_stdio,
            if self.chat_detail.is_empty() {
                String::new()
            } else {
                format!(" chat: {}", self.chat_detail)
            },
        )
    }
}

// -------------------------------------------------------------------- chat --

/// An agent chat on the host, as the app shows one: a chat tab of the host's store, its
/// session started there, attached on a connection of its own.
struct Chat {
    conn: Arc<Conn>,
    surface: u64,
    /// The newest seq of the attach page: the live records start after it.
    after_seq: u64,
}

impl Chat {
    fn open(remote: &Remote) -> Self {
        let control = Conn::connect(&remote.socket);
        let identity = control.request(json!({"cmd": "identify"}));
        let session = identity["session_id"].as_str().expect("identify names the session");
        control.request(json!({"cmd": "new-workspace"}));
        let tab = control.request(json!({
            "cmd": "new-conversation-tab", "agent_session": {"host": format!("registry:{session}")},
        }));
        let surface = tab["surface"].as_u64().expect("the chat tab's surface");
        let start = json!({
            "cmd": "agent-session-start", "surface": surface,
            "cwd": remote.dir.join("work").to_str().unwrap(),
        });
        let mut started = control.call(start.clone());
        if started["error_code"] == "agent_session.untrusted_folder" {
            // The person trusts the folder (the first start brought the host's acpmux up).
            remote.trust_work_folder();
            started = control.call(start);
        }
        assert_eq!(started["ok"], true, "agent-session-start: {started}");
        let conn = Conn::connect(&remote.socket);
        conn.request(json!({
            "cmd": "set-client-info", "name": "carrier-resume chat", "kind": "agent-session-attach",
        }));
        let page = conn.request(json!({"cmd": "agent-session-attach", "surface": surface}));
        let after_seq = page["lastSeq"].as_u64().unwrap_or(0);
        Self { conn, surface, after_seq }
    }

    /// A turn that streams one word every 50 ms until it is cancelled.
    fn prompt(&self) {
        self.conn.request(json!({
            "cmd": "agent-session-prompt", "surface": self.surface, "prompt_id": "carrier1",
            "text": "ticking:2400:50",
        }));
    }

    fn live_records(&self) -> Vec<Value> {
        let inbox = self.conn.inbox.0.lock().unwrap();
        inbox
            .chat
            .iter()
            .filter(|event| event["event"] == "agent-session-record")
            .map(|event| event["record"].clone())
            .collect()
    }

    fn ticks(&self) -> usize {
        ticks_in(&self.live_records()).len()
    }

    /// Cancels the turn, waits for its end, and checks the live records against the
    /// host's log: the same records, in order, each once; every word of the turn once.
    fn finish(&self, report: &mut Report) {
        self.conn.request(json!({"cmd": "agent-session-cancel", "surface": self.surface}));
        let ended = self
            .conn
            .wait(WAIT, |inbox| {
                inbox
                    .chat
                    .iter()
                    .any(|event| {
                        event["event"] == "agent-session-record"
                            && event["record"]["kind"] == "turn_end"
                    })
                    .then_some(())
            })
            .is_some();
        let closed: Vec<Value> = {
            let inbox = self.conn.inbox.0.lock().unwrap();
            inbox.chat.iter().filter(|e| e["event"] == "agent-session-closed").cloned().collect()
        };
        let mut logged = Vec::new();
        let mut after = self.after_seq;
        loop {
            let page = self.conn.request(json!({
                "cmd": "agent-session-events", "surface": self.surface, "after_seq": after,
                "limit": 500,
            }));
            let events = page["events"].as_array().cloned().unwrap_or_default();
            // Page on from the last record until a page is empty: a full page (500) does
            // not say whether more follow.
            let last = events.iter().filter_map(|event| event["seq"].as_u64()).max();
            logged.extend(events);
            match last {
                Some(seq) if seq > after => after = seq,
                _ => break,
            }
        }
        let seqs = |records: &[Value]| -> Vec<u64> {
            records.iter().filter_map(|record| record["seq"].as_u64()).collect()
        };
        // Records written after the turn end (its usage, the state) can reach the log before
        // they reach the attachment: wait for the live stream to reach the log's last one.
        let last = seqs(&logged).last().copied().unwrap_or(0);
        let _ = self.conn.wait(WAIT, |inbox| {
            inbox
                .chat
                .iter()
                .any(|event| {
                    event["event"] == "agent-session-record"
                        && event["record"]["seq"].as_u64().is_some_and(|seq| seq >= last)
                })
                .then_some(())
        });
        let live = self.live_records();
        let (live_seqs, logged_seqs) = (seqs(&live), seqs(&logged));
        let ordered = live_seqs.windows(2).all(|pair| pair[0] < pair[1]);
        let words = ticks_in(&live);
        let words_once = words.iter().enumerate().all(|(index, word)| *word == index);
        report.chat_ticks = words.len();
        let mut problems = Vec::new();
        if !ended {
            let kinds: std::collections::BTreeSet<String> =
                live.iter().filter_map(|r| r["kind"].as_str().map(str::to_owned)).collect();
            problems.push(format!("no turn_end (kinds {kinds:?})"));
        }
        if !closed.is_empty() {
            problems.push(format!("attachment closed: {closed:?}"));
        }
        if !ordered {
            problems.push("live seqs out of order or repeated".into());
        }
        if live_seqs != logged_seqs {
            problems.push(format!(
                "live {} records, log {} records",
                live_seqs.len(),
                logged_seqs.len()
            ));
        }
        if !words_once || words.is_empty() {
            problems
                .push(format!("words not each once in order: {:?}", &words[..words.len().min(20)]));
        }
        if words != ticks_in(&logged) {
            problems.push("live words differ from the log's".into());
        }
        report.chat_ok = problems.is_empty();
        report.chat_detail = problems.join("; ");
    }
}

/// The numbers of the `tick<N> ` words in `records`, in order.
fn ticks_in(records: &[Value]) -> Vec<usize> {
    let mut words = Vec::new();
    for record in records {
        let text = record.to_string();
        let mut rest = text.as_str();
        while let Some(at) = rest.find("tick") {
            rest = &rest[at + 4..];
            let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
            if !digits.is_empty() && rest[digits.len()..].starts_with(' ') {
                words.push(digits.parse().unwrap());
            }
        }
    }
    words
}

fn percentile(samples: &mut [f64], q: f64) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    samples.sort_by(f64::total_cmp);
    samples[((samples.len() - 1) as f64 * q).round() as usize]
}

/// A shell on the host behind a `READY>` prompt, attached in bytes mode.
fn terminal(conn: &Arc<Conn>) -> u64 {
    conn.request(json!({
        "cmd": "set-client-info", "name": "carrier-resume terminal", "kind": "terminal",
    }));
    let created = conn.request(json!({
        "cmd": "run", "new_workspace": true, "name": "carrier", "cols": 100, "rows": 30,
        "argv": ["/bin/sh", "-c", "PS1='READY> '; export PS1; exec /bin/sh -i"],
    }));
    let surface = created["surface"]
        .as_u64()
        .or_else(|| created["surface_id"].as_u64())
        .unwrap_or_else(|| panic!("run names no surface: {created}"));
    conn.request(json!({"cmd": "attach-surface", "surface": surface}));
    // The attach replays the screen as state; live output proves the shell runs.
    let from = conn.output_count();
    send_keys(conn, surface, b"echo ok$((40+2))\n");
    assert!(conn.output_with(from, b"ok42", WAIT).is_some(), "the shell never answered");
    surface
}

fn send_keys(conn: &Conn, surface: u64, keys: &[u8]) {
    conn.submit(json!({"cmd": "send", "surface": surface, "bytes": b64().encode(keys)}));
}

fn run_scenario(lanes: &str, link: Link, download: usize, mode: Mode) -> Report {
    run_pair(lanes, link, download, mode, Ends::both(mode))
}

fn run_pair(lanes: &str, link: Link, download: usize, mode: Mode, ends: Ends) -> Report {
    let mut report = Report {
        mode: mode.name().into(),
        ends: ends.name(),
        lanes: lanes.into(),
        rtt_ms: link.rtt_ms,
        download_bytes: download,
        ..Report::default()
    };
    let http = http_server();
    let websocket = websocket_server();
    let remote = Remote::start(lanes, lanes, link, ends);

    let term = Conn::connect(&remote.socket);
    let surface = terminal(&term);
    // Key to echo on an idle link: the floor the loaded numbers compare with.
    let mut idle = Vec::new();
    for key in 0..10_u8 {
        let byte = [b'm' + key];
        let from = term.output_count();
        let sent = Instant::now();
        send_keys(&term, surface, &byte);
        if let Some(at) = term.output_with(from, &byte, WAIT) {
            idle.push(at.saturating_duration_since(sent).as_secs_f64() * 1e3);
        }
    }
    send_keys(&term, surface, b"\x15");
    report.echo_idle_p50_ms = percentile(&mut idle, 0.5);
    let chat = Chat::open(&remote);
    let forwards = Conn::connect(&remote.socket);
    forwards.request(json!({
        "cmd": "set-client-info", "name": "carrier-resume loopback", "kind": "loopback-forward",
        "capabilities": [LOOPBACK_CAPABILITY],
    }));

    // The WebSocket: upgrade, then one numbered message every 50 ms until the download ends.
    let mut ws = Forward::open(&forwards, 3, websocket);
    ws.write(
        format!(
            "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
             Sec-WebSocket-Key: {WS_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )
        .as_bytes(),
    );
    let downloading = Arc::new(AtomicBool::new(true));
    let ws_thread = {
        let downloading = downloading.clone();
        std::thread::spawn(move || -> Result<usize, String> {
            let mut received = Vec::new();
            let mut sent = 0_usize;
            let mut head_done = false;
            let mut next_send = Instant::now();
            loop {
                let done = !downloading.load(Ordering::Acquire);
                if !done && Instant::now() >= next_send && head_done {
                    let message = format!("m{sent:05}");
                    let mut frame = vec![0x82, 0x80 | message.len() as u8, 0, 0, 0, 0];
                    frame.extend_from_slice(message.as_bytes());
                    ws.write(&frame);
                    sent += 1;
                    next_send = Instant::now() + Duration::from_millis(50);
                }
                for (_, bytes) in ws.read(Duration::from_millis(50)).or_else(|error| {
                    if error.starts_with("nothing") { Ok(Vec::new()) } else { Err(error) }
                })? {
                    received.extend_from_slice(&bytes);
                }
                if !head_done && let Some(end) = find(&received, b"\r\n\r\n") {
                    let head = String::from_utf8_lossy(&received[..end]).into_owned();
                    if !head.contains(WS_ACCEPT) {
                        return Err(format!("bad upgrade reply: {head}"));
                    }
                    received.drain(..end + 4);
                    head_done = true;
                }
                let echoed = received.len() / 8;
                if done && echoed >= sent {
                    for (index, frame) in received.chunks(8).enumerate() {
                        let expected = format!("m{index:05}");
                        if frame[0] != 0x82 || frame[1] != 6 || &frame[2..] != expected.as_bytes() {
                            return Err(format!("echo {index} is {frame:?}"));
                        }
                    }
                    return Ok(sent);
                }
            }
        })
    };

    // Keys typed one at a time during the download, each timed to its echo.
    let echo_thread = {
        let term = term.clone();
        let downloading = downloading.clone();
        std::thread::spawn(move || {
            let mut samples = Vec::new();
            let mut key = 0_usize;
            while downloading.load(Ordering::Acquire) {
                let byte = [b'a' + (key % 26) as u8];
                key += 1;
                let from = term.output_count();
                let sent = Instant::now();
                send_keys(&term, surface, &byte);
                match term.output_with(from, &byte, Duration::from_secs(20)) {
                    Some(at) => {
                        samples.push(at.saturating_duration_since(sent).as_secs_f64() * 1e3);
                    }
                    None => break,
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            send_keys(&term, surface, b"\x15");
            samples
        })
    };

    // The download, with the carrier killed at 40 %, while the chat's turn streams.
    chat.prompt();
    let (down_before, _) = remote.carried();
    let mut download_forward = Forward::open(&forwards, 1, http);
    report.tunnel = download_forward.tunnel;
    download_forward.write(format!("GET /bytes/{download} HTTP/1.1\r\nHost: x\r\n\r\n").as_bytes());
    let started = Instant::now();
    let mut head = Vec::new();
    let mut body_bytes = 0_usize;
    let mut hasher = Sha256::new();
    let mut arrivals = Vec::new();
    let mut kill_at: Option<(Instant, f64)> = None;
    let mut break_from = 0_usize;
    loop {
        match download_forward.read(WAIT) {
            Err(error) => {
                report.outcome = format!("download ended: {error}");
                break;
            }
            Ok(chunks) if chunks.is_empty() => {
                report.outcome = if body_bytes == download { "ok".into() } else { "short".into() };
                break;
            }
            Ok(chunks) => {
                for (at, mut bytes) in chunks {
                    arrivals.push(at);
                    if head.ends_with(b"\r\n\r\n") {
                        body_bytes += bytes.len();
                        hasher.update(&bytes);
                        continue;
                    }
                    let mut split = None;
                    for (index, byte) in bytes.iter().enumerate() {
                        head.push(*byte);
                        if head.ends_with(b"\r\n\r\n") {
                            split = Some(index + 1);
                            break;
                        }
                    }
                    if let Some(split) = split {
                        let rest = bytes.split_off(split);
                        body_bytes += rest.len();
                        hasher.update(&rest);
                    }
                }
            }
        }
        if kill_at.is_none() && body_bytes >= download * 2 / 5 {
            let killed = remote.signal_links(libc::SIGKILL);
            report.killed = killed.len();
            report.chat_ticks_at_kill = chat.ticks();
            kill_at = Some((Instant::now(), wall_ms()));
            // Keys typed while the carrier is down: queued, sent once on return.
            break_from = term.output_count();
            send_keys(&term, surface, b"q7w8e9");
        }
        if body_bytes >= download && head.ends_with(b"\r\n\r\n") {
            report.outcome = "ok".into();
            break;
        }
    }
    let elapsed = started.elapsed().as_secs_f64();
    downloading.store(false, Ordering::Release);
    report.received_bytes = body_bytes;
    let digest: [u8; 32] = hasher.finalize().into();
    report.digest_ok = body_bytes == download && digest == expected_digest(download);
    report.seconds = elapsed;
    report.mib_per_s = body_bytes as f64 / elapsed / (1024.0 * 1024.0);
    let (down_after, _) = remote.carried();
    report.carrier_down_per_payload =
        down_after.saturating_sub(down_before) as f64 / body_bytes.max(1) as f64;
    if let Some((killed, killed_wall)) = kill_at {
        report.pause_ms = arrivals
            .windows(2)
            .filter(|pair| pair[1] >= killed)
            .map(|pair| pair[1].saturating_duration_since(pair[0]).as_secs_f64() * 1e3)
            .fold(0.0, f64::max);
        let returned = remote.new_link_after(killed_wall, Duration::from_secs(60));
        let echoed = term.output_with(break_from, b"q7w8e9", Duration::from_secs(60));
        if let (Some(returned), Some(echoed)) = (returned, echoed) {
            let echoed_wall =
                killed_wall + echoed.saturating_duration_since(killed).as_secs_f64() * 1e3;
            report.usable_after_return_ms = echoed_wall - returned;
        }
        report.break_keys_echoed = count(&term.outputs_since(break_from), b"q7w8e9");
    }
    let mut samples = echo_thread.join().unwrap();
    report.echo_samples = samples.len();
    report.echo_p50_ms = percentile(&mut samples, 0.5);
    report.echo_p95_ms = percentile(&mut samples, 0.95);
    match ws_thread.join().unwrap() {
        Ok(messages) => {
            report.websocket_ok = true;
            report.websocket_messages = messages;
        }
        Err(error) => report.outcome.push_str(&format!("; websocket: {error}")),
    }
    send_keys(&term, surface, b"\x15");
    chat.finish(&mut report);

    // A silent carrier: the relays stop (no EOF). The link must notice and dial again.
    let stopped_wall = wall_ms();
    let stopped = remote.signal_links(libc::SIGSTOP);
    if !stopped.is_empty() {
        if let Some(new) = remote.new_link_after(stopped_wall, Duration::from_secs(120)) {
            report.silent_detect_ms = new - stopped_wall;
        } else {
            report.silent_detect_ms = f64::INFINITY;
        }
        for relay in &stopped {
            // SAFETY: recorded relay pids of this test, stopped above.
            unsafe {
                libc::kill(relay.pid, libc::SIGKILL);
                libc::kill(relay.pid, libc::SIGCONT);
            }
        }
    }
    // The same with a key typed as the carrier goes silent: how long a person who acts on a
    // silent path waits for a new link (today the heartbeat finds it), and the key reaches the
    // shell once.
    if report.silent_detect_ms.is_finite() {
        // An echo first: the redial above committed with every lane's link up, so a link
        // started after the key is the typed phase's own, not a late sibling of that redial.
        let settled = term.output_count();
        send_keys(&term, surface, b"k5j");
        let _ = term.output_with(settled, b"k5j", WAIT);
        let from = term.output_count();
        let typed_wall = wall_ms();
        let stopped = remote.signal_links(libc::SIGSTOP);
        send_keys(&term, surface, b"zx9");
        report.silent_typed_ms = remote
            .new_link_after(typed_wall, Duration::from_secs(120))
            .map_or(f64::INFINITY, |new| new - typed_wall);
        if term.output_with(from, b"zx9", WAIT).is_some() {
            report.silent_typed_echoed = count(&term.outputs_since(from), b"zx9");
        }
        for relay in &stopped {
            // SAFETY: recorded relay pids of this test, stopped above.
            unsafe {
                libc::kill(relay.pid, libc::SIGKILL);
                libc::kill(relay.pid, libc::SIGCONT);
            }
        }
    }
    // A pane that sends no Interactive frame: a chat message, then a browser tab's download,
    // each started as the carrier goes silent. Nothing answers them at once (the agent's turn,
    // the stream's open wait on the host's application), so only a probe of the carrier tells a
    // silent path from a slow application.
    if report.silent_typed_ms.is_finite() {
        let (silent, prompt) = silent_phase(&remote, &term, surface, b"c4h", || {
            chat.conn.submit(json!({
                "cmd": "agent-session-prompt", "surface": chat.surface, "prompt_id": "carrier2",
                "text": "ticking:4:50",
            }))
        });
        report.silent_chat_ms = silent;
        report.silent_chat_answered = chat
            .conn
            .wait(WAIT, |inbox| inbox.replies.remove(&prompt))
            .is_some_and(|reply| reply["ok"] == true);
    }
    if report.silent_chat_ms.is_finite() {
        const SMALL: usize = 1024 * 1024;
        let (silent, download) = silent_phase(&remote, &term, surface, b"d6l", || {
            let forwards = forwards.clone();
            std::thread::spawn(move || download_once(&forwards, 5, http, SMALL))
        });
        report.silent_download_ms = silent;
        report.silent_download_ok = download.join().is_ok_and(|result| result.is_ok());
    }
    // The carrier's log lines go to its client log, never to its events or its stderr.
    const MOVED: &str = "the session moved to a new carrier";
    let read = |name: &str| fs::read_to_string(remote.dir.join(name)).unwrap_or_default();
    report.carrier_log_moves = read("client/client.log").matches(MOVED).count();
    report.carrier_log_on_stdio = read("connect.log").contains(MOVED);
    eprintln!("remote_carrier_resume: {}", report.line());
    report
}

/// Stops every link relay right after an echo settled the link (marked with `settle`), runs
/// `act` at once, and returns how long the new link took to start after it, with `act`'s value.
/// The relays it stopped are killed after.
fn silent_phase<T>(
    remote: &Remote,
    term: &Conn,
    surface: u64,
    settle: &[u8],
    act: impl FnOnce() -> T,
) -> (f64, T) {
    send_keys(term, surface, b"\x15");
    let settled = term.output_count();
    send_keys(term, surface, settle);
    let _ = term.output_with(settled, settle, WAIT);
    let started = wall_ms();
    let stopped = remote.signal_links(libc::SIGSTOP);
    let value = act();
    let silent = remote
        .new_link_after(started, Duration::from_secs(120))
        .map_or(f64::INFINITY, |new| new - started);
    for relay in &stopped {
        // SAFETY: recorded relay pids of this test, stopped above.
        unsafe {
            libc::kill(relay.pid, libc::SIGKILL);
            libc::kill(relay.pid, libc::SIGCONT);
        }
    }
    (silent, value)
}

/// One forwarded `GET /bytes/total` on stream `id`, read to its end: whether its body is the
/// payload, once and in order.
fn download_once(conn: &Arc<Conn>, id: u64, port: u16, total: usize) -> Result<(), String> {
    let opened = conn.call(json!({
        "cmd": "loopback-open", "stream": id, "host": "127.0.0.1", "port": port,
        "window": MAC_WINDOW,
    }));
    if opened["ok"] != true {
        return Err(format!("open: {opened}"));
    }
    let data = &opened["data"];
    let mut forward = Forward {
        conn: conn.clone(),
        id,
        send_credit: data["window"].as_u64().unwrap_or(0) as usize,
        to_grant: 0,
        tunnel: data["tunnel"] == true,
    };
    forward.write(format!("GET /bytes/{total} HTTP/1.1\r\nHost: x\r\n\r\n").as_bytes());
    let mut received = Vec::new();
    loop {
        let chunks = forward.read(WAIT)?;
        if chunks.is_empty() {
            break;
        }
        received.extend(chunks.into_iter().flat_map(|(_, bytes)| bytes));
    }
    let body = find(&received, b"\r\n\r\n").map_or(&[][..], |end| &received[end + 4..]);
    let digest: [u8; 32] = Sha256::digest(body).into();
    if body.len() == total && digest == expected_digest(total) {
        Ok(())
    } else {
        Err(format!(
            "{} of {total} bytes, digest ok {}",
            body.len(),
            digest == expected_digest(total)
        ))
    }
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|window| window == needle)
}

fn env_list(name: &str, default: &str) -> Vec<String> {
    std::env::var(name)
        .unwrap_or_else(|_| default.into())
        .split(',')
        .map(|item| item.trim().to_owned())
        .filter(|item| !item.is_empty())
        .collect()
}

fn link(rtt_ms: u64) -> Link {
    let rate = std::env::var("CMUX_CARRIER_RATE")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(25 * 1024 * 1024);
    let extra = std::env::var("CMUX_CARRIER_QUEUE_EXTRA_KB")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(256)
        * 1024;
    Link { rtt_ms, rate, extra }
}

/// The gate: one download over full lanes survives a carrier kill with every byte once.
#[test]
fn survives_a_carrier_kill() {
    let report = run_scenario("auto", link(10), 8 * 1024 * 1024, Mode::New);
    assert_eq!(report.outcome, "ok", "{}", report.line());
    assert!(report.tunnel, "the forward did not take a tunnel stream: {}", report.line());
    assert!(report.chat_ok, "{}", report.line());
    assert!(report.chat_ticks > report.chat_ticks_at_kill, "the turn ended before the kill");
    assert!(report.digest_ok, "{}", report.line());
    assert!(report.killed > 0, "no link relay was killed: {}", report.line());
    assert!(report.websocket_ok, "{}", report.line());
    assert_eq!(report.break_keys_echoed, 1, "keys typed in the break: {}", report.line());
    assert!(report.silent_detect_ms.is_finite(), "a silent carrier was never replaced");
    assert!(report.silent_typed_ms.is_finite(), "a typed silent carrier: {}", report.line());
    assert_eq!(report.silent_typed_echoed, 1, "{}", report.line());
    // A send on any lane finds a silent carrier within its deadline (about one second at this
    // round trip), well before the heartbeat could (4 seconds at the soonest).
    assert!(report.silent_chat_ms < 3000.0, "a chat on a silent carrier: {}", report.line());
    assert!(report.silent_chat_answered, "{}", report.line());
    assert!(
        report.silent_download_ms < 3000.0,
        "a download on a silent carrier: {}",
        report.line()
    );
    assert!(report.silent_download_ok, "{}", report.line());
    // Each kill and each silent carrier moved the session, and the carrier's log took the line.
    assert!(report.carrier_log_moves > 0, "no carrier change in the client log: {}", report.line());
    assert!(!report.carrier_log_on_stdio, "a log line reached stdout or stderr: {}", report.line());
}

/// A mixed pair: one end turns `link-probe-v1` or `tunnel-resume-v1` off, as an older peer has
/// neither. The link works and the terminal, the forward and the chat survive a carrier kill by
/// the old rules (a forward without tunnel resume rides mux-control lines); a silent carrier is
/// found from a key at once, and with no probe a chat or a download waits for the heartbeat.
#[test]
fn a_mixed_pair_keeps_the_old_rules() {
    let on = Side { probe: true, tunnel: true };
    let pairs = [
        Ends { client: on, host: Side { probe: false, ..on } },
        Ends { client: Side { probe: false, ..on }, host: on },
        Ends { client: on, host: Side { tunnel: false, ..on } },
        Ends { client: Side { tunnel: false, ..on }, host: on },
    ];
    for ends in pairs {
        let report = run_pair("single", link(70), 8 * 1024 * 1024, Mode::New, ends);
        let line = report.line();
        let negotiated = ends.negotiated();
        assert_eq!(report.outcome, "ok", "{line}");
        assert!(report.digest_ok, "{line}");
        assert_eq!(report.tunnel, negotiated.tunnel, "the forward's path: {line}");
        assert!(report.killed > 0, "no link relay was killed: {line}");
        assert!(report.websocket_ok, "{line}");
        assert!(report.chat_ok, "{line}");
        assert_eq!(report.break_keys_echoed, 1, "keys typed in the break: {line}");
        assert!(report.silent_detect_ms.is_finite(), "a silent carrier was never replaced: {line}");
        // A key's own deadline runs with or without probes.
        assert!(report.silent_typed_ms < 3000.0, "a typed silent carrier: {line}");
        assert_eq!(report.silent_typed_echoed, 1, "{line}");
        assert!(report.silent_chat_answered, "{line}");
        assert!(report.silent_download_ok, "{line}");
        if negotiated.probe {
            assert!(report.silent_chat_ms < 3000.0, "{line}");
            assert!(report.silent_download_ms < 3000.0, "{line}");
        } else {
            // No probe: the heartbeat finds it (4 s at the soonest), as before link probes.
            assert!((3000.0..60_000.0).contains(&report.silent_chat_ms), "{line}");
            assert!((3000.0..60_000.0).contains(&report.silent_download_ms), "{line}");
        }
    }
}

/// The measurement matrix (ignored in the normal run; see the file's doc).
#[test]
#[ignore = "measurement: run with --ignored and the CMUX_CARRIER_* matrix"]
fn matrix() {
    let download = std::env::var("CMUX_CARRIER_DOWNLOAD_MB")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(50)
        * 1024
        * 1024;
    let mut reports = BTreeMap::new();
    for mode in env_list("CMUX_CARRIER_MODES", "old,new") {
        let mode = if mode == "old" { Mode::Old } else { Mode::New };
        for lanes in env_list("CMUX_CARRIER_LANES", "single,auto") {
            for rtt in env_list("CMUX_CARRIER_RTTS_MS", "5,70,250") {
                let rtt: u64 = rtt.parse().unwrap();
                let report = run_scenario(&lanes, link(rtt), download, mode);
                reports.insert((mode.name(), lanes.clone(), rtt), report.line());
            }
        }
    }
    for line in reports.values() {
        println!("{line}");
    }
}
