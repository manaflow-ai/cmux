//! A projection's upper layer and whiteouts as Bring Back carries them from the machine to the
//! Mac ([`crate::way_back`] plans what they do there). The machine sends the listing first
//! ([`Layer`], no bytes), then only the files the Mac asks for ([`send_files`]), so build output
//! the Mac's rules keep out never crosses the link.

use std::collections::HashSet;
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::manifest::Kind;
use crate::way_back::Upper;

/// The most paths a listing holds (a decode refuses more).
const MAX_PATHS: usize = 20_000_000;
/// The most bytes a listing decodes to.
const MAX_DECODED_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// The length a missing file is sent with.
const MISSING: u64 = u64::MAX;

/// Folders an agent's tools fill with dependencies, caches and build output, by name. A new one
/// (the Mac's manifest never had it) stays on the machine when Bring Back asks for a pruned
/// listing ([`Layer::collect_pruned`]), so an `npm install` or a build tree is never listed,
/// carried or planned path by path. Folders holding a `CACHEDIR.TAG` (Cargo's `target/`, ...)
/// count too. `dist` and `build` are not here: a repository's `.gitignore` decides those, as the
/// Mac's `git check-ignore` reads it.
pub const KEPT_ON_MACHINE: &[&str] = &[
    "node_modules",
    "bower_components",
    ".venv",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".tox",
    ".next",
    ".nuxt",
    ".turbo",
    ".parcel-cache",
    ".svelte-kit",
    ".gradle",
    ".cache",
];

/// A folder [`Layer::collect_pruned`] left out of the listing: its path and what it holds.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pruned {
    pub path: String,
    pub files: u64,
    pub bytes: u64,
}

/// Whether `tag_path` is a regular file (never a link or pipe) carrying the `CACHEDIR.TAG`
/// signature (<https://bford.info/cachedir/>).
fn has_cachedir_tag(tag_path: &Path) -> bool {
    // The agent wrote the tag: a link or a named pipe there is not one, and never blocks the read.
    let mut head = [0u8; 43];
    fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(tag_path)
        .and_then(|mut file| {
            if !file.metadata()?.is_file() {
                return Err(std::io::ErrorKind::InvalidInput.into());
            }
            file.read_exact(&mut head)
        })
        .is_ok_and(|()| head == *b"Signature: 8a477f597d28d172789f06886806bc55")
}

/// Counts `entries` into `(files, bytes)`, queueing subdirectories onto `stack`.
fn tally_entries(
    entries: impl IntoIterator<Item = fs::DirEntry>,
    files: &mut u64,
    bytes: &mut u64,
    stack: &mut Vec<PathBuf>,
) {
    for entry in entries {
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            stack.push(entry.path());
        } else {
            *files = files.saturating_add(1);
            if kind.is_file() {
                *bytes = bytes.saturating_add(entry.metadata().map_or(0, |meta| meta.len()));
            }
        }
    }
}

/// The files and bytes below `folder`, following no symlink (what cannot be read is not counted).
fn holds(folder: &Path) -> (u64, u64) {
    holds_with_stack(0, 0, vec![folder.to_path_buf()])
}

/// Counts a directory whose immediate `entries` were already read, avoiding a second `read_dir`.
fn holds_entries(entries: Vec<fs::DirEntry>) -> (u64, u64) {
    let (mut files, mut bytes) = (0u64, 0u64);
    let mut stack = Vec::new();
    tally_entries(entries, &mut files, &mut bytes, &mut stack);
    holds_with_stack(files, bytes, stack)
}

fn holds_with_stack(mut files: u64, mut bytes: u64, mut stack: Vec<PathBuf>) -> (u64, u64) {
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else { continue };
        tally_entries(entries.filter_map(Result::ok), &mut files, &mut bytes, &mut stack);
    }
    (files, bytes)
}

/// What the agent changed: the upper layer's paths (folders before what they hold) and the
/// whiteouts.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Layer {
    pub upper: Vec<Upper>,
    pub whiteouts: Vec<String>,
}

fn mtime_of(meta: &fs::Metadata) -> i64 {
    meta.mtime().saturating_mul(1_000_000_000).saturating_add(meta.mtime_nsec())
}

/// Joins `relative` and `name` with `/`, or returns `name` when `relative` is empty.
fn join_relative(relative: &str, name: String) -> String {
    if relative.is_empty() {
        name
    } else {
        let mut out =
            String::with_capacity(relative.len().saturating_add(1).saturating_add(name.len()));
        out.push_str(relative);
        out.push('/');
        out.push_str(&name);
        out
    }
}

/// Whether `path` is relative, `/`-separated plain names.
fn plain(path: &str) -> bool {
    !path.is_empty()
        && path.split('/').all(|name| !matches!(name, "" | "." | "..") && !name.contains('\0'))
}

impl Layer {
    /// The layer kept in the projection's state folder `state` (its `upper/` and `whiteouts`);
    /// empty when the projection never wrote anything. Expands the owned git swap link;
    /// preserves every other symlink as a link. Skips what is not a
    /// file, folder or link, and names that are not UTF-8.
    pub fn collect(state: &Path) -> anyhow::Result<Self> {
        Ok(Self::collect_with(state, false)?.0)
    }

    /// [`Layer::collect`] without the folders [`KEPT_ON_MACHINE`] names or `CACHEDIR.TAG` marks
    /// (nor anything below them): those, with what each holds. Bring Back asks for this listing
    /// (`"prune": true`) and asks again for the whole one when a pruned folder is one its manifest
    /// has (a repository that commits its `node_modules`).
    pub fn collect_pruned(state: &Path) -> anyhow::Result<(Self, Vec<Pruned>)> {
        Self::collect_with(state, true)
    }

    fn collect_with(state: &Path, prune: bool) -> anyhow::Result<(Self, Vec<Pruned>)> {
        let mut pruned = Vec::new();
        let root = state.join("upper");
        let swapped_git = crate::git_swap::swapped_repository(state)?;
        let mut upper = Vec::new();
        let mut stack: Vec<(PathBuf, String, Option<Upper>)> = Vec::new();
        if fs::symlink_metadata(&root).is_ok_and(|meta| meta.is_dir()) {
            stack.push((root, String::new(), None));
        }
        while let Some((dir, relative, pending_upper)) = stack.pop() {
            let entries = fs::read_dir(&dir)?;
            let dir_entries: Vec<fs::DirEntry> = if prune && pending_upper.is_some() {
                let collected: Vec<fs::DirEntry> = entries.filter_map(Result::ok).collect();
                let tagged = collected.iter().any(|entry| {
                    entry.file_name() == "CACHEDIR.TAG"
                        && entry.file_type().ok().is_none_or(|ft| ft.is_file())
                        && has_cachedir_tag(&entry.path())
                });
                if tagged {
                    let (files, bytes) = holds_entries(collected);
                    pruned.push(Pruned { path: relative, files, bytes });
                    continue;
                }
                collected
            } else {
                entries.filter_map(Result::ok).collect()
            };
            if let Some(entry) = pending_upper {
                upper.push(entry);
            }
            for entry in dir_entries {
                let Ok(name) = entry.file_name().into_string() else { continue };
                let is_swapped_git = relative.is_empty() && name == ".git" && swapped_git.is_some();
                if !is_swapped_git && let Ok(ft) = entry.file_type() {
                    if !ft.is_dir() && !ft.is_file() && !ft.is_symlink() {
                        continue;
                    }
                    if prune && ft.is_dir() && KEPT_ON_MACHINE.contains(&name.as_str()) {
                        let (files, bytes) = holds(&entry.path());
                        pruned.push(Pruned { path: join_relative(&relative, name), files, bytes });
                        continue;
                    }
                }
                let path = if is_swapped_git {
                    swapped_git.clone().unwrap_or_else(|| entry.path())
                } else {
                    entry.path()
                };
                let Ok(meta) = fs::symlink_metadata(&path) else { continue };
                let kind = if meta.is_dir() {
                    Kind::Dir
                } else if meta.file_type().is_symlink() {
                    Kind::Link
                } else if meta.is_file() {
                    Kind::File
                } else {
                    continue;
                };
                if kind == Kind::Dir && prune && KEPT_ON_MACHINE.contains(&name.as_str()) {
                    let (files, bytes) = holds(&path);
                    pruned.push(Pruned { path: join_relative(&relative, name), files, bytes });
                    continue;
                }
                let link = match kind {
                    Kind::Link => match fs::read_link(&path)?.into_os_string().into_string() {
                        Ok(text) => Some(text),
                        Err(_) => continue,
                    },
                    _ => None,
                };
                let child = join_relative(&relative, name);
                let upper_entry = Upper {
                    path: child.clone(),
                    kind,
                    size: if kind == Kind::Dir { 0 } else { meta.len() },
                    mode: meta.mode() & 0o7777,
                    mtime_ns: mtime_of(&meta),
                    link,
                };
                if kind == Kind::Dir {
                    if prune {
                        stack.push((path, child, Some(upper_entry)));
                    } else {
                        upper.push(upper_entry);
                        stack.push((path, child, None));
                    }
                } else {
                    upper.push(upper_entry);
                }
            }
        }
        upper.sort_unstable_by(|a, b| a.path.cmp(&b.path));
        // The overlay's log, replayed (its tombstones undo earlier whiteouts; a torn tail is no
        // entry); an older file of lines still reads.
        let whiteouts = fs::read(state.join("whiteouts"))
            .map(|bytes| {
                let (live, _, _) = crate::whiteouts::parse_whiteouts(&bytes);
                live.into_iter().filter(|path| plain(path)).collect()
            })
            .unwrap_or_default();
        pruned.sort_unstable_by(|a, b| a.path.cmp(&b.path));
        Ok((Self { upper, whiteouts }, pruned))
    }

    /// The listing as the wire carries it (bincode, then zstd).
    pub fn encode(&self) -> anyhow::Result<Vec<u8>> {
        Ok(zstd::encode_all(bincode::serialize(self)?.as_slice(), 3)?)
    }

    /// [`Layer::collect_pruned`]'s folders as the wire carries them, after the listing.
    pub fn encode_pruned(pruned: &[Pruned]) -> anyhow::Result<Vec<u8>> {
        Ok(zstd::encode_all(bincode::serialize(pruned)?.as_slice(), 3)?)
    }

    /// The folders from [`Layer::encode_pruned`]'s bytes: every path plain, no more than the
    /// limits.
    pub fn decode_pruned(bytes: &[u8]) -> anyhow::Result<Vec<Pruned>> {
        let mut raw = Vec::new();
        zstd::Decoder::new(bytes)?.take(MAX_DECODED_BYTES + 1).read_to_end(&mut raw)?;
        anyhow::ensure!(raw.len() as u64 <= MAX_DECODED_BYTES, "the pruned list is too large");
        let pruned: Vec<Pruned> = bincode::deserialize(&raw)?;
        anyhow::ensure!(pruned.len() <= MAX_PATHS, "too many paths");
        for folder in &pruned {
            anyhow::ensure!(plain(&folder.path), "bad path {:?}", folder.path);
        }
        Ok(pruned)
    }

    /// A listing from [`Layer::encode`]'s bytes: every path plain, no more than the limits.
    pub fn decode(bytes: &[u8]) -> anyhow::Result<Self> {
        let mut raw = Vec::new();
        zstd::Decoder::new(bytes)?.take(MAX_DECODED_BYTES + 1).read_to_end(&mut raw)?;
        anyhow::ensure!(raw.len() as u64 <= MAX_DECODED_BYTES, "the listing is too large");
        let layer: Self = bincode::deserialize(&raw)?;
        anyhow::ensure!(
            layer.upper.len().saturating_add(layer.whiteouts.len()) <= MAX_PATHS,
            "too many paths"
        );
        for path in layer.upper.iter().map(|entry| &entry.path).chain(&layer.whiteouts) {
            anyhow::ensure!(plain(path), "bad path {path:?}");
        }
        Ok(layer)
    }
}

/// Writes each of `paths` (files of the upper layer in `state`) to `out` as its length (u64,
/// little-endian) then its bytes; a path that is gone, or is no longer a regular file, as
/// [`MISSING`]. Opens nothing through a symlink at the last name. The bytes sent.
pub fn send_files(state: &Path, paths: &[String], out: &mut impl Write) -> anyhow::Result<u64> {
    let root = state.join("upper");
    let mut sent = 0u64;
    for path in paths {
        anyhow::ensure!(plain(path), "bad path {path:?}");
        let opened = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(root.join(path))
            .ok()
            .and_then(|file| {
                let meta = file.metadata().ok()?;
                meta.is_file().then_some((file, meta.len()))
            });
        let Some((mut file, len)) = opened else {
            out.write_all(&MISSING.to_le_bytes())?;
            continue;
        };
        out.write_all(&len.to_le_bytes())?;
        let copied = std::io::copy(&mut (&mut file).take(len), out)?;
        anyhow::ensure!(copied == len, "{path} shrank while it was sent");
        sent = sent.saturating_add(len);
    }
    out.flush()?;
    Ok(sent)
}

/// Reads [`send_files`]'s stream for `paths` into `into` (each at its relative path, folders made,
/// owner-only), stopping a file at `limit` bytes. Which paths arrived.
pub fn receive_files(
    input: &mut impl Read,
    paths: &[String],
    into: &Path,
    limit: u64,
) -> anyhow::Result<Vec<bool>> {
    let mut arrived = Vec::with_capacity(paths.len());
    let mut created_dirs: HashSet<PathBuf> = HashSet::new();
    for path in paths {
        anyhow::ensure!(plain(path), "bad path {path:?}");
        let mut len = [0u8; 8];
        input.read_exact(&mut len)?;
        let len = u64::from_le_bytes(len);
        if len == MISSING {
            arrived.push(false);
            continue;
        }
        anyhow::ensure!(len <= limit, "{path} is larger than {limit} bytes");
        let target = into.join(path);
        if let Some(parent) = target.parent()
            && created_dirs.insert(parent.to_path_buf())
        {
            fs::create_dir_all(parent)?;
        }
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&target)?;
        let copied = std::io::copy(&mut input.take(len), &mut file)?;
        anyhow::ensure!(copied == len, "the stream ended inside {path}");
        arrived.push(true);
    }
    Ok(arrived)
}

#[cfg(test)]
#[path = "layer_tests.rs"]
mod tests;
