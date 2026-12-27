//! A folder's pack that another machine made (`acpmux session move --from HOST`), made again here
//! from the parts a chat needs: files, folders and links. HOST could answer any bytes, so its own
//! exclusions prove nothing; this runs here, before the pack goes to the target.
//!
//! No repository comes with it. A `.git/config` names programs (filters, `core.fsmonitor`,
//! `core.sshCommand`, `core.hooksPath`, `include.path`, diff and credential helpers), and any
//! `git status` in the folder would run them. History comes only as a bundle
//! (`UNBUNDLE_SCRIPT`), fetched into a repository made there.

use anyhow::{Result, bail};
use std::collections::{BTreeSet, HashSet};
use std::io::Read as _;
use std::path::{Component, Path, PathBuf};
use tar::EntryType;

/// The most a pack may hold unpacked, and the most entries it may have.
pub(super) const MAX_UNPACKED: u64 = 2 << 30;
pub(super) const MAX_ENTRIES: usize = 500_000;
/// The longest path an entry may have, and the most names that are kept of all their paths: a
/// small pack can hold names that fill the memory.
const MAX_PATH: usize = 4096;
const MAX_NAMES: usize = 10_000_000;

/// What stayed out of a [`clean`]ed pack: repositories (their folders), and what is no plain file.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct LeftOut {
    pub(super) repositories: BTreeSet<String>,
    pub(super) other: Vec<String>,
}

impl LeftOut {
    /// What the person is told: which part of `folder` did not come, and that the original stays
    /// there (`files::Packed::Part`). `None`: all of it came.
    pub(super) fn notice(&self, folder: &Path) -> Option<String> {
        if self == &Self::default() {
            return None;
        }
        let mut said = format!("this is not a complete copy of {}.", folder.display());
        if !self.repositories.is_empty() {
            let names = some(self.repositories.iter());
            said.push_str(&format!(" Its git history and settings did not come: {names}."));
        }
        if !self.other.is_empty() {
            let names = some(self.other.iter());
            said.push_str(&format!(" These are no plain files and did not come: {names}."));
        }
        said.push_str(" The original folder stays on the other machine.");
        Some(said)
    }
}

/// The first names, as text that no terminal reads as anything else, and how many more there are.
pub(super) fn some<'a>(names: impl ExactSizeIterator<Item = &'a String>) -> String {
    let more = names.len().saturating_sub(20);
    let mut told: Vec<_> = names.take(20).map(|n| n.escape_debug().to_string()).collect();
    if more > 0 {
        told.push(format!("and {more} more"));
    }
    told.join(" ")
}

/// A name as a file system that ignores case compares it, without the characters some of them
/// ignore in a name (git's own `.git` check does the same). Through the upper case, which joins
/// what a lower case alone keeps apart (`\u{17f}` is an `s` there, `\u{fb01}` is `fi`). The disk has the
/// last word: `private::look`.
fn folded(name: &str) -> String {
    let ignored = |c: char| matches!(c, '\u{200c}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{206a}'..='\u{206f}' | '\u{feff}');
    name.chars()
        .filter(|c| !ignored(*c))
        .flat_map(char::to_uppercase)
        .flat_map(char::to_lowercase)
        .collect()
}

/// An entry's path inside the folder, and the same [`folded`], part by part. `None`: the folder
/// itself.
fn inside(path: &Path) -> Result<Option<(PathBuf, Vec<String>)>> {
    if path.as_os_str().len() > MAX_PATH {
        bail!("the folder's files hold a path of more than {MAX_PATH} bytes");
    }
    let (mut plain, mut key) = (PathBuf::new(), Vec::new());
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::Normal(name) => {
                plain.push(name);
                key.push(folded(&name.to_string_lossy()));
            }
            _ => bail!("the folder's files name a path outside it"),
        }
    }
    Ok((!key.is_empty()).then_some((plain, key)))
}

/// What the whole pack holds, read before anything of it is taken: an entry's meaning can depend
/// on a later one.
#[derive(Default)]
struct Seen {
    links: HashSet<Vec<String>>,
    entries: HashSet<Vec<String>>,
    /// The folders that hold another part of a repository than its `HEAD`, and those that hold one.
    parts: HashSet<Vec<String>>,
    heads: HashSet<Vec<String>>,
    /// How many names all of these hold.
    names: usize,
}

impl Seen {
    fn add(&mut self, key: &[String], link: bool) -> Result<()> {
        self.names = self.names.saturating_add(key.len());
        let again = !self.entries.insert(key.to_vec());
        if link {
            self.links.insert(key.to_vec());
        }
        if again && self.links.contains(key) {
            bail!("the folder's files hold {} twice, once as a link", key.join("/"));
        }
        for (at, name) in key.iter().enumerate() {
            let held = match name.as_str() {
                "config" | "objects" | "refs" | "commondir" => &mut self.parts,
                "head" => &mut self.heads,
                _ => continue,
            };
            held.extend(key.get(..at).map(<[String]>::to_vec));
            self.names = self.names.saturating_add(at);
        }
        if self.names > MAX_NAMES {
            bail!("the folder's files are too deep in one another");
        }
        Ok(())
    }

    /// The folder of the repository `key` belongs to, when it is a part of one that must not
    /// come: anything below `.git`, or a `HEAD` and any other part of a repository beside it.
    /// Without `HEAD` it is only files here; the complete tree is looked at once it is there.
    fn repository(&self, key: &[String]) -> Option<usize> {
        if let Some(at) = key.iter().position(|name| name == ".git") {
            return Some(at);
        }
        key.iter().enumerate().find_map(|(at, name)| {
            let folder = key.get(..at)?;
            let part =
                matches!(name.as_str(), "head" | "config" | "objects" | "refs" | "commondir");
            (part && self.parts.contains(folder) && self.heads.contains(folder)).then_some(at)
        })
    }
}

/// `pack` (a `tar.gz`) made again with only files, folders and links in it, each inside the
/// folder and none in a repository. All that a `tar` could read as something else is left out,
/// and the links come last: no file is unpacked through one, whatever names the disk joins. Refused whole when an entry leaves the folder, goes through
/// a link of the pack, or when it unpacks to more than `max` bytes.
pub(super) fn clean(pack: &[u8], max: u64) -> Result<(Vec<u8>, LeftOut)> {
    let open = || tar::Archive::new(flate2::read::GzDecoder::new(pack).take(max.saturating_add(1)));
    let mut seen = Seen::default();
    let mut size = 0u64;
    for (at, entry) in open().entries()?.enumerate() {
        let entry = entry?;
        // Counted from what each entry says: the bytes themselves are cut at `max` too.
        size = size.saturating_add(entry.size()).saturating_add(512);
        if size > max || at >= MAX_ENTRIES {
            bail!("the folder's files are more than {max} bytes unpacked, or too many");
        }
        if let Some((_, key)) = inside(&entry.path()?)? {
            seen.add(&key, entry.header().entry_type().is_symlink())?;
        }
    }
    let mut left = LeftOut::default();
    let mut links = Vec::new();
    let mut out =
        tar::Builder::new(flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast()));
    for entry in open().entries()? {
        let mut entry = entry?;
        let Some((path, key)) = inside(&entry.path()?)? else { continue };
        if (1..key.len()).any(|n| key.get(..n).is_some_and(|part| seen.links.contains(part))) {
            bail!("the folder's files go through its link: {}", path.display());
        }
        if let Some(at) = seen.repository(&key) {
            let folder: PathBuf = path.components().take(at).collect();
            let folder = match folder.to_string_lossy() {
                name if name.is_empty() => ".".to_owned(),
                name => name.into_owned(),
            };
            left.repositories.insert(folder);
            continue;
        }
        let kind = entry.header().entry_type();
        // What a Mac's tar knows of a file that is no part of it: its access rules, which could
        // forbid that the file is removed, and its attributes. The unpacking would set them.
        if path.file_name().is_some_and(|name| name.to_string_lossy().starts_with("._")) {
            continue;
        }
        // A file with holes, as a Mac's tar packs it: its bytes start with a map this reads not.
        let holes = entry
            .pax_extensions()?
            .into_iter()
            .flatten()
            .any(|e| e.is_ok_and(|e| e.key_bytes().starts_with(b"GNU.sparse.")));
        let mut header = tar::Header::new_gnu();
        header.set_entry_type(kind);
        header.set_mode(entry.header().mode().unwrap_or(0o644) & 0o777);
        header.set_mtime(entry.header().mtime().unwrap_or(0));
        match kind {
            EntryType::Regular if !holes => {
                header.set_size(entry.size());
                out.append_data(&mut header, &path, &mut entry)?;
            }
            EntryType::Directory => {
                // One that its owner cannot read would hide what is in it (`look`).
                header.set_mode(entry.header().mode().unwrap_or(0) & 0o777 | 0o700);
                header.set_size(0);
                out.append_data(&mut header, &path, std::io::empty())?;
            }
            EntryType::Symlink => {
                header.set_size(0);
                match entry.link_name()? {
                    Some(to) => links.push((header, path, to.into_owned())),
                    None => left.other.push(path.display().to_string()),
                }
            }
            _ => left.other.push(path.display().to_string()),
        }
    }
    for (mut header, path, to) in links {
        out.append_link(&mut header, &path, to)?;
    }
    Ok((out.into_inner()?.finish()?, left))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_pack_tests.rs"]
mod tests;
