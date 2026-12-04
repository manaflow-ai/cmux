//! Codex chats as threads of one shared app-server (`src/codex_pool.rs`), against a fake Codex
//! that serves many connections on a Unix socket (`tests/fake_codex_pool_server.py`): two chats
//! share one server and see only their own threads, a chat that ends unsubscribes its thread and
//! the server unloads it, the next start resumes it on the same warm server with the chat's own
//! env again, and a Codex that cannot listen falls back to a process of the chat's own.
#![cfg(unix)]

use serde_json::{Value, json};
use std::io::{BufRead as _, BufReader, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_pool_server.py");

struct Link {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<Value>,
    next: u64,
}

impl Link {
    fn start(home: &Path, log: &Path, session: &str, extra: &[(&str, &str)]) -> Self {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_acpmux"));
        cmd.args(["codex-link", "--", "python3", FAKE, "app-server"])
            .env("ACPMUX_HOME", home)
            .env("FAKE_POOL_LOG", log)
            .env("ACPMUX_SESSION_ID", session)
            .env("ACPMUX_CODEX_POOL_THREAD_ENV", "ACPMUX_SESSION_ID")
            .env_remove("ACPMUX_SOCKET")
            .env_remove("ACPMUX_CODEX_POOL")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        for (k, v) in extra {
            cmd.env(k, v);
        }
        let mut child = cmd.spawn().expect("start acpmux codex-link");
        let stdout = child.stdout.take().expect("stdout");
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if let Ok(v) = serde_json::from_str::<Value>(&line)
                    && tx.send(v).is_err()
                {
                    break;
                }
            }
        });
        let stdin = child.stdin.take();
        Link { child, stdin, lines, next: 0 }
    }

    fn send(&mut self, msg: Value) {
        let stdin = self.stdin.as_mut().expect("open stdin");
        writeln!(stdin, "{msg}").expect("write");
        stdin.flush().expect("flush");
    }

    /// Send a request and return its answer and every line before it.
    fn call(&mut self, method: &str, params: Value) -> (Value, Vec<Value>) {
        self.next += 1;
        let id = self.next;
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
        let mut before = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let msg = self.lines.recv_timeout(left).unwrap_or_else(|e| panic!("{method}: {e}"));
            if msg.get("id") == Some(&json!(id)) && msg.get("method").is_none() {
                return (msg, before);
            }
            before.push(msg);
        }
    }

    /// Lines that arrive within `wait`.
    fn drain(&mut self, wait: Duration) -> Vec<Value> {
        let mut out = Vec::new();
        while let Ok(msg) = self.lines.recv_timeout(wait) {
            out.push(msg);
        }
        out
    }

    fn end(mut self) {
        drop(self.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if self.child.try_wait().ok().flatten().is_some() {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = self.child.kill();
        panic!("codex-link did not end after its stdin closed");
    }
}

fn log_lines(log: &Path) -> Vec<Value> {
    std::fs::read_to_string(log)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect()
}

fn wait_for(log: &Path, what: impl Fn(&[Value]) -> bool) -> Vec<Value> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let lines = log_lines(log);
        if what(&lines) {
            return lines;
        }
        assert!(Instant::now() < deadline, "log never matched: {lines:#?}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

fn mentions(msgs: &[Value], tid: &str) -> bool {
    msgs.iter().any(|m| m.to_string().contains(&format!("\"{tid}\"")))
}

/// Ends the shared server so its keeper exits and removes the socket.
fn stop_server(pid: i64) {
    // SAFETY: a test's own fake server.
    unsafe { libc::kill(pid as i32, libc::SIGTERM) };
}

fn pool_socket_dir(home: &Path) -> PathBuf {
    home.join("run").join("codex-pool")
}

#[test]
fn chats_share_one_server_unsubscribe_on_idle_and_resume_warm() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();

    let mut a = Link::start(&home, &log, "chat-a", &[]);
    let mut b = Link::start(&home, &log, "chat-b", &[]);
    let (ia, _) = a.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    let (ib, _) = b.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    assert_eq!(ia["result"]["mode"], "shared", "{ia}");
    let server_pid = ia["result"]["pid"].as_i64().unwrap();
    assert_eq!(ib["result"]["pid"].as_i64(), Some(server_pid), "both chats on one server");
    assert_ne!(ia["result"]["conn"], ib["result"]["conn"]);
    let sockets: Vec<_> = std::fs::read_dir(pool_socket_dir(&home))
        .unwrap()
        .filter_map(Result::ok)
        .filter(|e| e.path().extension().is_some_and(|x| x == "sock"))
        .collect();
    assert_eq!(sockets.len(), 1);

    let (sa, _) = a.call("thread/start", json!({"cwd": "/a"}));
    let ta = sa["result"]["thread"]["id"].as_str().unwrap().to_owned();
    let (sb, before_b) = b.call("thread/start", json!({"cwd": "/b"}));
    let tb = sb["result"]["thread"]["id"].as_str().unwrap().to_owned();
    assert!(!mentions(&before_b, &ta), "b saw a's thread: {before_b:#?}");
    let seen_by_a = a.drain(Duration::from_millis(300));
    assert!(!mentions(&seen_by_a, &tb), "a saw b's thread: {seen_by_a:#?}");
    // Each chat's start carried its own env for its commands.
    let lines = log_lines(&log);
    let start_env = |tid_conn: &Value| {
        lines.iter().find(|l| l["msg"]["method"] == "thread/start" && l["conn"] == *tid_conn).map(
            |l| {
                l["msg"]["params"]["config"]["shell_environment_policy"]["set"]["ACPMUX_SESSION_ID"]
                    .clone()
            },
        )
    };
    assert_eq!(start_env(&ia["result"]["conn"]), Some(json!("chat-a")));
    assert_eq!(start_env(&ib["result"]["conn"]), Some(json!("chat-b")));

    // A turn's items reach only its chat.
    let (_, _) = a.call("turn/start", json!({"threadId": ta}));
    let a_turn = a.drain(Duration::from_millis(300));
    assert!(a_turn.iter().any(|m| m["method"] == "turn/completed"));
    assert!(b.drain(Duration::from_millis(200)).iter().all(|m| m["method"] != "turn/completed"));

    // Idle: the hub ends a's relay; it unsubscribes and the server unloads the thread. B stays.
    a.end();
    let lines = wait_for(&log, |l| l.iter().any(|e| e["unloaded"] == json!(ta)));
    assert!(lines.iter().any(|e| e["msg"]["method"] == "thread/unsubscribe"
        && e["msg"]["params"]["threadId"] == json!(ta)));
    let (loaded, _) = b.call("thread/loaded/list", json!({}));
    assert_eq!(loaded["result"]["data"], json!([tb]));

    // Wake: a new relay resumes the thread on the same warm server, with its env again.
    let mut a2 = Link::start(&home, &log, "chat-a", &[]);
    let (i2, _) = a2.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    assert_eq!(i2["result"]["pid"].as_i64(), Some(server_pid), "warm server reused");
    let (r, _) = a2.call("thread/resume", json!({"threadId": ta}));
    assert_eq!(r["result"]["thread"]["id"], json!(ta));
    let lines = log_lines(&log);
    let resume = lines.iter().rev().find(|l| l["msg"]["method"] == "thread/resume").unwrap();
    assert_eq!(
        resume["msg"]["params"]["config"]["shell_environment_policy"]["set"]["ACPMUX_SESSION_ID"],
        "chat-a"
    );
    a2.end();
    b.end();
    stop_server(server_pid);
    let deadline = Instant::now() + Duration::from_secs(10);
    while sockets[0].path().exists() {
        assert!(Instant::now() < deadline, "the keeper left its socket");
        std::thread::sleep(Duration::from_millis(25));
    }
}

#[test]
fn another_login_gets_another_server() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut a = Link::start(&home, &log, "chat-a", &[("CODEX_HOME", "/one")]);
    let mut b = Link::start(&home, &log, "chat-b", &[("CODEX_HOME", "/two")]);
    let (ia, _) = a.call("initialize", json!({}));
    let (ib, _) = b.call("initialize", json!({}));
    assert_ne!(ia["result"]["pid"], ib["result"]["pid"]);
    a.end();
    b.end();
    stop_server(ia["result"]["pid"].as_i64().unwrap());
    stop_server(ib["result"]["pid"].as_i64().unwrap());
}

#[test]
fn a_codex_that_cannot_listen_runs_the_chats_own() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut a = Link::start(&home, &log, "chat-a", &[("FAKE_POOL_NO_LISTEN", "1")]);
    let (ia, _) = a.call("initialize", json!({}));
    assert_eq!(ia["result"]["mode"], "stdio", "{ia}");
    let (s, _) = a.call("thread/start", json!({}));
    assert!(s["result"]["thread"]["id"].as_str().unwrap().starts_with("stdio-thread-"));
    a.end();
}
