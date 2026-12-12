//! What the last whole listing of a folder left on this Mac ([`super::fit`]), kept so the next
//! listing never walks those folders.
//!
//! A folder holding 111 checkouts walked 10 to 13 million entries and sorted them, only to keep
//! 3.6 million under a machine's manifest limit: 3 to 10 minutes of each whole listing
//! (2026-12-04). The projection cache ([`super::cache`]) answers a Send within its TTL; this makes
//! the walk on each cache miss (a later chat, a changed top folder, the composer's prewarm) walk
//! only what a machine takes.
//!
//! A hint is only a head start: a listing still past the budget leaves more ([`super::fit`]); one
//! whose hinted folders might all fit again forgets the hint; and a hint goes unused [`MOST_AGE`]
//! after the walk that made it, so the folder is walked whole and fitted afresh.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use super::fit;

/// Set to `0` to list every folder whole, never from a hint.
pub(super) const ENV: &str = "CMUX_PROJECTION_FIT_HINT";

/// A hint older than this is not used: what it says of the folders it keeps the listing from
/// walking goes stale (a checkout emptied stays on the Mac until then).
const MOST_AGE: Duration = Duration::from_secs(24 * 60 * 60);

const VERSION: u32 = 1;

/// One folder a listing left on this Mac: its path from the top, its files and links, and the
/// manifest bytes leaving it saved.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Folder {
    pub path: String,
    pub entries: u64,
    pub bytes: u64,
}

#[derive(Serialize, Deserialize)]
struct Saved {
    version: u32,
    folder: String,
    budget: u64,
    /// When the walk that chose these folders ran.
    walked_at_ms: u64,
    folders: Vec<Folder>,
}

/// Where hints live: one small JSON file per listed folder.
#[derive(Clone, Debug)]
pub(super) struct Store {
    dir: PathBuf,
}

impl Store {
    /// This Mac's store, unless [`ENV`] turned hints off.
    pub(super) fn user() -> Option<Self> {
        if matches!(std::env::var(ENV).ok().as_deref().map(str::trim), Some("0" | "false" | "off"))
        {
            return None;
        }
        super::registry::servers_dir().ok().map(|dir| Self { dir: dir.join("fit-hints") })
    }

    #[cfg(test)]
    pub(super) fn at(dir: &Path) -> Self {
        Self { dir: dir.to_path_buf() }
    }

    fn path(&self, folder: &Path) -> PathBuf {
        let mut hash = 0xcbf2_9ce4_8422_2325_u64;
        for &byte in folder.as_os_str().as_encoded_bytes() {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
        }
        self.dir.join(format!("{hash:016x}.json"))
    }

    /// The folders the last listing of `folder` under `budget` left on this Mac that may still be
    /// left: still a real folder there (not a link), never a head's ([`fit::may_leave`]).
    pub(super) fn load(&self, folder: &Path, budget: u64) -> Vec<Folder> {
        let Ok(bytes) = std::fs::read(self.path(folder)) else {
            return Vec::new();
        };
        let Ok(saved) = serde_json::from_slice::<Saved>(&bytes) else {
            return Vec::new();
        };
        let age = Duration::from_millis(now_ms().saturating_sub(saved.walked_at_ms));
        if saved.version != VERSION
            || saved.folder != folder.to_string_lossy()
            || saved.budget != budget
            || age > MOST_AGE
        {
            return Vec::new();
        }
        saved
            .folders
            .into_iter()
            .filter(|left| {
                !left.path.is_empty()
                    && left
                        .path
                        .split('/')
                        .all(|part| !part.is_empty() && part != "." && part != "..")
                    && fit::may_leave(&left.path)
                    && std::fs::symlink_metadata(folder.join(&left.path))
                        .is_ok_and(|meta| meta.is_dir())
            })
            .collect()
    }

    /// Remembers what a walk of `folder` left on this Mac; none forgets.
    pub(super) fn save(&self, folder: &Path, budget: u64, folders: &[Folder]) {
        if folders.is_empty() {
            self.forget(folder);
            return;
        }
        let saved = Saved {
            version: VERSION,
            folder: folder.to_string_lossy().into_owned(),
            budget,
            walked_at_ms: now_ms(),
            folders: folders.to_vec(),
        };
        let path = self.path(folder);
        let result = (|| -> std::io::Result<()> {
            std::fs::create_dir_all(&self.dir)?;
            let body = serde_json::to_vec(&saved).map_err(std::io::Error::other)?;
            let staged = path.with_extension(format!("json.{}", std::process::id()));
            std::fs::write(&staged, body)?;
            std::fs::rename(&staged, &path)
        })();
        if let Err(error) = result {
            eprintln!("cmux link project: what stayed on the Mac is not remembered: {error}");
        }
    }

    pub(super) fn forget(&self, folder: &Path) {
        let _ = std::fs::remove_file(self.path(folder));
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

#[cfg(test)]
#[path = "project_fit_hint_tests.rs"]
mod tests;
