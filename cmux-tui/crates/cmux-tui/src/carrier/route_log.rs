//! The carrier's own connect log: every route line, appended to
//! `<workspace state dir>/carrier/connect.log` as well as stderr.
//!
//! Whoever spawns `cmux carrier dial` may keep its stderr in a file it
//! empties when it relaunches the child (the app's `ChildProcess` empties its
//! `stderrLog` at each launch). This file is the dial's alone: it is only
//! ever appended to, never truncated in place. A line that would take it past
//! [`MAX_BYTES`] (about 40 000 connects) first moves it to `connect.log.1`
//! (replacing the one before) and starts a new file, so a reader whose offset
//! is past the new file's size reads it from the start. Before, the file
//! stopped growing at the cap and every later line went to stderr only: a
//! fleet Mac that ran the failover probe hourly filled it, and its rows lost
//! every route line (cmuxterm-hq probe cloud-carrier-ssh-failover, 2026-11-29
//! 06:01Z on build 4621784168701, whose 05:22Z row had 10).

use std::fs::{DirBuilder, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

/// The size a line may not take the file past: it moves to [`previous`] first.
pub(super) const MAX_BYTES: u64 = 4 * 1024 * 1024;

/// `<carrier state root>/carrier/connect.log` ([`super::state_root`]; `CMUX_TUI_STATE_DIR` overrides
/// the state dir), or None with no state dir.
pub(super) fn default_path() -> Option<PathBuf> {
    path_in(super::state_root::state_root())
}

/// [`default_path`] under the state root `root`.
pub(super) fn path_in(root: Option<PathBuf>) -> Option<PathBuf> {
    root.map(|dir| dir.join("carrier").join("connect.log"))
}

/// Where a full connect log moves: `connect.log.1` beside it.
pub(super) fn previous(path: &Path) -> PathBuf {
    let mut name = path.file_name().unwrap_or_default().to_os_string();
    name.push(".1");
    path.with_file_name(name)
}

/// Appends `line` to `path`: folder 0700, file 0600, never through a symlink.
/// A line that would take it past [`MAX_BYTES`] moves it to [`previous`] first
/// (a symlink at `path` is never moved). A failure is dropped: stderr still has
/// the line.
pub(super) fn append(path: &Path, line: &str) {
    if let Some(folder) = path.parent() {
        let _ = DirBuilder::new().recursive(true).mode(0o700).create(folder);
    }
    let full = std::fs::symlink_metadata(path).is_ok_and(|m| {
        m.file_type().is_file() && m.len().saturating_add(line.len() as u64) > MAX_BYTES
    });
    if full {
        let _ = std::fs::rename(path, previous(path));
    }
    let Ok(mut file) = OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)
    else {
        return;
    };
    if file.metadata().is_ok_and(|m| m.len().saturating_add(line.len() as u64) <= MAX_BYTES) {
        let _ = file.write_all(line.as_bytes());
    }
}
