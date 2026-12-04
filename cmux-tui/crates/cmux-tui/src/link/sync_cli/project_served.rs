//! What a projection server reads each file of its listing from, and how it answers the
//! machine's reads (`Source for Listed`), kept apart from the server's dials ([`super`]).

use std::os::unix::fs::{FileExt as _, MetadataExt as _};
use std::path::Path;
use std::sync::{Mutex, PoisonError};

use anyhow::bail;
use cmux_projection::link::Source;
use cmux_projection::wire::{self, Part};

use super::super::local::{self, LocalFile, Source as Origin};
use super::{Listed, mtime_ns};

/// One file of the manifest as this Mac reads it, for as long as the folder is served: no path of
/// its own (the manifest names it, [`Manifest::path_of`]). With the absolute and relative paths
/// it held before, a server of a 3.6 million file folder kept 2.2 GB for its whole life, one per
/// projected chat (cmux#74045).
pub(super) struct Served {
    /// What it is read from: the file listed, or the file at its path since a change re-listed it
    /// (a rewrite by rename, as git writes its index, is a new inode).
    pub(super) place: Mutex<Place>,
    /// Its size and modification time in the manifest.
    pub(super) size: u64,
    pub(super) mtime_ns: i64,
}

/// Where a [`Served`] file's bytes are.
#[derive(Clone)]
pub(super) enum Place {
    /// The file at its manifest path below the folder listed ([`Listed::root`]), with the device
    /// and inode it had when listed (or since a change re-listed it): nearly every file.
    Here(Option<(u64, u64)>),
    /// Any other (a linked worktree's git state, the carry files, bytes made here).
    Other(Box<LocalFile>),
}

impl Place {
    /// `file`, listed at `relative` of `folder`, kept without its path when it is the file there.
    pub(super) fn of(folder: &Path, relative: &str, file: LocalFile) -> Self {
        match &file.source {
            Origin::Here => Self::Here(file.id),
            Origin::File(path)
                if path.strip_prefix(folder).is_ok_and(|rest| rest == Path::new(relative)) =>
            {
                Self::Here(file.id)
            }
            _ => Self::Other(Box::new(file)),
        }
    }
}

/// Gives the allocator's free pages back to the system. A listing's build peaks at several times
/// what the server keeps; macOS's malloc and glibc's keep those pages after they are freed, so a
/// server that peaked at 5 GB held 2 GB more than its listing for as long as it served
/// (cmux#74045). The musl builds' mimalloc returns them on its own.
pub(super) fn release_free_pages() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        unsafe extern "C" {
            fn malloc_trim(pad: usize) -> std::ffi::c_int;
        }
        // SAFETY: no pointer is passed; glibc documents malloc_trim as MT-Safe, and zero asks it
        // to return every free whole page.
        let _ = unsafe { malloc_trim(0) };
    }
    #[cfg(target_os = "macos")]
    {
        unsafe extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut std::ffi::c_void, goal: usize) -> usize;
        }
        // SAFETY: the thread-safe allocator API takes NULL for every zone and zero for no goal;
        // no pointer of ours is passed.
        let _ = unsafe { malloc_zone_pressure_relief(std::ptr::null_mut(), 0) };
    }
}

/// Every file's size and modification time, read on a few threads (a stat each, no bytes).
pub(super) fn stat_all(folder: &Path, files: &[(String, LocalFile)]) -> Vec<Option<(u64, i64)>> {
    let threads = std::thread::available_parallelism().map_or(4, std::num::NonZero::get).min(16);
    let per = files.len().div_ceil(threads).max(1);
    std::thread::scope(|scope| {
        let parts: Vec<_> = files
            .chunks(per)
            .map(|part| {
                scope.spawn(move || {
                    part.iter()
                        .map(|(relative, file)| stat(folder, relative, file))
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        parts.into_iter().flat_map(|part| part.join().unwrap_or_default()).collect()
    })
}

/// `file`'s size and modification time, listed at `relative` of `folder`.
fn stat(folder: &Path, relative: &str, file: &LocalFile) -> Option<(u64, i64)> {
    let regular = |path: &Path| {
        let meta = std::fs::symlink_metadata(path).ok().filter(std::fs::Metadata::is_file)?;
        Some((meta.len(), mtime_ns(&meta)))
    };
    match &file.source {
        Origin::File(path) => regular(path),
        Origin::Here => regular(&folder.join(relative)),
        Origin::Checked(_) => {
            let meta = open(file).ok()?.metadata().ok()?;
            Some((meta.len(), mtime_ns(&meta)))
        }
        Origin::Bytes(bytes) => Some((bytes.len() as u64, 0)),
    }
}

/// Opens `file` the way the copy does: no symlink followed, and only the file that was listed.
fn open(file: &LocalFile) -> anyhow::Result<std::fs::File> {
    match &file.source {
        Origin::File(path) => local::open_listed(path, file.id),
        Origin::Checked(checked) => {
            let (opened, identity, root) =
                super::place::open_beneath(&checked.root, &checked.relative)?;
            if identity != checked.identity || root != checked.root_identity {
                bail!("{} changed after it was checked", checked.relative);
            }
            Ok(opened)
        }
        Origin::Bytes(_) => bail!("made here, not a file"),
        // Served from its manifest path ([`Place::Here`]), never opened from the listing.
        Origin::Here => bail!("listed below the folder: opened at its path there"),
    }
}

/// Up to `len` bytes of `opened` at `offset`, cut at `size`; `None` when it cannot be read.
fn read_range(opened: &std::fs::File, size: u64, offset: u64, len: u32) -> Option<Vec<u8>> {
    let want = u64::from(len).min(size.saturating_sub(offset));
    let mut bytes = vec![0u8; usize::try_from(want).unwrap_or(0)];
    let mut got = 0usize;
    while let Some(rest) = bytes.get_mut(got..).filter(|rest| !rest.is_empty()) {
        match opened.read_at(rest, offset.saturating_add(got as u64)) {
            Ok(0) => break,
            Ok(read) => got += read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
    bytes.truncate(got);
    Some(bytes)
}

/// How many times a read of a file being written right then is tried before it fails.
const STABLE_TRIES: u32 = 3;

impl Listed {
    /// Opens served `entry` from `place`, as the copy does: no symlink followed, and only the
    /// file that was listed.
    fn open(&self, entry: u32, place: &Place) -> anyhow::Result<std::fs::File> {
        match place {
            Place::Here(id) => {
                local::open_listed(&self.root.join(self.manifest.path_of(entry)), *id)
            }
            Place::Other(file) => open(file),
        }
    }

    /// The file at `entry`'s path now (RFD 0007, hard case 7: the Mac re-lists a file that
    /// changed): opened below the folder one name at a time with no symlink followed, a regular
    /// file, the folder still the one listed. It becomes what `served` is read from.
    fn relist(&self, entry: u32, served: &Served) -> Option<std::fs::File> {
        let (opened, identity, root) =
            super::place::open_beneath(&self.root, &self.manifest.path_of(entry)).ok()?;
        if self.root_identity.is_some_and(|listed| listed != root) {
            return None;
        }
        let mut place = served.place.lock().unwrap_or_else(PoisonError::into_inner);
        match &mut *place {
            Place::Here(id) => *id = Some(identity),
            Place::Other(file) => match &mut file.source {
                Origin::File(_) | Origin::Here => file.id = Some(identity),
                Origin::Checked(checked) => {
                    if checked.root_identity != root {
                        return None;
                    }
                    checked.identity = identity;
                }
                Origin::Bytes(_) => return None,
            },
        }
        Some(opened)
    }
}

impl Source for Listed {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        let Some(Some(served)) = self.served.get(entry as usize) else {
            return Part::status(wire::REFUSED);
        };
        let place = served.place.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Place::Other(file) = &place
            && let Origin::Bytes(bytes) = &file.source
        {
            let start = usize::try_from(offset).unwrap_or(usize::MAX).min(bytes.len());
            let end = start.saturating_add(len as usize).min(bytes.len());
            return Part::ok(bytes.get(start..end).unwrap_or_default().to_vec());
        }
        for _ in 0..STABLE_TRIES {
            // The file read so far; another one at its path once it was replaced.
            let place = served.place.lock().unwrap_or_else(PoisonError::into_inner).clone();
            let Some(opened) = self.open(entry, &place).ok().or_else(|| self.relist(entry, served))
            else {
                return Part::status(wire::FAILED);
            };
            let Ok(before) = opened.metadata() else { return Part::status(wire::FAILED) };
            let Some(bytes) = read_range(&opened, before.len(), offset, len) else {
                return Part::status(wire::FAILED);
            };
            // Read while it was being written: again.
            let Ok(after) = opened.metadata() else { return Part::status(wire::FAILED) };
            if (after.len(), mtime_ns(&after)) != (before.len(), mtime_ns(&before)) {
                continue;
            }
            if (before.len(), mtime_ns(&before)) == (served.size, served.mtime_ns) {
                return Part::ok(bytes);
            }
            // Changed since the manifest: its stat now, which the machine takes as the file's,
            // and the bytes as they are now. Answered so for as long as it differs from the
            // manifest, so an answer lost with a dropped stream is given again.
            let stat = wire::Restat {
                size: before.len(),
                mtime_ns: mtime_ns(&before),
                mode: local::permissions_of(before.mode()),
            };
            return Part::restated(stat, &bytes);
        }
        Part::status(wire::FAILED)
    }

    fn whole(&self, entry: u32) -> Part {
        let size = self
            .served
            .get(entry as usize)
            .and_then(Option::as_ref)
            .map_or(0, |served| served.size);
        if size > u64::from(wire::MAX_READ) {
            return Part::status(wire::FAILED);
        }
        // The whole file as it is now, which may have grown since the manifest.
        let mut part = self.read(entry, 0, wire::MAX_READ);
        if part.restat().is_some_and(|(stat, _)| stat.size > u64::from(wire::MAX_READ)) {
            // Too big for a batch now: the machine reads it in ranges.
            part.keep_stat_only();
        }
        part
    }
}
