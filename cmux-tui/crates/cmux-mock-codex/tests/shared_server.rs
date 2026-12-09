//! `cmux-mock-codex app-server --listen unix://PATH`: the shared server acpmux's Codex pool runs
//! for many chats. The real binary on a real socket, with the WebSocket client acpmux's relay is
//! built on: each connection gets its own threads' turns and no other chat's, every connection
//! hears of thread starts, and a thread whose connection left is unloaded.
#![cfg(unix)]

use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tungstenite::{Message, WebSocket};

const MOCK: &str = env!("CARGO_BIN_EXE_cmux-mock-codex");

/// The mock listening on a socket of its own; ended and reaped when dropped.
struct Shared {
    child: Child,
    socket: PathBuf,
    dir: PathBuf,
}

impl Shared {
    fn start(name: &str) -> Shared {
        // Short: a Unix socket's path has about a hundred bytes.
        let dir = PathBuf::from(format!("/tmp/cmux-mock-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("folder");
        let socket = dir.join("s.sock");
        // The keeper's command line (`acpmux codex-pool-serve`).
        let child = Command::new(MOCK)
            .args(["app-server", "-c", "thread_unload_delay_secs=5", "--listen"])
            .arg(format!("unix://{}", socket.display()))
            .env("CMUX_MOCK_CODEX_SPEED", "1000")
            .env("CMUX_MOCK_CODEX_SCRATCH", dir.join("scratch"))
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the mock");
        let began = Instant::now();
        while !socket.exists() {
            assert!(began.elapsed() < Duration::from_secs(10), "the mock never listened");
            std::thread::sleep(Duration::from_millis(10));
        }
        Shared { child, socket, dir }
    }

    fn connect(&self) -> Client {
        Client::connect(&self.socket)
    }
}

impl Drop for Shared {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

struct Client {
    ws: WebSocket<UnixStream>,
    /// Every line read that a wait did not ask for.
    seen: Vec<Value>,
}

impl Client {
    fn connect(socket: &Path) -> Client {
        let stream = UnixStream::connect(socket).expect("connect");
        stream.set_read_timeout(Some(Duration::from_millis(100))).expect("timeout");
        let (ws, _) = tungstenite::client("ws://localhost/", stream).expect("handshake");
        let mut client = Client { ws, seen: Vec::new() };
        let hello = client.ask("init", "initialize", json!({"clientInfo": {"name": "test"}}));
        assert!(hello["result"]["userAgent"].is_string(), "{hello}");
        client.send(json!({"jsonrpc": "2.0", "method": "initialized"}));
        client
    }

    fn send(&mut self, msg: Value) {
        self.ws.send(Message::Text(msg.to_string().into())).expect("send");
    }

    /// The next line within `limit`, if one comes.
    fn next(&mut self, limit: Duration) -> Option<Value> {
        let end = Instant::now() + limit;
        while Instant::now() < end {
            match self.ws.read() {
                Ok(Message::Text(text)) => return serde_json::from_str(text.as_str()).ok(),
                Ok(_) => {}
                Err(tungstenite::Error::Io(e))
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) => {}
                Err(e) => panic!("the connection failed: {e}"),
            }
        }
        None
    }

    /// Reads until a line `done` holds for; the lines before it are kept in `seen`.
    fn until(&mut self, what: &str, done: impl Fn(&Value) -> bool) -> Value {
        let end = Instant::now() + Duration::from_secs(20);
        while Instant::now() < end {
            if let Some(msg) = self.next(Duration::from_millis(200)) {
                if done(&msg) {
                    return msg;
                }
                self.seen.push(msg);
            }
        }
        panic!("no {what}; saw {:#?}", self.seen);
    }

    /// Sends a request (as acpmux's keeper and relay do, with `jsonrpc`) and returns its answer.
    fn ask(&mut self, id: &str, method: &str, params: Value) -> Value {
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
        self.until(method, |m| m["id"] == id && m.get("method").is_none())
    }

    fn start_thread(&mut self, id: &str) -> String {
        let answer = self.ask(id, "thread/start", json!({"cwd": "/nowhere"}));
        answer["result"]["thread"]["id"].as_str().expect("a thread id").to_owned()
    }

    /// Everything that comes within `quiet`, added to `seen`.
    fn drain(&mut self, quiet: Duration) {
        while let Some(msg) = self.next(quiet) {
            self.seen.push(msg);
        }
    }

    fn loaded(&mut self, id: &str) -> Vec<String> {
        let answer = self.ask(id, "thread/loaded/list", json!({}));
        assert_eq!(answer["result"]["nextCursor"], Value::Null, "{answer}");
        answer["result"]["data"]
            .as_array()
            .expect("data")
            .iter()
            .filter_map(|t| t.as_str().map(str::to_owned))
            .collect()
    }
}

fn about(msg: &Value, tid: &str) -> bool {
    msg["params"]["threadId"] == tid || msg["params"]["thread"]["id"] == tid
}

#[test]
fn each_connection_gets_its_own_turn_and_hears_of_every_thread() {
    let shared = Shared::start("turns");
    let (mut a, mut b) = (shared.connect(), shared.connect());
    let ta = a.start_thread("a1");
    let tb = b.start_thread("b1");
    assert_ne!(ta, tb);
    // Every connection is told a thread started, as Codex tells them: the relay drops another's.
    a.until("b's thread/started", |m| m["method"] == "thread/started" && about(m, &tb));
    b.drain(Duration::from_millis(300));
    assert!(
        b.seen.iter().any(|m| m["method"] == "thread/started" && about(m, &ta)),
        "{:#?}",
        b.seen
    );

    let turn = a.ask(
        "a2",
        "turn/start",
        json!({"threadId": ta, "input": [{"type": "text", "text": "go (mock:exec)"}]}),
    );
    let turn_id = turn["result"]["turn"]["id"].as_str().expect("a turn id").to_owned();
    let done = a.until("turn/completed", |m| m["method"] == "turn/completed" && about(m, &ta));
    assert_eq!(done["params"]["turn"]["id"], turn_id.as_str());
    assert_eq!(done["params"]["turn"]["status"], "completed", "{done}");
    assert!(a.seen.iter().any(|m| m["method"] == "turn/started"), "{:#?}", a.seen);
    assert!(
        a.seen.iter().any(|m| m["method"].as_str().is_some_and(|x| x.starts_with("item/"))),
        "the turn streamed no item"
    );

    // The other chat saw the thread's status change and nothing of its turn.
    b.drain(Duration::from_millis(300));
    let of_a: Vec<&Value> = b.seen.iter().filter(|m| about(m, &ta)).collect();
    assert!(of_a.iter().any(|m| m["params"]["status"]["type"] == "active"), "{of_a:#?}");
    for msg in of_a {
        let method = msg["method"].as_str().unwrap_or_default();
        assert!(
            matches!(method, "thread/started" | "thread/status/changed"),
            "another chat got {msg}"
        );
    }
}

#[test]
fn a_thread_is_unloaded_when_its_connection_unsubscribes_or_goes() {
    let shared = Shared::start("unload");
    let (mut a, mut b) = (shared.connect(), shared.connect());
    let ta = a.start_thread("a1");
    let tb = b.start_thread("b1");
    let tb2 = b.start_thread("b2");
    let mut want = vec![ta.clone(), tb.clone(), tb2.clone()];
    want.sort();
    // The keeper's question on a connection of its own (`loaded_threads`).
    let mut keeper = shared.connect();
    assert_eq!(keeper.loaded("k1"), want);

    // The relay's unsubscribe as its chat ends: answered, and the thread is let go of.
    let answer =
        b.ask("acpmux.codex-link.unsubscribe.0", "thread/unsubscribe", json!({"threadId": tb2}));
    assert!(answer.get("result").is_some(), "{answer}");
    a.until("thread/closed", |m| m["method"] == "thread/closed" && about(m, &tb2));
    // A connection that just goes (the chat was hibernated or ended) frees its threads too.
    drop(b);
    a.until("thread/closed", |m| m["method"] == "thread/closed" && about(m, &tb));
    assert_eq!(keeper.loaded("k2"), vec![ta.clone()]);

    // Waking: another connection resumes the thread and takes a turn on it.
    let mut woken = shared.connect();
    let resumed = woken.ask("w1", "thread/resume", json!({"threadId": tb, "cwd": "/nowhere"}));
    assert_eq!(resumed["result"]["thread"]["id"], tb.as_str());
    woken.ask(
        "w2",
        "turn/start",
        json!({"threadId": tb, "input": [{"type": "text", "text": "go (mock:exec)"}]}),
    );
    woken.until("turn/completed", |m| m["method"] == "turn/completed" && about(m, &tb));
    drop(a);
    drop(woken);
    let began = Instant::now();
    while !keeper.loaded("k3").is_empty() {
        assert!(began.elapsed() < Duration::from_secs(10), "threads stayed loaded");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn help(pool: Option<&str>) -> String {
    let mut command = Command::new(MOCK);
    command.args(["app-server", "--help"]).stdin(Stdio::null()).stderr(Stdio::null());
    command.env_remove("CMUX_MOCK_CODEX_POOL");
    if let Some(value) = pool {
        command.env("CMUX_MOCK_CODEX_POOL", value);
    }
    let out = command.output().expect("run the mock");
    assert!(out.status.success(), "{:?}", out.status);
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// acpmux's test of a Codex (`codex_pool::serves_unix`): `--version` names 0.154 or later and
/// `app-server --help` names `unix://`. The mock passes it only when asked to.
#[test]
fn the_help_offers_the_socket_only_with_the_pool_knob() {
    assert!(help(Some("1")).contains("unix://"));
    // As before the knob existed: stdin ends, nothing is printed, acpmux keeps a server per chat.
    assert_eq!(help(None), "");
    assert_eq!(help(Some("0")), "");
    let version = Command::new(MOCK).arg("--version").output().expect("run the mock");
    let text = String::from_utf8_lossy(&version.stdout).into_owned();
    let number = text.split_whitespace().nth(1).expect("a version");
    let mut parts = number.split('.').map(|p| p.parse::<u64>().expect("a number"));
    let (major, minor) = (parts.next().expect("major"), parts.next().expect("minor"));
    assert!((major, minor) >= (0, 154), "acpmux pools Codex 0.154 and later: {text}");
}
