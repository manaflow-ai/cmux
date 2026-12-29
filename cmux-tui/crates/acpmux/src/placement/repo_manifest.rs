//! Repository placement hints from `.cmux/setup.json` (`cmux.setup/v1`).
//!
//! A repository may declare an optional `placement` (or legacy `execution`) block in
//! `.cmux/setup.json` to steer Auto chat placement (`_acpmux/place_chat`) even when the local
//! machine is idle:
//!
//! ```json
//! {
//!   "schema": "cmux.setup/v1",
//!   "version": 1,
//!   "steps": [],
//!   "placement": {
//!     "prefer": "devbox",
//!     "localGitFetchRestricted": true
//!   }
//! }
//! ```
//!
//! Parsing and discovery always fail open: missing files, malformed JSON, unknown fields,
//! symlinks, oversized manifests, or unreadable paths yield `None` so placement falls back to the
//! daemon's default budget rules.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs::File;
use std::io::Read as _;
use std::path::Path;

/// Repo-relative folder holding cmux repository manifests.
pub const SETUP_REL_DIR: &str = ".cmux";
/// Setup manifest file name under [`SETUP_REL_DIR`].
pub const SETUP_FILE_NAME: &str = "setup.json";
/// Maximum ancestor directories walked from `cwd` toward the repository root.
pub const MAX_WALK_DEPTH: usize = 32;
/// Maximum manifest size read from disk (64 KiB).
pub const MAX_MANIFEST_BYTES: u64 = 64 * 1024;

/// Portable execution preference declared in `.cmux/setup.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PlacementPreference {
    /// Prefer keeping chats on the local machine.
    Local,
    /// Prefer any healthy remote target (devbox peer first, else Cloud).
    Remote,
    /// Prefer a connected healthy remote devbox/peer.
    Devbox,
    /// Prefer cmux Cloud.
    Cloud,
}

impl PlacementPreference {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Remote => "remote",
            Self::Devbox => "devbox",
            Self::Cloud => "cloud",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "local" => Some(Self::Local),
            "remote" => Some(Self::Remote),
            "devbox" => Some(Self::Devbox),
            "cloud" => Some(Self::Cloud),
            _ => None,
        }
    }
}

/// Actionable placement hint parsed from a repository's `.cmux/setup.json`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RepoPlacementHint {
    pub prefer: Option<PlacementPreference>,
    pub local_git_fetch_restricted: bool,
}

impl RepoPlacementHint {
    /// Whether the manifest declared no actionable placement steering.
    pub fn is_empty(&self) -> bool {
        self.prefer.is_none() && !self.local_git_fetch_restricted
    }

    /// Whether the hint prefers executing off the local machine.
    pub fn prefers_remote(&self) -> bool {
        match self.prefer {
            Some(PlacementPreference::Local) => false,
            Some(
                PlacementPreference::Remote
                | PlacementPreference::Devbox
                | PlacementPreference::Cloud,
            ) => true,
            None => self.local_git_fetch_restricted,
        }
    }
}

/// Parse a `.cmux/setup.json` document into a [`RepoPlacementHint`].
///
/// Unknown top-level keys, unknown placement keys, and unknown `prefer` values are ignored for
/// forward compatibility. Malformed JSON or wrong-typed blocks fail open (`None`).
pub fn parse_hint(text: &str) -> Option<RepoPlacementHint> {
    let root: Value = serde_json::from_str(text).ok()?;
    let root_obj = root.as_object()?;
    let block = match root_obj.get("placement") {
        Some(v) => v.as_object()?,
        None => root_obj.get("execution").and_then(Value::as_object)?,
    };
    let prefer = block.get("prefer").and_then(Value::as_str).and_then(PlacementPreference::parse);
    let local_git_fetch_restricted =
        block.get("localGitFetchRestricted").and_then(Value::as_bool) == Some(true);
    let hint = RepoPlacementHint { prefer, local_git_fetch_restricted };
    (!hint.is_empty()).then_some(hint)
}

/// Walk up from `cwd` (bounded by [`MAX_WALK_DEPTH`], git root, and `$HOME`) to find and parse a
/// repository's `.cmux/setup.json` placement hint. Fails open (`None`) on any error or policy
/// violation (relative path, symlinked `.cmux` or `setup.json`, oversized file, malformed JSON).
pub fn load_for_cwd(cwd: &Path) -> Option<RepoPlacementHint> {
    load_for_cwd_with_home(cwd, dirs::home_dir().as_deref())
}

pub(crate) fn load_for_cwd_with_home(cwd: &Path, home: Option<&Path>) -> Option<RepoPlacementHint> {
    if !cwd.is_absolute() {
        return None;
    }
    let start = std::fs::canonicalize(cwd).ok()?;
    if !start.is_dir() {
        return None;
    }
    let home_canon = home.and_then(|h| std::fs::canonicalize(h).ok());
    let mut dir = start.as_path();

    for _ in 0..MAX_WALK_DEPTH {
        if home.is_some_and(|h| dir == h) || home_canon.as_deref().is_some_and(|hc| dir == hc) {
            break;
        }
        if let Some(found) = read_manifest_in_dir(dir) {
            return found;
        }
        // Stop at the git repository or worktree root so nested repos never inherit an unrelated
        // parent folder's `.cmux/setup.json`.
        if std::fs::symlink_metadata(dir.join(".git")).is_ok() {
            break;
        }
        let Some(parent) = dir.parent() else {
            break;
        };
        if parent == dir {
            break;
        }
        dir = parent;
    }
    None
}

/// Look for `.cmux/setup.json` directly inside `dir`.
///
/// Returns `None` when no `.cmux/setup.json` exists in `dir` (caller may continue walking up),
/// `Some(Some(hint))` when a valid hint was parsed, and `Some(None)` when `.cmux` or
/// `.cmux/setup.json` was present but rejected or carried no hint (caller stops walking).
fn read_manifest_in_dir(dir: &Path) -> Option<Option<RepoPlacementHint>> {
    let cmux_dir = dir.join(SETUP_REL_DIR);
    let cmux_meta = std::fs::symlink_metadata(&cmux_dir).ok()?;
    if cmux_meta.file_type().is_symlink() {
        return Some(None);
    }
    if !cmux_meta.file_type().is_dir() {
        return None;
    }
    let setup_path = cmux_dir.join(SETUP_FILE_NAME);
    let file_meta = std::fs::symlink_metadata(&setup_path).ok()?;
    if file_meta.file_type().is_symlink() || !file_meta.file_type().is_file() {
        return Some(None);
    }
    if file_meta.len() > MAX_MANIFEST_BYTES {
        return Some(None);
    }
    let Ok(file) = File::open(&setup_path) else {
        return Some(None);
    };
    let mut buf = Vec::with_capacity(file_meta.len().min(MAX_MANIFEST_BYTES) as usize);
    if file.take(MAX_MANIFEST_BYTES + 1).read_to_end(&mut buf).is_err() {
        return Some(None);
    }
    if buf.len() as u64 > MAX_MANIFEST_BYTES {
        return Some(None);
    }
    let Ok(text) = std::str::from_utf8(&buf) else {
        return Some(None);
    };
    Some(parse_hint(text))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "repo_manifest_tests.rs"]
mod tests;
