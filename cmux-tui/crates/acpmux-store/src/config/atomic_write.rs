use anyhow::{Context, Result};
use std::path::Path;

use super::home_dir::refuse_lost_home;
#[cfg(any(test, feature = "test-support"))]
use super::startup_seams;

pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    // A copy of this file still waiting for the disk writer is older: it never lands after this.
    crate::disk_writer::settle(path);
    write_atomic_now(path, bytes)
}

/// [`write_atomic`] on the disk writer's thread (`disk_writer.rs`): the caller never waits on the
/// disk, and newer bytes for `path` replace older ones still waiting. A failed write is logged,
/// not returned: only for a file holding the latest state of something its next write (or a
/// rebuild) makes up for, never one a caller must know is on disk before it goes on.
pub fn write_atomic_later(path: &Path, bytes: Vec<u8>) {
    crate::disk_writer::write_later(path, bytes);
}

/// [`write_atomic`] with no wait for the disk writer: the writer's own write.
pub fn write_atomic_now(path: &Path, bytes: &[u8]) -> Result<()> {
    refuse_lost_home(path)?;
    write_atomic_synced(path, bytes)
}

/// [`write_atomic`] for a writer that checked `path` with [`refuse_lost_home`] itself before
/// preparing its folder: a second check would refuse a home replaced since the first, which the
/// writer's held folder (`home_fs`) already keeps the file out of.
pub fn write_atomic_checked(path: &Path, bytes: &[u8]) -> Result<()> {
    crate::disk_writer::settle(path);
    write_atomic_synced(path, bytes)
}

fn write_atomic_synced(path: &Path, bytes: &[u8]) -> Result<()> {
    // Sync before rename so a power loss cannot leave empty chat metadata behind.
    write_atomic_with(path, bytes, |file, tmp| {
        #[cfg(any(test, feature = "test-support"))]
        startup_seams::sync(tmp);
        // The fault harness's slow disk (`cmux-fault` `disk.rs`) slows these syncs too.
        #[cfg(debug_assertions)] // dev-nightly: debug-only test seam
        crate::store::disk_fault::sync();
        file.sync_all().with_context(|| format!("sync {}", tmp.display()))
    })?;
    // The rename itself is durable once its directory is synced.
    if let Some(dir) = path.parent() {
        #[cfg(any(test, feature = "test-support"))]
        startup_seams::sync(dir);
        let _ = crate::home_fs::sync_dir(dir);
    }
    Ok(())
}

/// Only for checked, rebuildable copies. A lost copy is rebuilt from its source.
/// The rename still keeps concurrent readers from seeing a partial write.
pub fn write_atomic_unsynced(path: &Path, bytes: &[u8]) -> Result<()> {
    refuse_lost_home(path)?;
    write_atomic_with(path, bytes, |_, _| Ok(()))
}

/// The write [`write_atomic`] and [`write_atomic_unsynced`] make once `path` is checked.
fn write_atomic_with(
    path: &Path,
    bytes: &[u8],
    sync: impl FnOnce(&std::fs::File, &Path) -> Result<()>,
) -> Result<()> {
    // One name per file and process, every write (`dead_temps`: each new name is one more
    // path fseventsd keeps); this process's writers of it take turns.
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let written = {
        let _turn = crate::dead_temps::hold(&tmp);
        let written = write_then_rename(&tmp, path, bytes, sync);
        // A failed write (a full disk) leaves no partial temporary file to hold
        // the space it ran out of.
        if written.is_err() {
            let _ = crate::home_fs::remove_file(&tmp);
        }
        written
    };
    // A writer stopped between its copy's open and its rename (a daemon stopped mid-write)
    // never removed its copy: the next write of the file does.
    crate::dead_temps::remove_beside(path);
    written
}

fn write_then_rename(
    tmp: &Path,
    path: &Path,
    bytes: &[u8],
    sync: impl FnOnce(&std::fs::File, &Path) -> Result<()>,
) -> Result<()> {
    // Owner-only from creation: these files hold tokens and session data.
    // Through the folder this daemon holds (`home_fs`): a home replaced after the check never
    // gets the file; it lands in the folder this daemon locked, wherever it is now.
    #[cfg(unix)]
    {
        use std::io::Write;
        let mut f = crate::home_fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(tmp)
            .with_context(|| format!("write {}", tmp.display()))?;
        f.write_all(bytes).with_context(|| format!("write {}", tmp.display()))?;
        sync(&f, tmp)?;
        crate::home_fs::before_rename(path);
    }
    // Windows: created with an owner-only access list (`owner_only.rs`).
    #[cfg(windows)]
    {
        use std::io::Write;
        // A file a crashed process left under a reused pid is stale.
        let mut f = match crate::owner_only::create_new(tmp) {
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                crate::home_fs::remove_file(tmp)
                    .with_context(|| format!("remove {}", tmp.display()))?;
                crate::owner_only::create_new(tmp)
            }
            other => other,
        }
        .with_context(|| format!("write {}", tmp.display()))?;
        f.write_all(bytes).with_context(|| format!("write {}", tmp.display()))?;
        sync(&f, tmp)?;
    }
    crate::home_fs::rename(tmp, path).with_context(|| format!("rename to {}", path.display()))?;
    Ok(())
}
