//! Codex chats as threads of one shared app-server (`src/codex_pool.rs`), against a fake Codex
//! that serves many connections on a Unix socket (`tests/fake_codex_pool_server.py`): two chats
//! share one server and see only their own threads, a chat that ends unsubscribes its thread and
//! the server unloads it, the next start resumes it on the same warm server with the chat's own
//! env again, and a Codex that cannot listen falls back to a process of the chat's own. A server
//! killed mid-turn is restarted by its keeper and every chat on it rejoins: idle chats notice
//! nothing, a turn that had not run a tool is run again under its id, one that had ends as failed.
//! Past 32 chats a launch gets another server.
#![cfg(unix)]

use serde_json::{Value, json};
use std::io::{BufRead as _, BufReader, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_pool_server.py");

fn acpmux_bin() -> PathBuf {
    if let Some(env_bin) = std::env::var_os("ACPMUX_TEST_BIN") {
        return PathBuf::from(env_bin);
    }
    let exe = std::env::current_exe().expect("test binary path");
    let name = if cfg!(windows) { "acpmux.exe" } else { "acpmux" };
    if let Some(dir) = exe.parent().and_then(Path::parent) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return candidate;
        }
    }
    panic!("build the acpmux binary first (`cargo build -p acpmux-cli --bin acpmux`) or set ACPMUX_TEST_BIN")
}

struct Link {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<Value>,
    next: u64,
}

impl Link {
    fn start(home: &Path, log: &Path, session: &str, extra: &[(&str, &str)]) -> Self {
        let mut cmd = Command::new(acpmux_bin());
        cmd.args(["codex-link", "--", FAKE, "app-server"])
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

/// Ends the shared server's keeper (from an `initialize` answer), which ends the server and
/// removes the socket.
fn stop_keeper(init: &Value) {
    let pid = init["result"]["keeper"].as_i64().expect("keeper pid");
    // SAFETY: a test's own keeper.
    unsafe { libc::kill(pid as i32, libc::SIGTERM) };
}

/// Lines until one matches, within 20 s.
fn until(link: &mut Link, what: impl Fn(&Value) -> bool) -> (Value, Vec<Value>) {
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut before = Vec::new();
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let msg = link.lines.recv_timeout(left).unwrap_or_else(|e| panic!("{e}: {before:#?}"));
        if what(&msg) {
            return (msg, before);
        }
        before.push(msg);
    }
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
    stop_keeper(&ia);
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
    stop_keeper(&ia);
    stop_keeper(&ib);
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

#[test]
fn a_server_killed_mid_turn_restarts_and_its_chats_rejoin() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut live = Link::start(&home, &log, "chat-live", &[]);
    let mut idle = Link::start(&home, &log, "chat-idle", &[]);
    let (il, _) = live.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    let (ii, _) = idle.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    let first = il["result"]["pid"].as_i64().unwrap();
    assert_eq!(ii["result"]["pid"].as_i64(), Some(first));
    let (sl, _) = live.call("thread/start", json!({"cwd": "/live", "approvalPolicy": "never"}));
    let tl = sl["result"]["thread"]["id"].as_str().unwrap().to_owned();
    let (si, _) = idle.call("thread/start", json!({"cwd": "/idle"}));
    let ti = si["result"]["thread"]["id"].as_str().unwrap().to_owned();
    idle.drain(Duration::from_millis(200));

    // A turn that has started only its prompt when the server is killed runs again, under the
    // turn id the chat already has.
    let input = json!([{"type": "text", "text": "STALL-1"}]);
    let (started, _) = live.call(
        "turn/start",
        json!({"threadId": tl, "input": input, "approvalPolicy": "on-request"}),
    );
    let turn = started["result"]["turn"]["id"].as_str().unwrap().to_owned();
    wait_for(&log, |l| l.iter().any(|e| e["stalled"] == "STALL-1"));
    let killed = Instant::now();
    // SAFETY: a test's own fake server.
    unsafe { libc::kill(first as i32, libc::SIGKILL) };
    let (done, _) = until(&mut live, |m| m["method"] == "turn/completed");
    let recovered = killed.elapsed();
    assert_eq!(done["params"]["turn"]["id"], json!(turn), "the chat's turn id: {done}");
    assert_eq!(done["params"]["turn"]["status"], "completed", "{done}");
    eprintln!(
        "kill -9 mid-turn: the turn completed again {} ms after the kill",
        recovered.as_millis()
    );
    assert!(recovered < Duration::from_secs(10), "{recovered:?}");

    // The new server got both chats' handshakes and resumes, with each chat's env and params,
    // and the retried turn its settings.
    let lines = log_lines(&log);
    let second = lines
        .iter()
        .filter_map(|l| l["pid"].as_i64())
        .find(|p| *p != first)
        .expect("a restarted server");
    let on_second = |method: &str| -> Vec<&Value> {
        lines
            .iter()
            .filter(|l| l["pid"].as_i64() == Some(second) && l["msg"]["method"] == method)
            .collect()
    };
    assert_eq!(on_second("initialize").len(), 2, "{lines:#?}");
    let resumes = on_second("thread/resume");
    let resume_of = |tid: &str| {
        resumes
            .iter()
            .find(|l| l["msg"]["params"]["threadId"] == tid)
            .unwrap_or_else(|| panic!("no resume of {tid}: {lines:#?}"))
    };
    let env = |l: &Value| {
        l["msg"]["params"]["config"]["shell_environment_policy"]["set"]["ACPMUX_SESSION_ID"].clone()
    };
    assert_eq!(env(resume_of(&tl)), "chat-live");
    assert_eq!(env(resume_of(&ti)), "chat-idle");
    assert_eq!(resume_of(&ti)["msg"]["params"]["cwd"], "/idle");
    assert_eq!(resume_of(&tl)["msg"]["params"]["approvalPolicy"], "on-request");
    let retried = on_second("turn/start");
    assert_eq!(retried.len(), 1, "{lines:#?}");

    // The idle chat noticed nothing but its thread works on the new server.
    let seen = idle.drain(Duration::from_millis(300));
    assert!(
        seen.iter().all(|m| m.get("error").is_none() && m["method"] != "turn/completed"),
        "{seen:#?}"
    );
    let (t2, _) = idle.call("turn/start", json!({"threadId": ti, "input": []}));
    assert!(t2.get("result").is_some(), "{t2}");
    let (_, _) = until(&mut idle, |m| m["method"] == "turn/completed");

    // A turn that had run a tool when the server is killed ends as failed, with why.
    let (started, _) = live.call(
        "turn/start",
        json!({"threadId": tl, "input": [{"type": "text", "text": "STALLTOOL-2"}]}),
    );
    let turn = started["result"]["turn"]["id"].as_str().unwrap().to_owned();
    wait_for(&log, |l| l.iter().any(|e| e["stalled"] == "STALLTOOL-2"));
    // SAFETY: a test's own fake server.
    unsafe { libc::kill(second as i32, libc::SIGKILL) };
    let (done, _) = until(&mut live, |m| m["method"] == "turn/completed");
    assert_eq!(done["params"]["turn"]["id"], json!(turn));
    assert_eq!(done["params"]["turn"]["status"], "failed", "{done}");
    assert!(done["params"]["turn"]["error"]["message"].as_str().unwrap().contains("restarted"));
    // And the chat goes on.
    let (t3, _) = live.call("turn/start", json!({"threadId": tl, "input": []}));
    assert!(t3.get("result").is_some(), "{t3}");
    live.end();
    idle.end();
    stop_keeper(&il);
}

#[test]
fn past_32_chats_a_launch_gets_another_server() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    // One after another, so the 33rd is the one past the first server.
    let mut links = Vec::new();
    let mut inits = Vec::new();
    for i in 0..33 {
        let mut link = Link::start(&home, &log, &format!("chat-{i}"), &[]);
        inits.push(link.call("initialize", json!({})).0);
        links.push(link);
    }
    let mut servers: std::collections::BTreeMap<i64, usize> = Default::default();
    for init in &inits {
        *servers.entry(init["result"]["pid"].as_i64().unwrap()).or_default() += 1;
    }
    let mut sizes: Vec<usize> = servers.values().copied().collect();
    sizes.sort();
    assert_eq!(sizes, vec![1, 32], "{servers:?}");
    // A chat that ends frees its seat; one that wakes goes back to its own server.
    let last = links.pop().unwrap();
    last.end();
    let mut again = Link::start(&home, &log, "chat-32", &[]);
    let (i, _) = again.call("initialize", json!({}));
    assert_eq!(i["result"]["pid"], inits[32]["result"]["pid"]);
    again.end();
    for link in links {
        link.end();
    }
    let mut keepers: Vec<i64> =
        inits.iter().map(|i| i["result"]["keeper"].as_i64().unwrap()).collect();
    keepers.sort();
    keepers.dedup();
    for keeper in keepers {
        // SAFETY: the test's own keepers.
        unsafe { libc::kill(keeper as i32, libc::SIGTERM) };
    }
}

#[test]
fn a_codex_before_0_154_keeps_an_app_server_per_chat() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    // It listens on a socket, but keeps a thread no chat subscribes to loaded.
    let mut a = Link::start(&home, &log, "chat-a", &[("FAKE_CODEX_VERSION", "0.153.0")]);
    let (ia, _) = a.call("initialize", json!({}));
    assert_eq!(ia["result"]["mode"], "stdio", "{ia}");
    let (s, _) = a.call("thread/start", json!({}));
    assert!(s["result"]["thread"]["id"].as_str().unwrap().starts_with("stdio-thread-"));
    let (t, _) = a.call("turn/start", json!({"threadId": "x", "input": []}));
    assert!(t.get("result").is_some());
    a.end();
    let socks = std::fs::read_dir(pool_socket_dir(&home))
        .map(|d| {
            d.filter_map(Result::ok)
                .filter(|e| e.path().extension().is_some_and(|x| x == "sock"))
                .count()
        })
        .unwrap_or(0);
    assert_eq!(socks, 0, "no shared server started");
}
