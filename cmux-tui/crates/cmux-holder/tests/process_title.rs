//! What `ps` shows for a holder says whether cmux uses it now.
//!
//! 2026-12-06 23:52 PT: a live holder (434 shells, every terminal of the
//! person's cmux) showed `ps` only `cmux-holder --socket ... --owner
//! com.cmuxterm.app.nightly:-@1210`, with parent pid 1 and an age of 44 h.
//! `@1210` was the daemon that started it; the daemon serving it then had
//! another pid. An agent read that line as "an orphaned holder that leaks
//! PTYs" and killed it and every shell under it. So the line must say, while
//! a daemon is linked, that it is in use, by which pid, how many terminals
//! it keeps open, and that ending it closes them; and while no daemon is
//! linked, that it waits for cmux and ends its terminals by itself.

#![cfg(any(target_vendor = "apple", target_os = "linux"))]

use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

use cmux_holder::client::{Event, HolderClient, launch_with};

mod support;

const TOKEN: [u8; 32] = [0x5d; 32];
/// The session file a holder watches (`cmux_holder::TOKEN_FILE_ENV`).
const TOKEN_FILE_NAME: &str = concat!("holder.", "token");

fn holder_binary() -> &'static Path {
    Path::new(env!("CARGO_BIN_EXE_cmux-holder"))
}

/// `ps`'s command column for `pid`: what a person or an agent reads.
fn ps_command(pid: u32) -> String {
    let output = Command::new("ps")
        .args(["-ww", "-o", "command=", "-p"])
        .arg(pid.to_string())
        .output()
        .unwrap();
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

/// `ps_command` once it contains `needle`, within 10 s (the holder writes
/// its title at the end of the turn that changed it; nothing tells this side
/// when an unlinked holder ran that turn).
fn ps_command_with(pid: u32, needle: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let line = ps_command(pid);
        if line.contains(needle) || Instant::now() >= deadline {
            return line;
        }
        std::thread::yield_now();
    }
}

/// Round trip one PING: the holder ran the turn that linked this daemon,
/// so it wrote its title.
fn sync(client: &mut HolderClient, nonce: u64) {
    client.ping(nonce).unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match client.next_event(deadline).unwrap() {
            Event::Pong { nonce: got } if got == nonce => return,
            _ => {}
        }
    }
}

struct Holder(Child);

impl Drop for Holder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn start(dir: &PathBuf) -> (Holder, PathBuf) {
    let socket = dir.join("h.sock");
    let holder = launch_with(holder_binary(), &socket, &TOKEN, |command| {
        command.arg(cmux_holder::STATUS_FLAG).arg(cmux_holder::reserved_status());
    })
    .unwrap();
    (Holder(holder), socket)
}

#[test]
fn ps_says_a_linked_holder_is_in_use_and_by_which_daemon() {
    let dir = support::unique_dir("cmpt");
    let (holder, socket) = start(&dir);
    let pid = holder.0.id();

    let (mut client, _) = HolderClient::connect(&socket, &TOKEN).unwrap();
    let request = cmux_holder::SpawnRequest {
        id: [7; 16],
        cols: 80,
        rows: 24,
        cwd: b"/tmp".to_vec(),
        argv: vec![b"/bin/sleep".to_vec(), b"600".to_vec()],
        env: vec![b"PATH=/usr/bin:/bin".to_vec()],
        ..cmux_holder::SpawnRequest::default()
    };
    client.spawn(1, &request).unwrap();
    sync(&mut client, 1);

    let linked = ps_command(pid);
    let daemon = format!("cmux pid {}", std::process::id());
    assert!(linked.contains("--status in use"), "a linked holder says it is in use: {linked:?}");
    assert!(linked.contains(&daemon), "it names the daemon linked now ({daemon}): {linked:?}");
    assert!(linked.contains("1 open terminal"), "it counts its terminals: {linked:?}");
    assert!(linked.contains("closes them"), "it says what ending it does: {linked:?}");
    // `tag_teardown.py` still finds it by its socket.
    assert!(linked.contains(&format!("--socket {}", socket.display())), "{linked:?}");

    client.end();
    let waiting = ps_command_with(pid, "waiting for cmux");
    assert!(waiting.contains("waiting for cmux"), "an unlinked holder says so: {waiting:?}");
    assert!(waiting.contains("1 open terminal"), "{waiting:?}");
    assert!(!waiting.contains(&daemon), "no daemon is named once none is linked: {waiting:?}");

    drop(holder);
    let _ = std::fs::remove_dir_all(dir);
}

/// A holder started without the reserved slot (a test's or an older
/// daemon's command line) runs as before and its command line stays as it
/// was given.
#[test]
fn a_holder_without_the_slot_keeps_its_command_line() {
    let dir = support::unique_dir("cmpu");
    let socket = dir.join("h.sock");
    let holder = Holder(cmux_holder::client::launch(holder_binary(), &socket, &TOKEN).unwrap());
    let (mut client, _) = HolderClient::connect(&socket, &TOKEN).unwrap();
    sync(&mut client, 2);
    let line = ps_command(holder.0.id());
    assert!(line.ends_with(&format!("--socket {}", socket.display())), "{line:?}");
    drop(client);
    drop(holder);
    let _ = std::fs::remove_dir_all(dir);
}

/// A SIGTERM from anyone but launchd leaves a linked holder and its
/// terminals running, and the holder writes who sent it beside its token
/// file (`holder-signals.log`). On 2026-12-06 nothing recorded the sender.
#[test]
fn a_refused_sigterm_is_logged_with_its_sender() {
    let dir = support::unique_dir("cmps");
    let socket = dir.join("h.sock");
    let token_file = dir.join(TOKEN_FILE_NAME);
    std::fs::write(&token_file, b"").unwrap();
    let holder = Holder(
        launch_with(holder_binary(), &socket, &TOKEN, |command| {
            command
                .arg(cmux_holder::STATUS_FLAG)
                .arg(cmux_holder::reserved_status())
                .env(cmux_holder::TOKEN_FILE_ENV, &token_file);
        })
        .unwrap(),
    );
    let pid = holder.0.id();
    let (mut client, _) = HolderClient::connect(&socket, &TOKEN).unwrap();
    let request = cmux_holder::SpawnRequest {
        id: [9; 16],
        cols: 80,
        rows: 24,
        cwd: b"/tmp".to_vec(),
        argv: vec![b"/bin/sleep".to_vec(), b"600".to_vec()],
        env: vec![b"PATH=/usr/bin:/bin".to_vec()],
        ..cmux_holder::SpawnRequest::default()
    };
    client.spawn(1, &request).unwrap();
    sync(&mut client, 3);

    // SAFETY: a plain kill(2) of the holder this test started.
    assert_eq!(unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) }, 0);
    // The holder still answers on the same link.
    sync(&mut client, 4);
    let log = dir.join(cmux_holder::holder::SIGNALS_LOG);
    let deadline = Instant::now() + Duration::from_secs(10);
    let text = loop {
        let text = std::fs::read_to_string(&log).unwrap_or_default();
        if !text.is_empty() || Instant::now() >= deadline {
            break text;
        }
        std::thread::yield_now();
    };
    let me = std::process::id();
    assert!(
        text.contains(&format!("refused SIGTERM from pid {me} (")),
        "the sender is named: {text:?}"
    );
    assert!(text.contains("1 terminals open"), "{text:?}");
    assert!(text.contains(&format!("linked cmux pid {me}")), "{text:?}");
    assert!(ps_command(pid).contains("in use"), "the holder still runs");

    drop(client);
    drop(holder);
    let _ = std::fs::remove_dir_all(dir);
}
