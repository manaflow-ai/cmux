//! The local side of `cmux link sync push`: which files of a working copy
//! go to the machine, and the git state that goes with them.
//!
//! In a git working copy (its top folder; a subfolder is refused): the
//! files `git ls-files --cached --others --exclude-standard` names (tracked,
//! and untracked ones that are not ignored, minus untracked secrets
//! ([`skips::secret_at`]: `.env*`, private keys, certificate stores,
//! `.netrc`, registry files with a token; the git seed's rule) and
//! credential files ([`skips::credential`]), which are shared only on
//! purpose), plus the repository itself as
//! `.git/`, so the branch, HEAD, index, stash and uncommitted changes
//! arrive exactly. What goes of the repository is allow-listed
//! ([`GIT_TOP`]); hooks never go at any level (they would run on the
//! machine, submodules' included), nor other worktrees' folders, lock files,
//! `FETCH_HEAD` (it names remote URLs) or LFS objects. Every git config file
//! (`config`, `config.worktree`, submodules' too) keeps only allow-listed
//! settings ([`clean_config`]), and URL user info is cut from them and from
//! reflogs. A linked worktree arrives as a plain repository: the common
//! folder without its checkout's own state, then the worktree's own HEAD,
//! index, logs and in-progress state over it. A repository that borrows
//! objects from another (`objects/info/alternates`, as `git clone --shared`
//! or `--reference` and worktree mirrors make) arrives standing alone: the
//! borrowed stores' object files (git's own: loose objects, packs, commit
//! graphs; nothing else of those folders) go into its `objects/` too, and the
//! alternates file, whose paths name folders of this Mac, never goes.
//!
//! Outside git, every regular file of the folder goes, except for a chat's
//! copy the dependency and build folders its project rebuilds on the
//! machine ([`skips::heavy`]) and secrets ([`skips::secret_at`]; credential
//! folders and files at any depth: [`skips::credential`]), and what a `.gitignore` there
//! names (any depth; [`Why::Ignored`]).
//! A symlink whose target stays inside the folder goes as a symlink
//! ([`super::links`]); other symlinks, special files and names the machine
//! cannot hold (control characters, over 255 bytes, not UTF-8) are skipped. Every skip is
//! named with why ([`Skips`]), except non-UTF-8 git paths (counted). A git copy names ignored
//! paths the same way (`node_modules/`, once; at most [`skips::IGNORED_LISTED`] named).

use cmux_process::Command;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};

use anyhow::{Context as _, bail};
use ignore::gitignore::Gitignore;

use super::place;
use super::skips::{self, Skips, Why};

#[cfg(test)]
pub(super) use super::listed::entry_in;
pub(super) use super::listed::{add_entry, add_working, git_text, open_listed, walk_in};

/// Where one file to push comes from.
#[derive(Clone, Debug)]
pub(super) enum Source {
    File(PathBuf),
    /// A file an upload checked below its folder, opened one name at a time
    /// with no symlink followed, and only while it and the folder are still
    /// the device and inode they were when checked.
    Checked(Checked),
    /// Bytes made here (a cleaned git config or reflog).
    Bytes(Vec<u8>),
}

/// A file an upload checked ([`Source::Checked`]).
#[derive(Clone, Debug)]
pub(super) struct Checked {
    pub root: PathBuf,
    pub relative: String,
    pub root_identity: (u64, u64),
    pub identity: (u64, u64),
}

/// One file to push, by its path relative to the folder.
#[derive(Clone, Debug)]
pub(super) struct LocalFile {
    pub source: Source,
    /// 0644, 0755, 0600 or 0700: the executable bit and whether group and
    /// others could read it here.
    pub permissions: u32,
    /// The device and inode a [`Source::File`] had when it was listed: the
    /// read refuses another file found at its path since (a folder above it
    /// swapped for a symlink), see [`open_listed`].
    pub id: Option<(u64, u64)>,
}

/// The files to push and what was skipped.
pub(super) struct LocalSet {
    pub files: BTreeMap<String, LocalFile>,
    /// Symlinks kept as symlinks ([`super::links`]), by path.
    pub links: BTreeMap<String, super::Linked>,
    /// Skips counted without a name.
    pub skipped: u64,
    /// Skips named with why.
    pub skips: Skips,
    pub git: bool,
    /// The copy's limits, counted as files are added ([`super::size_cap`]); none for a share.
    pub cap: Option<super::size_cap::Cap>,
    /// What a first pass ([`first_pass`]) left on this Mac, for the note on the machine
    /// ([`super::left_note`]); none for a copy sent whole.
    pub left: Option<super::left_note::LeftOnMac>,
}

impl LocalSet {
    fn new(skips: Skips) -> Self {
        Self {
            files: BTreeMap::new(),
            links: BTreeMap::new(),
            skipped: 0,
            skips,
            git: false,
            cap: None,
            left: None,
        }
    }

    /// Adds `file` as `relative`, `bytes` long, counted against the copy's limits: a
    /// [`super::size_cap::FileLimit`] error once its file limit is passed: nothing more is listed.
    pub(super) fn add(
        &mut self,
        relative: String,
        file: LocalFile,
        bytes: u64,
    ) -> anyhow::Result<()> {
        if let Some(cap) = self.cap.as_mut() {
            cap.charge(&relative, bytes)?;
        }
        self.files.insert(relative, file);
        Ok(())
    }
}

/// What [`collect`] leaves out beyond what every push does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Rules {
    /// Outside git, dependency and build folders and secrets stay here (a
    /// chat's copy: `cmux link sync push`, `cmux link start-chat copy`).
    Copy,
    /// Every regular file goes (a `cmux link access` share, which filters
    /// by its own rule).
    Share,
}

/// What goes from the top of a git folder.
const GIT_TOP: &[&str] = &[
    "HEAD",
    "ORIG_HEAD",
    "MERGE_HEAD",
    "MERGE_MSG",
    "MERGE_MODE",
    "MERGE_RR",
    "CHERRY_PICK_HEAD",
    "REVERT_HEAD",
    "AUTO_MERGE",
    "SQUASH_MSG",
    "COMMIT_EDITMSG",
    "BISECT_LOG",
    "BISECT_START",
    "BISECT_TERMS",
    "BISECT_EXPECTED_REV",
    "BISECT_ANCESTORS_OK",
    "BISECT_NAMES",
    "BISECT_RUN",
    "config",
    "config.worktree",
    "description",
    "index",
    "packed-refs",
    "shallow",
    "info",
    "logs",
    "objects",
    "refs",
    "modules",
    "rebase-merge",
    "rebase-apply",
    "sequencer",
    "rr-cache",
];

/// A checkout's own state: in a linked worktree it comes from the worktree's
/// folder, never from the common one (which holds the main checkout's).
const PER_WORKTREE: &[&str] = &[
    "HEAD",
    "ORIG_HEAD",
    "MERGE_HEAD",
    "MERGE_MSG",
    "MERGE_MODE",
    "MERGE_RR",
    "CHERRY_PICK_HEAD",
    "REVERT_HEAD",
    "AUTO_MERGE",
    "SQUASH_MSG",
    "COMMIT_EDITMSG",
    "BISECT_LOG",
    "BISECT_START",
    "BISECT_TERMS",
    "BISECT_EXPECTED_REV",
    "BISECT_ANCESTORS_OK",
    "BISECT_NAMES",
    "BISECT_RUN",
    "config.worktree",
    "index",
    "rebase-merge",
    "rebase-apply",
    "sequencer",
    "logs/HEAD",
    "refs/bisect",
    "refs/worktree",
    "logs/refs/bisect",
    "logs/refs/worktree",
    "info/sparse-checkout",
];

/// Longest name and path the machine's file owner takes.
const MAX_NAME_BYTES: usize = 255;
const MAX_PATH_BYTES: usize = 4000;

/// The files a push of `folder` sends, by `rules`, counted against `cap` (a chat's copy, see
/// [`super::size_cap`]) as they are listed; `None` counts nothing. A listing past the copy's
/// limits (stopped at its file limit, or more bytes than a copy sends whole) is sent as its first
/// pass ([`first_pass`]), never refused (Leo, 2026-11-15: "why are you guys still blocking on
/// these?").
pub(super) fn collect(
    folder: &Path,
    rules: Rules,
    cap: Option<super::size_cap::Cap>,
) -> anyhow::Result<LocalSet> {
    collect_within(folder, rules, cap, &|_| true)
}

/// [`collect`] of a folder outside git that enters only the folders `enter` takes (by their
/// paths from `folder`; a refused one counts once as skipped): a held copy's head lists only
/// the folders its files can be in. A git folder is listed whole, as git lists it.
pub(super) fn collect_within(
    folder: &Path,
    rules: Rules,
    cap: Option<super::size_cap::Cap>,
    enter: &(dyn Fn(&str) -> bool + Sync),
) -> anyhow::Result<LocalSet> {
    let mut set = LocalSet::new(Skips::new(folder));
    set.cap = cap;
    let stopped = match list_into(&mut set, folder, rules, enter) {
        Ok(()) => false,
        Err(error) if error.is::<super::size_cap::FileLimit>() => true,
        Err(error) => return Err(error),
    };
    if stopped || set.cap.as_ref().is_some_and(super::size_cap::Cap::past) {
        first_pass(&mut set, stopped);
    }
    Ok(set)
}

/// [`collect`]'s listing alone, counted against `cap`, with no first pass taken from it, and
/// whether it stopped at the cap's file limit or time bound ([`super::estimate`] reads both).
pub(super) fn listed(
    folder: &Path,
    rules: Rules,
    cap: Option<super::size_cap::Cap>,
) -> anyhow::Result<(LocalSet, bool)> {
    let mut set = LocalSet::new(Skips::new(folder));
    set.cap = cap;
    let stopped = match list_into(&mut set, folder, rules, &|_| true) {
        Ok(()) => false,
        Err(error) if error.is::<super::size_cap::FileLimit>() => true,
        Err(error) => return Err(error),
    };
    Ok((set, stopped))
}

#[path = "local_projection.rs"]
mod projection;
pub(super) use projection::{harness, worktree_root};

/// Whether `relative` is a repository's own state (`.git` or inside one, at any depth).
pub(super) fn in_history(relative: &str) -> bool {
    relative == ".git"
        || relative.starts_with(".git/")
        || relative.ends_with("/.git")
        || relative.contains("/.git/")
}

/// What a copy past its limits sends before the chat starts, out of what was listed: no
/// repository history (`.git` at any depth: a part of one is no repository), then the smallest
/// files first, by path among equals, until [`super::size_cap::FIRST_BYTES`] or
/// [`super::size_cap::FIRST_FILES`]. The rest stays on this Mac, counted `left_on_mac` (with the
/// file past the limit when the listing `stopped` there; what it never reached is not counted);
/// the folder goes as a plain copy (no git record), whatever it is here.
pub(super) fn first_pass(set: &mut LocalSet, stopped: bool) {
    let Some(cap) = set.cap.take() else { return };
    let (max_bytes, max_files) = super::size_cap::first_limits();
    let all_files = std::mem::take(&mut set.files);
    let mut order: Vec<(u64, String, LocalFile)> = Vec::with_capacity(all_files.len());
    let mut left = u64::from(stopped);
    let mut note = super::left_note::LeftOnMac::new(stopped);
    for (relative, file) in all_files {
        let size = cap.size_of(&relative);
        if in_history(&relative) {
            left = left.saturating_add(1);
            note.left(&relative, size);
        } else {
            order.push((size, relative, file));
        }
    }
    order.sort_unstable_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let (mut bytes, mut files) = (0u64, 0u64);
    for (size, relative, file) in order {
        if files < max_files && bytes.saturating_add(size) <= max_bytes {
            bytes = bytes.saturating_add(size);
            files = files.saturating_add(1);
            note.sent(size);
            set.files.insert(relative, file);
        } else {
            left = left.saturating_add(1);
            note.left(&relative, size);
        }
    }
    set.links.retain(|relative, _| !in_history(relative));
    set.git = false;
    set.skips.left_on_mac(left);
    set.left = Some(note);
}

/// [`collect`]'s listing into `set`, ended by the first error (a cap's
/// [`super::size_cap::FileLimit`] among them).
fn list_into(
    set: &mut LocalSet,
    folder: &Path,
    rules: Rules,
    enter: &(dyn Fn(&str) -> bool + Sync),
) -> anyhow::Result<()> {
    let Some(git) = GitDirs::of(folder)? else {
        return walk_plain(set, rules, enter, folder, folder);
    };
    set.git = true;
    add_worktree(set, folder, rules, &[])?;
    if rules == Rules::Copy {
        note_ignored(set, folder);
    }
    // A share of files sends no git state (`cmux link access` keeps no `.git` path), so it reads none:
    // an unreadable reflog or config never fails it.
    if rules == Rules::Share {
        return Ok(());
    }
    add_git_state(set, &git, &|_| true)
}

fn add_worktree(
    set: &mut LocalSet,
    folder: &Path,
    rules: Rules,
    pathspec: &[&str],
) -> anyhow::Result<()> {
    // Each untracked heavy folder is named once, as the folder.
    let mut heavy_named: BTreeSet<String> = BTreeSet::new();
    let top = place::Dir::open(folder)?;
    let mut chain = place::Chain::default();
    // Each file is counted as git lists it: past the copy's limit the listing stops there.
    let mut skipped = 0;
    working_files_at(folder, pathspec, &mut skipped, &mut |path, untracked| {
        if untracked
            && rules == Rules::Copy
            && let Some(heavy) = heavy_folder(folder, &path)
        {
            if heavy_named.insert(heavy.to_owned()) {
                set.skips.note(&format!("{heavy}/"), Why::Heavy);
            }
            return Ok(());
        }
        // Untracked secrets and credential files never go (tracked ones were
        // committed on purpose).
        if untracked
            && let Some(why) =
                skips::secret_at(folder, &path).or_else(|| skips::credential(&path, false))
        {
            set.skips.note(&path, why);
            return Ok(());
        }
        add_working(set, &mut chain, &top, folder, &path)
    })?;
    set.skipped += skipped;
    Ok(())
}

fn add_git_state(
    set: &mut LocalSet,
    git: &GitDirs,
    enter: &dyn Fn(&str) -> bool,
) -> anyhow::Result<()> {
    let linked = git.own != git.common;
    let common = place::Dir::open(&git.common)?;
    walk_in(&common, "", enter, &mut |relative, dir, name, entry| {
        if linked && is_per_worktree(relative) {
            return Ok(());
        }
        add_git(set, relative, &git.common.join(relative), dir, name, entry)
    })?;
    if linked {
        let own = place::Dir::open(&git.own)?;
        walk_in(&own, "", enter, &mut |relative, dir, name, entry| {
            if relative == "commondir" || relative == "gitdir" {
                return Ok(());
            }
            add_git(set, relative, &git.own.join(relative), dir, name, entry)
        })?;
    }
    // Borrowed objects go after the repository's own, which win a name both
    // hold (a loose object or pack of the same hash is the same data).
    for borrowed in borrowed_objects(&git.common.join("objects"))? {
        let handle = place::Dir::open(&borrowed)?;
        walk_in(&handle, "", &|_| true, &mut |relative, dir, name, entry| {
            if borrowed_skipped(relative) {
                return Ok(());
            }
            // Only git's own object files go: anything else in a borrowed
            // folder (which may be anywhere on this Mac) stays, counted.
            if !borrowed_object(relative) {
                set.skipped += 1;
                return Ok(());
            }
            let target = format!(".git/objects/{relative}");
            if set.files.contains_key(&target) {
                return Ok(());
            }
            add_entry(set, target, &borrowed.join(relative), dir, name, entry)
        })?;
    }
    Ok(())
}

/// Names what git's ignore rules leave out of a git copy (`node_modules/`, `.env`, build output):
/// an ignored folder once, as the folder; an ignored secret as the secret it is. Best effort: a
/// listing git cannot give (an old git) names nothing and fails nothing.
fn note_ignored(set: &mut LocalSet, folder: &Path) {
    let _ = git_listing(
        folder,
        &["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"],
        &mut |path| {
            let Ok(path) = String::from_utf8(path) else { return Ok(()) };
            if path == ".git/" || path.starts_with(".git/") {
                return Ok(());
            }
            let why = if path.ends_with('/') {
                Why::Ignored
            } else {
                skips::secret_at(folder, &path)
                    .or_else(|| skips::credential(&path, false))
                    .unwrap_or(Why::Ignored)
            };
            set.skips.note(&path, why);
            Ok(())
        },
    );
}

/// The `.gitignore` files of `top` and the folders below it down to `dir` (outermost first), for
/// a folder outside git: the rules a copy honours there.
pub(super) fn plain_ignores(top: &Path, dir: &Path) -> Vec<Gitignore> {
    let mut found = Vec::new();
    let mut at = top.to_path_buf();
    let below = dir.strip_prefix(top).unwrap_or(Path::new(""));
    let names = std::iter::once(None).chain(below.iter().map(Some));
    for name in names {
        if let Some(name) = name {
            at.push(name);
        }
        found.extend(read_gitignore(&at));
    }
    found
}

/// `dir`'s own `.gitignore` as rules, when it is a regular file (never a symlink) of a sane size.
pub(super) fn read_gitignore(dir: &Path) -> Option<Gitignore> {
    let file = dir.join(".gitignore");
    let meta = std::fs::symlink_metadata(&file).ok()?;
    if !meta.file_type().is_file() || meta.len() > 1 << 20 {
        return None;
    }
    let mut builder = ignore::gitignore::GitignoreBuilder::new(dir);
    builder.add(&file);
    builder.build().ok()
}

/// Whether the innermost `.gitignore` of `ignores` that has a say on `path` ignores it.
pub(super) fn ignored_by(ignores: &[Gitignore], path: &Path, folder: bool) -> bool {
    for gitignore in ignores.iter().rev() {
        match gitignore.matched(path, folder) {
            ignore::Match::Ignore(_) => return true,
            ignore::Match::Whitelist(_) => return false,
            ignore::Match::None => {}
        }
    }
    false
}

/// The heavy folder ([`skips::heavy`]) `relative` (a file git names in
/// `top`) is in, as a path in `top`, or `None`. The outermost one wins, as
/// [`walk_plain`] never enters a heavy folder.
pub(super) fn heavy_folder<'a>(top: &Path, relative: &'a str) -> Option<&'a str> {
    let (folders, _file) = relative.rsplit_once('/')?;
    let mut end: usize = 0;
    for name in folders.split('/') {
        let parent = relative.get(..end.saturating_sub(1)).unwrap_or_default();
        end = end.saturating_add(name.len()).saturating_add(1);
        // Only materialize `top.join(parent)` when `name` is an ambiguous heavy name (`target`,
        // `build`, `dist`, `venv`, `Pods`) that needs a sibling marker check.
        let mut parent_path: Option<PathBuf> = None;
        let is_heavy = skips::heavy_by(name, |file| {
            let dir = parent_path.get_or_insert_with(|| {
                if parent.is_empty() { top.to_path_buf() } else { top.join(parent) }
            });
            dir.join(file).is_file()
        });
        if is_heavy {
            return relative.get(..end.saturating_sub(1));
        }
    }
    None
}

/// A dropped folder's own files for a one-off upload: git's ignore rules
/// apply when it is in a working copy, its top or any folder inside one, and
/// no git state goes, not even a bare repository's (a folder holding `HEAD`
/// with `objects/`, `refs/` or `commondir`, whatever its name). Another
/// repository inside it stays whole.
///
/// A folder `enter` refuses (by its path from `folder`) is left out whole
/// and counted once, never listed, so one this Mac's user cannot read (a
/// `.config` of mode 000) fails nothing.
pub(super) fn collect_files(
    folder: &Path,
    enter: &(dyn Fn(&str) -> bool + Sync),
) -> anyhow::Result<LocalSet> {
    // The folder or one above it being git's own state (`bare/objects`, say).
    if folder.ancestors().any(git_state) {
        bail!("{} is in a git repository's own folder", folder.display());
    }
    let mut set = listed_files(folder, enter)?;
    let mut fenced: BTreeMap<PathBuf, bool> = BTreeMap::new();
    let before = set.files.len();
    set.files.retain(|relative, _| {
        !Path::new(relative).ancestors().skip(1).filter(|dir| !dir.as_os_str().is_empty()).any(
            |dir| *fenced.entry(dir.to_path_buf()).or_insert_with(|| fenced_dir(&folder.join(dir))),
        )
    });
    let left = u64::try_from(before.saturating_sub(set.files.len())).unwrap_or(u64::MAX);
    set.skipped = set.skipped.saturating_add(left);
    Ok(set)
}

/// A folder of git's own state: a bare repository, a `.git` folder by
/// another name, or a linked worktree's. Any `HEAD` beside any `objects`,
/// `refs` or `commondir` counts, a symlink or not, since git takes either.
fn git_state(dir: &Path) -> bool {
    let has = |name: &str| std::fs::symlink_metadata(dir.join(name)).is_ok();
    has("HEAD") && (has("objects") || has("refs") || has("commondir"))
}

/// A folder inside the dropped one that is git's state or another
/// repository's working copy (any `.git` in it): its files stay, since
/// their own ignore rules are not the dropped folder's.
fn fenced_dir(dir: &Path) -> bool {
    git_state(dir) || std::fs::symlink_metadata(dir.join(".git")).is_ok()
}

/// The top of the working copy `folder` is in, or None when it is in none.
/// A failed answer while `folder` or a folder above it holds a `.git` (a
/// repository git will not read, for its owner, an extension it does not
/// know or a `.git` pointing nowhere) is an error, as is `folder` inside
/// git's own folder: walking the folder plainly would send what git ignores.
fn work_tree_top(folder: &Path) -> anyhow::Result<Option<PathBuf>> {
    let output = Command::new("git")
        .args(["-c", "core.fsmonitor=false", "-c", "safe.bareRepository=explicit"])
        .args(["-c", "core.hooksPath=/dev/null", "-C"])
        .arg(folder)
        .args(["rev-parse", "--show-toplevel"])
        .output();
    let in_git =
        || folder.ancestors().any(|dir| std::fs::symlink_metadata(dir.join(".git")).is_ok());
    let output = match output {
        // With no git on this Mac, a folder with no `.git` on its way is plain.
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && !in_git() => return Ok(None),
        other => other.context("cannot run git")?,
    };
    if !output.status.success() {
        if !in_git() {
            return Ok(None);
        }
        bail!(
            "git cannot read the repository {} is in: {}",
            folder.display(),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    let top = String::from_utf8(output.stdout).context("git printed text that is not UTF-8")?;
    let top = top.trim();
    if top.is_empty() {
        bail!("{} is inside a git repository's own folder", folder.display());
    }
    Ok(Some(std::fs::canonicalize(top).unwrap_or_else(|_| PathBuf::from(top))))
}

fn listed_files(folder: &Path, enter: &(dyn Fn(&str) -> bool + Sync)) -> anyhow::Result<LocalSet> {
    let mut set = LocalSet::new(Skips::new(folder));
    let Some(top) = work_tree_top(folder)? else {
        walk_plain(&mut set, Rules::Share, enter, folder, folder)?;
        return Ok(set);
    };
    // A repository whose working copy is somewhere else (its `core.worktree`)
    // lists files that are not this folder's.
    if !folder.starts_with(&top) {
        bail!("{} is not in its repository's working copy {}", folder.display(), top.display());
    }
    set.git = true;
    let handle = place::Dir::open(folder)?;
    let mut chain = place::Chain::default();
    // Run in the folder, git lists only what is under it, by paths from it.
    let mut refused: BTreeSet<String> = BTreeSet::new();
    let mut skipped = 0;
    working_files(folder, &mut skipped, &mut |path, untracked| {
        // A crafted index can name a file anywhere: only a plain path below
        // the folder is the folder's.
        if !below(&path)
            || untracked && path.rsplit('/').next().is_some_and(|name| name.starts_with(".env"))
        {
            set.skipped = set.skipped.saturating_add(1);
            return Ok(());
        }
        // A file in a folder `enter` refuses is never looked at; the folder
        // counts once.
        if let Some(dir) = refused_dir(&path, enter) {
            if refused.insert(dir) {
                set.skipped = set.skipped.saturating_add(1);
            }
            return Ok(());
        }
        add_working(&mut set, &mut chain, &handle, folder, &path)
    })?;
    set.skipped = set.skipped.saturating_add(skipped);
    Ok(set)
}

/// The first folder on the way to `path` (`a`, then `a/b`, ...) that
/// `enter` refuses.
fn refused_dir(path: &str, enter: &dyn Fn(&str) -> bool) -> Option<String> {
    path.match_indices('/')
        .filter_map(|(slash, _)| path.get(..slash))
        .find(|dir| !enter(dir))
        .map(str::to_string)
}

#[path = "local_git.rs"]
mod local_git;
pub(super) use local_git::*;

/// Runs git as [`git_bytes`] does and calls `each` with every NUL-ended name
/// it prints, as it prints it. An error from `each` stops git (killed, then
/// reaped) and is returned.
pub(super) fn git_listing(
    folder: &Path,
    args: &[&str],
    each: &mut dyn FnMut(Vec<u8>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    use std::io::{BufRead as _, Read as _};
    let mut child = git_command(folder, args)
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::piped())
        .spawn()
        .context("cannot run git")?;
    // git's stderr is read beside its stdout, so a full stderr pipe never blocks it.
    let stderr = child.stderr.take().map(|mut stderr| {
        std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = stderr.read_to_end(&mut bytes);
            bytes
        })
    });
    let stdout = child.stdout.take().context("git gave no output pipe")?;
    let mut reader = std::io::BufReader::new(stdout);
    let mut read = || -> anyhow::Result<()> {
        let mut name = Vec::new();
        loop {
            name.clear();
            if reader.read_until(0, &mut name).context("cannot read git's output")? == 0 {
                return Ok(());
            }
            if name.last() == Some(&0) {
                name.pop();
            }
            if !name.is_empty() {
                each(std::mem::take(&mut name))?;
            }
        }
    };
    let listed = read();
    if listed.is_err() {
        let _ = child.kill();
    }
    drop(reader);
    let status = child.wait().context("cannot wait for git")?;
    let stderr = stderr.and_then(|reader| reader.join().ok()).unwrap_or_default();
    listed?;
    if !status.success() {
        bail!("git {}: {}", args.join(" "), String::from_utf8_lossy(&stderr).trim());
    }
    Ok(())
}

pub(super) fn git(folder: &Path, args: &[&str]) -> anyhow::Result<String> {
    String::from_utf8(git_bytes(folder, args)?).context("git printed text that is not UTF-8")
}

/// git reading a folder, never running anything the folder's own config
/// names (an fsmonitor or a hook) and never taking a bare repository in it
/// for its own.
pub(super) fn git_bytes(folder: &Path, args: &[&str]) -> anyhow::Result<Vec<u8>> {
    let name = format!("git {}", args.first().copied().unwrap_or("?"));
    let output = crate::spans::time(&name, || git_command(folder, args).output())
        .context("cannot run git")?;
    if !output.status.success() {
        bail!("git {}: {}", args.join(" "), String::from_utf8_lossy(&output.stderr).trim());
    }
    Ok(output.stdout)
}

/// git in `folder` with `args`, by [`git_bytes`]'s rules.
fn git_command(folder: &Path, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command
        .args(["-c", "core.fsmonitor=false", "-c", "safe.bareRepository=explicit"])
        .args(["-c", "core.hooksPath=/dev/null", "-C"])
        .arg(folder)
        .args(args);
    command
}

/// Whether `relative` (in a git folder) is a checkout's own state.
pub(super) fn is_per_worktree(relative: &str) -> bool {
    PER_WORKTREE.iter().any(|&name| {
        relative.strip_prefix(name).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
    })
}

/// Allowed Git state, including state in modules. Once inside refs, logs or objects,
/// names are user refs or hashes; a branch called `hooks` still goes.
pub(super) fn git_state_path(relative: &str) -> bool {
    let mut parts = relative.split('/');
    let Some(top) = parts.next() else { return false };
    GIT_TOP.contains(&top)
        && !std::iter::once(top)
            .chain(parts)
            .take_while(|part| !matches!(*part, "refs" | "logs" | "objects"))
            .any(|part| matches!(part, "hooks" | "worktrees" | "lfs" | "FETCH_HEAD"))
}

/// Adds the file at `relative` of a git folder as `.git/<relative>`, by the
/// rules in the module doc.
fn add_git(
    set: &mut LocalSet,
    relative: &str,
    path: &Path,
    dir: &place::Dir,
    name: &str,
    entry: place::Entry,
) -> anyhow::Result<()> {
    let target = format!(".git/{relative}");
    match git_pick(relative, path, dir, name, &entry)? {
        GitPick::Leave => Ok(()),
        GitPick::Bytes(bytes) => {
            let size = bytes.len() as u64;
            let source = Source::Bytes(bytes);
            set.add(target, LocalFile { source, permissions: 0o644, id: None }, size)
        }
        GitPick::AsIs => add_entry(set, target, path, dir, name, entry),
    }
}

/// Whether the machine's file owner can hold a file at `relative`: no name
/// over 255 bytes or with a control character, no path over 4000 bytes.
pub(super) fn holdable(relative: &str) -> bool {
    if relative.len() > MAX_PATH_BYTES {
        return false;
    }
    let mut seg_len = 0usize;
    let mut has_non_ascii = false;
    for &b in relative.as_bytes() {
        if b == b'/' {
            seg_len = 0;
            continue;
        }
        if b < 0x20 || b == 0x7f {
            return false;
        }
        if b >= 0x80 {
            has_non_ascii = true;
        }
        seg_len = seg_len.saturating_add(1);
        if seg_len > MAX_NAME_BYTES {
            return false;
        }
    }
    !has_non_ascii || !relative.chars().any(char::is_control)
}

/// The synced permissions for a file whose mode is `mode`: 0644, 0755, 0600
/// or 0700, by its executable bit and whether group and others could read it.
pub(super) fn permissions_of(mode: u32) -> u32 {
    match (mode & 0o111 != 0, mode & 0o077 == 0) {
        (true, true) => 0o700,
        (true, false) => 0o755,
        (false, true) => 0o600,
        (false, false) => 0o644,
    }
}

/// Adds every file below `dir` of a folder outside git (`top`), by the
/// module doc's rules. Each folder is opened by name in the folder that
/// listed it, never through a symlink ([`place::Dir::child`]), and listed
/// through that handle: a folder swapped for a symlink after its parent was
/// listed is never walked through, so nothing outside `top` is listed. A
/// folder `enter` refuses (by its path from `top`) is never entered and counts
/// once as skipped.
fn walk_plain(
    set: &mut LocalSet,
    rules: Rules,
    enter: &(dyn Fn(&str) -> bool + Sync),
    top: &Path,
    dir: &Path,
) -> anyhow::Result<()> {
    let mut handle =
        place::Dir::open(top).with_context(|| format!("cannot list {}", top.display()))?;
    let below =
        dir.strip_prefix(top).with_context(|| format!("{} is not in the folder", dir.display()))?;
    for name in below.iter() {
        let Some(name) = name.to_str() else { return Ok(()) };
        match handle.child(name) {
            Ok(Some(child)) => handle = child,
            Ok(None) => return Ok(()),
            Err(error) if swapped(&error) => return Ok(()),
            Err(error) => {
                return Err(error).with_context(|| format!("cannot list {}", dir.display()));
            }
        }
    }
    let ignores = if rules == Rules::Copy { plain_ignores(top, dir) } else { Vec::new() };
    walk_plain_in(set, rules, enter, top, dir, handle, ignores)
}

#[path = "local_walk.rs"]
mod walk;
pub(super) use walk::{GitPick, git_pick, read_exclude, walk_plain_in};

/// Whether opening a folder failed because something else is at its name
/// now (a symlink, a file).
pub(super) fn swapped(error: &std::io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR))
}

/// Sections whose settings may go, with the keys kept in each (lower case).
const CONFIG_KEYS: &[(&str, &[&str])] = &[
    (
        "core",
        &[
            "repositoryformatversion",
            "filemode",
            "bare",
            "logallrefupdates",
            "ignorecase",
            "precomposeunicode",
            "symlinks",
            "autocrlf",
            "eol",
            "safecrlf",
            "quotepath",
            "abbrev",
        ],
    ),
    (
        "extensions",
        &["objectformat", "worktreeconfig", "refstorage", "preciousobjects", "partialclone"],
    ),
    (
        "remote",
        &[
            "url",
            "pushurl",
            "fetch",
            "push",
            "tagopt",
            "prune",
            "mirror",
            "promisor",
            "partialclonefilter",
        ],
    ),
    ("branch", &["remote", "merge", "rebase", "pushremote", "description"]),
    ("submodule", &["url", "path", "active", "update", "branch", "shallow", "ignore"]),
    ("pull", &["rebase", "ff"]),
    ("push", &["default", "autosetupremote"]),
    ("init", &["defaultbranch"]),
];

/// `config` with only allow-listed settings ([`CONFIG_KEYS`]), URL user info
/// cut, and no continued values: credentials, extra headers, include files,
/// commands and paths of this Mac never go.
pub(super) fn clean_config(config: &str) -> String {
    let mut out = String::with_capacity(config.len());
    let mut keys: Option<&[&str]> = None;
    let mut continued = false;
    for line in config.lines() {
        if std::mem::replace(&mut continued, line.trim_end().ends_with('\\')) {
            continue;
        }
        let mut rest = line.trim();
        if let Some(header) = rest.strip_prefix('[') {
            let Some(end) = header.find(']') else {
                keys = None;
                continue;
            };
            let Some(section) = header.get(..end) else {
                keys = None;
                continue;
            };
            let plain = section.split('"').next().unwrap_or_default();
            let name = plain.split([' ', '.']).next().unwrap_or_default();
            // The old `[section.sub]` form is not allow-listed; a quoted
            // subsection name (`[remote "my.fork"]`) may hold dots.
            keys = if plain.contains('.') {
                None
            } else {
                CONFIG_KEYS
                    .iter()
                    .find(|(allowed, _)| allowed.eq_ignore_ascii_case(name))
                    .map(|(_, keys)| *keys)
            };
            if keys.is_some() {
                out.push('[');
                out.push_str(section);
                out.push_str("]\n");
            }
            // `[core] key = value` on one line: the setting follows the header.
            rest = header.get(end.saturating_add(1)..).unwrap_or_default().trim();
            if rest.is_empty() {
                continue;
            }
        }
        let Some(allowed) = keys else { continue };
        if rest.starts_with(['#', ';']) || rest.ends_with('\\') {
            continue;
        }
        let key = rest.split(['=', ' ', '\t']).next().unwrap_or_default();
        if allowed.iter().any(|&k| k.eq_ignore_ascii_case(key)) {
            out.push('\t');
            push_without_user_info(&mut out, rest);
            out.push('\n');
        }
    }
    out
}

/// Appends `text` to `out` with every `scheme://user[:password]@` cut to `scheme://`.
fn push_without_user_info(out: &mut String, text: &str) {
    let mut rest = text;
    while let Some(scheme_end) = rest.find("://") {
        let after_scheme = scheme_end.saturating_add(3);
        if let Some(prefix) = rest.get(..after_scheme) {
            out.push_str(prefix);
        }
        rest = rest.get(after_scheme..).unwrap_or_default();
        let authority_end = rest.find(['/', ' ', '\t', '"', '\n']).unwrap_or(rest.len());
        if let Some(authority) = rest.get(..authority_end)
            && let Some(at) = authority.rfind('@')
        {
            rest = rest.get(at.saturating_add(1)..).unwrap_or_default();
        }
    }
    out.push_str(rest);
}

/// `text` with every `scheme://user[:password]@` cut to `scheme://`.
fn without_user_info(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    push_without_user_info(&mut out, text);
    out
}

#[cfg(test)]
#[path = "local_tests.rs"]
mod tests;
