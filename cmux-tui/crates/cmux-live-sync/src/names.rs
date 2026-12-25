//! Two names in one folder changing hands in one step, so that whatever a write takes the place of
//! is still there to look at.
//!
//! A plain rename over a path destroys what was there, and a check just before it leaves a moment in
//! which someone's save is overwritten unseen. [`swap`] hands the replaced file back instead, and
//! [`place`] only ever takes a free name.

use std::fs;
use std::io;
use std::path::Path;

/// Swaps two names in one step; both must exist. An error [`unsupported`] knows means that this disk
/// or system has no such step (a network drive, some containers), and nothing changed.
pub fn swap(a: &Path, b: &Path) -> io::Result<()> {
    rename_with(a, b, Step::Swap)
}

/// Gives `from` the name `to` if that name is free, else `AlreadyExists`; never replaces anything.
/// Where the disk has no such rename, a second hard link does it, and without links a new file.
pub fn place(from: &Path, to: &Path) -> io::Result<()> {
    match rename_with(from, to, Step::OnlyIfFree) {
        Err(e) if unsupported(&e) => {}
        done => return done,
    }
    match link(from, to) {
        Ok(()) => {
            let _ = fs::remove_file(from);
            return Ok(());
        }
        Err(e) if matches!(e.kind(), io::ErrorKind::AlreadyExists | io::ErrorKind::NotFound) => {
            return Err(e);
        }
        Err(_) => {}
    }
    copy_to_free_name(from, to)?;
    let _ = fs::remove_file(from);
    Ok(())
}

/// Whether the error says that the disk or the system cannot do the step at all. A sandbox answers
/// `EPERM` for a call it does not know; where the folder itself is closed, the next way fails too.
pub fn unsupported(e: &io::Error) -> bool {
    #[cfg(unix)]
    {
        use rustix::io::Errno;
        if let Some(e) = Errno::from_io_error(e) {
            return [Errno::INVAL, Errno::NOSYS, Errno::NOTSUP, Errno::OPNOTSUPP, Errno::PERM]
                .contains(&e);
        }
    }
    e.kind() == io::ErrorKind::Unsupported
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    Swap,
    OnlyIfFree,
}

fn rename_with(from: &Path, to: &Path, step: Step) -> io::Result<()> {
    #[cfg(test)]
    if disk::now() != disk::Kind::Swaps {
        return Err(io::ErrorKind::Unsupported.into());
    }
    #[cfg(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios"))]
    {
        // `renameat2` on Linux, `renameatx_np` on Apple systems.
        use rustix::fs::{CWD, RenameFlags, renameat_with};
        let flags = match step {
            Step::Swap => RenameFlags::EXCHANGE,
            Step::OnlyIfFree => RenameFlags::NOREPLACE,
        };
        renameat_with(CWD, from, CWD, to, flags)?;
        Ok(())
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "android",
        target_os = "macos",
        target_os = "ios"
    )))]
    {
        let _ = (from, to, step);
        Err(io::ErrorKind::Unsupported.into())
    }
}

fn link(from: &Path, to: &Path) -> io::Result<()> {
    #[cfg(test)]
    if disk::now() == disk::Kind::NoLinks {
        return Err(io::ErrorKind::Unsupported.into());
    }
    fs::hard_link(from, to)
}

/// The last way, for a disk with neither (FAT, some network drives): a new file or link that only a
/// free name takes, filled from `from`.
fn copy_to_free_name(from: &Path, to: &Path) -> io::Result<()> {
    let meta = fs::symlink_metadata(from)?;
    if meta.file_type().is_symlink() {
        return super::replica::link_to(fs::read_link(from)?.as_os_str(), to);
    }
    let mut source = fs::File::open(from)?;
    let mut new = fs::OpenOptions::new().write(true).create_new(true).open(to)?;
    let filled =
        io::copy(&mut source, &mut new).and_then(|_| fs::set_permissions(to, meta.permissions()));
    if let Err(e) = filled {
        // Half a file must not stay, unless someone has saved there since.
        if fs::metadata(to).ok().map(|m| m.len()) == new.metadata().ok().map(|m| m.len()) {
            let _ = fs::remove_file(to);
        }
        return Err(e);
    }
    Ok(())
}

/// The disks a test can ask for: the ones without a swap are not at hand on a test machine.
#[cfg(test)]
pub(crate) mod disk {
    use std::cell::Cell;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(crate) enum Kind {
        Swaps,
        NoSwap,
        NoLinks,
    }

    thread_local! {
        static KIND: Cell<Kind> = const { Cell::new(Kind::Swaps) };
    }

    pub(crate) fn now() -> Kind {
        KIND.get()
    }

    pub(crate) fn set(kind: Kind) {
        KIND.set(kind);
    }
}
