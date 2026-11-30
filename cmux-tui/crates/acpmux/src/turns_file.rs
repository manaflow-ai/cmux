//! The daemon's turn count as a file (RFD 0133, AutoSize): `$ACPMUX_HOME/turns.json`, one line,
//! `{"localTurns":N,"at":MS}`. cmux Cloud's server sizes a Cloud machine from `acpmux host load`
//! (`host_load.rs`), and a turn running there is what lets a machine claimed a minute ago grow
//! (cmux-platform `CloudGrow.ts`). That count came only from `daemon status`, an RPC that does not
//! answer in time on a pegged 2-vCPU machine: production read-back 46217896376 (2026-11-29) had
//! every slow run wait out the 120 s unread-turn bound. A file needs no answer: `host load` reads
//! it first, and the platform's probe `cat`s it when `host load` itself is cut.
//!
//! The daemon writes it when the count changes and at least every [`HEARTBEAT`] (`hub/turns_file.rs`),
//! on the disk writer's thread ([`write_later`]), renamed into place so a reader never sees half a
//! file. A file older than [`FRESH`] is no answer: its daemon stopped or stalls, and the reader
//! falls back to asking the daemon, as before.
//!
//! The write is not synced (`config::write_atomic_unsynced`). The file is a heartbeat the daemon
//! rebuilds from its live sessions within a second, and a crash that loses it leaves a stale file
//! the reader already treats as no answer. A synced write was a file sync, a rename and a directory
//! sync 720 times an hour, which on macOS is `F_FULLFSYNC` each time. Leo, 2026-11-18: "i guess
//! idle gpu is def also relevant... disk growth too i feel like".

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

/// How often the daemon rewrites an unchanged count.
pub const HEARTBEAT: Duration = Duration::from_secs(5);
/// How old a file may be and still be the count.
pub const FRESH: Duration = Duration::from_secs(15);
/// How far ahead of the reader's clock a file may say it was written (a clock step).
const AHEAD: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Turns {
    pub local_turns: u64,
    /// Milliseconds since the epoch.
    pub at: u64,
}

/// `$ACPMUX_HOME/turns.json`.
pub fn path() -> PathBuf {
    crate::config::home().join("turns.json")
}

/// The file's bytes for `turns` at `at`.
pub fn encode(local_turns: u64, at: u64) -> Vec<u8> {
    let mut v = serde_json::to_vec(&Turns { local_turns, at }).unwrap_or_default();
    v.push(b'\n');
    v
}

/// The count `bytes` holds, when it was written within [`FRESH`] of `now`.
pub fn fresh(bytes: &[u8], now: u64) -> Option<u64> {
    let t: Turns = serde_json::from_slice(bytes).ok()?;
    let old = now.saturating_sub(t.at) > FRESH.as_millis() as u64;
    let ahead = t.at.saturating_sub(now) > AHEAD.as_millis() as u64;
    (!old && !ahead).then_some(t.local_turns)
}

/// The newest bytes per file still waiting for the disk writer.
static PENDING: Mutex<BTreeMap<PathBuf, Vec<u8>>> = Mutex::new(BTreeMap::new());

/// Writes `bytes` to `path` on the disk writer's thread, whole or not at all and with no sync
/// (module docs). Newer bytes for the same path replace older ones still waiting; the caller never
/// waits on the disk.
pub(crate) fn write_later(path: PathBuf, bytes: Vec<u8>) {
    let key = format!("turns-file:{}", path.display());
    PENDING.lock().unwrap_or_else(|e| e.into_inner()).insert(path.clone(), bytes);
    crate::disk_writer::run_later(&key, move || {
        let bytes = PENDING.lock().unwrap_or_else(|e| e.into_inner()).remove(&path);
        let Some(bytes) = bytes else { return };
        if let Err(e) = crate::config::write_atomic_unsynced(&path, &bytes) {
            tracing::warn!("turns file: could not write {}: {e:#}", path.display());
        }
    });
}

/// The count the running daemon last wrote, when fresh.
pub fn read_fresh() -> Option<u64> {
    fresh(&std::fs::read(path()).ok()?, crate::store::now_ms())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "turns_file_tests.rs"]
mod tests;
