//! Snapshots of every profile's encrypted stores, taken before a migration (and on the app's request before a new
//! version's first launch, #78408's policy), in `Chromium Lifecycle/snapshots/<UTC>-before-<app version>-cr<major>`.
//!
//! - Files are APFS clones (clonefile(2)), else plain copies; folders are 0700.
//! - `snapshot.json` is written last: a folder without it is not a snapshot and is never restored from.
//! - A copy that fails removes only its own folder.
//! - Retention, as CEFStoreBackup: a snapshot stays while younger than 14 days (at most 20), and the newest 3 stay
//!   whatever their age. Only folders this crate named are removed.

use crate::stamp::{private_dir, write_atomic};
use crate::store::{SIDECARS, STORE_FILES, present_store_files, profile_dirs};
use crate::time::{folder_stamp, now_ms, parse_folder_stamp, rfc3339};
use serde::{Deserialize, Serialize};
use std::io;
use std::path::{Path, PathBuf};

/// The newest snapshots that always stay.
pub const KEEP: usize = 3;
/// A snapshot younger than this stays (up to `KEEP_AT_MOST`).
pub const KEEP_AGE_MS: i64 = 14 * 24 * 3600 * 1000;
/// At most this many snapshots stay.
pub const KEEP_AT_MOST: usize = 20;
/// The marker, written last.
pub const MARKER: &str = "snapshot.json";

/// `snapshot.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotMarker {
    pub app_version: String,
    pub chromium_major: u32,
    pub reason: String,
    pub created_at: String,
    /// `<profile>/<store file>` of every file copied.
    pub files: Vec<String>,
}

/// A finished snapshot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub path: PathBuf,
    pub name: String,
    pub files: Vec<String>,
}

#[cfg(target_os = "macos")]
fn clonefile(src: &Path, dst: &Path) -> io::Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    unsafe extern "C" {
        fn clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32)
        -> libc::c_int;
    }
    let s = CString::new(src.as_os_str().as_bytes()).map_err(io::Error::other)?;
    let d = CString::new(dst.as_os_str().as_bytes()).map_err(io::Error::other)?;
    // SAFETY: two NUL-terminated paths that live through the call. CLONE_NOFOLLOW = 1.
    if unsafe { clonefile(s.as_ptr(), d.as_ptr(), 1) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(not(target_os = "macos"))]
fn clonefile(_src: &Path, _dst: &Path) -> io::Result<()> {
    Err(io::Error::from(io::ErrorKind::Unsupported))
}

/// Clones `src` to `dst` (a file or a whole folder) on APFS, else copies it. `dst` must not exist.
pub fn clone_or_copy(src: &Path, dst: &Path) -> io::Result<()> {
    if clonefile(src, dst).is_ok() {
        return Ok(());
    }
    let meta = std::fs::symlink_metadata(src)?;
    if meta.is_dir() {
        std::fs::create_dir(dst)?;
        std::fs::set_permissions(dst, meta.permissions())?;
        for entry in std::fs::read_dir(src)? {
            let entry = entry?;
            clone_or_copy(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else if meta.file_type().is_symlink() {
        std::os::unix::fs::symlink(std::fs::read_link(src)?, dst)
    } else {
        if dst.exists() {
            return Err(io::Error::from(io::ErrorKind::AlreadyExists));
        }
        std::fs::copy(src, dst).map(|_| ())
    }
}

/// `2.0.0 (123)` -> `2.0.0__123_`: letters, digits and dots stay, as CEFStoreBackup's label.
pub fn label(version: &str) -> String {
    version.chars().map(|c| if c.is_ascii_alphanumeric() || c == '.' { c } else { '_' }).collect()
}

/// Copies every store of every profile folder of `root` into a new snapshot folder in `parent`.
/// Returns None when the root has no store file at all (a fresh root: nothing to keep).
pub fn take(
    root: &Path,
    parent: &Path,
    app_version: &str,
    chromium_major: u32,
    reason: &str,
) -> io::Result<Option<Snapshot>> {
    take_at(root, parent, app_version, chromium_major, reason, now_ms())
}

pub(crate) fn take_at(
    root: &Path,
    parent: &Path,
    app_version: &str,
    chromium_major: u32,
    reason: &str,
    now: i64,
) -> io::Result<Option<Snapshot>> {
    let mut sources = Vec::new();
    for profile in profile_dirs(root) {
        for rel in present_store_files(&root.join(&profile)) {
            sources.push(PathBuf::from(&profile).join(rel));
        }
    }
    if sources.is_empty() {
        return Ok(None);
    }
    private_dir(parent)?;
    // Two snapshots in one millisecond: the next millisecond's name.
    let mut at = now;
    let (name, target) = loop {
        let name = format!("{}-before-{}-cr{chromium_major}", folder_stamp(at), label(app_version));
        let target = parent.join(&name);
        // Not create_dir_all: a folder already there is someone else's and is never removed below.
        match std::fs::create_dir(&target) {
            Ok(()) => break (name, target),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => at = at.saturating_add(1),
            Err(e) => return Err(e),
        }
    };
    let result = (|| -> io::Result<Vec<String>> {
        crate::stamp::set_mode(&target, 0o700)?;
        let mut files = Vec::new();
        for rel in &sources {
            let dst = target.join(rel);
            if let Some(dir) = dst.parent() {
                private_dir(dir)?;
            }
            clone_or_copy(&root.join(rel), &dst)?;
            files.push(rel.to_string_lossy().into_owned());
        }
        let marker = SnapshotMarker {
            app_version: app_version.to_string(),
            chromium_major,
            reason: reason.to_string(),
            created_at: rfc3339(now),
            files: files.clone(),
        };
        write_atomic(
            &target.join(MARKER),
            &serde_json::to_vec_pretty(&marker).map_err(io::Error::other)?,
        )?;
        Ok(files)
    })();
    match result {
        Ok(files) => Ok(Some(Snapshot { path: target, name, files })),
        Err(e) => {
            let _ = std::fs::remove_dir_all(&target);
            Err(e)
        }
    }
}

/// The snapshot folder names in `parent` this crate made, newest first.
fn names(parent: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(parent)
        .map(|rd| {
            rd.filter_map(Result::ok).filter_map(|e| e.file_name().into_string().ok()).collect()
        })
        .unwrap_or_default();
    names.retain(|n| parse_folder_stamp(n).is_some());
    names.sort_by(|a, b| b.cmp(a));
    names
}

/// Reads a finished snapshot (one with its marker).
pub fn read(path: &Path) -> Option<Snapshot> {
    let bytes = std::fs::read(path.join(MARKER)).ok()?;
    let marker: SnapshotMarker = serde_json::from_slice(&bytes).ok()?;
    Some(Snapshot {
        path: path.to_path_buf(),
        name: path.file_name()?.to_string_lossy().into_owned(),
        files: marker.files,
    })
}

/// Finished snapshots in `parent`, newest first.
pub fn list(parent: &Path) -> Vec<Snapshot> {
    names(parent).into_iter().filter_map(|n| read(&parent.join(n))).collect()
}

/// The names `prune` removes from `names` (newest first) at `now`: past the newest `KEEP`, every one that is not
/// both among the newest `KEEP_AT_MOST` and younger than `KEEP_AGE_MS`.
pub fn prune_plan(names: &[String], now: i64) -> Vec<String> {
    names
        .iter()
        .enumerate()
        .filter(|(index, name)| {
            *index >= KEEP && {
                let young = *index < KEEP_AT_MOST
                    && parse_folder_stamp(name)
                        .is_some_and(|t| now.saturating_sub(t) < KEEP_AGE_MS);
                !young
            }
        })
        .map(|(_, n)| n.clone())
        .collect()
}

/// Applies the retention to `parent`. Returns the removed names.
pub fn prune(parent: &Path, now: i64) -> Vec<String> {
    let doomed = prune_plan(&names(parent), now);
    doomed.into_iter().filter(|n| std::fs::remove_dir_all(parent.join(n)).is_ok()).collect()
}

/// Removes `profile`'s cookie files from every snapshot (Clear Browsing Data's cookies for all time).
pub fn forget_cookies(parent: &Path, profile: &str) {
    for name in names(parent) {
        let dir = parent.join(&name).join(profile);
        for file in ["Cookies", "Network/Cookies", "Extension Cookies"] {
            for side in SIDECARS {
                let _ = std::fs::remove_file(dir.join(format!("{file}{side}")));
            }
        }
    }
}

/// Puts `snapshot`'s files back into `root`, replacing what is there, and removes the store files (and sidecars)
/// of the snapshotted profiles that were not in it, so a journal or WAL written since cannot replay over the
/// restored file. `only` limits it to the given `<profile>/<file>` databases (with their sidecars).
pub fn restore(
    snapshot: &Snapshot,
    root: &Path,
    only: Option<&[String]>,
) -> io::Result<Vec<String>> {
    let wanted = |rel: &str| -> bool {
        only.is_none_or(|dbs| {
            dbs.iter().any(|db| SIDECARS.iter().any(|s| format!("{db}{s}") == rel))
        })
    };
    let mut restored = Vec::new();
    let profiles: std::collections::BTreeSet<&str> =
        snapshot.files.iter().filter_map(|f| f.split('/').next()).collect();
    // Remove what was written since, for the databases being restored.
    for profile in &profiles {
        for file in STORE_FILES {
            for side in SIDECARS {
                let rel = format!("{profile}/{file}{side}");
                if wanted(&rel) && !snapshot.files.contains(&rel) {
                    match std::fs::remove_file(root.join(&rel)) {
                        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
                        _ => {}
                    }
                }
            }
        }
    }
    for rel in snapshot.files.iter().filter(|f| wanted(f)) {
        let dst = root.join(rel);
        if let Some(dir) = dst.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = dst.with_file_name(format!(
            ".{}.restore.tmp",
            dst.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
        ));
        let _ = std::fs::remove_file(&tmp);
        clone_or_copy(&snapshot.path.join(rel), &tmp)?;
        std::fs::rename(&tmp, &dst)?;
        restored.push(rel.clone());
    }
    Ok(restored)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::time::folder_stamp;

    #[test]
    fn retention_keeps_newest_three_and_young_up_to_twenty() {
        let day = 24 * 3600 * 1000;
        let now = 1_796_670_243_123;
        // 25 snapshots one day apart, newest first.
        let names: Vec<String> =
            (0..25).map(|i| format!("{}-before-x-cr159", folder_stamp(now - i * day))).collect();
        let removed = prune_plan(&names, now);
        // Ages 0..13 days are young (index < 20): kept. 14.. removed.
        assert_eq!(removed, names[14..].to_vec());
        // All old: only the newest three stay.
        let old: Vec<String> = (0..6)
            .map(|i| format!("{}-before-x-cr159", folder_stamp(now - (30 + i) * day)))
            .collect();
        assert_eq!(prune_plan(&old, now), old[3..].to_vec());
        // 25 young ones within an hour: capped at 20.
        let young: Vec<String> =
            (0..25).map(|i| format!("{}-before-x-cr159", folder_stamp(now - i * 1000))).collect();
        assert_eq!(prune_plan(&young, now), young[20..].to_vec());
    }
}
