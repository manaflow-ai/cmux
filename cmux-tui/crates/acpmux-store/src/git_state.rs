//! A folder's git branch and HEAD commit, which session/new and session/fork
//! record in the session's meta (hq#1920: a session joins the pull request it
//! produced). Read from the repository's own files, never a git process, so
//! it costs a few small reads and cannot hang on a git that waits for input.
//!
//! The lookup finds `.git` in the folder or above it, follows a linked
//! worktree's or submodule's `gitdir:` file and its `commondir`, and resolves
//! HEAD through a loose ref, else `packed-refs`. Anything it cannot read
//! leaves that part `None`; it never fails the session.

use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

/// Where a session's folder came from in git (`SessionMeta::worktree`; `hub/worktree_care/revive.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeOrigin {
    pub cwd: PathBuf,
    pub root: PathBuf,
    pub common_dir: PathBuf,
    /// The branch checked out there: `None` on a detached HEAD, which comes back at `head`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// Its commit then: a worktree whose branch is gone comes back there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub head: Option<String>,
}

/// The git state of a folder at one moment.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GitState {
    /// The checked-out branch, without `refs/heads/`: `None` on a detached
    /// HEAD or outside a repository.
    pub branch: Option<String>,
    /// The full HEAD commit: `None` outside a repository or on a branch with
    /// no commit yet.
    pub head: Option<String>,
}

/// Symbolic refs followed before giving up (a ref that names a ref).
const MAX_REF_DEPTH: usize = 5;
/// The most read of HEAD, a ref, `gitdir` or `commondir` (each one line).
const MAX_SMALL_FILE: u64 = 4 * 1024;
/// The most read of `packed-refs`.
const MAX_PACKED_REFS: u64 = 16 * 1024 * 1024;
/// The longest ref name taken as a branch.
const MAX_REF_NAME: usize = 1024;
/// The most of a repository's `config` read for its origin.
const MAX_CONFIG: u64 = 256 * 1024;

impl GitState {
    /// The git state of `dir`, the folder a session runs in.
    pub fn read(dir: &Path) -> Self {
        // The physical folder, as git sees it: a symlinked folder walked by
        // name would miss its repository. A missing folder has no state.
        let Ok(dir) = std::fs::canonicalize(dir) else {
            return Self::default();
        };
        if !dir.is_dir() {
            return Self::default();
        }
        let Some(git_dir) = find_git_dir(&dir) else {
            return Self::default();
        };
        let common = common_dir(&git_dir);
        let Some(head) = read_trimmed(&git_dir.join("HEAD")) else {
            return Self::default();
        };
        let Some(name) = head.strip_prefix("ref: ").map(str::trim) else {
            return Self { branch: None, head: is_object_id(&head).then_some(head) };
        };
        // A reftable repository keeps refs out of files; its HEAD names this
        // placeholder. Its branch and commit are unreadable here, as are a
        // name git would refuse (it is stored and shown to clients).
        if name == "refs/heads/.invalid" || !is_ref_name(name) {
            return Self::default();
        }
        Self {
            branch: name.strip_prefix("refs/heads/").map(str::to_owned),
            head: resolve_ref(&git_dir, &common, name, 0),
        }
    }
}

/// The linked worktree `dir` is in, canonical: its top folder and the repository's common git
/// directory, which outlives the worktree (`hub/worktree_care/revive.rs` adds it back from there).
/// `None` outside a repository, in a main checkout (its git directory goes with it) or in a
/// submodule.
pub fn linked_worktree(dir: &Path) -> Option<(PathBuf, PathBuf)> {
    let dir = std::fs::canonicalize(dir).ok()?;
    let top = dir.ancestors().find(|folder| folder.join(".git").exists())?;
    let dot_git = top.join(".git");
    if dot_git.is_dir() {
        return None;
    }
    let text = read_trimmed(&dot_git)?;
    let git_dir = top.join(text.strip_prefix("gitdir:")?.trim());
    let common = read_trimmed(&git_dir.join("commondir"))?;
    Some((top.to_path_buf(), std::fs::canonicalize(git_dir.join(common)).ok()?))
}

/// The repository root containing `dir`, when the folder is inside a Git
/// checkout. This reads Git's marker files and never invokes the Git process.
pub fn repo_root(dir: &Path) -> Option<PathBuf> {
    let dir = std::fs::canonicalize(dir).ok()?;
    dir.ancestors().find(|folder| folder.join(".git").exists()).map(Path::to_path_buf)
}

/// The `owner/name` of the GitHub repository `dir`'s checkout names as its `origin` remote, read
/// from the shared git directory's `config` (a linked worktree's too); never the git process.
/// `None` outside a repository, with no origin, or one that is not on GitHub.
pub fn origin_repo(dir: &Path) -> Option<String> {
    let dir = std::fs::canonicalize(dir).ok()?;
    let config = common_dir(&find_git_dir(&dir)?).join("config");
    let file = open_file(&config)?.take(MAX_CONFIG);
    let mut in_origin = false;
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let line = line.trim();
        if line.starts_with('[') {
            in_origin = line.replace(char::is_whitespace, "") == "[remote\"origin\"]";
            continue;
        }
        if !in_origin {
            continue;
        }
        if let Some((key, value)) = line.split_once('=')
            && key.trim() == "url"
        {
            return github_repo(value.trim());
        }
    }
    None
}

/// `owner/name` of a GitHub remote URL: `https://github.com/o/n(.git)`, `git@github.com:o/n.git`,
/// `ssh://git@github.com/o/n`.
fn github_repo(url: &str) -> Option<String> {
    let rest =
        ["https://github.com/", "http://github.com/", "git@github.com:", "ssh://git@github.com/"]
            .iter()
            .find_map(|p| url.strip_prefix(p))?;
    let rest = rest.trim_end_matches('/');
    let rest = rest.strip_suffix(".git").unwrap_or(rest);
    let (owner, name) = rest.split_once('/')?;
    let ok = |s: &str| {
        !s.is_empty()
            && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    };
    (ok(owner) && ok(name)).then(|| format!("{owner}/{name}"))
}

/// The folder holding `dir`'s HEAD file (its worktree's git directory, a
/// linked worktree's under `.git/worktrees/`), resolved as FSEvents reports
/// it, for a watch that sees a checkout (`hub/git_watch.rs`). `None` outside
/// a repository.
pub fn head_dir(dir: &Path) -> Option<PathBuf> {
    let dir = std::fs::canonicalize(dir).ok()?;
    std::fs::canonicalize(find_git_dir(&dir)?).ok()
}

/// The repository's git directory for `dir`: the nearest `.git` folder at or
/// above it, or where the nearest `.git` file (`gitdir: <path>`) points.
fn find_git_dir(dir: &Path) -> Option<PathBuf> {
    for folder in dir.ancestors() {
        let dot_git = folder.join(".git");
        if dot_git.is_dir() {
            return Some(dot_git);
        }
        if dot_git.is_file() {
            let text = read_trimmed(&dot_git)?;
            let target = text.strip_prefix("gitdir:")?.trim();
            return Some(folder.join(target));
        }
    }
    None
}

/// Where the shared refs live: a linked worktree's `commondir`, else the
/// git directory itself.
fn common_dir(git_dir: &Path) -> PathBuf {
    match read_trimmed(&git_dir.join("commondir")) {
        Some(common) => git_dir.join(common),
        None => git_dir.to_path_buf(),
    }
}

/// The commit `name` points to: its loose ref in the worktree's git
/// directory or the shared one, else its `packed-refs` line.
fn resolve_ref(git_dir: &Path, common: &Path, name: &str, depth: usize) -> Option<String> {
    if depth > MAX_REF_DEPTH || !is_ref_name(name) {
        return None;
    }
    let loose = read_trimmed(&git_dir.join(name)).or_else(|| read_trimmed(&common.join(name)));
    if let Some(text) = loose {
        return match text.strip_prefix("ref: ") {
            Some(next) => resolve_ref(git_dir, common, next.trim(), depth.saturating_add(1)),
            None => is_object_id(&text).then_some(text),
        };
    }
    let packed = open_file(&common.join("packed-refs"))?.take(MAX_PACKED_REFS);
    BufReader::new(packed).lines().map_while(Result::ok).find_map(|line| {
        let (id, ref_name) = line.split_once(' ')?;
        (ref_name.trim() == name && is_object_id(id)).then(|| id.to_owned())
    })
}

/// The most loose remote-tracking refs [`is_remote_tip`] reads.
const MAX_REMOTE_REFS: usize = 4096;
/// The deepest folder under `refs/remotes/` [`is_remote_tip`] walks into.
const MAX_REMOTE_DEPTH: usize = 8;

/// Whether `head` is the tip of a remote-tracking branch of `dir`'s repository (a loose ref
/// under `refs/remotes/` or a `packed-refs` line naming one): a commit a push or a fetch saw
/// there (RFD 0158 §2, `hub/sidecars.rs`). `None` outside a repository. Bounded: at most
/// [`MAX_REMOTE_REFS`] loose refs and [`MAX_PACKED_REFS`] of `packed-refs` are read.
pub fn is_remote_tip(dir: &Path, head: &str) -> Option<bool> {
    let dir = std::fs::canonicalize(dir).ok()?;
    let git_dir = find_git_dir(&dir)?;
    if !is_object_id(head) {
        return Some(false);
    }
    let common = common_dir(&git_dir);
    let mut budget = MAX_REMOTE_REFS;
    if loose_tip(&common.join("refs").join("remotes"), head, 0, &mut budget) {
        return Some(true);
    }
    let Some(packed) = open_file(&common.join("packed-refs")) else { return Some(false) };
    Some(BufReader::new(packed.take(MAX_PACKED_REFS)).lines().map_while(Result::ok).any(|line| {
        line.split_once(' ')
            .is_some_and(|(id, name)| id == head && name.trim().starts_with("refs/remotes/"))
    }))
}

/// Whether a loose ref at or under `folder` holds `head`, `budget` entries read at most.
fn loose_tip(folder: &Path, head: &str, depth: usize, budget: &mut usize) -> bool {
    if depth > MAX_REMOTE_DEPTH {
        return false;
    }
    let Ok(entries) = std::fs::read_dir(folder) else { return false };
    for entry in entries.map_while(Result::ok) {
        if *budget == 0 {
            return false;
        }
        *budget = budget.saturating_sub(1);
        let Ok(kind) = entry.file_type() else { continue };
        let path = entry.path();
        let hit = if kind.is_dir() {
            loose_tip(&path, head, depth.saturating_add(1), budget)
        } else {
            kind.is_file() && read_trimmed(&path).as_deref() == Some(head)
        };
        if hit {
            return true;
        }
    }
    false
}

/// A SHA-1 or SHA-256 object id in git's lowercase hex.
fn is_object_id(text: &str) -> bool {
    matches!(text.len(), 40 | 64) && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// A ref name git would accept as a path under the git directory: relative,
/// no empty, `.` or `..` part on either separator, no control characters.
fn is_ref_name(name: &str) -> bool {
    name.len() <= MAX_REF_NAME
        && !name.chars().any(char::is_control)
        && name.split(['/', '\\']).all(|part| !matches!(part, "" | "." | ".."))
        && !name.contains(':')
}

/// `path` opened for reading only when it is a regular file: a FIFO or a
/// device (a planted `.git` file or ref) would block or never end. Opened
/// without blocking, then checked on the open handle, so a swap between the
/// check and the open cannot slip one through.
fn open_file(path: &Path) -> Option<File> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let file = options.open(path).ok()?;
    file.metadata().ok()?.is_file().then_some(file)
}

fn read_trimmed(path: &Path) -> Option<String> {
    let mut text = String::new();
    open_file(path)?.take(MAX_SMALL_FILE).read_to_string(&mut text).ok()?;
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

#[cfg(test)]
#[path = "git_state_tests.rs"]
mod tests;
