//! The moment a write or a delete touches a path someone may be saving at the same time.
//!
//! One rule covers every case: a file is only ever removed once its content was read and is the one
//! the round expected there, or the one the round brought. Anything else is someone's save, and it
//! goes back to its path, or beside it as a conflict copy when the path was taken again meanwhile.
//!
//! What stays open: a program that opened the file earlier, did not empty it, and writes through that
//! handle only after the replaced file was looked at. Its bytes go into a file that has no name any
//! more, as they do with any editor's atomic save.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;

use cmux_sync::two_way::CONFLICT_SUFFIX;

use super::{Now, Replica, Stat, TMP_MARK, TMP_SEQ, first_line, process_id};
use crate::names;

/// The points between two steps, where a save can fall.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) enum Gap {
    /// The path was checked and holds what the round expects.
    Checked,
    /// The file at the path was taken out and not looked at yet.
    Taken,
    /// It was someone's save and is about to go back.
    PutBack,
    /// The round's file is at the path and its stat is not read yet.
    Landed,
}

#[cfg(not(test))]
pub(super) fn gap(_: Gap, _: &Path) {}

#[cfg(test)]
pub(super) use super::put_tests::gap;

impl Replica {
    /// Puts the staged `tmp` (state `ours`) at `abs` if that holds `expect`; `false`, with the path
    /// as someone left it, if it does not. `tmp` is gone afterwards either way.
    pub(super) fn put(
        &mut self,
        tmp: &Path,
        abs: &Path,
        expect: Option<&str>,
        ours: &str,
    ) -> io::Result<bool> {
        let Some(expect) = expect else {
            return match names::place(tmp, abs) {
                Ok(()) => Ok(true),
                Err(e) => {
                    let _ = fs::remove_file(tmp);
                    // A folder in the way is not a save to decide about: it fails, as a rename does.
                    let folder = fs::symlink_metadata(abs).is_ok_and(|m| m.is_dir());
                    let saved = e.kind() == io::ErrorKind::AlreadyExists && !folder;
                    if saved { Ok(false) } else { Err(e) }
                }
            };
        };
        match names::swap(tmp, abs) {
            Ok(()) => {}
            Err(e) => {
                let put = if names::unsupported(&e) {
                    self.put_without_swap(tmp, abs, expect)
                } else if e.kind() == io::ErrorKind::NotFound {
                    Ok(false)
                } else {
                    Err(e)
                };
                let _ = fs::remove_file(tmp);
                return put;
            }
        }
        gap(Gap::Taken, abs);
        let taken = self.state_at(tmp);
        if taken.as_deref() == Some(expect) || taken.as_deref() == Some(ours) {
            let _ = fs::remove_file(tmp);
            return Ok(true);
        }
        gap(Gap::PutBack, abs);
        match names::swap(tmp, abs) {
            Ok(()) => {}
            // Deleted since: a delete that did not see this save. An edit beats a delete.
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if names::place(tmp, abs).is_err() {
                    Self::keep_beside(tmp, abs)?;
                }
                return Ok(false);
            }
            Err(_) => {
                Self::keep_beside(tmp, abs)?;
                return Ok(false);
            }
        }
        if self.state_at(tmp).as_deref() == Some(ours) {
            let _ = fs::remove_file(tmp);
            return Ok(false);
        }
        // Saved once more meanwhile: that newer save takes the path, the one before it stays beside.
        let _ = names::swap(tmp, abs);
        Self::keep_beside(tmp, abs)?;
        Ok(false)
    }

    /// [`Replica::put`] for a disk without a swap: the file at the path steps aside first and the new
    /// one only takes the free name, so nothing is overwritten. It steps aside under a conflict
    /// copy's name: if this process dies in between, the person finds it.
    fn put_without_swap(&mut self, tmp: &Path, abs: &Path, expect: &str) -> io::Result<bool> {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let aside = with_suffix(abs, &format!("{CONFLICT_SUFFIX}-{}-{seq}", process_id()));
        match fs::rename(abs, &aside) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(e) => return Err(e),
        }
        gap(Gap::Taken, abs);
        if self.state_at(&aside).as_deref() == Some(expect) {
            return match names::place(tmp, abs) {
                Ok(()) => {
                    let _ = fs::remove_file(&aside);
                    Ok(true)
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                    let _ = fs::remove_file(&aside);
                    Ok(false)
                }
                Err(e) => {
                    // If the path was taken again, it stays there: that is a conflict copy's name.
                    let _ = names::place(&aside, abs);
                    Err(e)
                }
            };
        }
        gap(Gap::PutBack, abs);
        // If the path was taken again, it stays there: that is a conflict copy's name.
        let _ = names::place(&aside, abs);
        Ok(false)
    }

    /// Removes `abs` if it holds `expect`; `false`, with the path as someone left it, if it does not.
    pub(super) fn remove(&mut self, abs: &Path, expect: &str) -> io::Result<bool> {
        let aside = tmp_beside(abs);
        match fs::rename(abs, &aside) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(true),
            Err(e) => return Err(e),
        }
        gap(Gap::Taken, abs);
        if self.state_at(&aside).as_deref() == Some(expect) {
            return match fs::remove_file(&aside) {
                Ok(()) => Ok(true),
                Err(e) => {
                    if names::place(&aside, abs).is_err() {
                        Self::keep_beside(&aside, abs)?;
                    }
                    Err(e)
                }
            };
        }
        gap(Gap::PutBack, abs);
        if names::place(&aside, abs).is_err() {
            Self::keep_beside(&aside, abs)?;
        }
        Ok(false)
    }

    /// What the index holds for a file just put at `abs`, whose stat was `staged` before. Someone may
    /// have saved there since: then the stat before is kept, which no file on disk has, so the next
    /// look reads the content again instead of taking that save for the round's own.
    pub(super) fn landed_stat(abs: &Path, staged: Stat) -> Stat {
        gap(Gap::Landed, abs);
        let same = |now: &Stat| {
            (now.ino, now.size, now.mtime_ns, now.mode)
                == (staged.ino, staged.size, staged.mtime_ns, staged.mode)
        };
        fs::symlink_metadata(abs).map(|m| Stat::of(&m)).ok().filter(same).unwrap_or(staged)
    }

    /// The state of the file at `abs` by its content, never by the index; `None` for a folder, an
    /// unreadable file or nothing.
    pub(super) fn state_at(&mut self, abs: &Path) -> Option<super::Hash> {
        let meta = fs::symlink_metadata(abs).ok()?;
        if meta.is_dir() {
            return None;
        }
        let scans = self.hashed;
        let now = self.hash_from_meta(abs, &meta, Stat::of(&meta));
        self.hashed = scans; // the count is a scan's cost
        match now {
            Now::Present(e) => Some(e.hash),
            Now::Absent | Now::Unknown(_) => None,
        }
    }

    /// Gives a save that cannot have its path back a conflict copy's name there. It syncs from there
    /// like any new file, and the leader reports it as the conflict it is.
    pub(super) fn keep_beside(save: &Path, abs: &Path) -> io::Result<PathBuf> {
        for n in 1u32..1000 {
            let suffix =
                if n == 1 { CONFLICT_SUFFIX.to_owned() } else { format!("{CONFLICT_SUFFIX}-{n}") };
            let copy = with_suffix(abs, &suffix);
            match names::place(save, &copy) {
                Ok(()) => return Ok(copy),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                Err(e) => {
                    let why = first_line(&e.to_string());
                    return Err(io::Error::other(format!(
                        "a save made meanwhile is in {}: {why}",
                        save.display()
                    )));
                }
            }
        }
        Err(io::Error::other(format!("a save made meanwhile is in {}", save.display())))
    }
}

fn with_suffix(abs: &Path, suffix: &str) -> PathBuf {
    let mut name = abs.as_os_str().to_owned();
    name.push(suffix);
    name.into()
}

/// A name beside `abs` for a file on its way in or out: never synced, never used twice.
pub(super) fn tmp_beside(abs: &Path) -> PathBuf {
    let name = abs.file_name().and_then(|n| n.to_str()).unwrap_or("f");
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    abs.with_file_name(format!("{TMP_MARK}{}-{seq}-{name}", process_id()))
}
