//! A daemon whose every runtime worker is blocked on one std mutex still ends: on SIGTERM through
//! the stop backstop (`daemon/term_backstop.rs`), and with no signal at all through the stall
//! exit (`daemon/runtime_stall.rs`).
//!
//! On a fleet host on 2026-11-29 acpmux pid 59317 had every tokio worker on one std mutex (a
//! `Session::inbox_load` re-entry), sat 22 hours at 0% CPU, ignored SIGTERM and took SIGKILL.
//! Leo: "anyways it mostly just doesnt load".
//!
//! The debug seam `ACPMUX_TEST_WEDGE_RUNTIME` blocks every worker on one mutex no one gives back
//! once the file `test-wedge` appears in the home. `WEDGE` prints one line per run: `term-off`
//! and `stall-off` (still running: the "before"), `term` (ms from SIGTERM to exit at a 2 s
//! backstop) and `stall` (ms from the wedge to exit at an 8 s stall bound, status 72).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::time::{Duration, Instant};

/// The backstop the held runs use, and the window each held exit must land in.
const BACKSTOP_MS: u64 = 2000;
const HELD_MAX_MS: f64 = 4500.0;

/// How long a held stop with the backstop off is watched: three backstops past the signal.
const UNCUT: Duration = Duration::from_secs(6);

/// How long one step of a run (a start, a reply, the exit) may take before the test fails.
const STEP: Duration = Duration::from_secs(120);

struct Daemon {
    child: Child,
    stderr: PathBuf,
}

impl Daemon {
    /// Started over `home` with `env`, and serving: it answered `initialize` and wrote its pid
    /// file.
    fn start(scratch: &Path, home: &Path, env: &[(&str, String)], stderr: PathBuf) -> Self {
        let socket = scratch.join("s.sock");
        let pid_file = home.join("daemon.pid");
        let _ = std::fs::remove_file(&pid_file);
        let log = std::fs::File::create(&stderr).expect("create the daemon's stderr file");
        let mut command = daemon_env::acpmux(scratch);
        command
            .args(["daemon", "run", "--log", "warn"])
            .env("ACPMUX_HOME", home)
            .env("ACPMUX_SOCKET", &socket)
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(log));
        for (key, value) in env {
            command.env(key, value);
        }
        let spawned = Instant::now();
        let mut daemon = Self { child: command.spawn().unwrap(), stderr };
        let stream = loop {
            if let Ok(stream) = UnixStream::connect(&socket) {
                break stream;
            }
            daemon.fail_if(spawned.elapsed() >= STEP, "the daemon did not bind its socket");
            std::thread::sleep(Duration::from_millis(1));
        };
        stream.set_read_timeout(Some(STEP)).unwrap();
        let hello = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": 1, "clientInfo": {"name": "term-backstop"}}});
        (&stream).write_all(format!("{hello}\n").as_bytes()).unwrap();
        let mut reader = BufReader::new(&stream);
        let answered = loop {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap_or(0) == 0 {
                break false;
            }
            let v: Value = serde_json::from_str(&line).unwrap_or_default();
            if v.get("method").is_none() && v["id"] == 1 {
                break true;
            }
        };
        daemon.fail_if(!answered, "the daemon did not answer initialize");
        while !pid_file.exists() {
            daemon.fail_if(spawned.elapsed() >= STEP, "the daemon wrote no pid file");
            std::thread::sleep(Duration::from_millis(5));
        }
        daemon
    }

    fn fail_if(&mut self, failed: bool, why: &str) {
        if failed {
            let _ = self.child.kill();
            let _ = self.child.wait();
            self.dump();
            panic!("{why}");
        }
    }

    fn dump(&self) {
        let text = std::fs::read(&self.stderr).unwrap_or_default();
        eprint!("{}", String::from_utf8_lossy(&text));
    }

    fn sigterm(&self) {
        // SAFETY: the pid is this test's own child, not yet reaped.
        unsafe { libc::kill(self.child.id() as i32, libc::SIGTERM) };
    }

    /// SIGTERM, then the exit within `within`: its ms and whether it exited with success, or
    /// `None` while it still runs.
    fn stop_within(&mut self, within: Duration) -> Option<(f64, bool)> {
        let sent = Instant::now();
        self.sigterm();
        while sent.elapsed() < within {
            if let Some(status) = self.child.try_wait().unwrap() {
                return Some((sent.elapsed().as_secs_f64() * 1000.0, status.success()));
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        None
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn write_config(home: &Path, start: bool) {
    let surfaces: &[&str] = if start { &["start"] } else { &[] };
    std::fs::create_dir_all(home).unwrap();
    std::fs::write(home.join("config.json"), json!({"acpmux.v2": surfaces}).to_string()).unwrap();
}

/// The stall exit's bound the held runs use: at least the 5 s stall threshold.
const STALL_EXIT_S: u64 = 8;
/// Its window: the bound, one 2.5 s check, the capture and the exit's last writes.
const STALL_MAX: Duration = Duration::from_secs(STALL_EXIT_S + 12);

fn wedge(daemon: &mut Daemon, home: &Path) -> Instant {
    std::fs::write(home.join("test-wedge"), b"").unwrap();
    let wedged = Instant::now();
    // The wedge holds: a client's request is not answered.
    std::thread::sleep(Duration::from_millis(500));
    let exited = daemon.child.try_wait().unwrap().is_some();
    daemon.fail_if(exited, "the daemon exited at the wedge");
    wedged
}

fn exit_within(daemon: &mut Daemon, from: Instant, within: Duration) -> Option<(f64, Option<i32>)> {
    while from.elapsed() < within {
        if let Some(status) = daemon.child.try_wait().unwrap() {
            return Some((from.elapsed().as_secs_f64() * 1000.0, status.code()));
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    None
}

#[test]
fn a_wedged_daemon_exits_on_sigterm_and_on_a_held_stall() {
    let _ = HERMETIC;
    if !cfg!(debug_assertions) {
        eprintln!("WEDGE-SKIP a release build has no seam");
        return;
    }
    let scratch = daemon_env::Scratch::new("runtime-wedge");
    let home = scratch.join("acpmux");
    write_config(&home, true);
    let env = |backstop: &str, stall: &str| {
        vec![
            ("ACPMUX_TEST_WEDGE_RUNTIME", "1".to_string()),
            ("ACPMUX_TEST_TERM_BACKSTOP_MS", backstop.to_string()),
            ("ACPMUX_STALL_EXIT_SECS", stall.to_string()),
        ]
    };
    let fresh = |home: &Path| {
        let _ = std::fs::remove_file(home.join("test-wedge"));
    };

    // SIGTERM, before: no backstop and no stall exit, every worker held: still running.
    fresh(&home);
    let mut daemon =
        Daemon::start(&scratch, &home, &env("off", "off"), scratch.join("term-off.stderr"));
    wedge(&mut daemon, &home);
    let off = daemon.stop_within(UNCUT);
    eprintln!(
        "WEDGE mode=term-off still_running_at_ms={} running={}",
        UNCUT.as_millis(),
        off.is_none()
    );
    drop(daemon);
    assert!(off.is_none(), "a wedged daemon with no backstop exited: {off:?}");

    // SIGTERM, after: the backstop ends it within its bound, its pid file gone.
    fresh(&home);
    let mut daemon = Daemon::start(
        &scratch,
        &home,
        &env(&BACKSTOP_MS.to_string(), "off"),
        scratch.join("term.stderr"),
    );
    wedge(&mut daemon, &home);
    let stopped = daemon.stop_within(STEP);
    eprintln!("WEDGE mode=term backstop_ms={BACKSTOP_MS} exit={stopped:?}");
    let Some((ms, _)) = stopped else {
        daemon.dump();
        panic!("a wedged daemon was still running {STEP:?} after SIGTERM");
    };
    if !(BACKSTOP_MS as f64..HELD_MAX_MS).contains(&ms) {
        daemon.dump();
    }
    assert!((BACKSTOP_MS as f64..HELD_MAX_MS).contains(&ms), "exited {ms:.0} ms after SIGTERM");
    assert!(!home.join("daemon.pid").exists(), "the backstop's exit left the pid file");
    drop(daemon);

    // No signal, before: the stall exit off, the wedge runs on past the bound's window.
    fresh(&home);
    let mut daemon =
        Daemon::start(&scratch, &home, &env("off", "off"), scratch.join("stall-off.stderr"));
    let wedged = wedge(&mut daemon, &home);
    let off = exit_within(&mut daemon, wedged, STALL_MAX);
    eprintln!(
        "WEDGE mode=stall-off still_running_at_ms={} running={}",
        STALL_MAX.as_millis(),
        off.is_none()
    );
    drop(daemon);
    assert!(off.is_none(), "a wedged daemon with no stall exit exited: {off:?}");

    // No signal, after: the stall exit ends it at its bound, status 72, with a capture.
    fresh(&home);
    let mut daemon = Daemon::start(
        &scratch,
        &home,
        &env("off", &STALL_EXIT_S.to_string()),
        scratch.join("stall.stderr"),
    );
    let wedged = wedge(&mut daemon, &home);
    let exited = exit_within(&mut daemon, wedged, STALL_MAX);
    eprintln!("WEDGE mode=stall stall_exit_s={STALL_EXIT_S} exit={exited:?}");
    let Some((ms, code)) = exited else {
        daemon.dump();
        panic!("a wedged daemon was still running {STALL_MAX:?} after the wedge");
    };
    if code != Some(72) || ms < (STALL_EXIT_S * 1000) as f64 - 1000.0 {
        daemon.dump();
    }
    assert_eq!(code, Some(72), "the stall exit's status");
    assert!(ms >= (STALL_EXIT_S * 1000) as f64 - 1000.0, "exited {ms:.0} ms in, before its bound");
    assert!(!home.join("daemon.pid").exists(), "the stall exit left the pid file");
    let captured = std::fs::read_dir(home.join("stalls")).map(|d| d.count()).unwrap_or(0);
    assert!(captured >= 1, "the stall exit took no capture");
}
