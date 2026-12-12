//! A Cloud Chief's host that systemd restarts (`cmux-chief.service`,
//! KillMode=process) finds the acpmux the previous host started still
//! answering on its socket. That daemon made itself not dumpable (cx-0q7o),
//! so the kernel hides its `/proc/PID/exe` and the peer check (`acpmux_peer`)
//! refuses it: it is not this host's child. Before, every connect was refused,
//! the host exited 1, systemd restarted it, and the Chief never answered a turn
//! (staging check `machine.chief_start`, cmux#56461). Now a local host, on its
//! first reach, hands that daemon off (`daemon shutdown` without
//! `--end-agents`, then SIGTERM when it still holds this home's daemon.lock)
//! and starts its own.
#![cfg(target_os = "linux")]

mod exe;

use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

use optchat_chief::acpmux_daemon::{Mode, ensure_with};

/// A child of this process that makes itself not dumpable, then listens on
/// `path` (SO_PEERCRED names the process that called listen).
struct NotDumpable {
    pid: libc::pid_t,
}

impl NotDumpable {
    fn start(path: &Path) -> Self {
        // Bound but not listening (UnixListener::bind would listen here, and
        // then this process would be the peer).
        let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
        assert!(fd >= 0, "socket failed");
        let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
        addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
        let bytes = path.as_os_str().as_encoded_bytes();
        assert!(bytes.len() < addr.sun_path.len());
        for (slot, b) in addr.sun_path.iter_mut().zip(bytes) {
            *slot = *b as libc::c_char;
        }
        let len = std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
        let bound = unsafe { libc::bind(fd, (&addr as *const libc::sockaddr_un).cast(), len) };
        assert_eq!(bound, 0, "bind failed");
        // SAFETY: the child only calls async-signal-safe libc functions, then _exit.
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0, "fork failed");
        if pid == 0 {
            unsafe {
                libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0);
                libc::listen(fd, 8);
                loop {
                    let c = libc::accept(fd, std::ptr::null_mut(), std::ptr::null_mut());
                    if c < 0 {
                        libc::_exit(0);
                    }
                    libc::close(c);
                }
            }
        }
        unsafe { libc::close(fd) };
        let deadline = Instant::now() + Duration::from_secs(10);
        while std::os::unix::net::UnixStream::connect(path).is_err() {
            assert!(Instant::now() < deadline, "the leftover never listened");
            std::thread::sleep(Duration::from_millis(20));
        }
        NotDumpable { pid }
    }

    /// Whether it still runs (reaped here once it exited).
    fn alive(&self) -> bool {
        unsafe { libc::waitpid(self.pid, std::ptr::null_mut(), libc::WNOHANG) == 0 }
    }

    /// Whether the kernel hides its executable from this process (root, or a
    /// ptrace capability, reads it: nothing to prove there).
    fn hidden(&self) -> bool {
        std::fs::read_link(format!("/proc/{}/exe", self.pid)).is_err()
    }
}

impl Drop for NotDumpable {
    fn drop(&mut self) {
        unsafe {
            libc::kill(self.pid, libc::SIGKILL);
            libc::waitpid(self.pid, std::ptr::null_mut(), 0);
        }
    }
}

/// An ACPMUX_BIN: `daemon shutdown ARGS` records its arguments and, when
/// `obeys`, ends the leftover; `daemon run` listens on `$ACPMUX_SOCKET` and
/// records its pid, there and as daemon.lock's first line (as acpmux does).
fn fake_acpmux(dir: &Path, leftover: i32, obeys: bool) -> (PathBuf, PathBuf, PathBuf) {
    let bin = dir.join("fake-acpmux");
    let calls = dir.join("shutdown-calls");
    let ran = dir.join("run-pid");
    let stop = if obeys {
        format!("kill -KILL {leftover}")
    } else {
        String::new()
    };
    exe::write_executable(
        &bin,
        &format!(
            r#"#!/bin/sh
if [ "$1 $2" = "daemon shutdown" ]; then
  shift 2
  echo "shutdown $*" >> '{calls}'
  {stop}
  exit 0
fi
if [ "$1 $2" = "daemon run" ]; then
  echo $$ > '{ran}'
  echo $$ > "$ACPMUX_HOME/daemon.lock"
  rm -f "$ACPMUX_SOCKET"
  exec python3 -I -c 'import os, socket, time
s = socket.socket(socket.AF_UNIX)
s.bind(os.environ["ACPMUX_SOCKET"])
s.listen(8)
time.sleep(60)'
fi
exit 2
"#,
            calls = calls.display(),
            ran = ran.display(),
        ),
    );
    (bin, calls, ran)
}

/// The home is the socket's folder only without `ACPMUX_HOME` and
/// `ACPMUX_SOCKET` (as in `acpmux_supervised`): set, they name a real home.
fn inherited_home() -> bool {
    let set =
        std::env::var_os("ACPMUX_HOME").is_some() || std::env::var_os("ACPMUX_SOCKET").is_some();
    if set {
        eprintln!("skipped: ACPMUX_HOME or ACPMUX_SOCKET is set");
    }
    set
}

fn end_started(ran: &Path) {
    if let Some(pid) = std::fs::read_to_string(ran)
        .ok()
        .and_then(|s| s.trim().parse::<libc::pid_t>().ok())
    {
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
}

#[test]
fn a_restarted_host_hands_off_the_hidden_daemon_its_home_left_and_starts_its_own() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    if inherited_home() {
        return;
    }
    let leftover = NotDumpable::start(&socket);
    if !leftover.hidden() {
        eprintln!("skipped: this process may read a not-dumpable process's exe");
        return;
    }
    let (bin, calls, ran) = fake_acpmux(dir.path(), leftover.pid, true);
    let seen = AtomicBool::new(false);
    let result = ensure_with(
        &socket,
        Mode::Local,
        &seen,
        Some(bin.to_str().unwrap()),
        Duration::from_secs(1),
        &|line| eprintln!("{line}"),
    );
    end_started(&ran);
    // Before: Ok(None), and every connect was then refused.
    assert!(matches!(result, Ok(Some(_))), "{result:?}");
    // A handoff: its agents are kept for the next daemon to adopt.
    assert_eq!(
        std::fs::read_to_string(&calls).unwrap().trim(),
        "shutdown",
        "`daemon shutdown` without --end-agents"
    );
    assert!(!leftover.alive());
}

#[test]
fn a_hidden_daemon_that_ignores_shutdown_gets_sigterm_only_while_it_holds_the_lock() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    if inherited_home() {
        return;
    }
    let leftover = NotDumpable::start(&socket);
    if !leftover.hidden() {
        eprintln!("skipped: this process may read a not-dumpable process's exe");
        return;
    }
    let (bin, _calls, ran) = fake_acpmux(dir.path(), leftover.pid, false);
    // acpmux writes its pid as daemon.lock's first line.
    std::fs::write(
        dir.path().join("daemon.lock"),
        format!("{}\n", leftover.pid),
    )
    .unwrap();
    let seen = AtomicBool::new(false);
    let result = ensure_with(
        &socket,
        Mode::Local,
        &seen,
        Some(bin.to_str().unwrap()),
        Duration::from_secs(1),
        &|line| eprintln!("{line}"),
    );
    end_started(&ran);
    assert!(matches!(result, Ok(Some(_))), "{result:?}");
    assert!(!leftover.alive());
}

#[test]
fn a_hidden_daemon_is_left_alone_after_this_host_reached_one_or_under_a_supervisor() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    if inherited_home() {
        return;
    }
    let leftover = NotDumpable::start(&socket);
    if !leftover.hidden() {
        eprintln!("skipped: this process may read a not-dumpable process's exe");
        return;
    }
    let (bin, calls, _ran) = fake_acpmux(dir.path(), leftover.pid, true);
    // A host that already reached a daemon: no takeover mid-run.
    let seen = AtomicBool::new(true);
    let result = ensure_with(
        &socket,
        Mode::Local,
        &seen,
        Some(bin.to_str().unwrap()),
        Duration::from_secs(1),
        &|_| {},
    );
    assert_eq!(result, Ok(None));
    // A supervised host: the supervisor owns the daemon.
    let fresh = AtomicBool::new(false);
    let result = ensure_with(
        &socket,
        Mode::Supervised,
        &fresh,
        Some(bin.to_str().unwrap()),
        Duration::from_secs(1),
        &|_| {},
    );
    assert_eq!(result, Ok(None));
    assert!(!calls.exists(), "no shutdown was asked");
    assert!(leftover.alive());
}
