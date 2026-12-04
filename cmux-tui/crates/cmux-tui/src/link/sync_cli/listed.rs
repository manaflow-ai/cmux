//! A plain copy's files and symlinks read through the descriptor of the folder holding them, and
//! each listed file read later as the file listed (local.rs walks the folder).

use std::path::Path;

use anyhow::{Context as _, bail};

#[cfg(test)]
use super::local::Rules;
use super::local::{LocalFile, LocalSet, Source, holdable, permissions_of, swapped};
use super::place;
use super::skips::{self, Why};

impl LocalFile {
    /// The regular file at `path`, as `meta` (its `symlink_metadata`) found it.
    pub(super) fn listed(path: &Path, meta: &std::fs::Metadata) -> Self {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        Self {
            source: Source::File(path.to_path_buf()),
            permissions: permissions_of(meta.permissions().mode()),
            id: Some((meta.dev(), meta.ino())),
        }
    }
}

/// Opens the file at `path` without following a symlink or blocking on a FIFO
/// swapped in since it was listed; anything but a regular file is refused, and
/// so is a file other than the one listed as `id` (a folder above it swapped for
/// a symlink that leads out of the folder copied).
pub(super) fn open_listed(path: &Path, id: Option<(u64, u64)>) -> anyhow::Result<std::fs::File> {
    use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
    let opened = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("cannot read {}", path.display()))?;
    let meta = opened.metadata()?;
    if !meta.is_file() {
        bail!("{} is no longer a regular file", path.display());
    }
    if id.is_some_and(|id| id != (meta.dev(), meta.ino())) {
        bail!("{} is not the file listed there (a folder above it changed)", path.display());
    }
    Ok(opened)
}

/// The entry `name` (not a folder) of the folder `handle` holds open, as
/// `entry` found it, read only through that descriptor: a secret or credential
/// file is left out, a regular file and a symlink go, anything else is named skipped.
#[cfg(test)]
pub(super) fn entry_in(
    set: &mut LocalSet,
    rules: Rules,
    relative: &str,
    path: &Path,
    handle: &place::Dir,
    name: &str,
    entry: place::Entry,
) -> anyhow::Result<()> {
    if let Some(why) = skips::secret_at(set.skips.top(), relative)
        .or_else(|| skips::credential(relative, false))
        .filter(|_| rules == Rules::Copy)
    {
        set.skips.note(relative, why);
        return Ok(());
    }
    add_entry(set, relative.to_string(), path, handle, name, entry)
}

/// The entry `name` of the folder `dir` holds open, as `entry` found it, as
/// `relative` (at `path` here), read only through `dir`: a regular file goes
/// as the file opened there, a symlink as its text, anything else is named
/// skipped.
pub(super) fn add_entry(
    set: &mut LocalSet,
    relative: String,
    path: &Path,
    dir: &place::Dir,
    name: &str,
    entry: place::Entry,
) -> anyhow::Result<()> {
    match entry {
        place::Entry::File { mode } => add_in(set, relative, path, dir, name, mode),
        place::Entry::Link => link_in(set, &relative, path, dir, name),
        place::Entry::Other => {
            set.skips.note(&relative, Why::Special);
            Ok(())
        }
        place::Entry::Missing | place::Entry::Dir => Ok(()),
    }
}

/// Adds the working file `path` of `folder` (`top` holds it open), reached
/// through the folders on its way, each opened by descriptor without following
/// a symlink; one gone or swapped since git listed it is left out. `chain`
/// keeps the folders the last path went through open for the next one.
pub(super) fn add_working(
    set: &mut LocalSet,
    chain: &mut place::Chain,
    top: &place::Dir,
    folder: &Path,
    path: &str,
) -> anyhow::Result<()> {
    match chain.parent_of(top, path) {
        Ok(Some((dir, name))) => {
            let entry = dir.entry(name)?;
            add_entry(set, path.to_string(), &folder.join(path), dir, name, entry)
        }
        Ok(None) => Ok(()),
        Err(error) if swapped(&error) => Ok(()),
        Err(error) => Err(error).with_context(|| format!("cannot read {path}")),
    }
}

/// Calls `visit(relative, folder, name, entry)` for every entry but a folder
/// below the folder `dir` holds open (`relative` under `prefix`). Each folder
/// is entered by descriptor without following a symlink, so a folder swapped
/// for one since it was listed lists nothing outside `dir`.
pub(super) fn walk_in(
    dir: &place::Dir,
    prefix: &str,
    enter: &dyn Fn(&str) -> bool,
    visit: &mut dyn FnMut(&str, &place::Dir, &str, place::Entry) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    for name in dir.names()? {
        let Some(name) = name.to_str() else { continue };
        let relative =
            if prefix.is_empty() { name.to_string() } else { format!("{prefix}/{name}") };
        if relative == ".DS_Store" {
            continue;
        }
        match dir.entry(name)? {
            place::Entry::Dir if !enter(&relative) => {}
            place::Entry::Dir => match dir.child(name) {
                Ok(Some(child)) => walk_in(&child, &relative, enter, visit)?,
                Ok(None) => {}
                Err(error) if swapped(&error) => {}
                Err(error) => return Err(error.into()),
            },
            place::Entry::Missing => {}
            entry => visit(&relative, dir, name, entry)?,
        }
    }
    Ok(())
}

/// The symlink `name` of the folder `handle` holds open, its text read
/// through that descriptor (a link goes as its text, never its target's bytes).
fn link_in(
    set: &mut LocalSet,
    relative: &str,
    path: &Path,
    handle: &place::Dir,
    name: &str,
) -> anyhow::Result<()> {
    match link_at(set.skips.top(), relative, path, handle, name)? {
        Some(Ok(kept)) => {
            set.links.insert(relative.to_string(), kept);
        }
        Some(Err(why)) => set.skips.note(relative, why),
        None => {}
    }
    Ok(())
}

/// What becomes of the symlink `name` of the folder `handle` holds open (`relative` in the folder
/// `top`, at `path` here): kept with its text, skipped with why, or none when it is gone or no
/// longer a symlink. Its text is read through `handle`, never through `path`.
pub(super) fn link_at(
    top: &Path,
    relative: &str,
    path: &Path,
    handle: &place::Dir,
    name: &str,
) -> anyhow::Result<Option<Result<super::Linked, Why>>> {
    if !holdable(relative) {
        return Ok(Some(Err(skips::unholdable(relative))));
    }
    let text = match handle.read_link(name) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::InvalidData => {
            return Ok(Some(Err(Why::NameNotUtf8)));
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        // Not a symlink there any more: left out, never read through `path`.
        Err(error) if error.raw_os_error() == Some(libc::EINVAL) => return Ok(None),
        Err(error) => return Err(error).with_context(|| format!("cannot read {}", path.display())),
    };
    Ok(Some(
        match super::links::local_with(top, relative, path, &text)
            .with_context(|| format!("cannot read {}", path.display()))?
        {
            super::links::Local::Keep(kept) => Ok(kept),
            super::links::Local::Skip(why) => Err(why),
        },
    ))
}

/// [`add`] for the regular file `name` (listed with `mode`) of the folder
/// `handle` holds open: its identity comes from a descriptor opened there, never
/// through `path`, so a folder above it swapped since the walk opened it lends
/// no other file's. One this user cannot read takes its identity from the entry
/// instead: a sharing rule may leave it out, and a copy fails when it reads it.
fn add_in(
    set: &mut LocalSet,
    relative: String,
    path: &Path,
    handle: &place::Dir,
    name: &str,
    mode: u32,
) -> anyhow::Result<()> {
    if !holdable(&relative) {
        set.skips.note(&relative, skips::unholdable(&relative));
        return Ok(());
    }
    match handle.open_file(name) {
        Ok(file) => {
            let meta = file.metadata()?;
            if meta.is_file() {
                set.add(relative, LocalFile::listed(path, &meta), meta.len())?;
            } else {
                set.skips.note_entry(&relative, path, &meta);
            }
        }
        // A symlink there since it was listed: as one, read through `handle`.
        Err(error) if swapped(&error) => link_in(set, &relative, path, handle, name)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
            if let Some(id) = handle.inode(name)? {
                let source = Source::File(path.to_path_buf());
                let file = LocalFile { source, permissions: permissions_of(mode), id: Some(id) };
                set.add(relative, file, 0)?;
            }
        }
        Err(error) => return Err(error).with_context(|| format!("cannot read {}", path.display())),
    }
    Ok(())
}

/// The bytes of the git file `name` (at `path`) that a copy rewrites before
/// it goes (config, a reflog), read only through `dir`: a regular file opened
/// there, or for a config, the file its symlink's text names, opened from
/// `dir`'s descriptor (a relative text starts at the folder listed, never at
/// whatever is at `path` now) to the end of its chain, as git reads it. A
/// symlinked reflog (git never makes one) and a config whose file is a key or
/// in a credential folder are left out: `None`, as is one gone since it was
/// listed, so the machine keeps its own. Any other failure fails the sync:
/// empty bytes in its place would overwrite the machine's config.
pub(super) fn git_text(
    dir: &place::Dir,
    name: &str,
    entry: &place::Entry,
    path: &Path,
) -> anyhow::Result<Option<Vec<u8>>> {
    use std::io::Read as _;
    let opened = match entry {
        place::Entry::File { .. } => dir.open_file(name).map(Some),
        place::Entry::Link if matches!(name, "config" | "config.worktree") => {
            dir.read_link(name).and_then(|text| dir.open_link_text(&text)).map(|(file, at)| {
                let at = at.to_string_lossy();
                let secret = skips::credential_folder_of(&at).is_some()
                    || at.rsplit('/').next().and_then(skips::secret).is_some();
                (!secret).then_some(file)
            })
        }
        place::Entry::Link => Ok(None),
        _ => Err(std::io::Error::other("not a file or a symlink")),
    };
    let read = opened.and_then(|file| {
        let Some(mut file) = file else { return Ok(None) };
        if !file.metadata()?.is_file() {
            return Err(std::io::Error::other("not a regular file"));
        }
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes).map(|_| Some(bytes))
    });
    match read {
        Ok(bytes) => Ok(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error).with_context(|| format!("cannot read {}", path.display())),
    }
}

/// A copy's file to send, opened as it was listed: no symlink followed, no FIFO blocking.
pub(super) fn open(file: &LocalFile) -> anyhow::Result<Box<dyn std::io::Read>> {
    Ok(match &file.source {
        Source::File(path) => Box::new(open_listed(path, file.id)?),
        Source::Checked(checked) => {
            let (opened, identity, root) = place::open_beneath(&checked.root, &checked.relative)?;
            if identity != checked.identity || root != checked.root_identity {
                anyhow::bail!(
                    "{} in {} changed after it was checked",
                    checked.relative,
                    checked.root.display()
                );
            }
            Box::new(opened)
        }
        Source::Bytes(bytes) => Box::new(std::io::Cursor::new(bytes.clone())),
        Source::Here => anyhow::bail!("a projection's listing, never sent as a copy"),
    })
}

/// `file`'s size now, opened as [`open`] opens it.
pub(super) fn size(file: &LocalFile) -> anyhow::Result<u64> {
    Ok(match &file.source {
        Source::File(path) => open_listed(path, file.id)?.metadata()?.len(),
        Source::Checked(checked) => {
            place::open_beneath(&checked.root, &checked.relative)?.0.metadata()?.len()
        }
        Source::Bytes(bytes) => bytes.len() as u64,
        Source::Here => anyhow::bail!("a projection's listing, never sent as a copy"),
    })
}

#[cfg(test)]
#[path = "listed_tests.rs"]
mod tests;
