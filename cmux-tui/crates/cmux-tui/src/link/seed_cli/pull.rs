//! `cmux link seed pull --socket PATH LOCAL REMOTE [--or-copy | --base-head SHA
//! --base-index SHA --base-work SHA]`: brings a seeded Cloud folder's changes
//! back to this Mac as a diff, never a folder copy (leo-workspace
//! `design/cloud.md`, "Getting the project onto the machine", rule 6; the
//! engine is [`sync_cli::seed_pull`]).
//!
//! The base it merges against is this Mac's [`record`] of the folder: the
//! seed the last `cmux link seed push` sent, or what the last pull brought
//! back. The three `--base-*` flags, all or none, override it. Every pull
//! that brings the folder up to the machine's state keeps the machine's
//! HEAD, INDEX and WORK as the new record, so the next pull and the next
//! `cmux link seed push --since-last` build on it.
//!
//! `--or-copy` is Bring Back Local's pull ([`bring_back`], which `cmux link
//! agent move --sync pull` runs too): a projected folder comes back from its
//! upper layer (`sync_cli::project_back`, `"mode":"projection"`); a folder with no seed to merge against
//! (no record, a record of a copy or of another machine) is pulled as `cmux
//! link sync pull` pulls a copy, a three-way merge against that copy's own
//! record. Nothing else falls back: a seed pull that fails or conflicts is
//! the answer, and a seeded folder on a machine without
//! `git-seed-export-v1` (checked in its capabilities, whatever its build) is
//! `machine_outdated`, so the app offers Update Machine.
//!
//! Output: one JSON line on stdout, the engine's `{"ok":true,"unchanged",
//! "written","deleted","bytes","bundle_bytes","fast_forwarded","staged",
//! "head","base":{"head","index","work"},"left_out","merged","conflict_files",
//! "kept_edits"}` (the working-tree paths both sides changed, as the three-tree module settled
//! them) with `"mode":"seed"`
//! (or the copy's own summary with `"mode":"copy"`), exit 0. A conflict is
//! `{"ok":false,"error","error_code":"sync_conflict","conflicts":[paths]}`
//! with nothing changed here; any other failure `{"ok":false,"error",
//! "error_code"}`: `seed.no_previous` when there is no base to merge
//! against, `sync_no_base` when this repository lacks the base's commits,
//! `machine_outdated` for a machine without `fs-v1`, or without
//! `git-seed-export-v1` for a seeded folder, `seed.partial_folder` for a
//! folder whose copy ended short (RFD 0206: it comes back once a chat there
//! resumes the copy, or, when its source on this Mac is gone for good, into a new
//! folder with `cmux link seed fetch --adopt`, which the refusal names). Both exit 1.

use std::path::Path;

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use cmux_cloud_start_core::moves::promote::{self, Candidate};

use super::record::{self, Kept, Record};
use super::{SeedError, machine_gate, sync_cli};
use sync_cli::{Back, SeedBase, SeedPulled};

/// What a pull merges against.
pub(super) enum Base {
    /// The `--base-*` flags.
    Given(SeedBase),
    /// This Mac's record; none is `seed.no_previous`.
    Record,
    /// This Mac's record; none (or a machine without the export) pulls the
    /// copy ([`bring_back`]).
    RecordOrCopy,
}

/// The CLI's pull (module docs): its line and exit code.
pub(super) fn run(socket: &Path, local: &Path, remote: &str, base: Base) -> (Value, i32) {
    let projected = || sync_cli::project_back::recorded(socket, local, remote).is_some();
    if let Some(line) = deferred(&base, projected) {
        return (line, 0);
    }
    match pull(socket, local, remote, base) {
        Back::Done(summary) => (summary, 0),
        Back::Conflict(conflicts, reasons) => {
            let mut error = format!(
                "{} changed both here and on the machine; nothing was brought back",
                conflicts.join(", ")
            );
            if !reasons.is_empty() {
                error = format!("{error} ({})", reasons.join("; "));
            }
            let line = json!({ "ok": false, "error": error, "error_code": "sync_conflict",
                               "conflicts": conflicts });
            (line, 1)
        }
        Back::Failed { code, error } => {
            (json!({ "ok": false, "error": error, "error_code": code }), 1)
        }
    }
}

/// Bring Back Local's first pass (the app's `--or-copy` pull before the chat freezes) of a
/// projected folder: nothing yet. Its edits come back once, in the frozen pass
/// ([`bring_back`], `link agent move --sync pull`), which frees the projection after they land.
/// Pulled here too, the projection was freed before the chat froze: the frozen pass found none
/// (`sync_failed`, "The folder's last changes didn't copy") and every Retry named an earlier
/// move's projection ("no projection chat-move-... here"), so the chat could not come back.
fn deferred(base: &Base, projected: impl FnOnce() -> bool) -> Option<Value> {
    (matches!(base, Base::RecordOrCopy) && projected())
        .then(|| json!({ "ok": true, "mode": "projection", "deferred": true }))
}

/// Bring Back Local's pull of `remote` into `local`: the seed's diff, or the
/// copy's pull when the folder was not seeded there (module docs).
pub(in crate::link) fn bring_back(socket: &Path, local: &Path, remote: &str) -> Back {
    pull(socket, local, remote, Base::RecordOrCopy)
}

fn pull(socket: &Path, local: &Path, remote: &str, base: Base) -> Back {
    // A projected folder (RFD 0007) comes back from its upper layer: the edits only, applied
    // against the manifest the chat started from (`sync_cli::project_back`).
    if matches!(base, Base::RecordOrCopy)
        && let Some(found) = sync_cli::project_back::recorded(socket, local, remote)
    {
        return sync_cli::project_back::bring_back(socket, &found, false);
    }
    let failed = |error: SeedError| Back::Failed { code: error.code, error: error.message };
    let identity = match machine_gate::reach(socket) {
        Ok(identity) => identity,
        Err(unreached) => return failed(SeedError::new("sync_failed", unreached.to_string())),
    };
    let fs = [cmux_tui_core::fs_ops::FS_CAPABILITY];
    if let Some(outdated) = machine_gate::outdated_identity(&identity, &fs) {
        let outdated = outdated.judged(socket);
        return failed(SeedError::new(outdated.code(), outdated.message()));
    }
    // A partial folder (RFD 0206: its copy ended short when the source went away) holds only
    // what landed; pulled back, its missing files would read as deleted over the restored
    // source here. It comes back once its copy resumes.
    // When its source is gone for good (option 3), it comes back into a new folder instead.
    match partial_reason(socket, remote) {
        Ok(None) => {}
        Ok(Some(reason)) => return failed(partial_refusal(local, remote, &reason)),
        Err(error) => return failed(error),
    }
    let or_copy = matches!(base, Base::RecordOrCopy);
    // The capability itself, whatever the machine's build (an `identify`
    // with no list serves none).
    let export = cmux_tui_core::git_seed::GIT_SEED_EXPORT_CAPABILITY;
    let exports = machine_gate::served(&identity).is_some_and(|served| served.contains(&export));
    let outdated = || {
        let build = machine_gate::build_id(&identity).map(str::to_owned);
        let outdated =
            machine_gate::Outdated { missing: vec![export.to_owned()], build, older: true }
                .judged(socket);
        SeedError::new(outdated.code(), outdated.message())
    };
    let machine = identity.get("session_id").and_then(Value::as_str).map(str::to_owned);
    let local_root = match std::fs::canonicalize(local) {
        Ok(path) => path,
        Err(error) => {
            let why = format!("cannot open {}: {error}", local.display());
            return failed(SeedError::new("sync_failed", why));
        }
    };
    let kept = record::load(&local_root, remote);
    let found = match base {
        Base::Given(base) => Ok(base),
        Base::Record | Base::RecordOrCopy => kept
            .as_ref()
            .map_err(|error| SeedError::new("seed.no_previous", format!("{error:#}")))
            .and_then(|kept| base_of(kept.as_ref(), machine.as_deref())),
    };
    let base = match route(found, exports, or_copy) {
        Route::Seed(base) => base,
        Route::Copy => return copy(socket, local, remote),
        Route::Fail(error) => return failed(error),
        Route::Outdated => return failed(outdated()),
    };
    match sync_cli::seed_pull(socket, &local_root, remote, &base) {
        Ok(SeedPulled::Done(mut summary)) => {
            let url = kept.ok().flatten().and_then(|record| record.url);
            keep(&local_root, remote, machine, url, &summary);
            summary.set("mode", json!("seed"));
            Back::Done(summary)
        }
        Ok(SeedPulled::Conflict(conflicts, reasons)) => Back::Conflict(conflicts, reasons),
        Err(error) => Back::Failed {
            code: sync_cli::seed_pull_failure_code(&error),
            error: format!("{error:#}"),
        },
    }
}

/// Why the machine folder `remote` holds only part of its files, as its partial note
/// (cmux-git `sync_barrier::partial`, beside the sync barrier) says; none when it is whole.
pub(super) fn partial_reason(socket: &Path, remote: &str) -> Result<Option<String>, SeedError> {
    let Some(marker) = super::barrier_marker(remote) else { return Ok(None) };
    let note = sync_cli::remote_read(socket, &format!("{marker}.partial"))
        .map_err(|error| SeedError::of(&error))?;
    Ok(note
        .map(|bytes| String::from_utf8_lossy(&bytes).trim().to_owned())
        .filter(|reason| !reason.is_empty()))
}

/// Bring Back Local's refusal of a partial folder (RFD 0206, settled 2026-11-29): it names
/// the next step, so the card says how the folder comes back.
///
/// - Its source is gone for good ([`promote::candidate`]: this Mac's record points at `local`,
///   which no longer exists, and the copy ended `source_missing`): no resume can fill it, so it
///   comes back into a new folder ([`promote::target`]) as Transfer to This Mac brings any Cloud
///   folder back, `cmux link seed fetch --adopt`, which marks it partial (option 3).
/// - Else a chat there resumes the copy, and then it comes back whole.
///
/// A candidate's store root is kept alive (`sync_cli::keep_root_alive`): Bring Back reading it
/// refreshes it, so the only copy outlives the 90 days while it waits to be promoted.
fn partial_refusal(local: &Path, remote: &str, reason: &str) -> SeedError {
    let kept = record::load(local, remote).ok().flatten().is_some();
    if promote::candidate(kept, local.exists(), Some(reason)) == Candidate::Yes {
        let _ = sync_cli::keep_root_alive(local, remote, sync_cli::now_secs());
    }
    SeedError::new(PARTIAL_FOLDER, partial_next_step(kept, local, remote, reason))
}

/// [`partial_refusal`]'s words, given whether this Mac keeps a record of `local`.
fn partial_next_step(kept: bool, local: &Path, remote: &str, reason: &str) -> String {
    match promote::candidate(kept, local.exists(), Some(reason)) {
        Candidate::Yes => {
            let target = promote::target(local, Path::exists);
            format!(
                "the folder on the machine is only partly copied ({reason}) and its source on \
                 this Mac is gone; nothing was brought back. Bring it back to a new folder: \
                 cmux link seed fetch --adopt '{}' '{remote}'",
                target.display()
            )
        }
        _ => format!(
            "the folder on the machine is only partly copied ({reason}); nothing was brought \
             back. Start a chat there again so the copy resumes, then bring it back"
        ),
    }
}

/// The closed code of [`partial_refusal`].
const PARTIAL_FOLDER: &str = "seed.partial_folder";

/// Which pull runs.
#[derive(Debug)]
enum Route {
    Seed(SeedBase),
    /// `cmux link sync pull`'s, for a folder that was copied.
    Copy,
    Fail(SeedError),
    /// The machine lacks `git-seed-export-v1`: `machine_outdated`, so the
    /// app offers Update Machine.
    Outdated,
}

/// The pull for the base `found`, on a machine that `exports` or not, with
/// `--or-copy` or not. Only a folder with no seed to merge against takes
/// the copy's pull: a seeded folder on a machine without the export has no
/// copy record there either (`sync_no_base`), so it asks for the update.
fn route(found: Result<SeedBase, SeedError>, exports: bool, or_copy: bool) -> Route {
    match found {
        Err(error) if or_copy && error.code == "seed.no_previous" => Route::Copy,
        Err(error) => Route::Fail(error),
        Ok(_) if !exports => Route::Outdated,
        Ok(base) => Route::Seed(base),
    }
}

/// `cmux link sync pull`'s pull of the copy, its summary marked `copy`.
fn copy(socket: &Path, local: &Path, remote: &str) -> Back {
    match sync_cli::pull_into(socket, local, remote) {
        Back::Done(mut summary) => {
            summary.set("mode", json!("copy"));
            Back::Done(summary)
        }
        other => other,
    }
}

/// The base a record gives a pull from the machine `machine`.
fn base_of(kept: Option<&Record>, machine: Option<&str>) -> Result<SeedBase, SeedError> {
    let no_previous = |why: &str| SeedError::new("seed.no_previous", why);
    let Some(kept) = kept else {
        return Err(no_previous(
            "this Mac never seeded this folder to that machine folder (or pass --base-head, \
             --base-index and --base-work)",
        ));
    };
    if let (Some(was), Some(now)) = (kept.machine.as_deref(), machine)
        && was != now
    {
        return Err(no_previous("the last seed of this folder went to another machine"));
    }
    if kept.mode == Kept::Copy {
        return Err(no_previous(
            "the last push of this folder was a copy, not a seed; bring it back with cmux link \
             sync pull",
        ));
    }
    match (&kept.head, &kept.index, &kept.work) {
        (Some(head), Some(index), Some(work)) => Ok(SeedBase {
            head: head.clone(),
            index: index.clone(),
            work: work.clone(),
            stash: kept.stash.clone(),
            stash_known: kept.stash_known,
        }),
        _ => Err(no_previous("the last seed's record is incomplete")),
    }
}

/// Keeps the machine's state, the answer's `base`, as this folder's record.
pub(super) fn keep(
    local: &Path,
    remote: &str,
    machine: Option<String>,
    url: Option<String>,
    summary: &Value,
) {
    let base = summary.get("base");
    let sha =
        |key: &str| base.and_then(|base| base.get(key)).and_then(Value::as_str).map(str::to_owned);
    let (Some(head), Some(index), Some(work)) = (sha("head"), sha("index"), sha("work")) else {
        return;
    };
    let record = Record {
        mode: Kept::Seed,
        machine,
        url,
        head: Some(head),
        index: Some(index),
        work: Some(work),
        stash: sha("stash"),
        stash_known: base.is_some_and(|base| base.get("stash").is_some()),
        // The export answered, so the machine's checkout is whole.
        filling: None,
        hop: None,
        snapshot: None,
        // A pull brings changes back; it never changes which side is the source.
        promoted: record::load(local, remote).ok().flatten().and_then(|kept| kept.promoted),
    };
    // A record that could not be kept only makes the next pull merge from
    // the older base, where what came back already matches both sides.
    let _ = record::save(local, remote, &record);
}

#[cfg(test)]
#[path = "pull_tests.rs"]
mod tests;
