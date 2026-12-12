//! Teardown of the Codex pool's keeper (`acpmux codex-pool-serve`, `src/codex_pool.rs`) and the
//! shared app-server it runs, run for real. The keeper is started as a relay starts it (a session
//! of its own) on the fake Codex (`tests/fake_codex_pool_server.py`), wrapped so that each server
//! has a child of its own in its process group, as npm's `codex` launcher has the native server.
//! The server leads a group of its own (`process_group(0)`), so a signal sent to the keeper never
//! reaches it: how the server ends is the keeper's doing.
//!
//! - SIGTERM to the keeper: the server and every process of its group are gone within seconds.
//! - The server ends on its own: the keeper reaps it (no zombie), ends what is left of its group
//!   and starts it again on the same socket; past `RESTARTS` (5) ends in a minute it exits.
//! - SIGINT or SIGKILL to the keeper: the keeper ends without a word to the server, which runs on
//!   with its child. This is the pool's behavior since its first version (#74745), and these tests
//!   record it, so the change that ties the server's group to the keeper's life updates them.
//!
//! On Linux the first two run again with `pidfd_open` refused (a seccomp filter on the keeper), as
//! on a kernel before 5.3 or in a sandbox that refuses it: the keeper has no exit event for its
//! server there and checks for the exit instead.
#![cfg(unix)]

use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt as _;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt as _;
use std::path::PathBuf;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::{self, Message};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_pool_server.py");
/// The longest a teardown may take.
const GONE_WITHIN: Duration = Duration::from_secs(10);

/// The fake Codex with a child of its own in its process group, its pid appended to
/// `$FAKE_POOL_CHILDREN`. `FAKE_EXIT_AT_ONCE` makes it a server that ends as soon as it starts.
const WRAPPER: &str = r#"#!/bin/sh
[ -n "$FAKE_EXIT_AT_ONCE" ] && exit 3
sleep 600 &
echo $! >> "$FAKE_POOL_CHILDREN"
exec "$FAKE_SERVER" "$@"
"#;

/// A keeper this test started, and every server it was seen to run (each leads its own group).
/// The drop ends whatever a test left running: the keeper, an orphaned server's group, a child.
struct Keeper {
    dir: tempfile::TempDir,
    socket: PathBuf,
    keeper: Option<Child>,
    servers: Vec<i32>,
}

impl Keeper {
    fn start(extra: &[(&str, &str)]) -> Self {
        Self::launch(extra, false)
    }

    /// `refuse_pidfd`: the keeper and what it starts run with `pidfd_open` refused (Linux).
    fn launch(extra: &[(&str, &str)], refuse_pidfd: bool) -> Self {
        // /tmp: a Unix socket's path has room for about 100 bytes.
        let dir = tempfile::Builder::new().prefix("cpool").tempdir_in("/tmp").unwrap();
        let wrapper = dir.path().join("codex");
        std::fs::write(&wrapper, WRAPPER).unwrap();
        std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755)).unwrap();
        let socket = dir.path().join("s.sock");
        let log = std::fs::File::create(dir.path().join("keeper.log")).unwrap();
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_acpmux"));
        cmd.arg("codex-pool-serve")
            .arg(&socket)
            .arg("--")
            .arg(&wrapper)
            .arg("app-server")
            .env("FAKE_SERVER", FAKE)
            .env("FAKE_POOL_CHILDREN", dir.path().join("children"))
            .env("FAKE_POOL_LOG", dir.path().join("pool.log"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(log);
        for (key, value) in extra {
            cmd.env(key, value);
        }
        #[cfg(target_os = "linux")]
        let filter = refuse_pidfd.then(refusing_pidfd_open);
        #[cfg(not(target_os = "linux"))]
        assert!(!refuse_pidfd, "pidfd_open is Linux's");
        // As a relay starts it (`start_keeper`): a session of its own, SIGINT at its default
        // (whatever this test runner was started with).
        // SAFETY: setsid, signal and prctl are async-signal-safe and touch only the child; the
        // filter was built before the fork and is copied onto the child's stack.
        unsafe {
            cmd.pre_exec(move || {
                libc::setsid();
                libc::signal(libc::SIGINT, libc::SIG_DFL);
                #[cfg(target_os = "linux")]
                if let Some(mut filter) = filter {
                    let program =
                        libc::sock_fprog { len: filter.len() as u16, filter: filter.as_mut_ptr() };
                    if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
                        || libc::prctl(libc::PR_SET_SECCOMP, libc::SECCOMP_MODE_FILTER, &program)
                            != 0
                    {
                        return Err(std::io::Error::last_os_error());
                    }
                }
                Ok(())
            });
        }
        let keeper = cmd.spawn().expect("start acpmux codex-pool-serve");
        Keeper { dir, socket, keeper: Some(keeper), servers: Vec::new() }
    }

    fn pid(&self) -> i32 {
        self.keeper.as_ref().map_or(0, |k| k.id() as i32)
    }

    fn log(&self) -> String {
        std::fs::read_to_string(self.dir.path().join("keeper.log")).unwrap_or_default()
    }

    /// The pids of the servers' own children, in start order.
    fn children(&self) -> Vec<i32> {
        std::fs::read_to_string(self.dir.path().join("children"))
            .unwrap_or_default()
            .lines()
            .filter_map(|line| line.trim().parse().ok())
            .collect()
    }

    /// The keeper's status once it exits within `limit` (this test reaps it).
    fn exited_within(&mut self, limit: Duration) -> Option<ExitStatus> {
        let deadline = Instant::now() + limit;
        let keeper = self.keeper.as_mut()?;
        loop {
            if let Ok(Some(status)) = keeper.try_wait() {
                return Some(status);
            }
            if Instant::now() >= deadline {
                return None;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// A client of the server on the socket, other than `not` (one that ended): its `initialize`
    /// answer names the server's pid and its keeper's. The connection stays open with the value.
    fn client(&mut self, not: Option<i32>) -> Client {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(client) = initialize(&self.socket)
                && Some(client.server) != not
            {
                self.servers.push(client.server);
                return client;
            }
            assert!(Instant::now() < deadline, "no server answered: {}", self.log());
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for Keeper {
    fn drop(&mut self) {
        for &group in &self.servers {
            // SAFETY: the test's own server's group (or nothing, once it is gone).
            unsafe { libc::kill(-group, libc::SIGKILL) };
        }
        for child in self.children() {
            // SAFETY: the test's fake's own child.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        if let Some(mut keeper) = self.keeper.take() {
            let _ = keeper.kill();
            let _ = keeper.wait();
        }
    }
}

struct Client {
    _ws: tungstenite::WebSocket<UnixStream>,
    server: i32,
    keeper: i32,
}

/// One WebSocket client's `initialize` on `socket`, or None when no server answers it now.
fn initialize(socket: &std::path::Path) -> Option<Client> {
    let stream = UnixStream::connect(socket).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(10))).ok()?;
    let (mut ws, _) = tungstenite::client("ws://localhost/", stream).ok()?;
    let ask = json!({"jsonrpc": "2.0", "id": "t1", "method": "initialize",
                     "params": {"clientInfo": {"name": "teardown", "version": "1"}}});
    ws.send(Message::Text(ask.to_string().into())).ok()?;
    loop {
        let Message::Text(text) = ws.read().ok()? else { continue };
        let answer: Value = serde_json::from_str(&text).ok()?;
        if answer["id"] == "t1" {
            let pid =
                |key: &str| answer["result"][key].as_i64().and_then(|p| i32::try_from(p).ok());
            return Some(Client { server: pid("pid")?, keeper: pid("keeper")?, _ws: ws });
        }
    }
}

/// Every process now: (pid, process group, state letter: `Z` a zombie).
fn processes() -> Vec<(i32, i32, char)> {
    let out = Command::new("ps").args(["-A", "-o", "pid=,pgid=,stat="]).output().expect("run ps");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let pid = words.next()?.parse().ok()?;
            let group = words.next()?.parse().ok()?;
            Some((pid, group, words.next()?.chars().next()?))
        })
        .collect()
}

/// `pid`'s state letter, or None when it is gone from the process table (reaped).
fn state(pid: i32) -> Option<char> {
    processes().into_iter().find(|p| p.0 == pid).map(|p| p.2)
}

/// Whether `pid` runs (in the table and not a zombie).
fn runs(pid: i32) -> bool {
    state(pid).is_some_and(|s| s != 'Z')
}

/// The processes of group `pgid` that still run (zombies left to another parent do not).
fn group(pgid: i32) -> Vec<i32> {
    processes().into_iter().filter(|p| p.1 == pgid && p.2 != 'Z').map(|p| p.0).collect()
}

fn holds_within(limit: Duration, what: impl Fn() -> bool) -> bool {
    let deadline = Instant::now() + limit;
    loop {
        if what() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn signal(pid: i32, signal: libc::c_int) {
    // SAFETY: a process this test started.
    assert_eq!(unsafe { libc::kill(pid, signal) }, 0, "kill {pid}");
}

/// A seccomp filter (classic BPF) that fails `pidfd_open` with ENOSYS, as a kernel before 5.3
/// does, and lets every other call through.
#[cfg(target_os = "linux")]
fn refusing_pidfd_open() -> [libc::sock_filter; 4] {
    const LOAD_NR: u16 = 0x20; // BPF_LD | BPF_W | BPF_ABS, offset 0: seccomp_data.nr
    const JUMP_EQ: u16 = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
    const RET: u16 = 0x06; // BPF_RET | BPF_K
    let step = |code, jt, jf, k| libc::sock_filter { code, jt, jf, k };
    [
        step(LOAD_NR, 0, 0, 0),
        step(JUMP_EQ, 0, 1, libc::SYS_pidfd_open as u32),
        step(RET, 0, 0, libc::SECCOMP_RET_ERRNO | libc::ENOSYS as u32),
        step(RET, 0, 0, libc::SECCOMP_RET_ALLOW),
    ]
}

/// How the keeper heard its server's exit, from its log: this change's keeper says when it has
/// no exit event and checks instead; the base's waited on its child either way.
fn heard_by(keeper: &Keeper) -> &'static str {
    if keeper.log().contains("no exit event") {
        "heard by checking (no exit event)"
    } else {
        "heard by its exit event or wait"
    }
}

/// A keeper with one client on its server; the server's pid and its own child's.
fn serving() -> (Keeper, Client, i32, i32) {
    serving_with(false)
}

fn serving_with(refuse_pidfd: bool) -> (Keeper, Client, i32, i32) {
    let mut keeper = Keeper::launch(&[], refuse_pidfd);
    let client = keeper.client(None);
    assert_eq!(client.keeper, keeper.pid(), "the server is the keeper's child");
    let child = *keeper.children().first().expect("the fake started its child");
    // SAFETY: getpgid reads a process's group.
    assert_eq!(
        unsafe { libc::getpgid(child) },
        client.server,
        "the child is in its server's group"
    );
    let server = client.server;
    (keeper, client, server, child)
}

/// SIGTERM to the keeper ends the server and everything in its group (the server's child too),
/// with a client connected: nothing of the group is left, and the keeper exits 0.
#[test]
fn sigterm_to_the_keeper_ends_the_server_and_its_whole_group() {
    sigterm_ends_the_whole_group(false);
}

/// As above, with `pidfd_open` refused: the keeper checks for the server's exit.
#[cfg(target_os = "linux")]
#[test]
fn sigterm_ends_the_whole_group_without_pidfd_open() {
    sigterm_ends_the_whole_group(true);
}

fn sigterm_ends_the_whole_group(refuse_pidfd: bool) {
    let (mut keeper, _client, server, child) = serving_with(refuse_pidfd);
    let began = Instant::now();
    signal(keeper.pid(), libc::SIGTERM);
    let status = keeper.exited_within(GONE_WITHIN).expect("the keeper exits after SIGTERM");
    assert!(status.success(), "the keeper's exit: {status:?}\n{}", keeper.log());
    assert!(
        holds_within(GONE_WITHIN, || group(server).is_empty()),
        "left in the server's group: {:?}",
        group(server)
    );
    assert_eq!(state(server), None, "the server was left unreaped");
    assert!(!runs(child), "the server's child outlived it");
    assert!(!keeper.socket.exists(), "the keeper left its socket");
    eprintln!(
        "SIGTERM (no pidfd_open: {refuse_pidfd}): keeper and server group gone in {} ms; {}",
        began.elapsed().as_millis(),
        heard_by(&keeper)
    );
}

/// The keeper ended by `sig`: its status, then whether the server and its child still run a
/// second later.
fn keeper_ended_by(sig: libc::c_int) -> (bool, bool) {
    let (mut keeper, _client, server, child) = serving();
    signal(keeper.pid(), sig);
    let status = keeper.exited_within(GONE_WITHIN).expect("the keeper ends");
    assert_eq!(std::os::unix::process::ExitStatusExt::signal(&status), Some(sig), "{status:?}");
    std::thread::sleep(Duration::from_secs(1));
    let left = (runs(server), runs(child));
    eprintln!("signal {sig}: the server runs on: {}, its child runs on: {}", left.0, left.1);
    left
}

/// SIGINT to the keeper ends it at once (it handles SIGTERM alone), and the server, in a group of
/// its own, runs on with its child. As on the pool's first version (#74745): recorded here.
#[test]
fn sigint_to_the_keeper_leaves_the_server_running_as_on_the_base() {
    assert_eq!(keeper_ended_by(libc::SIGINT), (true, true));
}

/// SIGKILL to the keeper: nothing of it runs to end the server, which runs on with its child. As
/// on the pool's first version (#74745): recorded here.
#[test]
fn sigkill_to_the_keeper_leaves_the_server_running_as_on_the_base() {
    assert_eq!(keeper_ended_by(libc::SIGKILL), (true, true));
}

/// The server ends on its own (killed alone): the keeper reaps it (no zombie), ends what is left of
/// its group (its child) and starts a new server on the same socket, which a client reaches.
#[test]
fn a_server_that_ends_on_its_own_is_reaped_its_group_ended_and_started_again() {
    ended_server_is_reaped_and_restarted(false);
}

/// As above, with `pidfd_open` refused: the keeper checks for the server's exit.
#[cfg(target_os = "linux")]
#[test]
fn a_server_that_ends_is_reaped_and_restarted_without_pidfd_open() {
    ended_server_is_reaped_and_restarted(true);
}

fn ended_server_is_reaped_and_restarted(refuse_pidfd: bool) {
    let (mut keeper, _client, first, child) = serving_with(refuse_pidfd);
    signal(first, libc::SIGKILL);
    let again = keeper.client(Some(first));
    assert_ne!(again.server, first);
    assert_eq!(again.keeper, keeper.pid(), "the same keeper started the new server");
    assert!(
        holds_within(Duration::from_secs(5), || state(first).is_none()),
        "the ended server is still in the table: {:?} (Z: unreaped)",
        state(first)
    );
    assert!(
        holds_within(Duration::from_secs(5), || group(first).is_empty()),
        "left in the ended server's group: {:?}",
        group(first)
    );
    assert!(!runs(child), "the ended server's child runs on");
    assert!(runs(again.server) && runs(keeper.pid()));
    let second = again.server;
    signal(keeper.pid(), libc::SIGTERM);
    assert!(keeper.exited_within(GONE_WITHIN).is_some_and(|s| s.success()), "{}", keeper.log());
    assert!(holds_within(GONE_WITHIN, || group(second).is_empty()), "{:?}", group(second));
    eprintln!(
        "server ended (no pidfd_open: {refuse_pidfd}): {first} reaped, group ended, {second} up; {}",
        heard_by(&keeper)
    );
}

/// A server that keeps ending on its own is started again until it has ended more than
/// `RESTARTS` (5) times in a minute: the sixth end stops the keeper, which exits 0.
#[test]
fn a_server_that_keeps_ending_is_started_six_times_then_the_keeper_exits() {
    let mut keeper = Keeper::start(&[("FAKE_EXIT_AT_ONCE", "1")]);
    let status = keeper.exited_within(Duration::from_secs(30)).expect("the keeper stops");
    let log = keeper.log();
    assert!(status.success(), "{status:?}\n{log}");
    assert_eq!(log.matches("app-server ended").count(), 6, "{log}");
    assert!(log.contains("not restarting"), "{log}");
}
