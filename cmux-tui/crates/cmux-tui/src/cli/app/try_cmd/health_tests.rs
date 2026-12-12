use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::fs;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::json;

use super::{Config, HealthProbe, ProbeResult, Sample, check_or_auto_undo, parse_status, verify};
use crate::cli::app::try_cmd::apply_with_helper;
use crate::cli::app::try_cmd::helper::Prepared;
use crate::cli::app::try_cmd::live::{self, Change, Daemon, Phases, Store};
use sha2::{Digest as _, Sha256};

const OLD_CMUX: &[u8] = b"old stable cmux binary";
const NEW_CMUX: &[u8] = b"new broken cmux binary";

fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

struct SequenceProbe {
    results: RefCell<VecDeque<ProbeResult>>,
    last: RefCell<ProbeResult>,
}

impl SequenceProbe {
    fn new(results: Vec<ProbeResult>) -> Self {
        let last =
            results.last().cloned().unwrap_or_else(|| ProbeResult::Unavailable("empty".to_owned()));
        Self { results: RefCell::new(results.into()), last: RefCell::new(last) }
    }
}

impl HealthProbe for SequenceProbe {
    fn sample(&self) -> ProbeResult {
        if let Some(next) = self.results.borrow_mut().pop_front() {
            *self.last.borrow_mut() = next.clone();
            next
        } else {
            self.last.borrow().clone()
        }
    }

    fn sleep(&self, dur: Duration) {
        if !dur.is_zero() {
            std::thread::sleep(dur.min(Duration::from_millis(5)));
        }
    }
}

struct FakeDaemon {
    pid: Cell<i32>,
    exe: PathBuf,
    terminated: Cell<u32>,
}

impl FakeDaemon {
    fn new(exe: PathBuf) -> Self {
        Self { pid: Cell::new(100), exe, terminated: Cell::new(0) }
    }
}

impl Daemon for FakeDaemon {
    fn owner(&self) -> Result<Option<(i32, PathBuf)>, String> {
        Ok(Some((self.pid.get(), self.exe.clone())))
    }

    fn terminate(&self, _pid: i32) {
        self.terminated.set(self.terminated.get() + 1);
        self.pid.set(self.pid.get() + 1);
    }

    fn owner_wait(&self) -> Duration {
        Duration::from_millis(50)
    }
}

fn fast_config() -> Config {
    Config {
        budget: Duration::from_millis(200),
        stability_window: Duration::from_millis(10),
        sample_interval: Duration::from_millis(2),
    }
}

#[test]
fn parses_status_epoch_pid_person_key_and_budget_exceeded() {
    let ok = json!({
        "pid": 1234,
        "personKey": true,
        "supervisor": { "state": "running", "owner": { "pid": 1234, "epoch": 7 } }
    });
    assert_eq!(
        parse_status(&ok),
        Sample {
            pid: Some(1234),
            epoch: Some(7),
            person_key: true,
            budget_exceeded: false,
            enroll_unavailable: false,
        }
    );

    let exceeded = json!({
        "pid": 1235,
        "personKey": false,
        "supervisor": { "state": "restart-budget-exceeded", "owner": { "pid": 1235, "epoch": 442 } }
    });
    let parsed = parse_status(&exceeded);
    assert!(parsed.budget_exceeded);
    assert!(!parsed.person_key);
    assert_eq!(parsed.epoch, Some(442));
}

#[test]
fn healthy_try_reports_stable_epoch_and_enroll_ok() {
    let sample = ProbeResult::Sample(Sample {
        pid: Some(500),
        epoch: Some(12),
        person_key: true,
        budget_exceeded: false,
        enroll_unavailable: false,
    });
    let probe = SequenceProbe::new(vec![sample.clone(), sample.clone(), sample]);
    let report = verify(&probe, fast_config()).unwrap();
    assert!(report.ok);
    assert_eq!(report.epoch, Some(12));
    assert_eq!(report.pid, Some(500));
    assert!(report.enroll_ok);
    assert_eq!(report.restarts, 0);
    assert!(report.human_line().contains("epoch 12 stable, enroll ok"));
}

#[test]
fn looping_daemon_epoch_triggers_auto_undo_and_reports_why() {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("cmux NIGHTLY.app");
    let bin = app.join(live::BIN);
    fs::create_dir_all(&bin).unwrap();
    fs::write(bin.join("cmux"), OLD_CMUX).unwrap();

    let new_src = dir.path().join("new-cmux");
    fs::write(&new_src, NEW_CMUX).unwrap();
    let store = Store { root: dir.path().join("state") };
    let daemon = FakeDaemon::new(bin.join("cmux"));
    let mut phases = Phases::default();

    let applied = apply_with_helper(
        &app,
        &[Change { file: "cmux".to_owned(), to: Some((new_src, sha(NEW_CMUX))), expect: None }],
        &Prepared::Untouched("none".to_owned()),
        &store,
        &daemon,
        &mut phases,
    )
    .unwrap();
    assert_eq!(fs::read(bin.join("cmux")).unwrap(), NEW_CMUX);

    // Daemon restarts repeatedly (epoch 10 -> 11 -> 12): health fails and auto-undoes back to OLD_CMUX.
    let looping_probe = SequenceProbe::new(vec![
        ProbeResult::Sample(Sample {
            pid: Some(201),
            epoch: Some(10),
            person_key: false,
            budget_exceeded: false,
            enroll_unavailable: false,
        }),
        ProbeResult::Sample(Sample {
            pid: Some(202),
            epoch: Some(11),
            person_key: false,
            budget_exceeded: false,
            enroll_unavailable: false,
        }),
        ProbeResult::Sample(Sample {
            pid: Some(203),
            epoch: Some(12),
            person_key: false,
            budget_exceeded: false,
            enroll_unavailable: false,
        }),
    ]);

    let err = check_or_auto_undo(
        &app,
        applied,
        &store,
        &daemon,
        Some(&looping_probe),
        fast_config(),
        &mut phases,
    )
    .unwrap_err();
    assert!(err.contains("daemon restart loop detected"), "{err}");
    assert!(err.contains("epoch moved 10 -> 12"), "{err}");
    assert!(err.contains("auto-undid"), "{err}");
    assert_eq!(fs::read(bin.join("cmux")).unwrap(), OLD_CMUX);
    assert_eq!(daemon.terminated.get(), 2, "one handoff for apply + one for auto-undo");
}

#[test]
fn enroll_unavailable_triggers_auto_undo_and_reports_why() {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("cmux NIGHTLY.app");
    let bin = app.join(live::BIN);
    fs::create_dir_all(&bin).unwrap();
    fs::write(bin.join("cmux"), OLD_CMUX).unwrap();

    let new_src = dir.path().join("new-cmux");
    fs::write(&new_src, NEW_CMUX).unwrap();
    let store = Store { root: dir.path().join("state") };
    let daemon = FakeDaemon::new(bin.join("cmux"));
    let mut phases = Phases::default();

    let applied = apply_with_helper(
        &app,
        &[Change { file: "cmux".to_owned(), to: Some((new_src, sha(NEW_CMUX))), expect: None }],
        &Prepared::Untouched("none".to_owned()),
        &store,
        &daemon,
        &mut phases,
    )
    .unwrap();

    let enroll_probe = SequenceProbe::new(vec![ProbeResult::Sample(Sample {
        pid: Some(301),
        epoch: Some(42),
        person_key: false,
        budget_exceeded: false,
        enroll_unavailable: true,
    })]);

    let err = check_or_auto_undo(
        &app,
        applied,
        &store,
        &daemon,
        Some(&enroll_probe),
        fast_config(),
        &mut phases,
    )
    .unwrap_err();
    assert!(err.contains("person.enroll_unavailable"), "{err}");
    assert!(err.contains("auto-undid"), "{err}");
    assert_eq!(fs::read(bin.join("cmux")).unwrap(), OLD_CMUX);
}

#[test]
fn daemon_log_enroll_unavailable_after_offset_triggers_failure_while_earlier_lines_are_ignored() {
    use std::io::Write as _;
    use std::time::{Duration, UNIX_EPOCH};

    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("daemon.log");
    fs::write(&log, "2020-01-01T00:00:00.000000Z  WARN person.enroll_unavailable\n").unwrap();

    // Probe created after the old log line ignores pre-existing bytes; sample() does not flag it.
    let probe = super::AcpmuxProbe::new(dir.path().join("missing.sock"), Some(dir.path()));
    assert!(matches!(probe.sample(), ProbeResult::Unavailable(_)));

    // Appending a new person.enroll_unavailable after the try starts causes AcpmuxProbe::sample()
    // itself to return an enrollment failure.
    let mut file = fs::OpenOptions::new().append(true).open(&log).unwrap();
    writeln!(file, "pid 999: person.enroll_unavailable").unwrap();
    assert!(matches!(
        probe.sample(),
        ProbeResult::Sample(Sample { enroll_unavailable: true, .. })
    ));

    // A probe started without `home` (with socket in a separate directory) discovers `daemon.log`
    // from `_acpmux/status` and preserves the start boundary so historical lines are ignored while
    // entries written while the first status call is in flight are still caught by sample().
    let sock_dir = tempfile::tempdir().unwrap();
    let late_home = tempfile::tempdir().unwrap();
    let late_log = late_home.path().join("daemon.log");
    fs::write(&late_log, "2020-01-01T00:00:00.000000Z  WARN person.enroll_unavailable\n").unwrap();

    let t0 = UNIX_EPOCH + Duration::from_secs(1_765_000_000);
    let status = json!({
        "pid": 1000,
        "personKey": true,
        "home": late_home.path().to_string_lossy(),
        "supervisor": { "owner": { "epoch": 1, "pid": 1000 } }
    });
    let clean_late = super::AcpmuxProbe::new_at(sock_dir.path().join("missing.sock"), None, t0);
    assert!(matches!(
        clean_late.sample_with(|| Ok(status.clone())),
        ProbeResult::Sample(Sample { enroll_unavailable: false, person_key: true, .. })
    ));

    // Write an enrollment failure at/after `t0` before the first status response arrives.
    let inflight_late = super::AcpmuxProbe::new_at(sock_dir.path().join("missing.sock"), None, t0);
    let mut late_file = fs::OpenOptions::new().append(true).open(&late_log).unwrap();
    writeln!(
        late_file,
        "{}  WARN person.enroll_unavailable",
        super::format_utc_timestamp(t0 + Duration::from_secs(1))
    )
    .unwrap();
    assert!(matches!(
        inflight_late.sample_with(|| Ok(status)),
        ProbeResult::Sample(Sample { enroll_unavailable: true, .. })
    ));
}
