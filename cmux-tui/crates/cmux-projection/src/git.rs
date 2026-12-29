//! A git commit as a projection's lower layer, for lane VMs and CI (hq
//! `docs/investigations/prior-art-projected-checkouts-2026-11-18.md`, step 6): the manifest is the
//! commit's tree (`git ls-tree -r -l`), and a file's bytes are its blob, read from the host's own
//! git object store on first read. No Mac is in the loop and no file is written to make a checkout.
//!
//! Three things keep tools working on it:
//! - **Stable mtimes.** Each path's mtime comes from a [`Book`] kept beside the mount: a path whose
//!   blob is the one it had last time keeps last time's mtime, and a path with new content gets
//!   "now". That is what a disk checkout looks like to cargo, so a fresh checkout at the same
//!   commit and the same mount path leaves `target/` fresh, and changed files still rebuild.
//! - **Build output on the real disk.** `target/` next to every `Cargo.lock`, `node_modules/` next
//!   to every `package.json` and `.build/` next to every `Package.swift` are links to folders on
//!   the machine's disk ([`Projection::real_dirs`]), so a build writes no byte through the mount.
//! - **git's own state on the real disk.** `.git` is a file naming a worktree of the host's mirror
//!   ([`Worktree`]), whose index is written here with the stat data the mount serves, so
//!   `git status` matches every file by stat and reads none.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, ChildStdout};

use cmux_process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

use sha1::{Digest as _, Sha1};

use crate::manifest::{Case, Item, Kind, Manifest};
#[cfg(any(target_os = "linux", target_os = "macos", test))]
use crate::sparse::Sparse;
use crate::{Fetch, FetchError};

/// What one manifest entry's bytes are.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Source {
    /// A folder or a link: nothing to read.
    None,
    /// A blob of the object store, by its id (hex).
    Blob(String),
    /// Bytes made here (the `.git` file).
    Bytes(Vec<u8>),
}

/// One path of a commit's tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TreeItem {
    pub path: String,
    /// git's mode: `0o100644`, `0o100755`, `0o120000` (a link) or `0o160000` (a submodule).
    pub mode: u32,
    /// The blob's id, or the submodule's commit.
    pub oid: String,
    /// The blob's size (0 for a submodule).
    pub size: u64,
}

const LINK: u32 = 0o120_000;
const GITLINK: u32 = 0o160_000;

/// The object format of a repository and its index checksum.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ObjectFormat {
    Sha1,
    Sha256,
}

impl ObjectFormat {
    #[must_use]
    pub fn id_bytes(self) -> usize {
        match self {
            Self::Sha1 => 20,
            Self::Sha256 => 32,
        }
    }

    fn digest(self, bytes: &[u8]) -> Vec<u8> {
        match self {
            Self::Sha1 => Sha1::digest(bytes).to_vec(),
            Self::Sha256 => sha2::Sha256::digest(bytes).to_vec(),
        }
    }
}

/// Reads the repository's object format (`sha1` or `sha256`).
pub fn object_format(git_dir: &Path) -> anyhow::Result<ObjectFormat> {
    let mut command = git(git_dir);
    command.args(["rev-parse", "--show-object-format"]);
    let text = String::from_utf8(output(command)?)?;
    match text.trim() {
        "sha1" => Ok(ObjectFormat::Sha1),
        "sha256" => Ok(ObjectFormat::Sha256),
        other => Err(Unsupported(format!("object format {other:?}")).into()),
    }
}

/// A commit the projection cannot represent as text; callers should use an ordinary checkout.
#[derive(Debug)]
pub struct Unsupported(pub String);

impl std::fmt::Display for Unsupported {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}; make an ordinary checkout instead", self.0)
    }
}
impl std::error::Error for Unsupported {}

fn git(git_dir: &Path) -> Command {
    let mut command = Command::new("git");
    command.arg("--git-dir").arg(git_dir);
    command
}

fn output(mut command: Command) -> anyhow::Result<Vec<u8>> {
    let out = command.stderr(Stdio::piped()).output()?;
    anyhow::ensure!(
        out.status.success(),
        "{command:?} failed: {}",
        String::from_utf8_lossy(&out.stderr).trim()
    );
    Ok(out.stdout)
}

/// The full id and the committer time (seconds) of `rev`.
pub fn resolve(git_dir: &Path, rev: &str) -> anyhow::Result<(String, i64)> {
    let mut command = git(git_dir);
    command.args(["show", "-s", "--format=%H %ct"]).arg(format!("{rev}^{{commit}}"));
    let text = String::from_utf8(output(command)?)?;
    let (id, time) = text.trim().split_once(' ').ok_or_else(|| anyhow::anyhow!("bad commit"))?;
    Ok((id.to_owned(), time.parse()?))
}

/// The id of `commit`'s tree: what a kept listing is keyed by, so a commit that changed no file
/// (a merge, a message edit) remounts from the listing of the commit before it.
pub fn tree_of(git_dir: &Path, commit: &str) -> anyhow::Result<String> {
    let mut command = git(git_dir);
    command.args(["rev-parse"]).arg(format!("{commit}^{{tree}}"));
    Ok(String::from_utf8(output(command)?)?.trim().to_owned())
}

/// The ids in `oids` the object store does not have. Never fetches (`GIT_NO_LAZY_FETCH`), so a
/// partial clone's promisor is not asked one blob at a time.
pub fn absent(git_dir: &Path, oids: &BTreeSet<&str>) -> anyhow::Result<Vec<String>> {
    if oids.is_empty() {
        return Ok(Vec::new());
    }
    let input: String = oids.iter().map(|oid| format!("{oid}\n")).collect();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let path =
        std::env::temp_dir().join(format!("cmux-projection-oids-{}-{nanos}", std::process::id()));
    std::fs::write(&path, input)?;
    let file = std::fs::File::open(&path);
    let _ = std::fs::remove_file(&path);
    let mut command = git(git_dir);
    command
        .args(["cat-file", "--batch-check"])
        .env("GIT_NO_LAZY_FETCH", "1")
        .stdin(Stdio::from(file?))
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let out = command.output()?;
    anyhow::ensure!(out.status.success(), "cat-file --batch-check failed");
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| line.strip_suffix(" missing"))
        .map(str::to_owned)
        .collect())
}

/// The blobs `commit` names that the object store does not have (a partial clone's mirror).
pub fn missing(git_dir: &Path, commit: &str) -> anyhow::Result<Vec<String>> {
    let mut command = git(git_dir);
    command.args(["rev-list", "--objects", "--no-walk", "--missing=print", commit]);
    let text = String::from_utf8(output(command)?)?;
    Ok(text.lines().filter_map(|line| line.strip_prefix('?')).map(str::to_owned).collect())
}

/// Fetches `oids` from the mirror's promisor remote in one request, as `git checkout` does for a
/// partial clone.
pub fn fetch_missing(git_dir: &Path, oids: &[String]) -> anyhow::Result<()> {
    if oids.is_empty() {
        return Ok(());
    }
    let mut child = git(git_dir)
        .args(["-c", "fetch.negotiationAlgorithm=noop", "fetch", "origin", "--no-tags"])
        .args(["--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none"])
        .arg("--stdin")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        for oid in oids {
            writeln!(stdin, "{oid}")?;
        }
    }
    anyhow::ensure!(child.wait()?.success(), "fetching {} missing blobs failed", oids.len());
    Ok(())
}

/// Every path of `commit`'s tree, in git's order.
pub fn ls_tree(git_dir: &Path, commit: &str) -> anyhow::Result<Vec<TreeItem>> {
    let mut command = git(git_dir);
    command.args(["ls-tree", "-r", "-l", "-z", "--full-tree", commit]);
    parse_ls_tree(&output(command)?)
}

/// [`ls_tree`], kept in `cache` (a file for this commit): the listing of a commit never changes,
/// and with a cold page cache `ls-tree -l` reads every blob's header out of the packs (about 11 s
/// for cmux's 58,000 files, against 0.2 s warm), so a remount after a reboot skips git. A commit
/// with no listing yet takes its sizes from the newest other listing in `cache`'s folder and asks
/// git only for the blobs that one lacks: `ls-tree` without sizes reads only trees (1.2 s cold
/// for cmux, against 11.9 s with them).
pub fn ls_tree_cached(git_dir: &Path, commit: &str, cache: &Path) -> anyhow::Result<Vec<TreeItem>> {
    ls_tree_cached_with(git_dir, commit, cache, &|_| Ok(()))
}

/// [`ls_tree_cached`] for a store that may lack blobs: a blob's size is the one thing a mount
/// needs of it, so only blobs with no size in a kept listing and none in the store are handed to
/// `fill` (before the mount, in one call); every other missing blob waits for its first read.
pub fn ls_tree_cached_with(
    git_dir: &Path,
    commit: &str,
    cache: &Path,
    fill: &dyn Fn(&[String]) -> anyhow::Result<()>,
) -> anyhow::Result<Vec<TreeItem>> {
    if let Some(items) = std::fs::read(cache).ok().and_then(|bytes| parse_ls_tree(&bytes).ok()) {
        return Ok(items);
    }
    let sizes = sizes_kept_beside(cache).unwrap_or_default();
    let bytes = listing_with_sizes(git_dir, commit, &sizes, fill)?;
    let items = parse_ls_tree(&bytes)?;
    if let Some(parent) = cache.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let temp = cache.with_extension(format!("tmp{}", std::process::id()));
    std::fs::write(&temp, &bytes)?;
    std::fs::rename(&temp, cache)?;
    if let Some(parent) = cache.parent() {
        prune_listings(parent);
    }
    Ok(items)
}

/// The listings folder every mount of `git_dir` shares by default: a new worktree's own keep
/// starts empty, and with no listing beside it `ls_tree_cached_with` reads every blob's size and
/// fetches each absent blob before the mount comes up (31-195 s for cmux's 77,000 files on a
/// loaded lane VM, 2026-11-27, against 1-2 s from the last commit's listing). In the mirror, so
/// wt, the cloud start and any other caller of one mirror share it with no flag.
pub fn shared_trees(git_dir: &Path) -> PathBuf {
    git_dir.join("cmux-projection-trees")
}

/// Listings a shared folder keeps (about 10 MB each for cmux): the newest are the ones a new
/// commit's sizes come from, and an older commit's listing is rebuilt from them in about a second.
pub const KEPT_LISTINGS: usize = 8;

/// Removes all but the newest [`KEPT_LISTINGS`] listings in `folder` (temp files, named with a
/// dot, are left to their writers).
fn prune_listings(folder: &Path) {
    let Ok(entries) = std::fs::read_dir(folder) else { return };
    let mut listings: Vec<_> = entries
        .flatten()
        .filter(|entry| !entry.file_name().to_string_lossy().contains('.'))
        .filter_map(|entry| Some((entry.metadata().ok()?.modified().ok()?, entry.path())))
        .collect();
    listings.sort_by_key(|b| std::cmp::Reverse(b.0));
    for (_, path) in listings.into_iter().skip(KEPT_LISTINGS) {
        let _ = std::fs::remove_file(path);
    }
}

/// Each blob's size in the newest listing beside `cache` (its folder's other files), if any.
fn sizes_kept_beside(cache: &Path) -> Option<HashMap<String, u64>> {
    let newest = std::fs::read_dir(cache.parent()?)
        .ok()?
        .flatten()
        .filter(|entry| entry.path() != cache && !entry.file_name().to_string_lossy().contains('.'))
        .filter_map(|entry| Some((entry.metadata().ok()?.modified().ok()?, entry.path())))
        .max()?
        .1;
    let items = parse_ls_tree(&std::fs::read(newest).ok()?).ok()?;
    Some(items.into_iter().map(|item| (item.oid, item.size)).collect())
}

/// `ls-tree -r -l -z` output for `commit`, its sizes from `sizes` and, for blobs not in it,
/// from one `cat-file --batch-check`.
fn listing_with_sizes(
    git_dir: &Path,
    commit: &str,
    sizes: &HashMap<String, u64>,
    fill: &dyn Fn(&[String]) -> anyhow::Result<()>,
) -> anyhow::Result<Vec<u8>> {
    let mut command = git(git_dir);
    command.args(["ls-tree", "-r", "-z", "--full-tree", commit]);
    let bytes = output(command)?;
    let mut rows = Vec::new();
    let mut unknown = BTreeSet::new();
    for record in bytes.split(|byte| *byte == 0).filter(|record| !record.is_empty()) {
        let record = std::str::from_utf8(record)
            .map_err(|_| Unsupported("a git path is not UTF-8".into()))?;
        let (head, path) =
            record.split_once('\t').ok_or_else(|| anyhow::anyhow!("bad ls-tree line"))?;
        let mut fields = head.split_whitespace();
        let (Some(mode), Some(kind), Some(oid)) = (fields.next(), fields.next(), fields.next())
        else {
            anyhow::bail!("bad ls-tree line {record:?}");
        };
        if kind == "blob" && !sizes.contains_key(oid) {
            unknown.insert(oid);
        }
        rows.push((mode, kind, oid, path));
    }
    let gone = absent(git_dir, &unknown)?;
    if !gone.is_empty() {
        fill(&gone)?;
    }
    let found = object_sizes(git_dir, &unknown)?;
    let mut listing = Vec::with_capacity(bytes.len().saturating_add(rows.len().saturating_mul(8)));
    for (mode, kind, oid, path) in rows {
        if kind == "blob" {
            let size = sizes
                .get(oid)
                .or_else(|| found.get(oid))
                .ok_or_else(|| anyhow::anyhow!("no size for blob {oid}"))?;
            write!(listing, "{mode} {kind} {oid} {size}\t{path}\0")?;
        } else {
            write!(listing, "{mode} {kind} {oid} -\t{path}\0")?;
        }
    }
    Ok(listing)
}

/// The sizes of `oids` in one `cat-file --batch-check`.
fn object_sizes(git_dir: &Path, oids: &BTreeSet<&str>) -> anyhow::Result<HashMap<String, u64>> {
    if oids.is_empty() {
        return Ok(HashMap::new());
    }
    // The ids come from a file, not a pipe: a long answer can never block git while the ids are
    // still being written to it.
    let input: String = oids.iter().map(|oid| format!("{oid}\n")).collect();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let path =
        std::env::temp_dir().join(format!("cmux-projection-oids-{}-{nanos}", std::process::id()));
    std::fs::write(&path, input)?;
    let file = std::fs::File::open(&path);
    let _ = std::fs::remove_file(&path);
    let mut command = git(git_dir);
    command
        .args(["cat-file", "--batch-check=%(objectname) %(objectsize)"])
        .stdin(Stdio::from(file?))
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let out = command.output()?;
    anyhow::ensure!(out.status.success(), "cat-file --batch-check failed");
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let (oid, size) = line.split_once(' ')?;
            Some((oid.to_owned(), size.parse().ok()?))
        })
        .collect())
}

/// `git ls-tree -r -l -z` output as items: `MODE TYPE OID SIZE\tPATH\0`.
pub fn parse_ls_tree(bytes: &[u8]) -> anyhow::Result<Vec<TreeItem>> {
    let mut items = Vec::new();
    for record in bytes.split(|byte| *byte == 0).filter(|record| !record.is_empty()) {
        let record = std::str::from_utf8(record)
            .map_err(|_| Unsupported("a git path is not UTF-8".into()))?;
        let (head, path) =
            record.split_once('\t').ok_or_else(|| anyhow::anyhow!("bad ls-tree line"))?;
        let mut fields = head.split_whitespace();
        let (Some(mode), Some(_kind), Some(oid), Some(size)) =
            (fields.next(), fields.next(), fields.next(), fields.next())
        else {
            anyhow::bail!("bad ls-tree line {record:?}");
        };
        items.push(TreeItem {
            path: path.to_owned(),
            mode: u32::from_str_radix(mode, 8)?,
            oid: oid.to_owned(),
            size: if size == "-" { 0 } else { size.parse()? },
        });
    }
    Ok(items)
}

/// Each path's last blob and mtime at one mount path: the record that keeps mtimes the same for
/// the same content, checkout after checkout. One line per path: `OID MTIME_NS PATH`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Book {
    paths: HashMap<String, (String, i64)>,
}

impl Book {
    /// The book at `file` (empty when there is none or it does not parse).
    #[must_use]
    pub fn load(file: &Path) -> Self {
        let Ok(text) = std::fs::read_to_string(file) else { return Self::default() };
        let mut paths = HashMap::new();
        for line in text.lines() {
            let mut parts = line.splitn(3, ' ');
            if let (Some(oid), Some(Ok(ns)), Some(path)) =
                (parts.next(), parts.next().map(str::parse::<i64>), parts.next())
            {
                paths.insert(path.to_owned(), (oid.to_owned(), ns));
            }
        }
        Self { paths }
    }

    /// The mtime to serve for `path` holding `oid`: last time's when the blob is the same, else
    /// `now_ns`. The book then holds exactly the paths asked for since [`Book::retain`].
    pub fn mtime(&mut self, path: &str, oid: &str, now_ns: i64) -> i64 {
        match self.paths.get(path) {
            Some((last, ns)) if last == oid => *ns,
            _ => {
                self.paths.insert(path.to_owned(), (oid.to_owned(), now_ns));
                now_ns
            }
        }
    }

    /// Forgets every path not in `keep`, so a path that comes back later counts as new content.
    pub fn retain(&mut self, keep: &BTreeSet<&str>) {
        self.paths.retain(|path, _| keep.contains(path.as_str()));
    }

    /// Writes the book to `file` (through a temporary file, so a crash leaves the old one).
    pub fn save(&self, file: &Path) -> anyhow::Result<()> {
        let mut text = String::new();
        for (path, (oid, ns)) in &self.paths {
            text.push_str(&format!("{oid} {ns} {path}\n"));
        }
        let temp = file.with_extension("tmp");
        std::fs::write(&temp, text)?;
        std::fs::rename(&temp, file)?;
        Ok(())
    }
}

/// One file of the commit as the index records it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IndexEntry {
    pub path: String,
    pub mode: u32,
    pub oid: String,
    pub size: u64,
    pub mtime_ns: i64,
    /// The manifest entry, whose inode number the mount serves (entry + 1).
    pub entry: u32,
}

/// A commit ready to mount: its manifest, where each entry's bytes come from, and its index.
pub struct Projection {
    pub commit: String,
    pub manifest: Manifest,
    pub sources: Vec<Source>,
    pub index: Vec<IndexEntry>,
    /// Paths that are links to folders on the machine's disk (build output).
    pub real_dirs: Vec<String>,
}

/// What [`Projection::build`] needs besides the tree.
pub struct Layout<'a> {
    /// Committer time of the commit, nanoseconds: the folders' mtime.
    pub commit_ns: i64,
    /// "Now", nanoseconds: the mtime of content the book has not seen at its path.
    pub now_ns: i64,
    /// The `.git` file's text (`gitdir: ...`), or none.
    pub gitfile: Option<String>,
    /// The folder on the machine's disk that holds the build output folders, or none: no links
    /// to build output folders at all (a read-only lower that many checkouts share, where each
    /// checkout's own upper keeps its `target/`).
    pub real_root: Option<&'a Path>,
    /// Link texts of the commit's symlinks, by blob id.
    pub links: &'a HashMap<String, String>,
}

/// The build output folder each marker file asks for, beside it.
const REAL_DIRS: [(&str, &str); 3] =
    [("Cargo.lock", "target"), ("package.json", "node_modules"), ("Package.swift", ".build")];

impl Projection {
    /// The projection of `commit`'s `items`, with mtimes from `book` (updated to this commit).
    pub fn build(
        commit: &str,
        items: &[TreeItem],
        book: &mut Book,
        layout: &Layout<'_>,
    ) -> anyhow::Result<Self> {
        let paths: BTreeSet<&str> = items.iter().map(|item| item.path.as_str()).collect();
        let mut folders = BTreeSet::new();
        for path in &paths {
            let mut at = *path;
            while let Some((above, _)) = at.rsplit_once('/') {
                if !folders.insert(above) {
                    break;
                }
                at = above;
            }
        }
        let mut wanted = BTreeSet::new();
        for item in items {
            let (dir, name) = match item.path.rsplit_once('/') {
                Some((dir, name)) => (dir, name),
                None => ("", item.path.as_str()),
            };
            for (marker, output) in REAL_DIRS {
                if name != marker || layout.real_root.is_none() {
                    continue;
                }
                let real =
                    if dir.is_empty() { output.to_owned() } else { format!("{dir}/{output}") };
                if !paths.contains(real.as_str()) && !folders.contains(real.as_str()) {
                    wanted.insert(real);
                }
            }
        }
        let mut list =
            Vec::with_capacity(items.len().saturating_add(wanted.len()).saturating_add(1));
        let mut sources = HashMap::with_capacity(items.len().saturating_add(1));
        let mut mtimes = HashMap::with_capacity(items.len());
        for item in items {
            let mtime_ns = if item.mode == GITLINK {
                layout.commit_ns
            } else {
                book.mtime(&item.path, &item.oid, layout.now_ns)
            };
            mtimes.insert(item.path.as_str(), mtime_ns);
            let (kind, link, source) = match item.mode {
                GITLINK => (Kind::Dir, None, Source::None),
                LINK => {
                    let text = layout
                        .links
                        .get(&item.oid)
                        .ok_or_else(|| anyhow::anyhow!("no link text for {}", item.path))?;
                    (Kind::Link, Some(text.clone()), Source::None)
                }
                _ => (Kind::File, None, Source::Blob(item.oid.clone())),
            };
            let mode = match item.mode {
                GITLINK => 0o755,
                LINK => 0o777,
                mode if mode & 0o111 != 0 => 0o755,
                _ => 0o644,
            };
            sources.insert(item.path.clone(), source);
            list.push(Item {
                path: item.path.clone(),
                kind,
                mode,
                size: item.size,
                mtime_ns,
                link,
            });
        }
        book.retain(&paths);
        if let Some(text) = &layout.gitfile {
            anyhow::ensure!(!paths.contains(".git"), "the commit has a .git of its own");
            sources.insert(".git".to_owned(), Source::Bytes(text.clone().into_bytes()));
            list.push(Item {
                path: ".git".into(),
                kind: Kind::File,
                mode: 0o644,
                size: text.len() as u64,
                mtime_ns: layout.commit_ns,
                link: None,
            });
        }
        // `wanted` is empty without a `real_root`.
        for (real, root) in wanted.iter().filter_map(|real| Some((real, layout.real_root?))) {
            let target = root.join(real);
            list.push(Item {
                path: real.clone(),
                kind: Kind::Link,
                mode: 0o777,
                size: 0,
                mtime_ns: layout.commit_ns,
                link: Some(target.to_string_lossy().into_owned()),
            });
        }
        let manifest = Manifest::build_with(layout.commit_ns, list, Case::Sensitive)?;
        let mut by_entry = vec![Source::None; manifest.len()];
        let mut index = Vec::with_capacity(items.len());
        for item in items {
            let entry = manifest
                .resolve(&item.path)
                .ok_or_else(|| anyhow::anyhow!("{} is not in the manifest", item.path))?;
            if let Some(source) = sources.remove(&item.path) {
                *by_entry
                    .get_mut(entry as usize)
                    .ok_or_else(|| anyhow::anyhow!("manifest entry {entry} is out of range"))? =
                    source;
            }
            index.push(IndexEntry {
                path: item.path.clone(),
                mode: item.mode,
                oid: item.oid.clone(),
                size: item.size,
                mtime_ns: mtimes.get(item.path.as_str()).copied().unwrap_or(layout.commit_ns),
                entry,
            });
        }
        if let (Some(source), Some(entry)) = (sources.remove(".git"), manifest.resolve(".git")) {
            *by_entry
                .get_mut(entry as usize)
                .ok_or_else(|| anyhow::anyhow!("manifest entry {entry} is out of range"))? = source;
        }
        index.sort_by(|a, b| a.path.as_bytes().cmp(b.path.as_bytes()));
        Ok(Self {
            commit: commit.to_owned(),
            manifest,
            sources: by_entry,
            index,
            real_dirs: wanted.into_iter().collect(),
        })
    }
}

/// The index (version 2) of `entries`, with the stat data the mount serves for each: mtime and
/// ctime from the manifest, inode number entry + 1, owner `uid`/`gid`. git then finds every file
/// unchanged by stat alone.
pub fn index_bytes(
    entries: &[IndexEntry],
    format: ObjectFormat,
    uid: u32,
    gid: u32,
) -> anyhow::Result<Vec<u8>> {
    index_bytes_sparse(entries, &[], format, uid, gid)
}

/// [`index_bytes`], plus `skipped`: the commit's paths a sparse checkout leaves out, as git
/// records them (skip-worktree, no stat), so the index still holds the whole commit and git sees
/// nothing deleted. Index version 3 when there are any (its extended flags carry the bit).
pub fn index_bytes_sparse(
    entries: &[IndexEntry],
    skipped: &[TreeItem],
    format: ObjectFormat,
    uid: u32,
    gid: u32,
) -> anyhow::Result<Vec<u8>> {
    let skip = skipped.iter().map(|item| IndexEntry {
        path: item.path.clone(),
        mode: item.mode,
        oid: item.oid.clone(),
        size: 0,
        mtime_ns: 0,
        entry: u32::MAX,
    });
    let mut all: Vec<(IndexEntry, bool)> = entries
        .iter()
        .cloned()
        .map(|entry| (entry, false))
        .chain(skip.map(|e| (e, true)))
        .collect();
    if !skipped.is_empty() {
        all.sort_by(|a, b| a.0.path.as_bytes().cmp(b.0.path.as_bytes()));
    }
    let version: u32 = if skipped.is_empty() { 2 } else { 3 };
    let mut out = Vec::with_capacity(all.len().saturating_mul(100).saturating_add(32));
    out.extend_from_slice(b"DIRC");
    out.extend_from_slice(&version.to_be_bytes());
    out.extend_from_slice(&u32::try_from(all.len())?.to_be_bytes());
    for (entry, skip_worktree) in &all {
        let (seconds, nanos) = if entry.mode == GITLINK || *skip_worktree {
            (0, 0)
        } else {
            (entry.mtime_ns.div_euclid(1_000_000_000), entry.mtime_ns.rem_euclid(1_000_000_000))
        };
        let (ino, uid, gid, size) = if entry.mode == GITLINK || *skip_worktree {
            (0, 0, 0, 0)
        } else {
            (u64::from(entry.entry) + 1, uid, gid, entry.size)
        };
        let start = out.len();
        // ctime, mtime (seconds, nanoseconds), dev, ino, mode, uid, gid, size: 32 bits each, the
        // low bits of a wider number, as git stores them.
        let (s, n, i, z) = (
            crate::low32_u64(seconds.cast_unsigned()),
            crate::low32_u64(nanos.cast_unsigned()),
            crate::low32_u64(ino),
            crate::low32_u64(size),
        );
        for field in [s, n, s, n, 0, i, entry.mode, uid, gid, z] {
            out.extend_from_slice(&field.to_be_bytes());
        }
        out.extend_from_slice(&hex(&entry.oid, format)?);
        let name = entry.path.as_bytes();
        let flags = u16::try_from(name.len().min(0xfff))?;
        if *skip_worktree {
            // The extended bit, then the extended flags with skip-worktree.
            out.extend_from_slice(&(flags | 0x4000).to_be_bytes());
            out.extend_from_slice(&0x4000u16.to_be_bytes());
        } else {
            out.extend_from_slice(&flags.to_be_bytes());
        }
        out.extend_from_slice(name);
        let len = out.len().saturating_sub(start);
        let padded = len.saturating_add(8) & !7;
        out.resize(start.saturating_add(padded), 0);
    }
    let digest = format.digest(&out);
    out.extend_from_slice(&digest);
    Ok(out)
}

fn hex(oid: &str, format: ObjectFormat) -> anyhow::Result<Vec<u8>> {
    let len = format.id_bytes();
    anyhow::ensure!(oid.len() == len.saturating_mul(2), "not a {format:?} object id: {oid}");
    let mut bytes = vec![0u8; len];
    for (byte, pair) in bytes.iter_mut().zip(oid.as_bytes().chunks_exact(2)) {
        let pair = std::str::from_utf8(pair)?;
        *byte = u8::from_str_radix(pair, 16)?;
    }
    Ok(bytes)
}

/// A worktree of the host's mirror whose files are the mount: its state folder lives in the
/// mirror (`worktrees/NAME`), on the real disk, as `git worktree add` would make it.
pub struct Worktree {
    pub admin: PathBuf,
}

impl Worktree {
    /// Checks that an existing admin directory belongs to this projection, without writing it.
    pub fn validate(git_dir: &Path, name: &str, at: &Path) -> anyhow::Result<Self> {
        let name_path = Path::new(name);
        anyhow::ensure!(
            name_path.components().count() == 1
                && matches!(name_path.components().next(), Some(std::path::Component::Normal(_))),
            "invalid worktree name {name:?}"
        );
        let admin = git_dir.join("worktrees").join(name_path);
        match std::fs::symlink_metadata(&admin) {
            Ok(metadata) => {
                anyhow::ensure!(
                    metadata.file_type().is_dir(),
                    "worktree admin {} is not a directory",
                    admin.display()
                );
                let expected_gitdir = format!("{}\n", at.join(".git").display());
                let checks = [
                    ("commondir", b"../..\n".as_slice()),
                    ("gitdir", expected_gitdir.as_bytes()),
                    ("locked", b"a cmux-projection mount\n".as_slice()),
                ];
                for (file, expected) in checks {
                    let held = std::fs::read(admin.join(file)).map_err(|error| {
                        anyhow::anyhow!(
                            "worktree admin {} is not owned by this projection: cannot read {file}: {error}",
                            admin.display()
                        )
                    })?;
                    anyhow::ensure!(
                        held == expected,
                        "worktree admin {} is not owned by this projection",
                        admin.display()
                    );
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        Ok(Self { admin })
    }

    /// Registers worktree `name` of `git_dir` at `at` on `commit` (detached), with `index`, and a
    /// `locked` note so `git worktree prune` keeps it while the mount is down. `excludes` are
    /// paths git should not list as untracked (the build output links), kept in this worktree's
    /// own config.
    pub fn write(
        git_dir: &Path,
        name: &str,
        at: &Path,
        commit: &str,
        index: &[u8],
        excludes: &[String],
    ) -> anyhow::Result<Self> {
        let worktree = Self::validate(git_dir, name, at)?;
        let admin = &worktree.admin;

        let mut bare = git(git_dir);
        bare.args(["config", "--bool", "core.bare"]);
        let bare = output(bare).is_ok_and(|out| config_is_true(&out));
        let mut shared_bare = Command::new("git");
        shared_bare
            .arg("config")
            .arg("--file")
            .arg(git_dir.join("config"))
            .args(["--bool", "core.bare"]);
        let shared_bare = output(shared_bare).is_ok_and(|out| config_is_true(&out));
        let mut extension = git(git_dir);
        extension.args(["config", "--bool", "extensions.worktreeConfig"]);
        let extension_enabled = output(extension).is_ok_and(|out| config_is_true(&out));
        if shared_bare {
            // A bare mirror's `core.bare=true` used to live in the shared config.  Once
            // worktreeConfig is enabled that value is inherited by every ordinary worktree,
            // making `git status` there fail with "must be run in a work tree".  Move the
            // setting to the mirror's own worktree config before enabling the extension, then
            // remove it from the shared config so ordinary worktrees stay non-bare.
            let main_config = git_dir.join("config.worktree");
            let mut command = Command::new("git");
            command.arg("config").arg("--file").arg(&main_config);
            command.args(["core.bare", "true"]);
            output(command)?;
            if !extension_enabled {
                let mut command = git(git_dir);
                command.args(["config", "extensions.worktreeConfig", "true"]);
                output(command)?;
            }
            let mut command = git(git_dir);
            command.args(["config", "--unset", "core.bare"]);
            output(command)?;
        }

        std::fs::create_dir_all(git_dir.join("worktrees"))?;
        match std::fs::create_dir(admin) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                // A concurrent claimant may have created this directory after the first
                // validation. Re-read all ownership markers before touching any file.
                Self::validate(git_dir, name, at)?;
            }
            Err(error) => return Err(error.into()),
        }
        // Each file is written only when its bytes change: build scripts watch `HEAD` (cmux's
        // build identity does), and a rewrite with the same commit would rerun them.
        write_if_changed(&admin.join("commondir"), b"../..\n")?;
        let gitdir = format!("{}\n", at.join(".git").display());
        write_if_changed(&admin.join("gitdir"), gitdir.as_bytes())?;
        write_if_changed(&admin.join("HEAD"), format!("{commit}\n").as_bytes())?;
        write_if_changed(&admin.join("locked"), b"a cmux-projection mount\n")?;
        let exclude = admin.join("projection-exclude");
        let mut text = String::new();
        for path in excludes {
            text.push_str(&format!("/{path}\n"));
        }
        write_if_changed(&exclude, text.as_bytes())?;
        write_if_changed(&admin.join("index"), index)?;
        // Git reads a worktree's own config only with extensions.worktreeConfig. Enable it for
        // bare mirrors too; without it the build output links show as untracked.
        if bare || extension_enabled {
            let config = admin.join("config.worktree");
            let mut read = Command::new("git");
            read.arg("config").arg("--file").arg(&config).args(["--get", "core.excludesFile"]);
            let set = output(read).unwrap_or_default();
            if set.strip_suffix(b"\n") != Some(exclude.as_os_str().as_encoded_bytes()) {
                let mut command = Command::new("git");
                command.arg("config").arg("--file").arg(&config);
                command.arg("core.excludesFile").arg(&exclude);
                output(command)?;
            }
            if bare {
                let mut command = Command::new("git");
                command.arg("config").arg("--file").arg(&config);
                command.args(["core.bare", "false"]);
                output(command)?;
            }
        }
        Ok(worktree)
    }

    /// Whether the worktree at `admin` already has `sparse` as its patterns (no `--sparse` and no
    /// `info/sparse-checkout` count as the same), so an index written for other patterns is
    /// written again.
    #[must_use]
    #[cfg(any(target_os = "linux", target_os = "macos", test))]
    pub fn sparse_matches(admin: &Path, sparse: Option<&Sparse>) -> bool {
        let held = std::fs::read_to_string(admin.join("info").join("sparse-checkout")).ok();
        held.as_deref() == sparse.map(Sparse::text)
    }

    /// Records `sparse` as this worktree's sparse patterns the way `git sparse-checkout set
    /// --no-cone` does: the patterns in `info/sparse-checkout`, `core.sparseCheckout=true` and
    /// `core.sparseCheckoutCone=false` in the worktree's own config. None turns sparse off again.
    #[cfg(any(target_os = "linux", target_os = "macos", test))]
    pub fn set_sparse(&self, git_dir: &Path, sparse: Option<&Sparse>) -> anyhow::Result<()> {
        let file = self.admin.join("info").join("sparse-checkout");
        let config = self.admin.join("config.worktree");
        let Some(sparse) = sparse else {
            if file.exists() {
                std::fs::remove_file(&file)?;
            }
            for key in ["core.sparseCheckout", "core.sparseCheckoutCone"] {
                let mut unset = Command::new("git");
                unset.arg("config").arg("--file").arg(&config).args(["--unset", key]);
                // Exit 5 (no such key) is the state wanted.
                let _ = output(unset);
            }
            return Ok(());
        };
        let mut command = git(git_dir);
        command.args(["config", "--bool", "extensions.worktreeConfig"]);
        anyhow::ensure!(
            output(command).is_ok_and(|out| out.starts_with(b"true")),
            "--sparse needs the worktree's own config: run `git --git-dir {} config \
             extensions.worktreeConfig true` first",
            git_dir.display()
        );
        std::fs::create_dir_all(self.admin.join("info"))?;
        write_if_changed(&file, sparse.text().as_bytes())?;
        for (key, value) in [("core.sparseCheckout", "true"), ("core.sparseCheckoutCone", "false")]
        {
            let mut read = Command::new("git");
            read.arg("config").arg("--file").arg(&config).args(["--get", key]);
            if output(read).is_ok_and(|out| out.strip_suffix(b"\n") == Some(value.as_bytes())) {
                continue;
            }
            let mut set = Command::new("git");
            set.arg("config").arg("--file").arg(&config).args([key, value]);
            output(set)?;
        }
        Ok(())
    }

    /// The `.git` file's text for this worktree.
    #[must_use]
    pub fn gitfile(admin: &Path) -> String {
        format!("gitdir: {}\n", admin.display())
    }
}

/// Whether remounting may replace the worktree's HEAD and index.  A symbolic HEAD means that
/// somebody used ordinary Git in the mounted checkout (for example `git switch -c topic`), so a
/// non-fresh remount must refuse instead of silently discarding that branch and its staged state.
pub fn remount_needs_reset(admin: &Path, commit: &str, fresh: bool) -> anyhow::Result<bool> {
    let head = std::fs::read_to_string(admin.join("HEAD")).ok();
    if !fresh && head.as_deref().is_some_and(|head| head.trim_start().starts_with("ref:")) {
        anyhow::bail!(
            "existing projection worktree has a symbolic HEAD; refusing remount without --fresh"
        );
    }
    Ok(fresh || head.is_none_or(|head| head.trim() != commit) || !admin.join("index").exists())
}

fn config_is_true(value: &[u8]) -> bool {
    value.strip_suffix(b"\n").unwrap_or(value) == b"true"
}

/// Writes `bytes` to `file` (through a temporary file) unless it already holds them, so its mtime
/// moves only when its content does.
fn write_if_changed(file: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    if std::fs::read(file).is_ok_and(|held| held == bytes) {
        return Ok(());
    }
    let temp = file.with_extension("projection.tmp");
    std::fs::write(&temp, bytes)?;
    std::fs::rename(&temp, file)?;
    Ok(())
}

/// Link texts of every symlink in `items`, by blob id, read in one `git cat-file --batch`.
pub fn link_texts(git_dir: &Path, items: &[TreeItem]) -> anyhow::Result<HashMap<String, String>> {
    let oids: BTreeSet<&str> =
        items.iter().filter(|item| item.mode == LINK).map(|item| item.oid.as_str()).collect();
    let mut texts = HashMap::new();
    if oids.is_empty() {
        return Ok(texts);
    }
    let mut cat = CatFile::spawn(git_dir)?;
    for oid in oids {
        let bytes = cat.blob_limited(oid, 4095).map_err(|_| {
            Unsupported(format!("link blob {oid} is missing or exceeds the 4095-byte target limit"))
        })?;
        let text = String::from_utf8(bytes)
            .map_err(|_| Unsupported(format!("link blob {oid} is not UTF-8")))?;
        texts.insert(oid.to_owned(), text);
    }
    Ok(texts)
}

/// One long-lived `git cat-file --batch`.
struct CatFile {
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    /// Held so the process ends with this handle, after its stdin (above) closes.
    _child: Child,
}

impl Drop for CatFile {
    /// Ends and reaps the process, so a retired one keeps no pack open and leaves no zombie. Only
    /// a process no read is using is dropped: the pool hands each to one read at a time.
    fn drop(&mut self) {
        let _ = self._child.kill();
        let _ = self._child.wait();
    }
}

impl CatFile {
    /// The process id (tests: which packs it maps).
    #[cfg(test)]
    fn pid(&self) -> u32 {
        self._child.id()
    }

    fn spawn(git_dir: &Path) -> anyhow::Result<Self> {
        Self::spawn_from(git(git_dir))
    }

    /// A reader that answers only from the objects `git_dir` holds: a blob it lacks is never
    /// fetched from its promisor remote. `GIT_NO_LAZY_FETCH` turns lazy fetches off (git 2.44 and
    /// later); `GIT_ALLOW_PROTOCOL=none` makes one fail at once without the network on an older
    /// git. Either way git ends the process on the first blob it lacks, so the caller spawns a
    /// fresh one ([`ObjectReader`]).
    fn spawn_local(git_dir: &Path) -> anyhow::Result<Self> {
        let mut command = git(git_dir);
        command.env("GIT_NO_LAZY_FETCH", "1").env("GIT_ALLOW_PROTOCOL", "none");
        Self::spawn_from(command)
    }

    /// `lazy_fetch` false: a blob the store lacks is answered from nothing, not fetched from the
    /// promisor remote (the caller asks its own sources first; see [`CatFile::spawn_local`]).
    fn spawn_with(git_dir: &Path, lazy_fetch: bool) -> anyhow::Result<Self> {
        if lazy_fetch { Self::spawn(git_dir) } else { Self::spawn_local(git_dir) }
    }

    fn spawn_from(mut command: Command) -> anyhow::Result<Self> {
        let mut child = command
            .args(["cat-file", "--batch"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let stdin = child.stdin.take().ok_or_else(|| anyhow::anyhow!("no stdin"))?;
        let stdout =
            BufReader::new(child.stdout.take().ok_or_else(|| anyhow::anyhow!("no stdout"))?);
        Ok(Self { _child: child, stdin, stdout })
    }

    fn record(&mut self, oid: &str) -> Result<(String, u64), FetchError> {
        writeln!(self.stdin, "{oid}").map_err(|_| FetchError::Failed)?;
        self.stdin.flush().map_err(|_| FetchError::Failed)?;
        let mut header = String::new();
        self.stdout.read_line(&mut header).map_err(|_| FetchError::Failed)?;
        let mut fields = header.split_whitespace();
        let (Some(_), Some(kind), Some(size), None) =
            (fields.next(), fields.next(), fields.next(), fields.next())
        else {
            return Err(FetchError::Failed);
        };
        Ok((kind.to_owned(), size.parse().map_err(|_| FetchError::Failed)?))
    }

    fn drain(&mut self, size: u64) -> Result<(), FetchError> {
        let mut limited = self.stdout.by_ref().take(size);
        std::io::copy(&mut limited, &mut std::io::sink()).map_err(|_| FetchError::Failed)?;
        if limited.limit() != 0 {
            return Err(FetchError::Failed);
        }
        let mut newline = [0_u8; 1];
        self.stdout.read_exact(&mut newline).map_err(|_| FetchError::Failed)?;
        if newline != *b"\n" {
            return Err(FetchError::Failed);
        }
        Ok(())
    }

    fn blob(&mut self, oid: &str) -> Result<Vec<u8>, FetchError> {
        let (kind, size) = self.record(oid)?;
        if kind != "blob" {
            self.drain(size)?;
            return Err(FetchError::Failed);
        }
        let mut bytes = Vec::with_capacity(usize::try_from(size).map_err(|_| FetchError::Failed)?);
        self.stdout.by_ref().take(size).read_to_end(&mut bytes).map_err(|_| FetchError::Failed)?;
        if bytes.len() as u64 != size {
            return Err(FetchError::Failed);
        }
        let mut newline = [0_u8; 1];
        self.stdout.read_exact(&mut newline).map_err(|_| FetchError::Failed)?;
        if newline != *b"\n" {
            return Err(FetchError::Failed);
        }
        Ok(bytes)
    }

    /// The next `len` bytes of the payload [`CatFile::record`] announced.
    fn take(&mut self, len: u64) -> Result<Vec<u8>, FetchError> {
        let mut bytes = Vec::with_capacity(usize::try_from(len).map_err(|_| FetchError::Failed)?);
        self.stdout.by_ref().take(len).read_to_end(&mut bytes).map_err(|_| FetchError::Failed)?;
        if bytes.len() as u64 != len {
            return Err(FetchError::Failed);
        }
        Ok(bytes)
    }

    /// Skips the next `len` bytes of the payload, holding none of them.
    fn skip(&mut self, len: u64) -> Result<(), FetchError> {
        let mut limited = self.stdout.by_ref().take(len);
        std::io::copy(&mut limited, &mut std::io::sink()).map_err(|_| FetchError::Failed)?;
        if limited.limit() != 0 {
            return Err(FetchError::Failed);
        }
        Ok(())
    }

    /// Reads the newline after a payload read to its end: the stream is at the next header.
    fn newline(&mut self) -> Result<(), FetchError> {
        let mut newline = [0_u8; 1];
        self.stdout.read_exact(&mut newline).map_err(|_| FetchError::Failed)?;
        if newline != *b"\n" {
            return Err(FetchError::Failed);
        }
        Ok(())
    }

    fn blob_limited(&mut self, oid: &str, max: u64) -> Result<Vec<u8>, FetchError> {
        let (kind, size) = self.record(oid)?;
        if kind != "blob" || size > max {
            self.drain(size)?;
            return Err(FetchError::Failed);
        }
        let mut bytes = Vec::with_capacity(usize::try_from(size).map_err(|_| FetchError::Failed)?);
        self.stdout.by_ref().take(size).read_to_end(&mut bytes).map_err(|_| FetchError::Failed)?;
        if bytes.len() as u64 != size {
            return Err(FetchError::Failed);
        }
        let mut newline = [0_u8; 1];
        self.stdout.read_exact(&mut newline).map_err(|_| FetchError::Failed)?;
        if newline != *b"\n" {
            return Err(FetchError::Failed);
        }
        Ok(bytes)
    }
}

/// Reads blobs of a git object store by id, for a seed ([`crate::peers::serve`]), from what the
/// store holds and nothing else. A seed's mirror is a partial clone, so a plain `cat-file` fetched
/// every blob it lacked from GitHub, one round trip per blob, inside the batch stream: a checkout
/// that asked the seed for 54 blobs it lacked waited about 560 ms each (30 s), when the next
/// source could have answered them in one request.
pub struct ObjectReader {
    git_dir: PathBuf,
    cat: Option<CatFile>,
}

impl ObjectReader {
    pub fn spawn(git_dir: &Path) -> anyhow::Result<Self> {
        Ok(Self { git_dir: git_dir.to_owned(), cat: Some(CatFile::spawn_local(git_dir)?) })
    }

    /// A reader that refuses promisor fetches, for a seed serving only local objects.
    pub fn spawn_local(git_dir: &Path) -> anyhow::Result<Self> {
        Self::spawn(git_dir)
    }

    /// The blob's bytes, or `None` when the store has no blob by that id. A miss may have ended
    /// the `cat-file` (see [`CatFile::spawn_local`]), so the next read starts a fresh one.
    pub fn blob(&mut self, oid: &str) -> Option<Vec<u8>> {
        let cat = match &mut self.cat {
            Some(cat) => cat,
            None => self.cat.insert(CatFile::spawn_local(&self.git_dir).ok()?),
        };
        // Local object readers serve S3 uploads and seed responses. Keep the local path
        // unbounded; the peer receive path applies MAX_HTTP_BODY_BYTES independently.
        let bytes = cat.blob(oid).ok();
        if bytes.is_none() {
            self.cat = None;
        }
        bytes
    }
}

/// The most blobs kept in memory, and their bytes, so a file read in many pieces costs one
/// object read.
const RECENT_FILES: usize = 64;
const RECENT_BYTES: usize = 64 * 1024 * 1024;
/// Blobs up to this size are read whole and kept. A bigger one is read a range at a time, and only
/// the ranges asked for are held: reading any part of a 5 GiB blob used to hold all 5 GiB.
const WHOLE_BYTES: u64 = 8 * 1024 * 1024;
/// The most `git cat-file` processes held part way through a big blob, ready to go on from where
/// they stopped. Fewer than [`MAX_CATS`], so a small file's read always finds a process; a read at
/// the cap ends the oldest stream first.
const STREAMS: usize = 2;
/// A stream ended with at most this much of its blob left is read to the end, so its process
/// serves again; with more left the process ends.
const DRAIN_BYTES: u64 = 1024 * 1024;

/// Bytes held from a blob: the whole of it (`start` 0, `bytes` of length `size`) or one range.
struct Piece {
    entry: u32,
    start: u64,
    /// The blob's size.
    size: u64,
    bytes: Arc<Vec<u8>>,
}

impl Piece {
    /// `len` bytes at `offset` (fewer at the blob's end), when this holds all of them.
    fn get(&self, entry: u32, offset: u64, len: u64) -> Option<Vec<u8>> {
        if entry != self.entry || offset < self.start {
            return None;
        }
        let end = self.start.saturating_add(self.bytes.len() as u64);
        if offset.saturating_add(len).min(self.size) > end {
            return None;
        }
        Some(range(&self.bytes, self.start, offset, len))
    }
}

/// A `git cat-file --batch` part way through blob `entry`'s payload, at byte `at` of its `size`.
struct Stream {
    entry: u32,
    at: u64,
    size: u64,
    cat: CatFile,
    generation: u64,
    used: Instant,
}

/// `len` bytes at `offset` of a blob whose bytes from `start` on are `bytes` (fewer at its end).
fn range(bytes: &[u8], start: u64, offset: u64, len: u64) -> Vec<u8> {
    let from = usize::try_from(offset.saturating_sub(start)).unwrap_or(usize::MAX).min(bytes.len());
    let to = from.saturating_add(usize::try_from(len).unwrap_or(usize::MAX)).min(bytes.len());
    bytes.get(from..to).unwrap_or_default().to_vec()
}

/// What [`GitBlobs::open`] found: a small blob's bytes, or a stream at the start of a big one.
enum Opened {
    Whole(Arc<Vec<u8>>),
    Stream(Stream),
}

/// How long a pooled `git cat-file --batch` may sit unused, and the recent blobs stay held, before
/// the mount gives that memory back. Each process keeps its own delta-base cache and heap (tens of
/// MB, some past 150 MB). An agent's checkout sits idle most of its life: that memory is what packs
/// more agents on a host.
const IDLE: Duration = Duration::from_secs(30);
/// How often the reaper looks.
const SWEEP: Duration = Duration::from_secs(10);
/// How often the reaper checks the store's packs. A `git cat-file --batch` opens the packs it
/// finds and keeps them open for its life: after a `git repack -ad` (gc, or the mirror's own
/// maintenance) deletes them, a pooled process that is never idle for [`IDLE`] keeps their bytes
/// on the disk, out of sight of `du` (a lane VM had 62 GB held so, by processes days old).
const PACK_CHECK: Duration = Duration::from_secs(60);
/// The most `git cat-file --batch` processes one mount runs at once. The pool starts empty, the
/// first read starts one, and a second (up to this cap) starts only while every live one is busy;
/// past the cap a read waits for the next free one (a blob read takes about a millisecond). The
/// mount runs 16 FUSE workers, and the pool used to grow to all 16: on one lane VM 128 checkouts
/// held 1,459 git processes and 73 GB, and the host thrashed. 4 keeps a parallel build's reads
/// moving (the kernel's page cache and the recent blobs below answer most repeats) at a quarter of
/// the worst case.
const MAX_CATS: usize = 4;

struct Pooled {
    cat: CatFile,
    used: Instant,
    /// The store's [`Packs::generation`] when the process started.
    generation: u64,
}

/// The store's `objects/pack` folder, as last seen: its mtime moves whenever a pack is added or
/// deleted, and each move is a new generation. A process from an older generation is retired.
struct Packs {
    dir: PathBuf,
    mtime: Option<std::time::SystemTime>,
    checked: Instant,
    generation: u64,
}

impl Packs {
    fn new(git_dir: &Path) -> Self {
        let dir = objects_dir(git_dir).join("pack");
        let mtime = std::fs::metadata(&dir).and_then(|meta| meta.modified()).ok();
        Self { dir, mtime, checked: Instant::now(), generation: 0 }
    }

    /// Reads the folder's mtime when [`PACK_CHECK`] (`every`) has passed, and starts a new
    /// generation when it moved.
    fn check(&mut self, now: Instant, every: Duration) {
        if now.saturating_duration_since(self.checked) < every {
            return;
        }
        self.checked = now;
        let mtime = std::fs::metadata(&self.dir).and_then(|meta| meta.modified()).ok();
        if mtime != self.mtime {
            self.mtime = mtime;
            self.generation = self.generation.saturating_add(1);
        }
    }
}

/// The object folder of `git_dir`, or of the repository it shares one with (`commondir`).
fn objects_dir(git_dir: &Path) -> PathBuf {
    let common = std::fs::read_to_string(git_dir.join("commondir"))
        .map(|text| git_dir.join(text.trim()))
        .unwrap_or_else(|_| git_dir.to_owned());
    common.join("objects")
}

/// The pool's processes: the free ones, and how many are alive (free and in use).
#[derive(Default)]
struct Pool {
    /// Most recently used last: a read takes from the end, so the oldest age out first.
    free: Vec<Pooled>,
    live: usize,
}

/// What [`GitBlobs`] holds between reads, shared with its reaper thread by a weak handle.
struct Held {
    pool: Mutex<Pool>,
    /// Signalled when a process goes back to the pool or ends, for a read waiting at the cap.
    freed: Condvar,
    /// The most processes alive at once (tests and the bench).
    peak: AtomicUsize,
    recent: Mutex<VecDeque<Piece>>,
    /// Processes part way through a big blob, most recently used first (at most [`STREAMS`]).
    streams: Mutex<VecDeque<Stream>>,
    last_read: Mutex<Instant>,
    packs: Mutex<Packs>,
}

impl Held {
    /// The store's pack generation now.
    fn generation(&self) -> u64 {
        self.packs.lock().unwrap_or_else(PoisonError::into_inner).generation
    }

    /// A free process, a new one while fewer than [`MAX_CATS`] live, or the next one freed;
    /// with the pack generation it started in.
    /// `lazy_fetch` false: the new process never fetches a blob the store lacks
    /// ([`CatFile::spawn_with`]); every process of one mount is spawned the same way.
    fn take(&self, git_dir: &Path, lazy_fetch: bool) -> Result<(CatFile, u64), FetchError> {
        let mut pool = self.pool.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            if let Some(pooled) = pool.free.pop() {
                return Ok((pooled.cat, pooled.generation));
            }
            if pool.live < MAX_CATS {
                pool.live = pool.live.saturating_add(1);
                self.peak.fetch_max(pool.live, Ordering::Relaxed);
                drop(pool);
                let generation = self.generation();
                return match CatFile::spawn_with(git_dir, lazy_fetch) {
                    Ok(cat) => Ok((cat, generation)),
                    Err(_) => {
                        self.ended(1);
                        Err(FetchError::Failed)
                    }
                };
            }
            // At the cap: a process held part way through a big blob makes way first.
            drop(pool);
            let retired = self.retire_stream();
            pool = self.pool.lock().unwrap_or_else(PoisonError::into_inner);
            if !retired && pool.free.is_empty() && pool.live >= MAX_CATS {
                pool = self.freed.wait(pool).unwrap_or_else(PoisonError::into_inner);
            }
        }
    }

    /// Ends the least recently used stream; false when none is held.
    fn retire_stream(&self) -> bool {
        let oldest = self.streams.lock().unwrap_or_else(PoisonError::into_inner).pop_back();
        match oldest {
            Some(stream) => {
                self.finish(stream);
                true
            }
            None => false,
        }
    }

    /// Ends `stream`: a short rest is read so the process goes back to the pool; else it ends.
    fn finish(&self, mut stream: Stream) {
        let rest = stream.size.saturating_sub(stream.at);
        if rest <= DRAIN_BYTES && stream.cat.skip(rest).and_then(|()| stream.cat.newline()).is_ok()
        {
            self.give(stream.cat, stream.generation);
        } else {
            drop(stream);
            self.ended(1);
        }
    }

    /// Holds `stream` for the next range, ending the least recently used past [`STREAMS`].
    fn keep_stream(&self, mut stream: Stream) {
        stream.used = Instant::now();
        let retired = {
            let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
            streams.push_front(stream);
            if streams.len() > STREAMS { streams.pop_back() } else { None }
        };
        if let Some(retired) = retired {
            self.finish(retired);
        }
    }

    /// The stream of `entry` furthest along that has not passed `offset`.
    fn take_stream(&self, entry: u32, offset: u64) -> Option<Stream> {
        let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
        let at = streams
            .iter()
            .enumerate()
            .filter(|(_, stream)| stream.entry == entry && stream.at <= offset)
            .max_by_key(|(_, stream)| stream.at)
            .map(|(at, _)| at)?;
        streams.remove(at)
    }

    /// `len` bytes at `offset` of `entry` when a held piece has all of them.
    fn piece(&self, entry: u32, offset: u64, len: u64) -> Option<Vec<u8>> {
        let recent = self.recent.lock().unwrap_or_else(PoisonError::into_inner);
        recent.iter().find_map(|piece| piece.get(entry, offset, len))
    }

    /// Holds `piece`, forgetting the oldest until at most [`RECENT_FILES`] pieces and
    /// [`RECENT_BYTES`] bytes are held. A piece over [`WHOLE_BYTES`] is not held.
    fn hold(&self, piece: Piece) {
        if piece.bytes.len() as u64 > WHOLE_BYTES || piece.bytes.is_empty() {
            return;
        }
        let mut recent = self.recent.lock().unwrap_or_else(PoisonError::into_inner);
        recent.push_front(piece);
        let mut total = 0usize;
        let mut keep = 0;
        for piece in recent.iter() {
            if keep >= RECENT_FILES || total.saturating_add(piece.bytes.len()) > RECENT_BYTES {
                break;
            }
            total = total.saturating_add(piece.bytes.len());
            keep = keep.saturating_add(1);
        }
        recent.truncate(keep);
    }

    /// Puts a process that answered back in the pool, or ends it when it started before the
    /// store's packs last changed (a repack may have deleted a pack it holds open).
    fn give(&self, cat: CatFile, generation: u64) {
        if generation != self.generation() {
            drop(cat);
            self.ended(1);
            return;
        }
        self.pool.lock().unwrap_or_else(PoisonError::into_inner).free.push(Pooled {
            cat,
            used: Instant::now(),
            generation,
        });
        self.freed.notify_one();
    }

    /// Counts `n` processes gone (a failed read drops its process: its pipe state is unknown).
    fn ended(&self, n: usize) {
        let mut pool = self.pool.lock().unwrap_or_else(PoisonError::into_inner);
        pool.live = pool.live.saturating_sub(n);
        drop(pool);
        self.freed.notify_all();
    }

    /// Ends every pooled process unused for `idle` (dropping it closes its stdin, and git exits),
    /// and every one that started before the store's packs last changed (checked once per
    /// `pack_check`: a repack that deletes a pack moves the folder's mtime); when the mount was
    /// not read for `idle`, drops the recent blobs and gives the freed heap back to the system.
    /// A process a read is using is not in the pool: it finishes that read, and is ended instead
    /// of pooled when it comes back ([`Held::give`]).
    fn sweep(&self, now: Instant, idle: Duration, pack_check: Duration) {
        let generation = {
            let mut packs = self.packs.lock().unwrap_or_else(PoisonError::into_inner);
            packs.check(now, pack_check);
            packs.generation
        };
        let ended: Vec<Pooled> = {
            let mut pool = self.pool.lock().unwrap_or_else(PoisonError::into_inner);
            let (old, fresh): (Vec<_>, Vec<_>) = pool.free.drain(..).partition(|p| {
                now.saturating_duration_since(p.used) >= idle || p.generation != generation
            });
            pool.free = fresh;
            pool.live = pool.live.saturating_sub(old.len());
            old
        };
        let streams: VecDeque<Stream> = {
            let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
            let (old, fresh): (VecDeque<_>, VecDeque<_>) = streams.drain(..).partition(|s| {
                now.saturating_duration_since(s.used) >= idle || s.generation != generation
            });
            *streams = fresh;
            old
        };
        let any_ended = !ended.is_empty() || !streams.is_empty();
        drop(ended);
        if !streams.is_empty() {
            let count = streams.len();
            drop(streams);
            self.ended(count);
        }
        let quiet = now.saturating_duration_since(
            *self.last_read.lock().unwrap_or_else(PoisonError::into_inner),
        ) >= idle;
        if quiet {
            let gone =
                std::mem::take(&mut *self.recent.lock().unwrap_or_else(PoisonError::into_inner));
            let any_gone = !gone.is_empty();
            drop(gone);
            if any_ended || any_gone {
                trim_heap();
            }
        }
    }
}

/// Returns freed heap pages to the system. glibc keeps what a burst of reads freed (the recent
/// blobs, up to 64 MB, and the read buffers) mapped in the process until asked, so an idle mount
/// kept its busiest moment's RSS.
fn trim_heap() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    // SAFETY: malloc_trim only returns free heap pages to the system; it touches no live allocation.
    unsafe {
        libc::malloc_trim(0);
    }
}

/// A projection's bytes from the host's git object store: a pool of `git cat-file --batch`
/// processes and the last few blobs read. Nothing is copied to disk. Both are given back after
/// [`IDLE`] unused, by a thread that ends with the mount.
pub struct GitBlobs {
    git_dir: PathBuf,
    sources: Vec<Source>,
    held: Arc<Held>,
    filler: Option<Filler>,
}

/// Gets one blob into the object store (peers, the controller disk, R2, then a blobless fetch),
/// true when it is there afterwards: what a first read of a missing blob calls.
pub type Filler = Arc<dyn Fn(&str) -> bool + Send + Sync>;

impl GitBlobs {
    #[must_use]
    pub fn new(git_dir: &Path, sources: Vec<Source>) -> Self {
        let held = Arc::new(Held {
            pool: Mutex::new(Pool::default()),
            freed: Condvar::new(),
            peak: AtomicUsize::new(0),
            recent: Mutex::new(VecDeque::new()),
            streams: Mutex::new(VecDeque::new()),
            last_read: Mutex::new(Instant::now()),
            packs: Mutex::new(Packs::new(git_dir)),
        });
        let weak: Weak<Held> = Arc::downgrade(&held);
        // Without the thread (spawn refused) the mount still works; it only keeps its memory.
        let _ = std::thread::Builder::new().name("projection-reaper".into()).spawn(move || {
            loop {
                std::thread::sleep(SWEEP);
                let Some(held) = weak.upgrade() else { return };
                held.sweep(Instant::now(), IDLE, PACK_CHECK);
            }
        });
        Self { git_dir: git_dir.to_owned(), sources, held, filler: None }
    }

    /// Blobs the store lacks are got by `filler` on their first read, not before the mount.
    #[must_use]
    pub fn with_filler(mut self, filler: Filler) -> Self {
        self.filler = Some(filler);
        self
    }

    /// How many `git cat-file` processes wait in the pool (tests).
    #[cfg(test)]
    fn pooled(&self) -> usize {
        self.held.pool.lock().unwrap_or_else(PoisonError::into_inner).free.len()
    }

    /// The most `git cat-file` processes alive at once (tests).
    #[cfg(test)]
    fn peak(&self) -> usize {
        self.held.peak.load(Ordering::Relaxed)
    }

    /// Bytes held in memory now, never more than [`RECENT_BYTES`] (tests).
    #[cfg(test)]
    fn retained(&self) -> usize {
        let recent = self.held.recent.lock().unwrap_or_else(PoisonError::into_inner);
        recent.iter().map(|piece| piece.bytes.len()).sum()
    }

    /// A process at the header of blob `oid`, with its generation and the blob's size. A process
    /// that answered anything else ends: its stream state is unknown.
    fn start(&self, oid: &str, lazy: bool) -> Result<(CatFile, u64, u64), FetchError> {
        let (mut cat, generation) = self.held.take(&self.git_dir, lazy)?;
        match cat.record(oid) {
            Ok((kind, size)) if kind == "blob" => Ok((cat, generation, size)),
            Ok(_) => {
                drop(cat);
                self.held.ended(1);
                Err(FetchError::Failed)
            }
            Err(error) => {
                drop(cat);
                self.held.ended(1);
                Err(error)
            }
        }
    }

    /// Starts reading blob `entry`: the whole of it, held, when it is at most [`WHOLE_BYTES`];
    /// else a stream at its start. A mount with a filler reads only what the store holds; a blob
    /// it lacks is filled, then read by a fresh process (the one that answered `missing` ended).
    fn open(&self, entry: u32, oid: &str) -> Result<Opened, FetchError> {
        let lazy = self.filler.is_none();
        let started = match self.start(oid, lazy) {
            Ok(started) => started,
            Err(error) => {
                if !self.filler.as_ref().is_some_and(|fill| fill(oid)) {
                    return Err(error);
                }
                self.start(oid, lazy)?
            }
        };
        let (mut cat, generation, size) = started;
        if size > WHOLE_BYTES {
            return Ok(Opened::Stream(Stream {
                entry,
                at: 0,
                size,
                cat,
                generation,
                used: Instant::now(),
            }));
        }
        let bytes = match cat.take(size).and_then(|bytes| cat.newline().map(|()| bytes)) {
            Ok(bytes) => bytes,
            Err(error) => {
                drop(cat);
                self.held.ended(1);
                return Err(error);
            }
        };
        self.held.give(cat, generation);
        let bytes = Arc::new(bytes);
        self.held.hold(Piece { entry, start: 0, size, bytes: bytes.clone() });
        Ok(Opened::Whole(bytes))
    }

    /// `len` bytes at `offset` of big blob `stream`, holding only them; the stream goes on from
    /// where they end.
    fn read_stream(
        &self,
        mut stream: Stream,
        offset: u64,
        len: u64,
    ) -> Result<Vec<u8>, FetchError> {
        if offset >= stream.size {
            self.held.keep_stream(stream);
            return Ok(Vec::new());
        }
        let len = len.min(stream.size.saturating_sub(offset));
        let read =
            stream.cat.skip(offset.saturating_sub(stream.at)).and_then(|()| stream.cat.take(len));
        let bytes = match read {
            Ok(bytes) => bytes,
            Err(error) => {
                drop(stream);
                self.held.ended(1);
                return Err(error);
            }
        };
        stream.at = offset.saturating_add(len);
        let bytes = Arc::new(bytes);
        self.held.hold(Piece {
            entry: stream.entry,
            start: offset,
            size: stream.size,
            bytes: bytes.clone(),
        });
        if stream.at == stream.size {
            self.held.finish(stream);
        } else {
            self.held.keep_stream(stream);
        }
        Ok(Arc::unwrap_or_clone(bytes))
    }
}

impl Fetch for GitBlobs {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Result<Vec<u8>, FetchError> {
        *self.held.last_read.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
        let len = u64::from(len);
        let oid = match self.sources.get(entry as usize) {
            Some(Source::Blob(oid)) => oid,
            Some(Source::Bytes(bytes)) => return Ok(range(bytes, 0, offset, len)),
            _ => return Err(FetchError::Failed),
        };
        if let Some(bytes) = self.held.piece(entry, offset, len) {
            return Ok(bytes);
        }
        let stream = match self.held.take_stream(entry, offset) {
            Some(stream) => stream,
            None => match self.open(entry, oid)? {
                Opened::Whole(bytes) => return Ok(range(&bytes, 0, offset, len)),
                Opened::Stream(stream) => stream,
            },
        };
        self.read_stream(stream, offset, len)
    }

    /// Whole files, for small ones only: a blob over [`WHOLE_BYTES`] is refused (the overlay asks
    /// whole only for files up to its chunk size, and reads a big file a range at a time).
    fn batch(&self, entries: &[u32]) -> Vec<Result<Vec<u8>, FetchError>> {
        *self.held.last_read.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
        entries
            .iter()
            .map(|entry| {
                let oid = match self.sources.get(*entry as usize) {
                    Some(Source::Blob(oid)) => oid,
                    Some(Source::Bytes(bytes)) => return Ok(bytes.clone()),
                    _ => return Err(FetchError::Failed),
                };
                if let Some(bytes) = self.held.piece(*entry, 0, WHOLE_BYTES + 1) {
                    return Ok(bytes);
                }
                match self.open(*entry, oid)? {
                    Opened::Whole(bytes) => Ok(Arc::unwrap_or_clone(bytes)),
                    Opened::Stream(stream) => {
                        self.held.finish(stream);
                        Err(FetchError::Failed)
                    }
                }
            })
            .collect()
    }

    fn cache(&self) -> bool {
        false
    }
}

#[cfg(test)]
#[path = "git_tests.rs"]
mod tests;
