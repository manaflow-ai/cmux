//! The daemon on the supervisor contract (`cmux-supervise-core`, hq
//! `docs/design/remote-cloud-durability.md` 4.1), the same one `cmux host run` keeps on a Cloud
//! machine.
//!
//! - Once it holds `daemon.lock`, before it serves, the daemon settles how the one before it
//!   ended and writes its own owner record (`daemon.owner.json`: pid, start time, pgid, boot id,
//!   epoch, argv). A client tells "the daemon still runs" from that record, never from a pid
//!   alone: after a reboot or a crash a recorded pid may be anyone's (F7, `client::closed_error`).
//! - Every stop is counted with its cause in `daemon.stops.json`, per day. A stop it makes itself
//!   writes its end first (`daemon.end.json`); a previous owner that wrote none and is gone died
//!   (a crash, a kill, a power loss), and its death goes to `daemon.deaths.jsonl` naming what it
//!   owned. Deaths and self-stops count against [`BUDGET_PER_DAY`]; meant stops and update
//!   handovers do not. Above it, `_acpmux/status` reads `restart-budget-exceeded` with the causes.
//!   The service manager (launchd `KeepAlive`, systemd `Restart=always`) still starts it: a held
//!   daemon would turn a loop into an outage of every chat on the machine, so here the budget is
//!   the alarm, and the loop is visible instead of looking like normal life.

use std::path::Path;
use std::sync::Mutex;

use cmux_supervise_core::{Files, OwnerRecord, StopCause, ends, record};
use serde_json::{Value, json};

/// Faults (deaths, self-stops) a day before the daemon reads `restart-budget-exceeded`. A daemon
/// that never crashes and never stops itself spends none (leo-workspace `daemon_stops.py` keeps
/// 0 outside installs); a few are a bad day, more is a loop.
pub(crate) const BUDGET_PER_DAY: u32 = 3;

/// This daemon's files in `home`.
pub(crate) fn files(home: &Path) -> Files {
    Files::new(home, "daemon", BUDGET_PER_DAY)
}

/// The record this daemon wrote at its start, while it runs.
static OWNER: Mutex<Option<OwnerRecord>> = Mutex::new(None);
/// Why this daemon is stopping, as the stop that won named it; the first one stays.
static STOPPING: Mutex<Option<StopCause>> = Mutex::new(None);

/// Writes under the held home only (`config::write_atomic`).
fn write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    crate::config::write_atomic(path, bytes).map_err(std::io::Error::other)
}

/// The stop's writer (`finish`): atomic (a reader never sees a partial file) but not synced, so
/// a stop never waits on the disk for its own bookkeeping. On a slow disk each synced write held
/// the stop's runtime for hundreds of ms, past the shutdown budget. The next start syncs them
/// ([`sync_records`]); a power loss before that can only lose the end mark, which the next
/// start then reads as a death: counted, never a lost chat.
fn write_unsynced(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    crate::config::write_atomic_unsynced(path, bytes).map_err(std::io::Error::other)
}

/// The previous stop's end and count (written unsynced by its `finish`) and this start's owner
/// record ([`claim`]) made durable, with their folder once for all three, on a thread of their
/// own: the start never waits on it.
fn sync_records(files: &Files) {
    let paths = [files.end.clone(), files.budget.path().to_path_buf(), files.owner.clone()];
    let spawned = std::thread::Builder::new().name("supervision-sync".into()).spawn(move || {
        for path in &paths {
            if let Ok(f) = std::fs::File::open(path) {
                let _ = f.sync_all();
            }
        }
        if let Some(dir) = paths[0].parent() {
            let _ = crate::home_fs::sync_dir(dir);
        }
    });
    if let Err(e) = spawned {
        tracing::warn!("could not sync the daemon's start and end records: {e}");
    }
}

/// This process's owner record in place of the previous one: whole for every reader at once, on
/// the disk a moment later ([`sync_records`]), so no client waits for the disk before it is
/// answered. The record tells whether a process of this boot still runs. A power loss in that
/// moment ends the process with it and leaves the earlier record, or one that cannot be read; the
/// next start then writes its own, and at most does not count this one's end.
fn claim(files: &Files) -> std::io::Result<OwnerRecord> {
    record::claim_current_with(&files.owner, &write_unsynced)
}

/// After the lock, before serving: settle the previous owner's end, then write this one's
/// record. Best effort: a daemon that cannot write it (a full disk) serves without it; a client
/// then reads its liveness as unknown and keeps it.
pub(super) fn start(home: &Path) {
    let files = files(home);
    let owned = ["daemon.log", "logs", "sessions"].map(|n| home.join(n).display().to_string());
    match ends::settle_previous(&files, &owned, &write) {
        ends::Previous::Died(death) => {
            tracing::warn!(
                pid = death.owner.pid,
                epoch = death.owner.epoch,
                "the daemon before this one died without a stop; counted ({:?})",
                files.budget.state()
            );
        }
        ends::Previous::Ended(prev, end) => {
            tracing::info!(pid = prev.pid, epoch = prev.epoch, cause = ?end.cause, "the daemon before this one stopped");
        }
        ends::Previous::None | ends::Previous::Running(_) => {}
    }
    match claim(&files) {
        Ok(owner) => *OWNER.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(owner),
        Err(e) => tracing::warn!("the daemon's owner record: {e}"),
    }
    sync_records(&files);
}

/// Name why this daemon stops; the first cause stays.
pub(crate) fn stopping(cause: StopCause) {
    let mut slot = STOPPING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    slot.get_or_insert(cause);
}

/// Whether this daemon is stopping to hand its home over to an update's successor.
pub(crate) fn handing_over() -> bool {
    matches!(
        *STOPPING.lock().unwrap_or_else(std::sync::PoisonError::into_inner),
        Some(StopCause::Update(_))
    )
}

/// Why this daemon stops, as a log line names it (`update_turns.rs` notes it with a restart).
pub(crate) fn cause_label() -> Option<String> {
    STOPPING
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .as_ref()
        .map(|c| format!("{c:?}"))
}

/// The cause of a client's `_acpmux/shutdown`: an update's or a take-over's handover, else a
/// meant stop.
pub(crate) fn shutdown_cause(reason: &str, restart: bool) -> StopCause {
    // The app's version handoff ("app: version handoff: another build (build A -> B)") stops this
    // daemon so the new build's starts: an update, whose chats' waiting retries the next daemon
    // restores. Read as a meant stop, it settled every waiting rate-limit continuation for good
    // (2026-12-02 07:47Z: 15 Antigravity chats stranded for 21 h).
    if restart
        || reason.starts_with("handover")
        || reason.contains("update")
        || reason.contains("version handoff")
    {
        StopCause::Update(reason.to_owned())
    } else {
        StopCause::Intentional(reason.to_owned())
    }
}

/// While the daemon still holds its home lock, leave restart state for the
/// next owner. An exec in place keeps the pid file and owner record so that
/// `start` can claim the next epoch under the same pid.
pub(super) fn release(home: &Path, hub: &crate::hub::Hub, handing_off: bool) {
    if !hub.ends_agents_at_shutdown() {
        #[cfg(unix)]
        crate::config::chief_builtins::handoff::leave(home, &super::socket_path());
    }
    if !handing_off {
        finish(home, super::exit_status());
        let _ = crate::home_fs::remove_file(home.join("daemon.pid"));
    }
}

/// At the end of `run`, before the process exits: write this daemon's end and count it.
pub(super) fn finish(home: &Path, exit_status: i32) {
    let Some(owner) = OWNER.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take() else {
        return;
    };
    let named = STOPPING.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
    let cause = match exit_status {
        super::EXIT_REPAIR => {
            StopCause::SelfStop("the store asked for a repair restart (74)".into())
        }
        super::stop_causes::EXIT_TASK_PANIC => {
            StopCause::SelfStop("a supervised task could not go on (70)".into())
        }
        super::stop_causes::EXIT_RUNTIME_STALL => {
            StopCause::SelfStop("the runtime ran no task past the stall exit's bound (72)".into())
        }
        #[cfg(unix)]
        super::stop_causes::EXIT_HANDOFF_FAILED => {
            StopCause::SelfStop("a restart's exec in place failed (71)".into())
        }
        _ => named.unwrap_or_else(|| StopCause::Intentional("stopped".into())),
    };
    if let Err(e) = ends::mark(&files(home), owner.epoch, cause, &write_unsynced) {
        tracing::warn!("the daemon's end: {e}");
    }
}

/// The `supervisor` block of `_acpmux/status`: this daemon's owner record, the app it follows
/// ([`owner_app`]) and today's stops.
pub(crate) fn status(home: &Path) -> Value {
    let files = files(home);
    let ledger = files.budget.today();
    let state = files.budget.state_of(&ledger);
    let owner = OWNER.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
    let recent: Vec<_> = ledger.recent.iter().rev().take(10).collect();
    json!({
        "state": if state.exceeded() { "restart-budget-exceeded" } else { "running" },
        "owner": owner,
        "ownerApp": owner_app(),
        "budget": state,
        "stopsToday": ledger.stops,
        "faultsToday": ledger.faults,
        "recent": recent,
    })
}

/// `supervisor.ownerApp`: the app launch this daemon follows (`owner_exit.rs`: the one that started
/// it, or the same app relaunched), `{pid, gone}`; null for a daemon no app started (the CLI's, a
/// service unit's). Another launch of the same app reads it to tell a daemon a newer launch
/// started, which it leaves alone, from a leftover one it may hand off (`AcpmuxPersonKey.swift`):
/// two launches that each handed off the other's daemon restarted it 267 times in 7 minutes
/// (2026-12-01, try5).
fn owner_app() -> Value {
    crate::owner_exit::current_pid()
        .map_or(Value::Null, |pid| json!({"pid": pid, "gone": crate::owner_exit::owner_gone()}))
}

#[cfg(all(test, acpmux_tests_rest))]
mod shutdown_cause_tests {
    use super::*;

    #[test]
    fn the_apps_version_handoff_is_an_update() {
        let reason =
            "app: version handoff: another build (build c56e475d9 2026-12-02 -> 1e8c3 2026-12-02)";
        assert!(matches!(shutdown_cause(reason, false), StopCause::Update(_)));
        assert!(matches!(shutdown_cause("handover: another daemon", false), StopCause::Update(_)));
        assert!(matches!(shutdown_cause("cli: acpmux shutdown", false), StopCause::Intentional(_)));
    }
}

/// The owner record in `home`, if any.
pub(crate) fn owner(home: &Path) -> Option<OwnerRecord> {
    record::load(&files(home).owner).record().cloned()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "supervision_tests.rs"]
mod tests;
