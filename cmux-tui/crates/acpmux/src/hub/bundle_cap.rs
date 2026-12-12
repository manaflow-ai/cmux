//! Part of `Hub` (`transfer.rs`): the cap on the bundles folder (`<home>/bundles`).
//!
//! Leo, 2026-12-08: "could you guys also fix my disk once and for all and prevent it from
//! filling". `export` (`acpmux session export`, a move) and a fetched peer bundle each write
//! `<home>/bundles/<id>/`, and nothing removed one after its import: one Mac, 2026-12-09, kept
//! 40 of them (5.8 GiB, written 2026-10-20..11-19), every large one a chat its own store already
//! held.
//!
//! After each export and import, [`sweep`] removes a bundle (a folder holding `manifest.json`)
//! whose manifest is older than [`KEEP_HELD`] while this store holds its chat
//! (`<home>/sessions/<id>/session.json`), or older than [`KEEP_ANY`] whatever it holds. A folder
//! with no manifest (an export still writing, or not a bundle), a symlink and a file stay.

use std::path::Path;
use std::time::{Duration, SystemTime};

/// How long a bundle of a chat this store holds is kept: long enough to import it again by hand.
pub(crate) const KEEP_HELD: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// How long any bundle is kept.
pub(crate) const KEEP_ANY: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// What one [`sweep`] removed: bundles and their bytes (apparent, as `du -A`).
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Swept {
    pub(crate) removed: usize,
    pub(crate) bytes: u64,
}

/// [`sweep`] over this daemon's home, logged when it removed any.
pub(crate) fn sweep_home() {
    let home = crate::config::home();
    let swept = sweep(&home.join("bundles"), &home.join("sessions"), SystemTime::now());
    if swept.removed > 0 {
        tracing::info!(
            "bundles: removed {} past their keep ({} bytes)",
            swept.removed,
            swept.bytes
        );
    }
}

/// Removes the bundles in `bundles` past their keep at `now` (module docs); `sessions` is the
/// store's chats folder.
pub(crate) fn sweep(bundles: &Path, sessions: &Path, now: SystemTime) -> Swept {
    let mut swept = Swept::default();
    let Ok(entries) = crate::home_fs::read_dir(bundles) else {
        return swept;
    };
    for entry in entries {
        if !entry.is_dir || entry.is_symlink {
            continue;
        }
        let dir = bundles.join(&entry.name);
        let Ok(written) =
            crate::home_fs::symlink_metadata(dir.join("manifest.json")).and_then(|m| m.modified())
        else {
            continue;
        };
        let age = now.duration_since(written).unwrap_or_default();
        let held = crate::home_fs::exists_nofollow(sessions.join(&entry.name).join("session.json"));
        if age <= KEEP_ANY && !(held && age > KEEP_HELD) {
            continue;
        }
        let bytes = size_of(&dir);
        match crate::home_fs::remove_dir_all(&dir) {
            Ok(()) => {
                swept.removed += 1;
                swept.bytes += bytes;
            }
            Err(e) => tracing::warn!("bundles: {} not removed: {e}", dir.display()),
        }
    }
    swept
}

/// The bytes of the files under `dir`, symlinks not followed.
fn size_of(dir: &Path) -> u64 {
    let Ok(entries) = crate::home_fs::read_dir(dir) else {
        return 0;
    };
    entries
        .iter()
        .map(|e| {
            let path = dir.join(&e.name);
            if e.is_dir && !e.is_symlink {
                size_of(&path)
            } else {
                crate::home_fs::symlink_metadata(&path).map_or(0, |m| m.len())
            }
        })
        .sum()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "bundle_cap_tests.rs"]
mod tests;
