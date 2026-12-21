//! The agent chats of the shared app daemon session (feedback restored-chats-dead, 2026-12-21).
//!
//! The release app (`com.cmuxterm.app`) keeps the names it had before per-build isolation: its app daemon runs the
//! session `cmux-app` in cmux-tui's default root (`Application Support/cmux-tui/sessions`, `BuildIdentity::app_session`
//! and `daemon_state_dir`). An untagged NIGHTLY, RC or staging app that adopted the old shared session
//! (`legacy-session-adopted`, CmuxNext `LegacyChannelSession`) runs that same session. Its acpmux home is per build
//! (`BuildIdentity::acpmux_home`): NIGHTLY's `~/.acpmux`, `~/.acpmux/builds/<key>` for the others. So one workspace
//! store, with its agent chat tabs, is shared by builds whose chats live in different homes. A person who used an RC
//! or NIGHTLY on that session and then took the 2.0.0 update got every workspace back with chat tabs bound to
//! sessions the release home never held: the tabs showed nothing and said nothing.
//!
//! At launch (`cmux __adopt-build-homes`, before the app starts its acpmux daemon), a build that runs the shared
//! session reads that session's launch snapshot, takes the acpmux session of each chat tab of this Mac (`host`
//! `install:<id>`, or none; never a Chief's or another Mac's), and copies every one its own home lacks from the home
//! of another build that ran the session (the shared `~/.acpmux`, `builds/com.cmuxterm.app[.rc|.staging]`). A
//! session folder holds its whole chat (`session.json`, `events/`, `blobs/`, `cold.zst`), so the copy is the chat.
//!
//! - Copied, never moved: the other build keeps its chats unchanged (no data loss; the Chief adoption copies
//!   too). Files are APFS clones, databases copied consistently ([`super::copy`]).
//! - A source home whose daemon is not running first gets its event journal written into its chat folders (the
//!   replay its own daemon makes at its next start), so the copy has every acknowledged change. A running source is
//!   copied as its folders are (its daemon keeps the journal).
//! - Never into a home whose daemon runs: the app stops it (`daemon shutdown --keep-agents`), the CLI defers.
//! - A session already in this home is never replaced. A chat no home holds stays unknown: its tab shows
//!   "session not found" (the app's part).
//! - Each copy is appended to `shared-session-adoptions.json` in this home ({id, from, at, by}).
//!
//! Every launch checks again: the session is shared, so another build can bind new tabs later. A launch with
//! nothing to copy reads one snapshot and stats a folder per chat tab.

use std::collections::BTreeSet;
use std::fs::File;
use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, NIGHTLY_BUNDLE_ID};
use cmux_daemon_launch_core::legacy;
use serde_json::Value;

use super::{Outcome, Steps};

/// The record of every copy, in the adopting home.
pub(crate) const RECORD: &str = "shared-session-adoptions.json";
/// The longest session id taken from a snapshot.
const MAX_ID: usize = 128;

/// Whether `build` runs the shared `cmux-app` session in the default root: a build that keeps the old names
/// (`BuildIdentity::app_session` `cmux-app`, no state directory of its own: the release build), or an untagged
/// NIGHTLY, RC or staging build once it adopted that session (its marker beside its state directory).
pub(crate) fn applies(build: &BuildIdentity, user_home: &Path) -> bool {
    let shared_names = build.app_session().as_deref() == Some(legacy::SESSION)
        && build.daemon_state_dir(Path::new("/")).is_none();
    shared_names
        || [
            build.legacy_session_marker(user_home),
            build.legacy_session_marker_before_move(user_home),
        ]
        .into_iter()
        .flatten()
        .any(|marker| marker.exists())
}

/// The acpmux homes of the other builds that run, or ran, the shared session: the shared `~/.acpmux` (NIGHTLY's, and
/// every build's before per-build isolation) and each `~/.acpmux/builds/<key>` whose build runs it ([`applies`]:
/// the release build, a channel build that adopted it). `own` is left out.
pub(crate) fn source_homes(user_home: &Path, own: &Path) -> Vec<PathBuf> {
    let shared = BuildIdentity::new(Some(NIGHTLY_BUNDLE_ID), None).acpmux_home(user_home);
    let mut homes: Vec<PathBuf> = Vec::new();
    if shared != own {
        homes.push(shared.clone());
    }
    let mut builds: Vec<PathBuf> = std::fs::read_dir(shared.join("builds"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let key = entry.file_name().to_string_lossy().into_owned();
            let build = BuildIdentity::new(Some(&key), None);
            let home = build.acpmux_home(user_home);
            (build.key() == key
                && home == entry.path()
                && home != own
                && applies(&build, user_home))
            .then_some(home)
        })
        .collect();
    builds.sort();
    homes.extend(builds);
    homes
}

/// The shared session's launch snapshot: the newest `cmux-app-<id>/launch-snapshot.json` in the default root.
pub(crate) fn snapshot(user_home: &Path) -> Option<PathBuf> {
    let root =
        user_home.join("Library").join("Application Support").join("cmux-tui").join("sessions");
    legacy::find_snapshot(legacy::SESSION, &root.to_string_lossy()).map(PathBuf::from)
}

/// The acpmux sessions of this Mac's chat tabs in a launch snapshot's bytes, in order: every `agent_session`
/// object with a `session` id whose `host` is absent or `install:<id>`. An id that is no plain path component is
/// left out.
pub(crate) fn chat_sessions(bytes: &[u8]) -> Vec<String> {
    let Ok(value) = serde_json::from_slice::<Value>(bytes) else { return Vec::new() };
    let mut found = Vec::new();
    let mut seen = BTreeSet::new();
    let mut pending = vec![&value];
    while let Some(next) = pending.pop() {
        match next {
            Value::Object(map) => {
                if let Some(id) = map.get("agent_session").and_then(local_session)
                    && seen.insert(id.to_owned())
                {
                    found.push(id.to_owned());
                }
                pending.extend(map.values().rev());
            }
            Value::Array(items) => pending.extend(items.iter().rev()),
            _ => {}
        }
    }
    found
}

fn local_session(binding: &Value) -> Option<&str> {
    let host = binding.get("host");
    let local = match host {
        None | Some(Value::Null) => true,
        Some(Value::String(host)) => host.starts_with("install:"),
        Some(_) => false,
    };
    let id = binding.get("session")?.as_str()?;
    (local && is_session_id(id)).then_some(id)
}

/// A session id that names one folder below `sessions/`: `[A-Za-z0-9._-]`, not led by `.`.
pub(crate) fn is_session_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID
        && !id.starts_with('.')
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn has_session(home: &Path, id: &str) -> bool {
    home.join("sessions").join(id).join("session.json").is_file()
}

/// The source home that holds `id`, the one whose `session.json` changed last when several do.
fn holder(sources: &[PathBuf], id: &str) -> Option<PathBuf> {
    sources
        .iter()
        .filter(|home| has_session(home, id))
        .max_by_key(|home| {
            std::fs::metadata(home.join("sessions").join(id).join("session.json"))
                .and_then(|m| m.modified())
                .ok()
        })
        .cloned()
}

/// What one launch did, beside its [`Outcome`].
#[derive(Debug, Default)]
pub(crate) struct Report {
    /// `(id, from home)` of each copy.
    pub copied: Vec<(String, PathBuf)>,
    /// Chat tabs' sessions no home holds.
    pub unknown: Vec<String>,
}

/// Copies the chats of the shared session's tabs that `home` (this build's acpmux home) lacks. `exe` is this binary
/// (it stops this home's running daemon); the CLI passes none and defers instead.
pub(crate) fn adopt(
    user_home: &Path,
    home: &Path,
    exe: Option<&Path>,
    by: &str,
) -> (Outcome, Report) {
    let mut report = Report::default();
    let Some(snapshot) = snapshot(user_home) else { return (Outcome::Nothing, report) };
    let bytes = match std::fs::metadata(&snapshot) {
        Ok(meta) if meta.len() <= legacy::SNAPSHOT_MAX_BYTES => {
            std::fs::read(&snapshot).unwrap_or_default()
        }
        _ => return (Outcome::Nothing, report),
    };
    let missing: Vec<String> =
        chat_sessions(&bytes).into_iter().filter(|id| !has_session(home, id)).collect();
    if missing.is_empty() {
        return (Outcome::Nothing, report);
    }
    let sources = source_homes(user_home, home);
    let mut wanted: Vec<(String, PathBuf)> = Vec::new();
    for id in missing {
        match holder(&sources, &id) {
            Some(from) => wanted.push((id, from)),
            None => report.unknown.push(id),
        }
    }
    if wanted.is_empty() {
        return (Outcome::Nothing, report);
    }
    let mut steps = Steps::new("chats");
    steps.step(format!(
        "{} chat tab(s) of the shared session {} name sessions {} lacks; copying them from the homes that hold them",
        wanted.len(),
        legacy::SESSION,
        home.display()
    ));
    let outcome = copy_locked(home, wanted, exe, by, &mut steps, &mut report);
    if let Outcome::Deferred(why) = &outcome {
        steps.step(format!("deferred to a later launch: {why}"));
    }
    (outcome, report)
}

fn copy_locked(
    home: &Path,
    wanted: Vec<(String, PathBuf)>,
    exe: Option<&Path>,
    by: &str,
    steps: &mut Steps,
    report: &mut Report,
) -> Outcome {
    if let Err(error) = std::fs::create_dir_all(home.join("sessions")) {
        return Outcome::Deferred(format!("create {}: {error}", home.join("sessions").display()));
    }
    let key = home.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let lock_dir = home.parent().map(Path::to_path_buf).unwrap_or_else(|| home.to_path_buf());
    // One adoption of this home at a time (the app's and a CLI's), the lock the NEXT adoption takes too.
    let _adopting = match super::wait_lock(&lock_dir.join(format!(".adopt-{key}.lock"))) {
        Ok(Some(lock)) => lock,
        Ok(None) => return Outcome::Deferred("another adoption of this home runs".into()),
        Err(error) => return Outcome::Deferred(format!("adoption lock: {error}")),
    };
    // This home's daemon lists its chats once, at start: never copy under a running one.
    let _own = match super::acpmux::quiesce(home, exe, steps) {
        Ok(locks) => locks,
        Err(why) => return Outcome::Deferred(why),
    };
    let mut sources: Vec<PathBuf> = wanted.iter().map(|(_, from)| from.clone()).collect();
    sources.dedup();
    let mut held: Vec<File> = Vec::new();
    for source in sources.iter().filter(|s| s.as_path() != home) {
        held.extend(catch_up_if_idle(source, steps));
    }
    let (_, at) = super::now_stamps();
    let mut entries = Vec::new();
    for (id, from) in wanted {
        let target = home.join("sessions").join(&id);
        if std::fs::symlink_metadata(&target).is_ok() {
            steps.step(format!("session {id} is in this home now: kept as it is"));
            continue;
        }
        let partial =
            home.join("sessions").join(format!(".adopting-{id}-{}", super::random_hex(4)));
        let source = from.join("sessions").join(&id);
        let copied = super::copy::clone_tree(&source, &partial, &|_| false)
            .and_then(|_| std::fs::rename(&partial, &target));
        match copied {
            Ok(()) => {
                steps.step(format!("copied session {id} from {}", from.display()));
                entries.push(serde_json::json!({"id": id, "from": from, "at": at, "by": by}));
                report.copied.push((id, from));
            }
            Err(error) => {
                let _ = std::fs::remove_dir_all(&partial);
                steps.step(format!("session {id} not copied from {}: {error}", from.display()));
            }
        }
    }
    drop(held);
    if !entries.is_empty() {
        let path = home.join(RECORD);
        let mut record: Value = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .filter(Value::is_object)
            .unwrap_or_else(|| serde_json::json!({"sessions": []}));
        if !record.get("sessions").is_some_and(Value::is_array) {
            record["sessions"] = Value::Array(Vec::new());
        }
        if let Some(list) = record.get_mut("sessions").and_then(Value::as_array_mut) {
            list.extend(entries);
        }
        if let Err(error) = super::write_record(&path, &record) {
            steps.step(format!("record not written: {error}"));
        }
    }
    if report.copied.is_empty() {
        return Outcome::Deferred("no session could be copied".into());
    }
    Outcome::Adopted("copy")
}

/// Holds the daemon lock of `source` when no daemon runs there and writes its event journal into its chat folders
/// (the replay its own daemon makes at start). A running source is read as it is; a home no daemon ever ran in
/// (no `daemon.lock`) is not written at all.
fn catch_up_if_idle(source: &Path, steps: &mut Steps) -> Option<File> {
    let lock = source.join("daemon.lock");
    if super::held(&lock) {
        steps.step(format!(
            "the acpmux daemon of {} runs: its chat folders are copied as they are",
            source.display()
        ));
        return None;
    }
    // No lock file: no daemon ever ran there, so it has no journal to write (and nothing is created in it).
    let file = std::fs::OpenOptions::new().write(true).open(&lock).ok()?;
    if file.try_lock().is_err() {
        return None;
    }
    if let Err(error) =
        acpmux::store::catch_up_journal(&acpmux::config::StoreConfig::default(), source)
    {
        steps.step(format!(
            "the event journal of {} did not replay ({error:#}): copied as it is",
            source.display()
        ));
    }
    Some(file)
}

#[cfg(test)]
#[path = "shared_session_tests.rs"]
mod tests;
