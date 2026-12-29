//! Small local filesystem helpers extracted from `store.rs`.

use std::io::Read;
use std::path::Path;

use anyhow::Result;

#[cfg(unix)]
use super::{SyncFailed, log_sync};
#[cfg(all(any(test, feature = "test-support"), unix))]
use super::sync_model;

/// `path`'s bytes, read in the held home (`None` when it is missing or unreadable).
pub(super) fn held_file_bytes(path: &Path) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    crate::home_fs::private_state_file(path).ok()?.read_to_end(&mut bytes).ok()?;
    Some(bytes)
}

/// Sync a directory entry after a file or subdirectory was created or replaced.
#[cfg(unix)]
pub(super) fn sync_directory(path: &Path) -> Result<()> {
    #[cfg(any(test, feature = "test-support"))]
    if log_sync::fail_dir_sync(path) {
        return Err(SyncFailed(std::io::Error::other("a failed folder sync (a test)")).into());
    }
    // The folder the held home has at `path` (`home_fs`), the one a rename through it changed.
    let dir = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    log_sync::sync_full(&dir).map_err(SyncFailed)?;
    #[cfg(any(test, feature = "test-support"))]
    sync_model::folder_synced(path);
    Ok(())
}

#[cfg(not(unix))]
pub(super) fn sync_directory(_path: &Path) -> Result<()> {
    Ok(())
}

pub(super) fn is_zero(v: &u64) -> bool {
    *v == 0
}
