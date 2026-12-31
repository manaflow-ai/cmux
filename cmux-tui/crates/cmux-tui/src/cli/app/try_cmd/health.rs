//! Post-try health verification (within 60 s): confirms the app's `acpmux` daemon settles on a
//! stable epoch and completes person enrollment (`personKey: true`, no `person.enroll_unavailable`).
//! If the daemon loops or enrollment fails, the try is automatically undone and the reason reported.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use super::live::{Applied, Change, Daemon, Phases, Store};
use super::{apply_with_helper, helper};

/// Hard upper bound for post-try health verification (within a minute).
pub(super) const HEALTH_BUDGET: Duration = Duration::from_secs(60);
/// How long an already-enrolled daemon must stay on the same epoch/pid to be considered stable.
pub(super) const STABILITY_WINDOW: Duration = Duration::from_secs(15); // timeout: steady-epoch observation window inside the 60s health budget
/// Interval between consecutive `_acpmux/status` probes.
pub(super) const SAMPLE_INTERVAL: Duration = Duration::from_secs(3);
/// Per-RPC deadline for one `_acpmux/status` probe.
const PROBE_RPC_DEADLINE: Duration = Duration::from_secs(5); // timeout: per-sample status poll inside the 60s health budget
/// Number of epoch/pid advances after the first post-swap observation that proves a restart loop.
const LOOP_ADVANCES: usize = 2;

/// One snapshot of the app's `acpmux` daemon health.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Sample {
    pub pid: Option<i32>,
    pub epoch: Option<u64>,
    pub person_key: bool,
    pub budget_exceeded: bool,
    pub enroll_unavailable: bool,
}

/// Result of one probe tick.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum ProbeResult {
    Sample(Sample),
    Unavailable(String),
}

/// Verdict returned by [`verify`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct HealthReport {
    pub ok: bool,
    pub epoch: Option<u64>,
    pub pid: Option<i32>,
    pub enroll_ok: bool,
    pub samples: usize,
    pub restarts: usize,
    pub checked_ms: u64,
    pub reason: Option<String>,
}

impl HealthReport {
    pub(super) fn json(&self) -> Value {
        json!({
            "ok": self.ok,
            "epoch": self.epoch,
            "pid": self.pid,
            "enroll_ok": self.enroll_ok,
            "samples": self.samples,
            "restarts": self.restarts,
            "checked_s": ((self.checked_ms as f64) / 1000.0 * 100.0).round() / 100.0,
            "reason": self.reason,
        })
    }

    #[cfg(test)]
    pub(super) fn human_line(&self) -> String {
        let secs = format!("{:.1}", (self.checked_ms as f64) / 1000.0);
        if self.ok {
            let epoch = self.epoch.map_or_else(|| "unknown".to_owned(), |e| e.to_string());
            format!("health ok: daemon epoch {epoch} stable, enroll ok ({secs}s)")
        } else {
            let why = self.reason.as_deref().unwrap_or("unhealthy");
            format!("health failed ({secs}s): {why}")
        }
    }
}

/// Injectable timing & probing parameters so unit tests run instantaneously.
#[derive(Debug, Clone, Copy)]
pub(super) struct Config {
    pub budget: Duration,
    pub stability_window: Duration,
    pub sample_interval: Duration,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            budget: HEALTH_BUDGET,
            stability_window: STABILITY_WINDOW,
            sample_interval: SAMPLE_INTERVAL,
        }
    }
}

/// Probe interface for `_acpmux/status` and `daemon.log`.
pub(super) trait HealthProbe {
    fn sample(&self) -> ProbeResult;
    fn sleep(&self, dur: Duration);
}

/// Formats `time` as UTC `YYYY-MM-DDTHH:MM:SS.ffffffZ` to compare with `acpmux` tracing lines.
fn format_utc_timestamp(time: SystemTime) -> String {
    let dur = time.duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = dur.as_secs();
    let micros = dur.subsec_micros();
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{min:02}:{sec:02}.{micros:06}Z")
}

/// Extracts a leading ISO-8601 UTC timestamp token (`YYYY-MM-DDTHH:MM:SS...Z`) from a log line.
fn leading_utc_timestamp(line: &str) -> Option<&str> {
    let tok = line.split_whitespace().next()?;
    let bytes = tok.as_bytes();
    if bytes.len() >= 20
        && bytes[4] == b'-'
        && bytes[7] == b'-'
        && bytes[10] == b'T'
        && bytes[13] == b':'
        && bytes[16] == b':'
        && tok.ends_with('Z')
    {
        Some(tok)
    } else {
        None
    }
}

enum LogCursor {
    /// Exact byte offset captured before health verification started (or from a log untouched
    /// since `started_at`).
    Offset(u64),
    /// Log discovered from `_acpmux/status` after verification started: inspect entries written
    /// at/after `started_at` so failures written while the first status call was in flight are
    /// never skipped.
    Since { started_at: SystemTime, started_iso: String },
}

/// Real probe that queries `_acpmux/status` on the app's `acpmux` socket and inspects new entries
/// appended to `daemon.log` since health verification began.
pub(super) struct AcpmuxProbe {
    pub socket: PathBuf,
    started_at: SystemTime,
    started_iso: String,
    log_state: std::cell::RefCell<Option<(PathBuf, LogCursor)>>,
}

impl AcpmuxProbe {
    pub(super) fn new(socket: PathBuf, home: Option<&Path>) -> Self {
        Self::new_at(socket, home, SystemTime::now())
    }

    pub(super) fn new_at(socket: PathBuf, home: Option<&Path>, started_at: SystemTime) -> Self {
        let started_iso = format_utc_timestamp(started_at);
        let initial_path = home
            .map(|h| h.join("daemon.log"))
            .or_else(|| socket.parent().map(|p| p.join("daemon.log")).filter(|p| p.is_file()));
        let log_state = initial_path.map(|path| {
            let offset = fs::metadata(&path).ok().map_or(0, |m| m.len());
            (path, LogCursor::Offset(offset))
        });
        Self { socket, started_at, started_iso, log_state: std::cell::RefCell::new(log_state) }
    }

    fn note_status_home(&self, status: &Value) {
        let mut slot = self.log_state.borrow_mut();
        if slot.is_some() {
            return;
        }
        if let Some(home) = status.get("home").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            let path = PathBuf::from(home).join("daemon.log");
            let cursor = match fs::metadata(&path) {
                Ok(meta) if meta.modified().ok().is_some_and(|mtime| mtime < self.started_at) => {
                    LogCursor::Offset(meta.len())
                }
                _ => LogCursor::Since {
                    started_at: self.started_at,
                    started_iso: self.started_iso.clone(),
                },
            };
            *slot = Some((path, cursor));
        }
    }

    fn log_has_enroll_unavailable(&self) -> bool {
        let guard = self.log_state.borrow();
        let Some((path, cursor)) = guard.as_ref() else {
            return false;
        };
        let Ok(bytes) = fs::read(path) else {
            return false;
        };
        match cursor {
            LogCursor::Offset(offset) => {
                let start = usize::try_from(*offset).unwrap_or(0).min(bytes.len());
                String::from_utf8_lossy(&bytes[start..]).contains("person.enroll_unavailable")
            }
            LogCursor::Since { started_at, started_iso } => {
                let mtime_after = fs::metadata(path)
                    .and_then(|m| m.modified())
                    .ok()
                    .is_none_or(|m| m >= *started_at);
                let text = String::from_utf8_lossy(&bytes);
                text.lines().any(|line| {
                    if !line.contains("person.enroll_unavailable") {
                        return false;
                    }
                    match leading_utc_timestamp(line) {
                        Some(ts) => ts >= started_iso.as_str(),
                        None => mtime_after,
                    }
                })
            }
        }
    }

    fn sample_with<F>(&self, fetch_status: F) -> ProbeResult
    where
        F: FnOnce() -> Result<Value, String>,
    {
        if self.log_has_enroll_unavailable() {
            return ProbeResult::Sample(Sample {
                pid: None,
                epoch: None,
                person_key: false,
                budget_exceeded: false,
                enroll_unavailable: true,
            });
        }
        match fetch_status() {
            Ok(status) => {
                self.note_status_home(&status);
                let mut sample = parse_status(&status);
                if self.log_has_enroll_unavailable() {
                    sample.enroll_unavailable = true;
                }
                ProbeResult::Sample(sample)
            }
            Err(error) => ProbeResult::Unavailable(error),
        }
    }
}

impl HealthProbe for AcpmuxProbe {
    fn sample(&self) -> ProbeResult {
        self.sample_with(|| query_acpmux_status(&self.socket, PROBE_RPC_DEADLINE))
    }

    fn sleep(&self, dur: Duration) {
        std::thread::sleep(dur);
    }
}

/// Parses `_acpmux/status` JSON into a [`Sample`].
pub(super) fn parse_status(status: &Value) -> Sample {
    let pid = status
        .get("pid")
        .or_else(|| status.pointer("/supervisor/owner/pid"))
        .and_then(Value::as_i64)
        .and_then(|v| i32::try_from(v).ok())
        .filter(|p| *p > 0);
    let epoch = status.pointer("/supervisor/owner/epoch").and_then(Value::as_u64);
    let person_key = status.get("personKey").and_then(Value::as_bool).unwrap_or(false);
    let budget_exceeded = status.pointer("/supervisor/state").and_then(Value::as_str)
        == Some("restart-budget-exceeded");
    Sample { pid, epoch, person_key, budget_exceeded, enroll_unavailable: false }
}

fn query_acpmux_status(socket: &Path, deadline: Duration) -> Result<Value, String> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("runtime: {e}"))?;
    runtime.block_on(async {
        tokio::time::timeout(deadline, async {
            let client = acpmux::client::Client::connect_without_caller(socket)
                .await
                .map_err(|e| format!("acpmux connect: {e:#}"))?;
            client
                .request(acpmux::rpc::method::MUX_STATUS, json!({}))
                .await
                .map_err(|e| format!("acpmux status: {e:#}"))
        })
        .await
        .map_err(|_| format!("acpmux status timed out after {}s", deadline.as_secs()))?
    })
}

/// Queries the running app on `stream` for its `acpmux` socket and home directory.
pub(super) fn probe_for_app(
    stream: Option<&mut std::os::unix::net::UnixStream>,
) -> Option<AcpmuxProbe> {
    let stream = stream?;
    let Ok(Ok(value)) =
        super::super::exchange(stream, "agent.acpmux", json!({}), Duration::from_secs(5)) // timeout: pre-swap control socket lookup before the 60s health budget
    else {
        return None;
    };
    let socket = value
        .get("socketPath")
        .or_else(|| value.get("socket_path"))
        .or_else(|| value.get("socket"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)?;
    let home =
        value.get("home").and_then(Value::as_str).filter(|s| !s.is_empty()).map(PathBuf::from);
    Some(AcpmuxProbe::new(socket, home.as_deref()))
}

/// Runs the bounded post-try health check (within `config.budget`, default 60 s).
/// Fails immediately on a restart loop or `person.enroll_unavailable`; succeeds once the daemon
/// stays on one epoch/pid with `personKey == true` across `config.stability_window`.
pub(super) fn verify(
    probe: &dyn HealthProbe,
    config: Config,
) -> Result<HealthReport, HealthReport> {
    let started = Instant::now();
    let deadline = started + config.budget;
    let mut first_epoch: Option<u64> = None;
    let mut last_epoch: Option<u64> = None;
    let mut last_pid: Option<i32> = None;
    let mut restarts: usize = 0;
    let mut samples: usize = 0;
    let mut stable_since: Option<Instant> = None;
    let mut last_unavailable: Option<String> = None;
    let mut saw_unkeyed = false;

    loop {
        samples += 1;
        match probe.sample() {
            ProbeResult::Sample(sample) => {
                if sample.enroll_unavailable {
                    return Err(HealthReport {
                        ok: false,
                        epoch: sample.epoch.or(last_epoch),
                        pid: sample.pid.or(last_pid),
                        enroll_ok: false,
                        samples,
                        restarts,
                        checked_ms: started.elapsed().as_millis() as u64,
                        reason: Some(
                            "person enrollment failed (person.enroll_unavailable)".to_owned(),
                        ),
                    });
                }
                if sample.budget_exceeded {
                    return Err(HealthReport {
                        ok: false,
                        epoch: sample.epoch.or(last_epoch),
                        pid: sample.pid.or(last_pid),
                        enroll_ok: sample.person_key,
                        samples,
                        restarts,
                        checked_ms: started.elapsed().as_millis() as u64,
                        reason: Some(
                            "daemon restart loop detected (restart-budget-exceeded)".to_owned(),
                        ),
                    });
                }
                let identity_changed = match (last_epoch, sample.epoch) {
                    (Some(prev), Some(curr)) => curr != prev,
                    _ => match (last_pid, sample.pid) {
                        (Some(prev), Some(curr)) => curr != prev,
                        _ => false,
                    },
                };
                if first_epoch.is_none() {
                    first_epoch = sample.epoch;
                }
                if identity_changed {
                    restarts += 1;
                    stable_since = None;
                }
                if sample.epoch.is_some() {
                    last_epoch = sample.epoch;
                }
                if sample.pid.is_some() {
                    last_pid = sample.pid;
                }
                if restarts >= LOOP_ADVANCES {
                    let span = match (first_epoch, last_epoch) {
                        (Some(a), Some(b)) => format!("epoch moved {a} -> {b}"),
                        _ => format!("{restarts} daemon restarts"),
                    };
                    return Err(HealthReport {
                        ok: false,
                        epoch: last_epoch,
                        pid: last_pid,
                        enroll_ok: sample.person_key,
                        samples,
                        restarts,
                        checked_ms: started.elapsed().as_millis() as u64,
                        reason: Some(format!(
                            "daemon restart loop detected ({span} within {}s)",
                            started.elapsed().as_secs().max(1)
                        )),
                    });
                }
                if sample.person_key {
                    let anchor = *stable_since.get_or_insert_with(Instant::now);
                    if anchor.elapsed() >= config.stability_window {
                        return Ok(HealthReport {
                            ok: true,
                            epoch: last_epoch,
                            pid: last_pid,
                            enroll_ok: true,
                            samples,
                            restarts,
                            checked_ms: started.elapsed().as_millis() as u64,
                            reason: None,
                        });
                    }
                } else {
                    saw_unkeyed = true;
                    stable_since = None;
                }
            }
            ProbeResult::Unavailable(error) => {
                last_unavailable = Some(error);
                stable_since = None;
            }
        }

        if Instant::now() >= deadline {
            let reason = if restarts > 0 {
                format!(
                    "daemon did not stabilize ({restarts} restart(s) in {}s)",
                    config.budget.as_secs()
                )
            } else if saw_unkeyed {
                format!(
                    "person enrollment did not succeed (personKey stayed false for {}s)",
                    config.budget.as_secs()
                )
            } else {
                format!(
                    "agent daemon did not become healthy within {}s ({})",
                    config.budget.as_secs(),
                    last_unavailable.as_deref().unwrap_or("unreachable")
                )
            };
            return Err(HealthReport {
                ok: false,
                epoch: last_epoch,
                pid: last_pid,
                enroll_ok: false,
                samples,
                restarts,
                checked_ms: started.elapsed().as_millis() as u64,
                reason: Some(reason),
            });
        }
        probe.sleep(config.sample_interval.min(deadline.saturating_duration_since(Instant::now())));
    }
}

/// Builds rollback [`Change`]s directly from an [`Applied`] swap's `prior` map.
fn rollback_changes(applied: &Applied) -> Result<Vec<Change>, String> {
    applied
        .prior
        .iter()
        .map(|(file, was)| {
            let to = match was {
                Value::Null => None,
                value => {
                    let copy = value.get("copy").and_then(Value::as_str).ok_or("no backup copy")?;
                    let sha =
                        value.get("sha256").and_then(Value::as_str).ok_or("no backup sha256")?;
                    Some((PathBuf::from(copy), sha.to_owned()))
                }
            };
            Ok(Change { file: file.clone(), to, expect: None })
        })
        .collect()
}

/// Runs post-try health verification after a live swap; if health fails, automatically undoes the
/// swap back to the previous binaries/helper and returns an error explaining why.
pub(super) fn check_or_auto_undo(
    app: &Path,
    applied: Applied,
    store: &Store,
    daemon: &dyn Daemon,
    probe: Option<&dyn HealthProbe>,
    config: Config,
    phases: &mut Phases,
) -> Result<(Applied, Option<HealthReport>), String> {
    if !applied.changed {
        return Ok((applied, None));
    }
    let Some(probe) = probe else {
        return Ok((applied, None));
    };
    let t = Instant::now();
    let verdict = verify(probe, config);
    phases.add("health", t);
    match verdict {
        Ok(report) => Ok((applied, Some(report))),
        Err(report) => {
            let why = report.reason.unwrap_or_else(|| "daemon unhealthy".to_owned());
            let changes = rollback_changes(&applied)?;
            let helper_undo = applied
                .helper_undo
                .as_ref()
                .map(|undo| {
                    let synth = json!({ "undo": { helper::KEY: undo } });
                    super::undo_helper(&synth)
                })
                .unwrap_or_else(|| helper::Prepared::Untouched("no helper changed".to_owned()));
            match apply_with_helper(app, &changes, &helper_undo, store, daemon, phases) {
                Ok(_) => Err(format!(
                    "try failed health check ({why}); auto-undid back to previous files"
                )),
                Err(undo_err) => Err(format!(
                    "try failed health check ({why}); auto-undo also failed: {undo_err}"
                )),
            }
        }
    }
}

/// Convenience wrapper used by `run_try` on `Plan::Live`: verifies health within 60 s, records
/// the health summary in `receipt["health"]`, or auto-undoes on failure.
#[allow(clippy::too_many_arguments)]
pub(super) fn finish_live(
    app: &Path,
    result: Result<Applied, String>,
    store: &Store,
    daemon: &dyn Daemon,
    probe: Option<&AcpmuxProbe>,
    phases: &mut Phases,
    receipt: &mut Value,
) -> Result<Applied, String> {
    let applied = result?;
    let probe = probe.map(|p| p as &dyn HealthProbe);
    let (applied, report) =
        check_or_auto_undo(app, applied, store, daemon, probe, Config::default(), phases)?;
    if let Some(report) = report {
        super::set(receipt, "health", report.json());
    }
    Ok(applied)
}

/// One human summary line for `receipt["health"]`, if present.
pub(super) fn human_line(receipt: &Value) -> Option<String> {
    let h = receipt.get("health")?;
    let secs = h.get("checked_s").and_then(Value::as_f64).unwrap_or(0.0);
    if h.get("ok").and_then(Value::as_bool) == Some(true) {
        let epoch = h
            .get("epoch")
            .and_then(Value::as_u64)
            .map_or_else(|| "unknown".to_owned(), |e| e.to_string());
        Some(format!("health ok: daemon epoch {epoch} stable, enroll ok ({secs:.1}s)"))
    } else {
        let why = h.get("reason").and_then(Value::as_str).unwrap_or("unhealthy");
        Some(format!("health failed ({secs:.1}s): {why}"))
    }
}

#[cfg(test)]
#[path = "health_tests.rs"]
mod tests;
