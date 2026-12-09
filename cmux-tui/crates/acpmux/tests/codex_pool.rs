//! Codex chats as threads of one shared app-server (`src/codex_pool.rs`), against a fake Codex
//! that serves many connections on a Unix socket (`tests/fake_codex_pool_server.py`): two chats
//! share one server and see only their own threads, a chat that ends unsubscribes its thread and
//! the server unloads it, the next start resumes it on the same warm server with the chat's own
//! env again, and a Codex that cannot listen falls back to a process of the chat's own. A server
//! killed mid-turn is restarted by its keeper and every chat on it rejoins: idle chats notice
//! nothing, a turn that had not run a tool is run again under its id, one that had ends as failed.
//! Past 32 chats a launch gets another server. Chats of different agent hosts and workspaces
//! share a server that carries neither chat's marks and is no chat's child, so ending one chat's
//! leftovers by its host's mark leaves the server to the others.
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

/// A test's folder, under `/tmp`: a Unix socket's path has room for about 100 bytes, and the
/// pool keeps its sockets under the home only while they fit (`socket_for`). A macOS temporary
/// folder (`/var/folders/...`) is too long, and the pool then shares one folder in `/tmp`.
fn scratch() -> tempfile::TempDir {
    tempfile::Builder::new().prefix("cpl").tempdir_in("/tmp").unwrap()
}

fn pool_socket_dir(home: &Path) -> PathBuf {
    home.join("run").join("codex-pool")
}

/// A value no other process on this machine has in its env.
fn unique(tag: &str) -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    format!("{tag}-{}-{}", std::process::id(), now.as_nanos())
}

/// The parent of `pid`, from `ps`.
fn parent_of(pid: i64) -> Option<i64> {
    let out = Command::new("ps").args(["-o", "ppid=", "-p", &pid.to_string()]).output().ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse().ok()
}

fn runs(pid: i64) -> bool {
    // SAFETY: signal 0 sends nothing; it only asks whether the process exists.
    unsafe { libc::kill(pid as i32, 0) == 0 }
}

#[test]
fn chats_share_one_server_unsubscribe_on_idle_and_resume_warm() {
    let tmp = scratch();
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

/// The pool's first live run (cmux NIGHTLY f41fd1174ed1): 113 Codex chats, 113 servers. A relay's
/// env holds its agent host's mark (`ACPMUX_HOST_NONCE`) and its chat's workspace
/// (`CMUX_WORKSPACE_ID`), and the daemon's list of per-chat variables names neither, so both
/// were part of the pool key. They are the chat's own now: one server, whose env names no
/// chat; each chat's `thread/start`, `thread/resume` and `thread/fork` carry its own; and the
/// keeper is no child of the relay that started it. So ending chat A's leftovers by its host's
/// mark (`end_left_behind`, as the daemon does for a host that died) ends chat A's relay and
/// nothing of chat B's.
#[test]
fn chats_of_different_hosts_and_workspaces_share_a_server_that_carries_neither() {
    use std::os::unix::process::ExitStatusExt as _;
    let tmp = scratch();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let (nonce_a, nonce_b) = (unique("nonce-a"), unique("nonce-b"));
    let mut a = Link::start(
        &home,
        &log,
        "chat-a",
        &[("ACPMUX_HOST_NONCE", &nonce_a), ("CMUX_WORKSPACE_ID", "ws-a")],
    );
    let mut b = Link::start(
        &home,
        &log,
        "chat-b",
        &[("ACPMUX_HOST_NONCE", &nonce_b), ("CMUX_WORKSPACE_ID", "ws-b")],
    );
    let (ia, _) = a.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    let (ib, _) = b.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
    assert_eq!(ia["result"]["mode"], "shared", "{ia}");
    let server = ia["result"]["pid"].as_i64().unwrap();
    assert_eq!(ib["result"]["pid"].as_i64(), Some(server), "one server for both chats: {ib}");

    // The server's own env names no chat.
    let env = &ia["result"]["env"];
    assert!(env["ACPMUX_HOME"].is_string(), "the fake Codex reports its env: {ia}");
    for mark in [
        "ACPMUX_HOST_NONCE",
        "CMUX_WORKSPACE_ID",
        "ACPMUX_SESSION_ID",
        "ACPMUX_CODEX_POOL_THREAD_ENV",
    ] {
        assert!(env.get(mark).is_none(), "the shared server carries a chat's {mark}: {env}");
    }
    // Nor is its keeper a process of either chat: its starter ended before the relay went on.
    let keeper = ia["result"]["keeper"].as_i64().unwrap();
    let parent = parent_of(keeper).expect("the keeper's parent");
    assert_ne!(
        parent,
        i64::from(a.child.id()),
        "the keeper is a child of the relay that started it"
    );
    assert_ne!(parent, i64::from(b.child.id()));

    // Each chat's threads carry its own marks, for its commands.
    let (sa, _) = a.call("thread/start", json!({"cwd": "/a"}));
    let ta = sa["result"]["thread"]["id"].as_str().unwrap().to_owned();
    let (sb, _) = b.call("thread/start", json!({"cwd": "/b"}));
    let tb = sb["result"]["thread"]["id"].as_str().unwrap().to_owned();
    for (link, thread) in [(&mut a, &ta), (&mut b, &tb)] {
        link.call("thread/resume", json!({"threadId": thread}));
        link.call("thread/fork", json!({"threadId": thread}));
    }
    let lines = log_lines(&log);
    for (init, nonce, workspace) in [(&ia, &nonce_a, "ws-a"), (&ib, &nonce_b, "ws-b")] {
        for method in ["thread/start", "thread/resume", "thread/fork"] {
            let sent = lines
                .iter()
                .find(|l| l["conn"] == init["result"]["conn"] && l["msg"]["method"] == method)
                .unwrap_or_else(|| panic!("no {method} of {workspace}: {lines:#?}"));
            let set = &sent["msg"]["params"]["config"]["shell_environment_policy"]["set"];
            assert_eq!(set["ACPMUX_HOST_NONCE"], json!(nonce), "{method}: {sent}");
            assert_eq!(set["CMUX_WORKSPACE_ID"], workspace, "{method}: {sent}");
        }
    }

    // Chat A's host died: what it left running is ended by its mark.
    acpmux::agent_host::end_left_behind(&nonce_a);
    let deadline = Instant::now() + Duration::from_secs(10);
    let ended = loop {
        if let Some(status) = a.child.try_wait().unwrap() {
            break status;
        }
        assert!(Instant::now() < deadline, "chat A's relay outlived its host's mark");
        std::thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(ended.signal(), Some(libc::SIGKILL), "{ended:?}");
    // The server, its keeper and chat B are not chat A's: B's next turn runs on the same server.
    assert!(runs(keeper), "chat A's end ended the shared server's keeper");
    assert!(runs(server), "chat A's end ended the shared server");
    let (turn, _) = b.call("turn/start", json!({"threadId": tb, "input": []}));
    assert!(turn.get("result").is_some(), "{turn}");
    let (done, _) = until(&mut b, |m| m["method"] == "turn/completed");
    assert_eq!(done["params"]["turn"]["status"], "completed", "{done}");
    let servers: std::collections::BTreeSet<i64> =
        log_lines(&log).iter().filter_map(|l| l["pid"].as_i64()).collect();
    assert_eq!(
        servers,
        std::collections::BTreeSet::from([server]),
        "chat B was moved to another server"
    );
    b.end();
    stop_keeper(&ia);
}

#[test]
fn another_login_gets_another_server() {
    let tmp = scratch();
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
    let tmp = scratch();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut a = Link::start(
        &home,
        &log,
        "chat-a",
        &[
            ("FAKE_POOL_NO_LISTEN", "1"),
            ("ACPMUX_HOST_NONCE", "nonce-own"),
            ("CMUX_WORKSPACE_ID", "ws-own"),
        ],
    );
    let (ia, _) = a.call("initialize", json!({}));
    assert_eq!(ia["result"]["mode"], "stdio", "{ia}");
    // The chat's own app-server is its host's process, in the relay's place: it keeps the
    // chat's marks, so the host finds it and its commands by them.
    let env = &ia["result"]["env"];
    assert_eq!(env["ACPMUX_HOST_NONCE"], "nonce-own", "{ia}");
    assert_eq!(env["CMUX_WORKSPACE_ID"], "ws-own", "{ia}");
    assert_eq!(env["ACPMUX_SESSION_ID"], "chat-a", "{ia}");
    assert!(env.get("ACPMUX_CODEX_POOL_THREAD_ENV").is_none(), "{ia}");
    let (s, _) = a.call("thread/start", json!({}));
    assert!(s["result"]["thread"]["id"].as_str().unwrap().starts_with("stdio-thread-"));
    a.end();
}

#[test]
fn a_server_killed_mid_turn_restarts_and_its_chats_rejoin() {
    let tmp = scratch();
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
    // and the retried turn its settings. The idle chat rejoins on its own time: wait for it.
    let lines = wait_for(&log, |l| {
        let resumed =
            |e: &&Value| e["pid"].as_i64() != Some(first) && e["msg"]["method"] == "thread/resume";
        l.iter().filter(resumed).count() == 2
    });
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

/// The `pool-thread-N` ids a line names.
fn threads_named(msg: &Value) -> Vec<String> {
    let text = msg.to_string();
    text.split("pool-thread-")
        .skip(1)
        .map(|rest| {
            let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
            format!("pool-thread-{digits}")
        })
        .collect()
}

/// Every line of `seen` that names a thread names `own`.
fn only_own(seen: &[Value], own: &str, who: &str) {
    for msg in seen {
        for tid in threads_named(msg) {
            assert_eq!(tid, own, "{who} got a line of another chat's thread: {msg}");
        }
    }
}

/// A full server (32 chats, each of its own host and workspace) is killed while two of them are
/// mid-turn. Every chat rejoins the restarted server with its own env; the 30 idle chats get no
/// line at all and their threads work; the turn that had only its prompt runs again under its
/// id; the turn that had run a tool ends as failed, with why. No chat ever gets a line of
/// another chat's thread.
#[test]
fn a_full_server_killed_mid_turn_is_rejoined_by_all_32_chats() {
    let tmp = scratch();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut chats = Vec::new();
    let mut first = None;
    for i in 0..32 {
        let (nonce, workspace) = (format!("nonce-{i}"), format!("ws-{i}"));
        let mut link = Link::start(
            &home,
            &log,
            &format!("chat-{i}"),
            &[("ACPMUX_HOST_NONCE", &nonce), ("CMUX_WORKSPACE_ID", &workspace)],
        );
        let (init, _) =
            link.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
        let pid = init["result"]["pid"].as_i64().unwrap();
        assert_eq!(*first.get_or_insert(pid), pid, "chat {i} is on another server: {init}");
        let (started, before) = link.call("thread/start", json!({"cwd": format!("/w/{i}")}));
        let tid = started["result"]["thread"]["id"].as_str().unwrap().to_owned();
        only_own(&before, &tid, &format!("chat {i}"));
        chats.push((link, tid, init));
    }
    let first = first.unwrap();
    for (i, (link, tid, _)) in chats.iter_mut().enumerate() {
        only_own(&link.drain(Duration::from_millis(20)), tid, &format!("chat {i}"));
    }

    // Chat 0 is in a turn that ran a tool, chat 1 in one that has only its prompt.
    let turn_of = |link: &mut Link, tid: &str, word: &str| {
        let input = json!([{"type": "text", "text": word}]);
        let (started, _) = link.call("turn/start", json!({"threadId": tid, "input": input}));
        started["result"]["turn"]["id"].as_str().unwrap().to_owned()
    };
    let (tool_tid, prompt_tid) = (chats[0].1.clone(), chats[1].1.clone());
    let tool_turn = turn_of(&mut chats[0].0, &tool_tid, "STALLTOOL-32");
    let prompt_turn = turn_of(&mut chats[1].0, &prompt_tid, "STALL-33");
    wait_for(&log, |l| {
        ["STALLTOOL-32", "STALL-33"].iter().all(|w| l.iter().any(|e| e["stalled"] == *w))
    });
    // SAFETY: a test's own fake server.
    unsafe { libc::kill(first as i32, libc::SIGKILL) };

    let (failed, before) = until(&mut chats[0].0, |m| m["method"] == "turn/completed");
    only_own(&before, &tool_tid, "chat 0");
    assert_eq!(failed["params"]["turn"]["id"], json!(tool_turn), "{failed}");
    assert_eq!(failed["params"]["turn"]["status"], "failed", "{failed}");
    assert!(failed["params"]["turn"]["error"]["message"].as_str().unwrap().contains("restarted"));
    let (done, before) = until(&mut chats[1].0, |m| m["method"] == "turn/completed");
    only_own(&before, &prompt_tid, "chat 1");
    assert_eq!(done["params"]["turn"]["id"], json!(prompt_turn), "{done}");
    assert_eq!(done["params"]["turn"]["status"], "completed", "{done}");

    // One restarted server, which got every chat's handshake and resume with that chat's env.
    let on_second = |lines: &[Value], method: &str| -> Vec<Value> {
        lines
            .iter()
            .filter(|l| l["pid"].as_i64() != Some(first) && l["msg"]["method"] == method)
            .cloned()
            .collect()
    };
    let lines = wait_for(&log, |l| on_second(l, "thread/resume").len() == 32);
    let servers: std::collections::BTreeSet<i64> =
        lines.iter().filter_map(|l| l["pid"].as_i64()).collect();
    assert_eq!(servers.len(), 2, "one server, restarted once: {servers:?}");
    assert_eq!(on_second(&lines, "initialize").len(), 32);
    let resumes = on_second(&lines, "thread/resume");
    for (i, (_, tid, _)) in chats.iter().enumerate() {
        let resume = resumes
            .iter()
            .find(|l| l["msg"]["params"]["threadId"] == json!(tid))
            .unwrap_or_else(|| panic!("chat {i} did not resume {tid}"));
        let set = &resume["msg"]["params"]["config"]["shell_environment_policy"]["set"];
        assert_eq!(set["ACPMUX_SESSION_ID"], json!(format!("chat-{i}")), "{resume}");
        assert_eq!(set["ACPMUX_HOST_NONCE"], json!(format!("nonce-{i}")), "{resume}");
        assert_eq!(set["CMUX_WORKSPACE_ID"], json!(format!("ws-{i}")), "{resume}");
        assert_eq!(resume["msg"]["params"]["cwd"], json!(format!("/w/{i}")), "{resume}");
    }

    // The 30 idle chats got nothing, and each one's thread works on the new server.
    for (i, (link, tid, _)) in chats.iter_mut().enumerate().skip(2) {
        let seen = link.drain(Duration::from_millis(20));
        assert!(seen.is_empty(), "idle chat {i} noticed the restart: {seen:#?}");
        let (turn, _) = link.call("turn/start", json!({"threadId": tid, "input": []}));
        assert!(turn.get("result").is_some(), "{turn}");
        let (done, before) = until(link, |m| m["method"] == "turn/completed");
        only_own(&before, tid, &format!("chat {i}"));
        assert_eq!(done["params"]["threadId"], json!(tid), "{done}");
    }
    let keeper = chats[0].2.clone();
    for (link, ..) in chats {
        link.end();
    }
    stop_keeper(&keeper);
}

/// The server tells every connection when any thread starts, changes status or closes. With
/// eight chats starting, resuming and forking threads and running turns on one server at once,
/// each chat gets its own answers and its own turn, and never a line that names another chat's
/// thread.
#[test]
fn no_chat_gets_another_chats_events() {
    let tmp = scratch();
    let home = tmp.path().join("h");
    let log = tmp.path().join("pool.log");
    std::fs::create_dir_all(&home).unwrap();
    let mut chats: Vec<(Link, String, Vec<Value>)> = Vec::new();
    let mut keeper = None;
    for i in 0..8 {
        let mut link = Link::start(&home, &log, &format!("chat-{i}"), &[]);
        let (init, _) =
            link.call("initialize", json!({"clientInfo": {"name": "t", "version": "1"}}));
        keeper.get_or_insert(init);
        let (started, before) = link.call("thread/start", json!({"cwd": format!("/w/{i}")}));
        let tid = started["result"]["thread"]["id"].as_str().unwrap().to_owned();
        chats.push((link, tid, before));
    }
    // Every chat's requests are in flight before any chat reads an answer.
    for (link, tid, _) in &mut chats {
        for (id, method) in [(101, "thread/resume"), (102, "thread/fork"), (103, "turn/start")] {
            link.send(json!({"jsonrpc": "2.0", "id": id, "method": method,
                             "params": {"threadId": tid, "input": []}}));
        }
    }
    for (i, (link, tid, seen)) in chats.iter_mut().enumerate() {
        let (done, before) = until(link, |m| m["method"] == "turn/completed");
        assert_eq!(done["params"]["threadId"], json!(tid), "chat {i}: {done}");
        seen.extend(before);
        seen.push(done);
        seen.extend(link.drain(Duration::from_millis(300)));
        only_own(seen, tid, &format!("chat {i}"));
        for id in [101, 102, 103] {
            let answers = seen.iter().filter(|m| m["id"] == json!(id)).count();
            assert_eq!(answers, 1, "chat {i} got {answers} answers to request {id}: {seen:#?}");
        }
        let turns = seen.iter().filter(|m| m["method"] == "turn/completed").count();
        assert_eq!(turns, 1, "chat {i} got {turns} turns' ends: {seen:#?}");
    }
    // The server did tell all eight connections of all eight threads: the relays dropped them.
    let lines = log_lines(&log);
    assert_eq!(lines.iter().filter(|l| l["msg"]["method"] == "thread/start").count(), 8);
    // A chat that ends closes its thread, which the server tells the others: still none of theirs.
    let (gone, ..) = chats.remove(0);
    gone.end();
    wait_for(&log, |l| l.iter().any(|e| e["unloaded"] == "pool-thread-1"));
    for (i, (link, tid, _)) in chats.iter_mut().enumerate() {
        only_own(&link.drain(Duration::from_millis(100)), tid, &format!("chat {}", i + 1));
    }
    for (link, ..) in chats {
        link.end();
    }
    stop_keeper(&keeper.unwrap());
}

#[test]
fn past_32_chats_a_launch_gets_another_server() {
    let tmp = scratch();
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
    let tmp = scratch();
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
