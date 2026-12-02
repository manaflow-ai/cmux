//! What a projection leaves on this Mac, said by name (Leo, 2026-12-01, on the move: nothing is
//! dropped silently). A projected folder is listed by the copy's rules ([`super::local`]), so
//! the same paths stay here as a copy leaves: a name Linux cannot hold (a newline or a tab in
//! it), a link out of the folder or to nothing, a linked worktree's `.git` file, secrets, heavy
//! and ignored folders. The copy's answer named them (`skipped_files`); the projected one named
//! none. Now:
//!
//! - the folder server's ready answer carries `left_behind`: `{"total", "counts": {kind: N},
//!   "files": [{"path", "kind", "why"}], "whole"}` (the first [`super::skips::LISTED`] named, the
//!   counts cover the rest). `whole` is false when only the head was listed so far: the whole
//!   folder is listed behind it;
//! - the list of the whole folder is kept beside the projection's record
//!   (`<name>.left.json`), so `cmux link project sync-status` says it per chat and Bring Back's
//!   answer ends with it (`left_behind`).

use serde_json::{Value, json};

use super::skips::Skips;

/// What a listing left out, as `left_behind` carries it (`whole` is added by [`stamp`] and
/// [`keep`]): its named `skips`, and the `unnamed` ones counted into them.
pub(super) fn of(skips: &mut Skips, unnamed: u64) -> Value {
    skips.unnamed(unnamed);
    let (files, counts) = skips.json();
    json!({"total": skips.total(), "counts": counts, "files": files})
}

fn with_whole(left: &Value, whole: bool) -> Value {
    let mut left = left.clone();
    if let Some(fields) = left.as_object_mut() {
        fields.insert("whole".into(), json!(whole));
    }
    left
}

/// Puts `left` on the folder server's ready `answer` (`data.left_behind`).
pub(super) fn stamp(answer: &mut Value, left: &Value, whole: bool) {
    if let Some(data) = answer.get_mut("data").and_then(Value::as_object_mut) {
        data.insert("left_behind".into(), with_whole(left, whole));
    }
}

fn path_of(name: &str) -> Option<std::path::PathBuf> {
    let dir = cmux_tui_core::platform::workspace_state_dir()?;
    Some(dir.join("link-sync").join("projections").join(format!("{name}.left.json")))
}

/// Keeps the whole folder's `left` beside projection `name`'s record. Best effort: a list that
/// cannot be kept is said on stderr, and the answers that read it say nothing was kept.
pub(super) fn keep(name: &str, left: &Value) {
    let written =
        path_of(name).ok_or_else(|| std::io::Error::other("no state folder")).and_then(|path| {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(path, with_whole(left, true).to_string())
        });
    if let Err(error) = written {
        eprintln!("cmux link project: cannot keep what was left on this Mac: {error}");
    }
}

/// What projection `name` left on this Mac, as [`keep`] wrote it; null when none was kept (the
/// whole folder is not listed yet, or the projection is from before this list).
pub(super) fn kept(name: &str) -> Value {
    path_of(name)
        .and_then(|path| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or(Value::Null)
}

/// How many paths the `{"name", "left"}` entries of a chat count in all.
pub(super) fn total(left_behind: &[Value]) -> u64 {
    left_behind
        .iter()
        .filter_map(|entry| entry.pointer("/left/total").and_then(Value::as_u64))
        .sum()
}

#[cfg(test)]
#[path = "project_left_tests.rs"]
mod tests;
