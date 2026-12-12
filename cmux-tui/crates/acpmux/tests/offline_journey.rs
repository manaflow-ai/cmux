//! Offline and degraded, end to end: the whole flow a person lives through when their daemon
//! dies under them (lifecycle-flows-audit part 9).
//!
//! Leo, 2026-11-30: "there's prob a lot more lifecycle flows we need to audit and just have down
//! pat for everybody".
//!
//! The pieces have tests of their own (`send_across_restart`, `daemon_take_over`,
//! `carrier_faults`, `cli_disk_writes`); this file walks each flow whole, through the CLI a
//! person or the app drives:
//! - a daemon killed with SIGKILL in the middle of a turn: the next send starts a daemon of its
//!   own, the chat is still there, and the send is delivered once.
//! - a disk that fills while the chat is idle and a send arrives: the daemon stays up, the send
//!   is either held or refused naming the full disk (never a bare error), and once space returns
//!   the next send runs and the chat goes on. (The mid-turn fill, every word once, is
//!   `rc_faults` `disk_full_mid_turn_loses_nothing`.)
//! - a 3 s carrier blip: `carrier_faults` `a_three_second_blip_heals_inside_the_ten_second_bound`.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use serde_json::json;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Output;
use std::time::{Duration, Instant};

fn scratch(tag: &str) -> PathBuf {
    // Short: the socket path must stay under the Unix limit. The chat's folder sits beside the
    // home, never in it (the daemon refuses its own state folder as a session's).
    let dir = PathBuf::from("/tmp").join(format!("amx-oj-{tag}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("p")).unwrap();
    fs::create_dir_all(dir.join("h")).unwrap();
    // The daemon refuses a state folder others may write to.
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(dir.join("h"), fs::Permissions::from_mode(0o700)).unwrap();
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    fs::write(
        dir.join("h/config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake",
               "permissionPolicy": "approve-all"})
        .to_string(),
    )
    .unwrap();
    fs::set_permissions(dir.join("h/config.json"), fs::Permissions::from_mode(0o600)).unwrap();
    dir
}

fn cli(dir: &Path, args: &[&str]) -> Output {
    daemon_env::command(dir, daemon_env::Agents::StandIn, &[])
        .args(args)
        .env("ACPMUX_HOME", dir.join("h"))
        .env("ACPMUX_LOGIN_ENV", "0")
        // The store's debug disk switch (`store/disk_fault.rs`): no file, a healthy disk. The
        // daemon a CLI call starts inherits it.
        .env("ACPMUX_TEST_DISK_FAULT_FILE", dir.join("disk-fault"))
        .current_dir(dir.join("p"))
        .output()
        .unwrap()
}

fn text(dir: &Path, o: &Output) -> String {
    format!(
        "status {:?}\nstdout: {}\nstderr: {}\ndaemon.log: {}",
        o.status,
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr),
        fs::read_to_string(dir.join("h/daemon.log")).unwrap_or_default()
    )
}

fn daemon_pid(dir: &Path) -> i32 {
    let raw = fs::read_to_string(dir.join("h/daemon.pid")).expect("the daemon writes daemon.pid");
    raw.trim().parse().expect("daemon.pid holds a pid")
}

fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the pid exists.
    unsafe { libc::kill(pid, 0) == 0 }
}

struct Shutdown<'a>(&'a Path);

impl Drop for Shutdown<'_> {
    fn drop(&mut self) {
        let _ = cli(self.0, &["daemon", "shutdown", "--end-agents"]);
        let _ = fs::remove_dir_all(self.0);
    }
}

#[test]
fn a_daemon_killed_mid_turn_comes_back_and_the_next_send_is_delivered_once() {
    let dir = scratch("k9");
    let _shutdown = Shutdown(&dir);

    let made = cli(&dir, &["run", "-n", "lane", "warm up"]);
    assert!(made.status.success(), "the chat: {}", text(&dir, &made));

    // A turn that is still streaming when the daemon dies.
    let busy = cli(&dir, &["send", "--no-wait", "lane", "slow"]);
    assert!(busy.status.success(), "the slow turn: {}", text(&dir, &busy));
    std::thread::sleep(Duration::from_millis(300));

    let pid = daemon_pid(&dir);
    // SAFETY: the daemon this test's CLI started, in this test's own home.
    assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
    let gone = Instant::now();
    while alive(pid) && gone.elapsed() < Duration::from_secs(5) {
        std::thread::sleep(Duration::from_millis(20));
    }

    // The person sends again with no daemon running: the CLI starts the next one.
    let started = Instant::now();
    let sent =
        cli(&dir, &["send", "--no-wait", "--prompt-id", "after-crash", "lane", "after the crash"]);
    assert!(sent.status.success(), "the send after the crash: {}", text(&dir, &sent));
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "the send after the crash took {:?} (the 10 s bound the app shows an error at)",
        started.elapsed()
    );
    assert_ne!(daemon_pid(&dir), pid, "a new daemon answered");

    let waited = cli(&dir, &["wait", "lane", "--timeout", "30"]);
    assert!(waited.status.success(), "the chat's turn: {}", text(&dir, &waited));
    let last = cli(&dir, &["last", "lane"]);
    assert!(
        String::from_utf8_lossy(&last.stdout).contains("echo: after the crash"),
        "the send after the crash was not delivered: {}",
        text(&dir, &last)
    );

    let tail = cli(&dir, &["tail", "lane", "--last", "200"]);
    assert!(tail.status.success(), "tail: {}", text(&dir, &tail));
    // One send leaves several journal lines (queued, dequeued, user_message,
    // turn_started, the prompt to the agent); a resend after the crash would
    // show as a second chat message or a second prompt to the agent.
    let journal = String::from_utf8_lossy(&tail.stdout);
    let of_kind = |kind: &str| {
        journal
            .lines()
            .filter(|line| line.contains(&format!("\"kind\":\"{kind}\"")))
            .filter(|line| line.contains("after the crash"))
            .count()
    };
    assert_eq!(of_kind("user_message"), 1, "the send is in the chat once: {journal}");
    assert_eq!(of_kind("session/prompt"), 1, "the agent got the send once: {journal}");
}

#[test]
fn a_full_disk_holds_or_names_the_send_and_the_chat_goes_on_once_space_returns() {
    let dir = scratch("df");
    let _shutdown = Shutdown(&dir);

    let made = cli(&dir, &["run", "-n", "lane", "warm up"]);
    assert!(made.status.success(), "the chat: {}", text(&dir, &made));
    let pid = daemon_pid(&dir);

    fs::write(dir.join("disk-fault"), "enospc").unwrap();
    let started = Instant::now();
    let full = cli(&dir, &["send", "--no-wait", "--prompt-id", "while-full", "lane", "while full"]);
    let answered = started.elapsed();
    let said = format!(
        "{}{}",
        String::from_utf8_lossy(&full.stdout),
        String::from_utf8_lossy(&full.stderr)
    )
    .to_lowercase();
    eprintln!(
        "offline_journey disk-full send: ok={} ms={} said={said:?}",
        full.status.success(),
        answered.as_millis()
    );
    assert!(
        answered < Duration::from_secs(10),
        "the send on a full disk took {answered:?} (the 10 s bound the app shows an error at)"
    );
    if !full.status.success() {
        assert!(
            said.contains("disk") || said.contains("space"),
            "a send refused on a full disk must say the disk is full: {}",
            text(&dir, &full)
        );
    }
    std::thread::sleep(Duration::from_millis(500));
    assert!(alive(pid), "the daemon exited on a full disk: {}", text(&dir, &full));

    fs::remove_file(dir.join("disk-fault")).unwrap();
    let freed = Instant::now();
    let after =
        cli(&dir, &["send", "--no-wait", "--prompt-id", "after-space", "lane", "after space"]);
    assert!(after.status.success(), "the send after space returned: {}", text(&dir, &after));
    let waited = cli(&dir, &["wait", "lane", "--timeout", "30"]);
    assert!(waited.status.success(), "the chat's turn: {}", text(&dir, &waited));
    eprintln!("offline_journey disk-full recovered_ms={}", freed.elapsed().as_millis());
    assert_eq!(daemon_pid(&dir), pid, "the same daemon served through the full disk");

    let tail = cli(&dir, &["tail", "lane", "--last", "200"]);
    let tail = String::from_utf8_lossy(&tail.stdout).into_owned();
    assert_eq!(
        tail.lines().filter(|l| l.contains("echo: after space")).count(),
        1,
        "the send after space returned ran once: {tail}"
    );
    let held = tail.lines().filter(|l| l.contains("echo: while full")).count();
    assert!(held <= 1, "the send on the full disk ran {held} times: {tail}");
    if full.status.success() {
        assert_eq!(held, 1, "a send the full disk accepted must run once space returns: {tail}");
    }
}
