//! `cmux link seed promote --socket PATH LOCAL_FOLDER REMOTE_FOLDER` keeps the Cloud copy as
//! the folder's source when its source on this Mac is gone for good (RFD 0206 option 3, step 3;
//! the coordinator, 12-06: "Yes to the promoted field. It is reversible: --undo, and a later
//! record can clear it. Readers ignore unknown values.").
//!
//! It promotes only a candidate ([`rule::candidate`]): this Mac's seed record for the pair
//! exists, its local path does not, and the machine's partial note says `source_missing`. It
//! adds `promoted` to that record and deletes nothing on either side. From then on
//! `seed push --since-last` and `sync push` of that pair refuse [`sync_cli::SEED_PROMOTED`]
//! before they dial, even when a folder is back at the old path: a restored source is another
//! tree, and pushing it would write over what the chat did since.
//!
//! `--undo` (no `--socket` needed) clears `promoted`, so the next push resumes into the Cloud
//! copy as a partial folder's push does. Both are idempotent.
//!
//! Output: one JSON line, `{"ok":true,"promoted":bool,"unchanged":bool}`, exit 0; a refusal
//! `{"ok":false,"error","error_code"}`, exit 1: `seed.no_previous` (no record),
//! `seed.not_candidate` (the words say why and what to do instead), or the machine's own code.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use cmux_cloud_start_core::moves::promote::{self as rule, Candidate};
use serde_json::{Value, json};

use super::record::{self, Promoted, Record};
use super::{SeedError, pull, sync_cli};

/// The closed code of a folder that is not a candidate.
const NOT_CANDIDATE: &str = "seed.not_candidate";

/// What a promote or `--undo` does to the record.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Change {
    Set(Promoted),
    Clear,
    Unchanged,
}

/// The rule (module docs), on what the caller read: the record, whether its path exists and
/// the machine's partial note (unread for `--undo`). `now` is seconds since 1970.
pub(super) fn decide(
    kept: Option<&Record>,
    local_exists: bool,
    partial_reason: Option<&str>,
    undo: bool,
    now: u64,
) -> Result<Change, SeedError> {
    let Some(kept) = kept else {
        return Err(SeedError::new(
            "seed.no_previous",
            "this Mac never pushed this folder to that machine folder",
        ));
    };
    if undo {
        return Ok(if kept.promoted.is_some() { Change::Clear } else { Change::Unchanged });
    }
    if kept.promoted.is_some() {
        return Ok(Change::Unchanged);
    }
    let why = match rule::candidate(true, local_exists, partial_reason) {
        Candidate::Yes => {
            return Ok(Change::Set(Promoted {
                at: now,
                reason: partial_reason.unwrap_or(rule::SOURCE_MISSING).to_owned(),
            }));
        }
        Candidate::Whole => {
            "the Cloud copy is whole, so it is not promoted; bring it back with Bring Back Local"
                .to_owned()
        }
        Candidate::OtherReason => format!(
            "the Cloud copy is partial ({}), not because its source went away; start a chat \
             there so the copy resumes",
            partial_reason.unwrap_or_default()
        ),
        Candidate::SourcePresent => "the folder is still on this Mac, so it is not promoted; \
             push it with --since-last so the copy resumes"
            .to_owned(),
        Candidate::NoRecord => {
            "this Mac never pushed this folder to that machine folder".to_owned()
        }
    };
    Err(SeedError::new(NOT_CANDIDATE, why))
}

/// The paths a record of `local` may be kept under: as given, and as it resolves while it
/// exists (a push keeps it under the resolved path; a deleted folder no longer resolves).
fn keys(local: &Path) -> Vec<PathBuf> {
    let mut keys = vec![local.to_path_buf()];
    if let Ok(resolved) = std::fs::canonicalize(local)
        && resolved != local
    {
        keys.push(resolved);
    }
    keys
}

/// The first record of `local` pushed to `remote`, with the path it is kept under.
fn find(local: &Path, remote: &str) -> anyhow::Result<Option<(PathBuf, Record)>> {
    for key in keys(local) {
        if let Some(kept) = record::load(&key, remote)? {
            return Ok(Some((key, kept)));
        }
    }
    Ok(None)
}

/// Whether the person kept the Cloud copy of `local` at `remote` as the source: a push of
/// that pair refuses [`sync_cli::SEED_PROMOTED`]. A record that cannot be read is not promoted.
fn promoted(local: &Path, remote: &str) -> bool {
    keys(local).iter().any(|key| {
        record::load(key, remote).ok().flatten().is_some_and(|kept| kept.promoted.is_some())
    })
}

/// The command (module docs). `socket` is None only with `undo`.
pub(super) fn run(socket: Option<&Path>, local: &Path, remote: &str, undo: bool) -> (Value, i32) {
    match promote(socket, local, remote, undo) {
        Ok(line) => (line, 0),
        Err(error) => (error.line(), 1),
    }
}

fn promote(
    socket: Option<&Path>,
    local: &Path,
    remote: &str,
    undo: bool,
) -> Result<Value, SeedError> {
    let found =
        find(local, remote).map_err(|error| SeedError::new("sync_failed", format!("{error:#}")))?;
    let partial = match (undo, socket, &found) {
        (false, Some(socket), Some((_, kept))) if kept.promoted.is_none() => {
            pull::partial_reason(socket, remote)?
        }
        _ => None,
    };
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs());
    let change = decide(
        found.as_ref().map(|(_, kept)| kept),
        local.exists(),
        partial.as_deref(),
        undo,
        now,
    )?;
    let Some((key, mut kept)) = found else {
        return Err(SeedError::new("seed.no_previous", "no seed record"));
    };
    let unchanged = change == Change::Unchanged;
    match change {
        Change::Set(promoted) => kept.promoted = Some(promoted),
        Change::Clear => kept.promoted = None,
        Change::Unchanged => {}
    }
    if !unchanged {
        record::save(&key, remote, &kept)
            .map_err(|error| SeedError::new("sync_failed", format!("{error:#}")))?;
    }
    Ok(json!({"ok": true, "promoted": kept.promoted.is_some(), "unchanged": unchanged}))
}

/// The refusal a push of a promoted pair answers, before it dials.
pub(in crate::link) fn refusal(local: &Path, remote: &str) -> Option<anyhow::Error> {
    promoted(local, remote).then(|| sync_cli::promoted_error(local))
}

#[cfg(test)]
#[path = "promote_tests.rs"]
mod tests;
