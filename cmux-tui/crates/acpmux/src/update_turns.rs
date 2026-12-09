//! Turns cut by a restart for an update (hq RFD 0224 "Graceful hand-off: no lost turn or
//! message"; hq findings 2026-11-29-version-skew-30d, class RD). A Cloud machine's updater counts
//! the turns its flip cut (`cmux-host` `updater::turns_lost_in`, the census's
//! `update_turns_lost`). A Mac app relaunch, a Linux package upgrade, a launchd executable swap, an
//! `acpmux host self-update` and `nightly-update` restart this daemon through other paths, and
//! none of them counted: 2026-11-24 lost Leo's live work, and an update installed by hand
//! (Restart to Update) still reads as `no report`.
//!
//! So the daemon counts it itself, whatever asked it to restart:
//!
//! 1. A stop that is a restart (a client's restart or handover request, an update's swap, a
//!    service manager's SIGTERM) writes the sessions mid-turn right then, by id, with its build
//!    and cause, to [`PENDING`] ([`note_at_stop`]).
//! 2. The next daemon, once its agent hosts are adopted and the unadopted settled, reads it back
//!    and asks each of those sessions where it stands ([`settle`]): one still running, waiting,
//!    `ready` (its turn ended under the new daemon) or closed by its person was handed over; one
//!    gone or with no live agent (`idle`: none was adopted; `disconnected`: it died) was cut.
//!    The same rule as the Cloud updater's.
//! 3. The result goes to [`FILE`]: the last restart, the last ten, and totals since the file
//!    began. `_acpmux/status` serves it as `updateTurns`, beside `updateInventory`, so the
//!    census, NOW and the app read one number per host for every surface.

use serde_json::{Value, json};
use std::path::{Path, PathBuf};

pub const SCHEMA: &str = "acpmux-update-turns/v1";
/// The counted restarts, under the acpmux home.
pub const FILE: &str = "update-turns.json";
/// The sessions mid-turn at a restart, written by the daemon that stops, read once by the next.
pub const PENDING: &str = "update-turns.pending.json";
/// Recent restarts kept in [`FILE`].
const RECENT: usize = 10;
/// Most session ids a pending note or a result names; counts go on past it.
const NAMED: usize = 64;

/// A session as the restart rules read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Row {
    pub id: String,
    pub name: String,
    /// The list's status word (`SessionStatus::as_str`).
    pub status: &'static str,
    /// A turn runs, its harness runs one of its own, or a permission waits.
    pub mid_turn: bool,
}

/// The sessions a restart would cut if nothing carried them: mid-turn or in a running or waiting
/// status. Closed sessions never are.
pub fn mid_turn(rows: &[Row]) -> Vec<&Row> {
    rows.iter()
        .filter(|r| r.status != "closed")
        .filter(|r| r.mid_turn || matches!(r.status, "running" | "waiting"))
        .collect()
}

/// Whether a session mid-turn at the restart was handed over, from its row in the new daemon
/// (None: the new daemon has no such session).
pub fn kept(row: Option<&Row>) -> bool {
    row.is_some_and(|r| !matches!(r.status, "idle" | "disconnected"))
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// The pending note for a restart of build `from` named `cause`, with `rows` as they are now.
pub fn pending(from: &str, cause: &str, rows: &[Row], at_ms: u64) -> Value {
    let busy = mid_turn(rows);
    let named: Vec<Value> =
        busy.iter().take(NAMED).map(|r| json!({"id": r.id, "name": r.name})).collect();
    json!({
        "schema": SCHEMA,
        "atMs": at_ms,
        "from": from,
        "cause": cause,
        "turnsAtRestart": busy.len(),
        "sessions": named,
    })
}

/// The restart `note` (a [`pending`] note) as the new daemon of build `to` finds it, `rows` its
/// sessions now.
pub fn result(note: &Value, to: &str, rows: &[Row], at_ms: u64) -> Value {
    let at_restart = note.get("turnsAtRestart").and_then(Value::as_u64).unwrap_or(0);
    let named = note.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut lost = Vec::new();
    let mut kept_ids = Vec::new();
    for s in &named {
        let id = s.get("id").and_then(Value::as_str).unwrap_or_default();
        if kept(rows.iter().find(|r| r.id == id)) {
            kept_ids.push(json!(id));
        } else {
            lost.push(s.clone());
        }
    }
    // Past the named ones nothing can be checked: they count as unknown, never as kept.
    let unchecked = at_restart.saturating_sub(named.len() as u64);
    let from = note.get("from").and_then(Value::as_str).unwrap_or_default();
    json!({
        "from": from,
        "to": to,
        "buildChanged": from != to,
        "cause": note.get("cause").cloned().unwrap_or(Value::Null),
        "stoppedAtMs": note.get("atMs").cloned().unwrap_or(Value::Null),
        "servedAtMs": at_ms,
        "turnsAtRestart": at_restart,
        "turnsHandedOver": kept_ids.len() as u64,
        "turnsLost": lost.len() as u64,
        "turnsUnchecked": unchecked,
        "lost": lost,
        "kept": kept_ids,
    })
}

/// A pause shorter than this reads as no pause: the chat draws no line for it.
pub const VISIBLE_GAP_MS: u64 = 1_000;
/// The record a handed-over chat gets where its turn paused (`restart_pause`).
pub const PAUSE_KIND: &str = "restart_pause";

/// The line each chat [`result`] `last` handed over gets where its turn paused, or None when the
/// pause was too short to see ([`VISIBLE_GAP_MS`]). Leo, 2026-12-09: "can we make it as if a
/// session in progress just had an extra long tool call response or something? worst case is
/// just a graceful pause and resume." The chat draws it with its handoff divider
/// (webviews `conversation/MovedDivider.tsx`): "Updated cmux · 3 s".
pub fn pause_line(last: &Value) -> Option<Value> {
    let stopped = last.get("stoppedAtMs").and_then(Value::as_u64)?;
    let served = last.get("servedAtMs").and_then(Value::as_u64)?;
    let gap_ms = served.saturating_sub(stopped);
    if gap_ms < VISIBLE_GAP_MS {
        return None;
    }
    let update = last.get("buildChanged").and_then(Value::as_bool).unwrap_or(false);
    // To the nearest second, never 0: a 1.0 s pause reads "1 s", not "2 s".
    let secs = gap_ms.saturating_add(500).div_euclid(1_000).max(1);
    let verb = if update { "Updated" } else { "Restarted" };
    Some(json!({
        "text": format!("{verb} cmux · {secs} s"),
        "cause": if update { "update" } else { "restart" },
        "gapMs": gap_ms,
        "from": last.get("from").cloned().unwrap_or(Value::Null),
        "to": last.get("to").cloned().unwrap_or(Value::Null),
        "why": last.get("cause").cloned().unwrap_or(Value::Null),
    }))
}

/// The sessions [`result`] `last` handed over, by id.
pub fn kept_ids(last: &Value) -> Vec<String> {
    last.get("kept")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect()
}

/// [`FILE`]'s record after `previous` with `last` counted.
pub fn next(previous: &Value, last: Value) -> Value {
    let mut recent: Vec<Value> =
        previous.get("recent").and_then(Value::as_array).cloned().unwrap_or_default();
    recent.push(last.clone());
    let cut = recent.len().saturating_sub(RECENT);
    recent.drain(..cut);
    let total = |k: &str| {
        previous.pointer(&format!("/totals/{k}")).and_then(Value::as_u64).unwrap_or(0)
            + last.get(k).and_then(Value::as_u64).unwrap_or(0)
    };
    let restarts = previous.pointer("/totals/restarts").and_then(Value::as_u64).unwrap_or(0) + 1;
    json!({
        "schema": SCHEMA,
        "last": last,
        "recent": recent,
        "totals": {
            "restarts": restarts,
            "turnsAtRestart": total("turnsAtRestart"),
            "turnsHandedOver": total("turnsHandedOver"),
            "turnsLost": total("turnsLost"),
        },
    })
}

fn busy_at(note: &Value) -> Option<u64> {
    note.get("turnsAtRestart").and_then(Value::as_u64).filter(|n| *n > 0)
}

fn read_schema(path: &Path) -> Option<Value> {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .filter(|v| v.get("schema").and_then(Value::as_str) == Some(SCHEMA))
}

pub fn path_in(home: &Path) -> PathBuf {
    home.join(FILE)
}

/// The counted restarts in `home`, or null when none was counted here.
pub fn read_in(home: &Path) -> Value {
    read_schema(&path_in(home)).unwrap_or(Value::Null)
}

/// At a restart's stop: note the sessions mid-turn. Best effort: a note that cannot be written
/// leaves the restart uncounted, never held.
pub fn note_at_stop(home: &Path, from: &str, cause: &str, rows: &[Row]) {
    let note = pending(from, cause, rows, now_ms());
    let body = serde_json::to_vec(&note).unwrap_or_default();
    if let Err(e) = crate::home_fs::write_durable(home.join(PENDING), body) {
        tracing::warn!("noting the turns at the restart: {e}");
    } else if let Some(n) = busy_at(&note) {
        tracing::warn!(
            "restart ({cause}): {n} session(s) mid-turn; the next daemon counts what it kept"
        );
    }
}

/// At the next start, once its agents are adopted: count the noted restart, if any, and remove
/// the note. Returns the counted restart.
pub fn settle(home: &Path, to: &str, rows: &[Row]) -> Option<Value> {
    let pending_path = home.join(PENDING);
    let note = read_schema(&pending_path)?;
    let last = result(&note, to, rows, now_ms());
    let record = next(&read_in(home), last.clone());
    let body = serde_json::to_vec_pretty(&record).unwrap_or_default();
    match crate::home_fs::write_durable(path_in(home), body) {
        Ok(()) => {
            let _ = crate::home_fs::remove_file(&pending_path);
        }
        Err(e) => tracing::warn!("recording the turns the restart kept: {e}"),
    }
    let lost = last.get("turnsLost").and_then(Value::as_u64).unwrap_or(0);
    let handed = last.get("turnsHandedOver").and_then(Value::as_u64).unwrap_or(0);
    let names = last.get("lost").map(Value::to_string).unwrap_or_default();
    // Past the named sessions nothing was checked: "kept every turn" is said only of a restart
    // whose every turn was checked (tools reading this line count such a restart as cutting none).
    let unchecked = last.get("turnsUnchecked").and_then(Value::as_u64).unwrap_or(0);
    if lost > 0 {
        tracing::warn!("the restart before this start cut {lost} turn(s): {names}");
    } else if unchecked > 0 {
        tracing::warn!(
            "the restart before this start kept the {handed} turn(s) it checked; {unchecked} more were not checked"
        );
    } else {
        tracing::info!("the restart before this start kept every turn ({handed} handed over)");
    }
    Some(last)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "update_turns_tests.rs"]
mod update_turns_tests;
