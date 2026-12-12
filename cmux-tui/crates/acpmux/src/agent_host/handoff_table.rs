//! The agent hosts a daemon hands to the next one (`hosts-handoff.json` in the home).
//!
//! Leo, 2026-12-08: "we know what processes we own, we know what should happen after." A daemon
//! that stops with its hosts still running writes their session ids here, beside a stamp of
//! `hosts/` itself (its inode and mtime, which change whenever a record or lock is added or
//! removed). The next daemon's start reads that table once and reads only those hosts' records,
//! instead of listing `hosts/` once for the store load and again for adoption
//! (`hub/store_load.rs`, `hub/hosts.rs` `adopt_agent_hosts`). It still checks each host's lock:
//! the table says which hosts to look at, never that one lives.
//!
//! The table is taken (read and removed) by the first start that reads it. It is not used, and
//! the start lists `hosts/` as before, when it is missing, unreadable, of another version, or its
//! stamp no longer matches `hosts/`: something was added or removed since it was written (a
//! host that ended, a daemon of an older build that started in between).
//!
//! Each chat still starts on its own (cmuxterm-hq `docs/design/acpmux-per-chat-startup.md`): the
//! table only replaces the listing that finds the chats with a host, not any chat's own steps.

use super::{HostRecord, Path, PathBuf, Result, UnreadableRecord};
use serde::{Deserialize, Serialize};

const VERSION: u32 = 1;
const FILE: &str = "hosts-handoff.json";

/// Where this home's table is.
pub(crate) fn table_path() -> PathBuf {
    crate::config::home().join(FILE)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Stamp {
    ino: u64,
    mtime_s: i64,
    mtime_ns: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Table {
    v: u32,
    stamp: Stamp,
    sessions: Vec<String>,
}

#[cfg(unix)]
fn stamp(dir: &Path) -> Option<Stamp> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::symlink_metadata(dir).ok()?;
    m.is_dir().then(|| Stamp { ino: m.ino(), mtime_s: m.mtime(), mtime_ns: m.mtime_nsec() })
}

#[cfg(not(unix))]
fn stamp(_dir: &Path) -> Option<Stamp> {
    None
}

/// Writes the table of `dir`'s hosts: every session with a record there, live or not, so the
/// next start still ends a dead host's leftovers as its listing would. Nothing is written when
/// `dir` cannot be stamped; a stale table from before is removed either way.
pub(crate) fn write(
    dir: &Path,
    path: &Path,
    sessions: impl IntoIterator<Item = String>,
) -> Result<()> {
    clear(path)?;
    let Some(stamp) = stamp(dir) else { return Ok(()) };
    let mut sessions: Vec<String> = sessions.into_iter().collect();
    sessions.sort();
    sessions.dedup();
    let table = Table { v: VERSION, stamp, sessions };
    crate::config::write_atomic(path, &serde_json::to_vec(&table)?)
}

/// Removes the table at `path`, when a stop could not read its hosts: the next start lists them.
pub(crate) fn clear(path: &Path) -> Result<()> {
    match crate::home_fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
        _ => Ok(()),
    }
}

/// Takes the table at `path`: the session ids it lists when it still describes `dir`, else
/// None (the caller lists `dir`). The file is removed in both cases: it describes one handoff.
pub(crate) fn take(dir: &Path, path: &Path) -> Option<Vec<String>> {
    let bytes = std::fs::read(path).ok()?;
    let _ = crate::home_fs::remove_file(path);
    let table: Table = serde_json::from_slice(&bytes).ok()?;
    if table.v != VERSION || stamp(dir).as_ref() != Some(&table.stamp) {
        tracing::info!(
            "agent hosts: the handed table no longer matches the hosts folder; listing it"
        );
        return None;
    }
    let valid = |id: &String| Path::new(id).file_name() == Some(std::ffi::OsStr::new(id));
    table.sessions.iter().all(valid).then_some(table.sessions)
}

/// The records of `sessions` in `dir`, as [`super::load_records`] returns them for a folder that
/// holds just those, read one by one with no listing.
pub(crate) fn load_listed(
    dir: &Path,
    sessions: &[String],
) -> Result<(Vec<(PathBuf, HostRecord)>, Vec<UnreadableRecord>)> {
    let mut good = Vec::new();
    let mut bad = Vec::new();
    for id in sessions {
        match super::load_record(dir, id)? {
            Some(Ok(record)) => good.push((super::record_path(dir, id), record)),
            Some(Err(record)) => bad.push(record),
            None => {}
        }
    }
    good.sort_by(|a, b| a.0.cmp(&b.0));
    bad.sort_by(|a, b| a.path.cmp(&b.path));
    Ok((good, bad))
}

#[cfg(test)]
#[path = "handoff_table_tests.rs"]
mod tests;
