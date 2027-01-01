//! What `acpmux session move` decides before it touches anything (`cli/run/session_move.rs`):
//! whether a chat may move, and where its folder goes on the target. Pure, so the rules are
//! tested without a daemon, ssh or git.
//!
//! - A chat whose turn is running moves too: the move waits for its tool calls in flight to end,
//!   then stops the turn there and it goes on where the chat lands (`cli/run/transfer.rs`
//!   `begin_move_live`); `--after-turn` waits for the turn to end instead, `--interrupt` stops it
//!   at once. A dry run (the preflight) names the running turn, so its caller can offer those
//!   choices. One being moved, or one that moved away already, never moves.
//! - A folder in a git checkout on a branch becomes a fresh worktree of the same branch on the
//!   target (`Folder::Worktree`), its subfolder kept. The branch is pushed first, so the target
//!   checks out what this machine has. A detached HEAD (including a snapshot checkout a previous
//!   move created from a shared default branch) moves as a detached snapshot (`snapshot: true`
//!   when an owner/name `origin` exists, or `Folder::Bundle` without one), so round-trip moves
//!   back and forth never require creating throwaway branches. Uncommitted changes are refused
//!   unless `--carry-changes` (they go with the chat, `session_move_carry.rs`) or `--leave-dirty`
//!   (they then stay on this machine and the move's record says so). `leave_dirty` below is
//!   either: the folder may be dirty.
//! - A checkout with no `origin`, or one whose `origin` is not an owner/name remote (a local
//!   path, a `file://` URL, a nested group the target cannot clone by name), has nowhere to push
//!   a branch the target can fetch (and a move never adds a remote to it): its branches and tags go as a `git bundle` and become a fresh repository at the same path
//!   under the target's home as its top folder (`Folder::Bundle`), with no remote; uncommitted
//!   changes go as for any branch.
//! - Any other folder under this machine's home maps to the same path under the target's home
//!   (`~/Projects/x` stays `~/Projects/x`), made there if missing (`Folder::Plain`). Its files go
//!   with it, packed by `cli/run/session_move_files.rs` (secrets and heavy folders stay and are
//!   named; a folder over 64 MiB packed is refused, naming `--cwd`), unless `--cwd` names the
//!   folder there. A folder outside the home is refused: pass `--cwd`.
//! - A checkout on a shared default branch (`main`, `master`, or the branch `origin/HEAD` names)
//!   never pushes that branch: other people's work lands there, and a move that pushed it would
//!   either fail (origin moved on) or publish this machine's unpushed commits to everyone. Its
//!   HEAD is pushed to a ref of the move's own outside `refs/heads` instead
//!   (`refs/acpmux/moves/ID`), and the target checks that commit out detached
//!   (`Folder::Worktree { snapshot: true }`); uncommitted changes go as for any branch.
//! - `--cwd PATH` (`target_cwd`) runs the chats in PATH on the target as it is there, for any
//!   folder: no worktree is made and no branch pushed.

use serde_json::Value;
use std::path::{Component, Path, PathBuf};

/// A chat folder's git checkout, as this machine sees it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Checkout {
    /// The checkout's top folder (`git rev-parse --show-toplevel`).
    pub top: PathBuf,
    /// The branch checked out; None for a detached HEAD.
    pub branch: Option<String>,
    /// `origin`'s URL; None when it has no `origin`.
    pub origin: Option<String>,
    /// It has uncommitted changes (tracked or untracked, ignoring ignored files).
    pub dirty: bool,
    /// The branch `origin/HEAD` names (`main` for `refs/remotes/origin/main`), when it is set.
    pub default_branch: Option<String>,
}

/// Whether `branch` is one others share and a move must never push: `main`, `master`, or the
/// checkout's `default_branch` (origin's HEAD).
pub(crate) fn shared_branch(branch: &str, default_branch: Option<&str>) -> bool {
    matches!(branch, "main" | "master") || default_branch == Some(branch)
}

/// Where the chat's folder goes on the target.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Folder {
    /// The same path under the target's home.
    Plain { cwd: String },
    /// A worktree of `branch` of `repo` (`owner/name`) on the target, then `subdir` inside it.
    /// `snapshot`: `branch` is shared (`shared_branch`), so it is never pushed; HEAD goes under a
    /// ref of the move's own and the target's checkout is of that commit, detached.
    Worktree {
        repo: String,
        url: String,
        branch: String,
        subdir: String,
        dirty: bool,
        snapshot: bool,
    },
    /// A checkout with no `origin`: its branches and tags carried as a `git bundle` into a fresh
    /// repository at `top` on the target (the same path under its home), `branch` checked out,
    /// then `subdir` inside it. No remote is added on either side.
    Bundle { top: String, branch: String, subdir: String, dirty: bool },
}

/// Whether the chat `summary` (`_acpmux/info`) may move now; the reason when not. With
/// `running_ok` a running turn is no reason: the move takes it along.
pub(crate) fn refusal(summary: &Value, running_ok: bool) -> Option<String> {
    if summary.get("movedTo").is_some_and(|m| !m.is_null()) {
        let to = moved_to_text(&summary["movedTo"]);
        return Some(format!("it moved away already ({to}); it never runs here again"));
    }
    if summary["moving"] == true {
        return Some("it is being moved already".into());
    }
    if running(summary) && !running_ok {
        return Some(
            "a turn is running; the move takes it along between its tool calls, --after-turn \
             waits for it to end, --interrupt stops it now"
                .into(),
        );
    }
    None
}

/// A turn admitted but not yet started also needs the person's running-turn choice.
pub(crate) fn running(summary: &Value) -> bool {
    summary.get("turn").is_some_and(|t| !t.is_null())
        || summary.get("status").and_then(Value::as_str) == Some("running")
}

/// `HOST/SESSION` of a `movedTo` record, for a sentence.
pub(crate) fn moved_to_text(to: &Value) -> String {
    let host = to["host"].as_str().unwrap_or("another daemon");
    match to["sessionId"].as_str() {
        Some(id) => format!("to {host}/{id}"),
        None => format!("to {host}"),
    }
}

/// `owner/name` of a GitHub-style remote URL: `https://github.com/o/n(.git)`,
/// `git@github.com:o/n(.git)`, `ssh://git@github.com/o/n`. None for anything else.
pub(crate) fn repo_slug(url: &str) -> Option<String> {
    let url = url.trim();
    let path = if let Some(rest) = url.split_once("://").map(|(_, r)| r) {
        rest.split_once('/')?.1
    } else {
        // scp-like `user@host:path`.
        let (head, path) = url.split_once(':')?;
        if head.contains('/') {
            return None;
        }
        path
    };
    let path = path.trim_end_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path);
    let mut parts = path.split('/');
    let (owner, name) = (parts.next()?, parts.next()?);
    let plain = |s: &str| {
        !s.is_empty()
            && !s.starts_with(['-', '.'])
            && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    };
    (parts.next().is_none() && plain(owner) && plain(name)).then(|| format!("{owner}/{name}"))
}

/// The hosts a hub move clones from. The other machine names the repository, and git sends the
/// person's credentials to the host in its URL (`url.TOKEN@HOST.insteadOf` too).
const KNOWN_HOSTS: [&str; 3] = ["github.com", "gitlab.com", "bitbucket.org"];

/// The URL of `repo` (`owner/name`) at the host that `url` names, when `url` is that repository
/// at one of [`KNOWN_HOSTS`]. It is made from these parts, so nothing else of `url` is used: no
/// user, no password, no port.
pub(crate) fn known_remote(repo: &str, url: &str) -> Option<String> {
    if repo_slug(url)? != repo {
        return None;
    }
    let (rest, https) = match url.split_once("://") {
        Some(("https", rest)) => (rest, true),
        Some(("ssh", rest)) => (rest, false),
        Some(_) => return None,
        None => (url, false),
    };
    let end = if url.contains("://") { '/' } else { ':' };
    let (server, _) = rest.split_once(end)?;
    let host = server.rsplit_once('@').map_or(server, |(_, host)| host);
    let host = KNOWN_HOSTS.iter().find(|known| known.eq_ignore_ascii_case(host))?;
    Some(if https {
        format!("https://{host}/{repo}.git")
    } else {
        format!("git@{host}:{repo}.git")
    })
}

/// Why [`known_remote`] refuses, and what works.
pub(crate) fn no_known_remote(repo: &str) -> String {
    format!(
        "a move through the team hub makes a checkout of {repo} only from {}: move it over ssh, or \
         pass --cwd with a folder that the target already has",
        KNOWN_HOSTS.join(", ")
    )
}

/// A branch name safe to hand a remote script as one line: git's own rules (no `..`, no
/// leading `-`, no control or space characters), nothing a shell or git reads as an option.
pub(crate) fn plain_branch(branch: &str) -> bool {
    !branch.is_empty()
        && !branch.starts_with(['-', '/', '.'])
        && !branch.ends_with(['/', '.'])
        && !branch.ends_with(".lock")
        && !branch.contains("..")
        && !branch.contains("//")
        && !branch.contains("@{")
        && branch.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-+".contains(&b))
}

/// `path` relative to `base`, when it is `base` or inside it, with no `..` on the way.
fn under(path: &Path, base: &Path) -> Option<PathBuf> {
    let rel = path.strip_prefix(base).ok()?;
    rel.components().all(|c| matches!(c, Component::Normal(_))).then(|| rel.to_path_buf())
}

/// Where the folder `cwd` of a chat on this machine (home `home`) goes on a target whose home
/// is `target_home`; `checkout` is its git checkout, if it is in one. `target_cwd` (`--cwd`)
/// names the folder there outright.
pub(crate) fn plan_folder(
    cwd: &Path,
    home: &Path,
    checkout: Option<&Checkout>,
    target_home: &str,
    leave_dirty: bool,
    target_cwd: Option<&str>,
) -> Result<Folder, String> {
    if let Some(there) = target_cwd {
        let plain = there.starts_with('/')
            && super::hosts::plain_path(there)
            && !there.split('/').any(|c| c == "..");
        if !plain {
            return Err(format!("--cwd {there:?} is not a plain absolute path"));
        }
        return Ok(Folder::Plain { cwd: there.to_owned() });
    }
    if !target_home.starts_with('/') {
        return Err(format!("the target's home {target_home:?} is not an absolute path"));
    }
    if let Some(c) = checkout {
        let subdir = under(cwd, &c.top).ok_or_else(|| {
            format!("{} is not inside its checkout {}", cwd.display(), c.top.display())
        })?;
        let branch = match c.branch.as_deref() {
            Some(branch) => {
                if !plain_branch(branch) {
                    return Err(format!("branch {branch:?} is not a plain branch name"));
                }
                Some(branch)
            }
            None => None,
        };
        // An origin that is not an owner/name remote goes as no origin does: as a bundle.
        let repo = c.origin.as_deref().and_then(repo_slug);
        if c.dirty && !leave_dirty {
            return Err(format!(
                "{} has uncommitted changes: commit them, pass --carry-changes to bring them, or --leave-dirty to move without them",
                c.top.display()
            ));
        }
        let subdir = subdir.to_string_lossy().into_owned();
        if !subdir.is_empty() && !super::hosts::plain_path(&format!("/{subdir}")) {
            return Err(format!("subfolder {subdir:?} is not a plain path"));
        }
        let (Some(repo), Some(url)) = (repo, c.origin.as_deref()) else {
            // No owner/name origin: nowhere to push, so the repository itself goes
            // (`Folder::Bundle`). An empty branch name means detached HEAD.
            let top = same_under_home(&c.top, home, target_home)?;
            return Ok(Folder::Bundle {
                top,
                branch: branch.unwrap_or_default().to_owned(),
                subdir,
                dirty: c.dirty,
            });
        };
        // Detached HEAD (e.g. moving back from a prior shared-branch snapshot) moves as a
        // detached snapshot ref under `refs/acpmux/moves/`, never pushing a branch ref.
        let snapshot = branch.is_none_or(|b| shared_branch(b, c.default_branch.as_deref()));
        return Ok(Folder::Worktree {
            repo,
            url: url.to_owned(),
            branch: branch.unwrap_or_default().to_owned(),
            subdir,
            dirty: c.dirty,
            snapshot,
        });
    }
    Ok(Folder::Plain { cwd: same_under_home(cwd, home, target_home)? })
}

/// Whether the folder a move makes on the target is the chat's own, so its namespace manifest
/// (`session_manifest.rs`) still holds there and the target rebinds it (`hub/transfer_in.rs`):
/// the same checkout with nothing left behind (clean, or `changes_go`: `--carry-changes`), or a
/// plain folder whose files go with it (`files_go`). A folder `--cwd` names (`named`) is
/// whatever it is there; uncommitted changes left behind may hold the settings or MCP config the
/// record was made from; a plain folder made empty has none of it. Those record anew there.
pub(crate) fn same_folder(folder: &Folder, named: bool, files_go: bool, changes_go: bool) -> bool {
    match folder {
        _ if named => false,
        Folder::Plain { .. } => files_go,
        Folder::Worktree { dirty, .. } | Folder::Bundle { dirty, .. } => !dirty || changes_go,
    }
}

/// The path `path` here (under `home`) has under the target's home `target_home`; refused when it
/// is outside the home or not plain.
fn same_under_home(path: &Path, home: &Path, target_home: &str) -> Result<String, String> {
    let rel = under(path, home).ok_or_else(|| {
        format!("{} is outside this machine's home: pass --cwd for the target", path.display())
    })?;
    let base = match target_home.trim_end_matches('/') {
        "" => "/",
        base => base,
    };
    // The home itself is the target's home, with no trailing `/`.
    let target =
        if rel.as_os_str().is_empty() { PathBuf::from(base) } else { Path::new(base).join(rel) };
    let cwd = target.to_string_lossy().into_owned();
    if !super::hosts::plain_path(&cwd) {
        return Err(format!("{cwd:?} is not a plain path"));
    }
    Ok(cwd)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_plan_tests.rs"]
mod tests;
