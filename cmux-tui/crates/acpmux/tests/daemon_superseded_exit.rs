//! A daemon that no longer owns its socket, or a start that cannot become its home's owner,
//! exits within a bound instead of running on beside the owner (2026-12-06: four
//! `daemon run --ready-fd` processes stayed alive for hours while other daemons owned the
//! socket). RFD 0082: the new instance takes the listener, then the old one drains and stops.
//! The real binary, on Unix.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// How long a superseded daemon or a losing start may stay alive: the home watch's 2 s look,
/// the shutdown's own budget, and slack for a loaded CI host.
const EXIT_BOUND: Duration = Duration::from_secs(20);

struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("amx-sup-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn home(&self, name: &str) -> PathBuf {
        let home = self.0.join(name);
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(home.join("config.json"), "{}").unwrap();
        home
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn daemon(dir: &Path, home: &Path, socket: &Path) -> tokio::process::Command {
    let mut cmd = daemon_env::acpmux(dir);
    cmd.args(["daemon", "run", "--memory", "--listen", "127.0.0.1:0", "--log", "warn"])
        .args(["--ready-fd", "1"])
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SOCKET", socket)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut cmd = tokio::process::Command::from(cmd);
    cmd.kill_on_drop(true);
    cmd
}

/// The first JSON line a start writes on its ready fd.
async fn ready_line(child: &mut tokio::process::Child) -> Value {
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    tokio::time::timeout(EXIT_BOUND, async {
        while let Some(line) = lines.next_line().await.unwrap() {
            if let Ok(value) = serde_json::from_str::<Value>(&line) {
                return value;
            }
        }
        panic!("daemon exited before its ready line");
    })
    .await
    .expect("ready line in time")
}

/// The pid the daemon answering at `socket` reports.
async fn status_pid(socket: &Path) -> u64 {
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut stream = tokio::net::UnixStream::connect(socket).await.unwrap();
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/status"});
        stream.write_all(format!("{request}\n").as_bytes()).await.unwrap();
        let mut lines = BufReader::new(stream).lines();
        while let Some(line) = lines.next_line().await.unwrap() {
            let value: Value = serde_json::from_str(&line).unwrap();
            if value["id"] == 1 {
                return value["result"]["pid"].as_u64().expect("status names its pid");
            }
        }
        panic!("daemon closed status connection");
    })
    .await
    .expect("status in time")
}

fn signal(pid: u32, sig: i32) {
    // SAFETY: every pid here is a child this test spawned and has not reaped.
    unsafe { libc::kill(pid as libc::pid_t, sig) };
}

async fn exits_within(child: &mut tokio::process::Child, who: &str) {
    tokio::time::timeout(EXIT_BOUND, child.wait())
        .await
        .unwrap_or_else(|_| panic!("{who} still runs after {EXIT_BOUND:?}"))
        .unwrap();
}

/// A serves its socket; B and C race for another home, and the winner takes A's socket path
/// while A is stalled (as under load). A sees it only through the timed look (its events are
/// dropped), exits within the bound and leaves the socket to the winner; the race's loser exits.
#[tokio::test]
async fn a_superseded_daemon_and_a_racing_loser_exit_and_the_new_owner_serves() {
    let dir = Scratch::new();
    let home_a = dir.home("a");
    let home_b = dir.home("b");
    // Outside both homes: no daemon's lock names its folder.
    let socket = dir.0.join("s.sock");

    let mut a = daemon(&dir.0, &home_a, &socket)
        .env("ACPMUX_TEST_HOME_WATCH_NO_EVENTS", "1")
        .spawn()
        .unwrap();
    let a_pid = a.id().unwrap();
    assert_eq!(ready_line(&mut a).await["ready"], true);
    assert_eq!(status_pid(&socket).await, u64::from(a_pid));

    // A stalls; its socket file goes, and B and C start at once for home b on that path.
    signal(a_pid, libc::SIGSTOP);
    std::fs::remove_file(&socket).unwrap();
    let mut b = daemon(&dir.0, &home_b, &socket).spawn().unwrap();
    let mut c = daemon(&dir.0, &home_b, &socket).spawn().unwrap();
    let (b_pid, c_pid) = (b.id().unwrap(), c.id().unwrap());
    let (b_ready, c_ready) = tokio::join!(ready_line(&mut b), ready_line(&mut c));
    let owner = status_pid(&socket).await;
    assert!(owner == u64::from(b_pid) || owner == u64::from(c_pid), "no racer serves: {owner}");
    for answer in [&b_ready, &c_ready] {
        if answer["ready"] == true {
            assert_eq!(answer["pid"], owner, "a racer named another owner: {answer}");
        }
    }
    let (mut owner_child, mut loser) = if owner == u64::from(b_pid) { (b, c) } else { (c, b) };
    exits_within(&mut loser, "the race's loser").await;

    // A runs again and finds its path served by another daemon: it stops.
    signal(a_pid, libc::SIGCONT);
    let started = std::time::Instant::now();
    exits_within(&mut a, "the superseded daemon").await;
    eprintln!("the superseded daemon exited {:?} after it ran again", started.elapsed());
    assert!(socket.exists(), "the superseded daemon removed its successor's socket");
    assert_eq!(status_pid(&socket).await, owner, "the new owner no longer serves");
    assert!(owner_child.try_wait().unwrap().is_none(), "the new owner exited");

    signal(owner_child.id().unwrap(), libc::SIGTERM);
    exits_within(&mut owner_child, "the owner on SIGTERM").await;
}

/// Eight starts at once in one home: exactly one is left serving, every other one exits.
#[tokio::test]
async fn concurrent_starts_in_one_home_leave_exactly_one_daemon() {
    let dir = Scratch::new();
    let home = dir.home("h");
    let socket = home.join("s.sock");
    let mut children: Vec<_> =
        (0..8).map(|_| daemon(&dir.0, &home, &socket).spawn().unwrap()).collect();
    let mut answers = Vec::new();
    for child in &mut children {
        answers.push(ready_line(child).await);
    }
    let owner = status_pid(&socket).await;
    for answer in &answers {
        if answer["ready"] == true {
            assert_eq!(answer["pid"], owner, "a start named another owner: {answer}");
        }
    }
    let mut alive = Vec::new();
    for child in &mut children {
        let pid = child.id().unwrap();
        if u64::from(pid) == owner {
            alive.push(pid);
            continue;
        }
        exits_within(child, "a losing start").await;
    }
    assert_eq!(alive.len(), 1, "expected exactly one daemon alive: {alive:?}");
    let owner_child = children.iter_mut().find(|c| c.id() == Some(alive[0])).unwrap();
    assert!(owner_child.try_wait().unwrap().is_none(), "the owner exited");
    signal(alive[0], libc::SIGTERM);
    exits_within(owner_child, "the owner on SIGTERM").await;
}

/// A start whose home's lock is held by something that never answers and never lets go (no
/// live pid recorded, so nothing to replace) gives up with a refusal on its ready fd and exits,
/// where it used to wait for as long as the lock stayed held.
#[tokio::test]
async fn a_start_that_never_becomes_owner_gives_up_with_a_refusal() {
    use std::os::fd::AsRawFd;
    let dir = Scratch::new();
    let home = dir.home("h");
    let lock = std::fs::File::create(home.join("daemon.lock")).unwrap();
    assert_eq!(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    let mut child = daemon(&dir.0, &home, &home.join("s.sock"))
        .env("ACPMUX_TEST_WAITER_GIVES_UP_MS", "1500")
        .spawn()
        .unwrap();
    let answer = ready_line(&mut child).await;
    exits_within(&mut child, "a start that cannot become owner").await;
    assert_eq!(answer["ready"], false, "{answer}");
    assert_eq!(answer["lockHeld"], true, "{answer}");
    assert_eq!(answer["gaveUp"], true, "{answer}");
    assert!(answer["reason"].as_str().is_some_and(|r| r.contains("daemon.lock")), "{answer}");
    drop(lock);
}
