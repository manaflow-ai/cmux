//! The pre-copy: make a staged filesystem hold what the live volume holds, before the swap.
//!
//! [`sync_tree`] is one idempotent pass. The first pass copies everything; run again right before the
//! swap it is the catch-up delta: only files whose size or mtime changed are copied, and what was
//! removed from the source is removed from the copy. Each file is reflinked (`FICLONE`) when source
//! and destination share a copy-on-write filesystem, and copied otherwise. Mode, owner and mtime are
//! kept; hard links, xattrs and ACLs are not (a lane-data volume has none of its own).
//!
//! Mount points under the source (live FUSE checkouts) are never entered, and never stat'ed (root
//! cannot stat a FUSE mount made without `allow_other`): their paths come in `skip`, and the copy
//! gets an empty directory there for the swap to carry the mount onto. Anything on another device
//! is skipped the same way.

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Instant;

#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Serialize)]
pub struct CopyStats {
    pub files: u64,
    pub dirs: u64,
    pub symlinks: u64,
    pub unchanged: u64,
    pub removed: u64,
    pub bytes_copied: u64,
    pub bytes_cloned: u64,
    pub ms: f64,
}

pub fn sync_tree(src: &Path, dst: &Path, skip: &[PathBuf]) -> io::Result<CopyStats> {
    let t0 = Instant::now();
    let skip: BTreeSet<&Path> = skip.iter().map(PathBuf::as_path).collect();
    let dev = fs::metadata(src)?.dev();
    let mut st = CopyStats::default();
    fs::create_dir_all(dst)?;
    walk(src, dst, dev, &skip, &mut st)?;
    st.ms = t0.elapsed().as_secs_f64() * 1e3;
    Ok(st)
}

fn walk(
    src: &Path,
    dst: &Path,
    dev: u64,
    skip: &BTreeSet<&Path>,
    st: &mut CopyStats,
) -> io::Result<()> {
    let mut names = BTreeSet::new();
    for ent in fs::read_dir(src)? {
        let ent = ent?;
        let name = ent.file_name();
        let s = ent.path();
        let d = dst.join(&name);
        names.insert(name);
        if skip.contains(s.as_path()) {
            ensure_dir(&d)?;
            continue;
        }
        let md = fs::symlink_metadata(&s)?;
        if md.dev() != dev {
            ensure_dir(&d)?;
            continue;
        }
        let ft = md.file_type();
        if ft.is_dir() {
            if fs::symlink_metadata(&d).is_ok_and(|m| !m.is_dir()) {
                fs::remove_file(&d)?;
            }
            if !d.exists() {
                fs::create_dir(&d)?;
                st.dirs += 1;
            }
            walk(&s, &d, dev, skip, st)?;
            set_meta(&d, &md)?;
        } else if ft.is_symlink() {
            let target = fs::read_link(&s)?;
            if fs::read_link(&d).ok().as_ref() == Some(&target) {
                st.unchanged += 1;
                continue;
            }
            remove_any(&d, &mut CopyStats::default())?;
            std::os::unix::fs::symlink(&target, &d)?;
            lchown(&d, &md);
            st.symlinks += 1;
        } else if ft.is_file() {
            if let Ok(dm) = fs::symlink_metadata(&d) {
                if dm.is_file()
                    && dm.len() == md.len()
                    && dm.mtime() == md.mtime()
                    && dm.mtime_nsec() == md.mtime_nsec()
                {
                    st.unchanged += 1;
                    continue;
                }
                // A replacement, not a removal.
                remove_any(&d, &mut CopyStats::default())?;
            }
            if clone_or_copy(&s, &d)? {
                st.bytes_cloned += md.len();
            } else {
                st.bytes_copied += md.len();
            }
            set_meta(&d, &md)?;
            st.files += 1;
        }
        // Sockets, fifos and devices are not carried.
    }
    // What the source no longer has.
    for ent in fs::read_dir(dst)? {
        let ent = ent?;
        if !names.contains(&ent.file_name()) {
            remove_any(&ent.path(), st)?;
        }
    }
    Ok(())
}

fn ensure_dir(d: &Path) -> io::Result<()> {
    match fs::symlink_metadata(d) {
        Ok(m) if m.is_dir() => Ok(()),
        Ok(_) => {
            fs::remove_file(d)?;
            fs::create_dir(d)
        }
        Err(_) => fs::create_dir_all(d),
    }
}

fn remove_any(p: &Path, st: &mut CopyStats) -> io::Result<()> {
    match fs::symlink_metadata(p) {
        Ok(m) if m.is_dir() => fs::remove_dir_all(p)?,
        Ok(_) => fs::remove_file(p)?,
        Err(_) => return Ok(()),
    }
    st.removed += 1;
    Ok(())
}

/// True when reflinked, false when copied.
fn clone_or_copy(s: &Path, d: &Path) -> io::Result<bool> {
    let mut from = fs::File::open(s)?;
    let mut to = fs::OpenOptions::new().write(true).create_new(true).open(d)?;
    #[cfg(target_os = "linux")]
    {
        use std::os::fd::AsRawFd;
        // SAFETY: two open file descriptors, owned by `from` and `to` for the whole call.
        let r = unsafe { libc::ioctl(to.as_raw_fd(), libc::FICLONE, from.as_raw_fd()) };
        if r == 0 {
            return Ok(true);
        }
    }
    io::copy(&mut from, &mut to)?;
    Ok(false)
}

fn set_meta(d: &Path, md: &fs::Metadata) -> io::Result<()> {
    lchown(d, md);
    fs::set_permissions(d, fs::Permissions::from_mode(md.mode() & 0o7777))?;
    let t = filetime(md);
    fs::File::options()
        .read(true)
        .open(d)
        .and_then(|f| f.set_times(fs::FileTimes::new().set_modified(t)))
        .or_else(|e| if md.is_dir() { Ok(()) } else { Err(e) })
}

fn filetime(md: &fs::Metadata) -> std::time::SystemTime {
    let secs = u64::try_from(md.mtime()).unwrap_or(0);
    let nanos = u32::try_from(md.mtime_nsec()).unwrap_or(0);
    std::time::UNIX_EPOCH + std::time::Duration::new(secs, nanos)
}

/// Keep the owner when we may (root); a non-root copy keeps the copier's.
fn lchown(d: &Path, md: &fs::Metadata) {
    let _ = std::os::unix::fs::lchown(d, Some(md.uid()), Some(md.gid()));
}

#[cfg(test)]
#[path = "copy_tests.rs"]
mod tests;
