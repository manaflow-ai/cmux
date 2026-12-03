//! test-category: guard why=a-live-model-probe-outlived-its-daemon-97-claude-probes-12GB-2026-12-01
//!
//! A live model probe dies with the daemon that started it, however the daemon ends: SIGKILL
//! (no drop, no handler) or a clean stop (`daemon run` ends with `process::exit`, which drops
//! nothing either). The probe's 15 s deadline lives in the daemon, so an orphaned probe ran on:
//! a try build's daemon in a restart loop left ~97 `claude` probes (~12 GB) behind.
//!
//! The real binary, a `claude-stdio` harness whose `claude` never answers and runs its work in
//! a grandchild (as a launcher script does). Both hold a FIFO open; the test reads it to its end,
//! which comes only when both have exited. No poll: the read is the event.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the slow fake `claude` under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use serde_json::json;
use std::io::{BufRead, BufReader, Read};
use std::path::Path;
use std::time::Duration;

const SLOW_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_slow_claude.sh");

/// How long a probe may outlive its daemon: the watchdog kills its group at once.
const GONE_WITHIN: Duration = Duration::from_secs(10);

/// A daemon with one probe in flight: the daemon's child, the probe's FIFO (read end) and the
/// pids of the probe's `claude` and its grandchild.
struct Probing {
    daemon: std::process::Child,
    fifo: BufReader<std::fs::File>,
    pids: [i32; 2],
}

async fn daemon_with_a_probe_in_flight(dir: &Path) -> Probing {
    let fifo = dir.join("probe.fifo");
    let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    // SAFETY: a valid path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0, "mkfifo");
    std::fs::write(
        dir.join("config.json"),
        json!({
            "harnesses": {"slowclaude": {
                "argv": [SLOW_CLAUDE],
                "kind": "claude-stdio",
                "env": {"FAKE_PROBE_FIFO": fifo},
            }},
            "defaultHarness": "slowclaude",
        })
        .to_string(),
    )
    .unwrap();
    let daemon = daemon_env::command(dir, daemon_env::Agents::StandIn, &[])
        .args(["daemon", "run", "--memory", "--log", "warn"])
        .env("ACPMUX_HOME", dir)
        .env("ACPMUX_SOCKET", dir.join("s.sock"))
        .env("ACPMUX_LOGIN_ENV", "0")
        .env("ACPMUX_PROBE_HARNESSES", "slowclaude")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    // The open waits for the probe's `claude` to open its end: the probe started.
    let opened = tokio::task::spawn_blocking(move || {
        let mut fifo = BufReader::new(std::fs::File::open(&fifo).unwrap());
        let mut line = String::new();
        fifo.read_line(&mut line).unwrap();
        (fifo, line)
    });
    let (fifo, line) = tokio::time::timeout(Duration::from_secs(60), opened)
        .await
        .expect("the daemon started its live model probe")
        .unwrap();
    let pids: Vec<i32> = line.split_whitespace().map(|p| p.parse().unwrap()).collect();
    assert_eq!(pids.len(), 2, "the probe wrote its pid and its grandchild's: {line:?}");
    Probing { daemon, fifo, pids: [pids[0], pids[1]] }
}

/// Reads the probe's FIFO to its end: every process holding it exited. Kills what is left when
/// it does not come, so a failed run leaves nothing behind.
async fn probe_is_gone(probing: Probing, how: &str) {
    let Probing { mut daemon, mut fifo, pids } = probing;
    let reaped = tokio::task::spawn_blocking(move || daemon.wait().unwrap());
    let status = tokio::time::timeout(Duration::from_secs(30), reaped)
        .await
        .unwrap_or_else(|_| panic!("the daemon did not end after {how}"))
        .unwrap();
    eprintln!("daemon ended after {how}: {status:?}");
    let drained = tokio::task::spawn_blocking(move || {
        let mut rest = Vec::new();
        fifo.read_to_end(&mut rest).map(|_| ())
    });
    let gone = tokio::time::timeout(GONE_WITHIN, drained).await;
    if gone.is_err() {
        for pid in pids {
            // SAFETY: plain signal to a pid this test was told of; cleanup only.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
    }
    assert!(
        gone.is_ok(),
        "the live model probe (claude pid {}, its child pid {}) outlived its daemon by {} s after {how}",
        pids[0],
        pids[1],
        GONE_WITHIN.as_secs()
    );
}

#[tokio::test]
async fn a_probe_dies_with_a_sigkilled_daemon() {
    let dir = daemon_env::Scratch::new("amx-pk");
    let probing = daemon_with_a_probe_in_flight(&dir).await;
    let pid = i32::try_from(probing.daemon.id()).unwrap();
    // SAFETY: the daemon this test started and has not reaped.
    unsafe { libc::kill(pid, libc::SIGKILL) };
    probe_is_gone(probing, "SIGKILL").await;
}

#[tokio::test]
async fn a_probe_dies_with_a_daemon_that_stops() {
    let dir = daemon_env::Scratch::new("amx-pt");
    let probing = daemon_with_a_probe_in_flight(&dir).await;
    let pid = i32::try_from(probing.daemon.id()).unwrap();
    // SAFETY: the daemon this test started and has not reaped.
    unsafe { libc::kill(pid, libc::SIGTERM) };
    probe_is_gone(probing, "SIGTERM (a clean stop)").await;
}
