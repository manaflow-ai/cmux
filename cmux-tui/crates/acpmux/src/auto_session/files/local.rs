//! The laptop's folder: what is in it, and writing into it.

use std::collections::HashMap;
use std::io::Write as _;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context as _, Result, bail};
use cmux_auto_session::chunks::name_of;
use cmux_sync::two_way::Tree;

use super::{MAX_FILE_BYTES, MAX_FILES, file_key};

/// A file whose time is this close to the scan is hashed again next time: a second write in the
/// same clock tick keeps its size and time.
const RACY_NS: i128 = 2_000_000_000;

/// Whether `rel` may be synced: a plain relative path of a folder's own file, never inside a
/// version control store, and no file that looks like a secret (`cmux_git::secrets`). A path from
/// the other side is untrusted: this is what keeps it inside the folder.
pub(crate) fn keep_path(root: &Path, rel: &str, plain_folder: bool) -> bool {
    if rel.is_empty() || rel.len() > 4096 || rel.starts_with('/') {
        return false;
    }
    if rel.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return false;
    }
    for part in rel.split('/') {
        if part.is_empty() || part == "." || part == ".." || part == ".git" {
            return false;
        }
    }
    if plain_folder {
        let mut parts = rel.split('/').peekable();
        while let Some(part) = parts.next() {
            if super::super::export::ignored(Path::new(part), parts.peek().is_some()) {
                return false;
            }
        }
    }
    cmux_git::secrets::reason(root, rel.as_bytes()).is_none()
}

/// The folder's files as git lists them, or every file of a folder that is no checkout.
fn listed(root: &Path) -> Result<(Vec<String>, bool)> {
    if root.join(".git").exists() {
        let out = Command::new("git")
            .arg("--no-optional-locks")
            .args(["ls-files", "-z", "--cached", "--others", "--exclude-standard"])
            .current_dir(root)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .context("running git")?;
        if !out.status.success() {
            bail!("git ls-files failed in {}", root.display());
        }
        let mut names: Vec<String> = out
            .stdout
            .split(|b| *b == 0)
            .filter(|name| !name.is_empty())
            .filter_map(|name| std::str::from_utf8(name).ok().map(str::to_owned))
            .collect();
        names.sort();
        names.dedup();
        return Ok((names, false));
    }
    let mut names = Vec::new();
    walk(root, root, &mut names)?;
    names.sort();
    Ok((names, true))
}

fn walk(root: &Path, dir: &Path, out: &mut Vec<String>) -> Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let name = entry.file_name();
        if super::super::export::ignored(Path::new(&name), kind.is_dir()) {
            continue;
        }
        if kind.is_dir() {
            walk(root, &entry.path(), out)?;
        } else if kind.is_file()
            && let Ok(rel) = entry.path().strip_prefix(root)
            && let Some(rel) = rel.to_str()
        {
            out.push(rel.to_owned());
        }
        if out.len() > MAX_FILES {
            bail!("more than {MAX_FILES} files");
        }
    }
    Ok(())
}

#[derive(Clone)]
struct Seen {
    mtime_ns: i128,
    size: u64,
    mode: u32,
    key: String,
}

/// The folder as a tree, with what the last scan learned kept so only changed files are read.
pub(crate) struct Scanner {
    root: PathBuf,
    seen: HashMap<String, Seen>,
    /// The folder is no checkout (its own ignore rules apply).
    pub plain: bool,
}

fn mtime_ns(meta: &std::fs::Metadata) -> i128 {
    i128::from(meta.mtime()) * 1_000_000_000 + i128::from(meta.mtime_nsec())
}

fn now_ns() -> i128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos() as i128)
}

impl Scanner {
    pub fn new(root: &Path) -> Scanner {
        Scanner { root: root.to_owned(), seen: HashMap::new(), plain: false }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Every synced file of the folder and its key.
    pub fn scan(&mut self) -> Result<Tree> {
        let started = now_ns();
        let (names, plain) = listed(&self.root)?;
        self.plain = plain;
        if names.len() > MAX_FILES {
            bail!("more than {MAX_FILES} files");
        }
        let mut tree = Tree::new();
        let mut next: HashMap<String, Seen> = HashMap::with_capacity(names.len());
        for rel in names {
            if !keep_path(&self.root, &rel, plain) {
                continue;
            }
            let path = self.root.join(&rel);
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            if !meta.file_type().is_file() || meta.len() > MAX_FILE_BYTES {
                continue;
            }
            let (m, size, mode) = (mtime_ns(&meta), meta.len(), meta.mode());
            let reuse = self
                .seen
                .get(&rel)
                .filter(|s| s.mtime_ns == m && s.size == size && s.mode == mode)
                .filter(|s| started - s.mtime_ns > RACY_NS)
                .cloned();
            let seen = match reuse {
                Some(seen) => seen,
                None => {
                    let Ok(bytes) = std::fs::read(&path) else { continue };
                    Seen {
                        mtime_ns: m,
                        size,
                        mode,
                        key: file_key(&name_of(&bytes), mode & 0o100 != 0),
                    }
                }
            };
            tree.insert(rel.clone(), seen.key.clone());
            next.insert(rel, seen);
        }
        self.seen = next;
        Ok(tree)
    }

    /// The key of the file at `rel` now, or None when it is not a regular file there.
    pub fn key_now(&self, rel: &str) -> Option<String> {
        key_of(&self.root, rel)
    }
}

/// The key of the file at `rel` now, read from its bytes; None when there is none (or it is no
/// plain file).
pub(crate) fn key_of(root: &Path, rel: &str) -> Option<String> {
    let path = root.join(rel);
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.file_type().is_file() || meta.len() > MAX_FILE_BYTES {
        return None;
    }
    let bytes = std::fs::read(&path).ok()?;
    Some(file_key(&name_of(&bytes), meta.mode() & 0o100 != 0))
}

/// The file at `rel` is not what the round saw: someone wrote it meanwhile, so it is left alone.
#[derive(Debug)]
pub(crate) struct Changed;

impl std::fmt::Display for Changed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the file changed while the round ran")
    }
}

impl std::error::Error for Changed {}

/// Makes sure every folder above `rel` is a real folder inside `root` (made when it is not
/// there), never a link: a write goes where the path says.
fn parents(root: &Path, rel: &str) -> Result<PathBuf> {
    let mut dir = root.to_owned();
    let parts: Vec<&str> = rel.split('/').collect();
    for part in &parts[..parts.len() - 1] {
        dir.push(part);
        match std::fs::symlink_metadata(&dir) {
            Ok(meta) if meta.file_type().is_dir() => {}
            Ok(_) => bail!("{} is not a folder", dir.display()),
            Err(_) => {
                std::fs::create_dir(&dir).with_context(|| format!("making {}", dir.display()))?
            }
        }
    }
    Ok(dir.join(parts[parts.len() - 1]))
}

/// Writes `bytes` at `rel`: to a file beside it, then renamed over it, so a reader never sees half.
///
/// `expected` is the key the round saw at `rel` (None: no file). It is checked again after the new
/// bytes are on disk, right before they are moved into place, so an edit made while the round ran
/// is never written over ([`Changed`]).
pub(crate) fn write(
    root: &Path,
    rel: &str,
    bytes: &[u8],
    executable: bool,
    expected: Option<&str>,
) -> Result<()> {
    let target = parents(root, rel)?;
    let tmp = target.with_file_name(format!(
        ".cmux-sync-{}.tmp",
        now_ns() % 1_000_000_007 + u128::from(std::process::id()) as i128
    ));
    let result = (|| -> Result<()> {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        file.write_all(bytes)?;
        let mut mode =
            std::fs::metadata(&target).map(|m| m.permissions().mode() & 0o777).unwrap_or(0o644);
        mode = if executable { mode | 0o111 } else { mode & !0o111 };
        file.set_permissions(std::fs::Permissions::from_mode(mode))?;
        file.sync_data().ok();
        if key_of(root, rel).as_deref() != expected {
            return Err(Changed.into());
        }
        std::fs::rename(&tmp, &target)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result.with_context(|| format!("writing {rel}"))
}

/// Removes the file at `rel` when it is still `expected`, and the folders it leaves empty (never
/// the root).
pub(crate) fn remove(root: &Path, rel: &str, expected: Option<&str>) -> Result<()> {
    let target = parents_existing(root, rel)?;
    if key_of(root, rel).as_deref() != expected {
        return Err(Changed.into());
    }
    match std::fs::remove_file(&target) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e).with_context(|| format!("removing {rel}")),
    }
    let mut dir = target.parent().map(Path::to_owned);
    while let Some(d) = dir {
        if d == root || std::fs::remove_dir(&d).is_err() {
            break;
        }
        dir = d.parent().map(Path::to_owned);
    }
    Ok(())
}

fn parents_existing(root: &Path, rel: &str) -> Result<PathBuf> {
    let mut dir = root.to_owned();
    let parts: Vec<&str> = rel.split('/').collect();
    for part in &parts[..parts.len() - 1] {
        dir.push(part);
        match std::fs::symlink_metadata(&dir) {
            Ok(meta) if meta.file_type().is_dir() => {}
            Ok(_) => bail!("{} is not a folder", dir.display()),
            Err(_) => return Ok(root.join(rel)),
        }
    }
    Ok(root.join(rel))
}
