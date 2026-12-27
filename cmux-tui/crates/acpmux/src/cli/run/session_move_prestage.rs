//! The chat's folder made on the target before the chat is frozen. Leo, 2026-12-01: "i think it
//! should be able to go faster end to end". A move froze the chat and only then cloned its
//! repository, bundled it or packed its files: with a 48 MB folder the chat stood frozen 1.3 s
//! (a plain folder), 2.6 s (a clone) or 0.6 to 3 s (a bundle), nine tenths of the whole move
//! (`tests/transfer_cli/move_shapes.rs`).
//!
//! `session_move_steps.rs` now runs `prepare` twice. Before the freeze it makes the folder
//! there and keeps what it was made from ([`Staged`]). Once the chat is frozen it reads the
//! source again: when nothing the folder was made from changed, the folder stands and the freeze
//! holds only the uncommitted changes (carried by default) and the chat's own copy. When it did
//! change (the agent committed or wrote a file in between), the folder made there is brought
//! up to date in place ([`update_worktree`], [`update_bundle`], [`refresh_plain`]); a folder
//! that cannot be is left as it is and a fresh one is made, as before this file.
//!
//! Only a move from this machine stages (`Source::Here`): the source is read with local calls.
//! A move that fails after staging leaves the folder on the target, as a move that failed after
//! its folder was made always did.

use super::*;

/// What a move made on the target before the freeze, and the source state it was made from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Staged {
    /// A plain folder's files, unpacked into `there` from the source tree `print`.
    Plain { print: String, bytes: usize, there: String },
    /// A checkout with an origin: `commit` of its branch `source_branch` pushed to `dest` (the
    /// branch `branch` there, or with `snapshot` a ref of the move's own, dropped since) and
    /// checked out in `there`.
    Worktree {
        commit: String,
        dest: String,
        branch: String,
        source_branch: String,
        snapshot: bool,
        there: String,
    },
    /// A checkout with no origin, unbundled into `there` at `commit` from the refs `print`.
    Bundle { commit: String, print: String, there: String },
}

impl Staged {
    /// The same, made in the folder `made` on the target.
    pub(super) fn at(mut self, made: String) -> Self {
        match &mut self {
            Staged::Plain { there, .. }
            | Staged::Worktree { there, .. }
            | Staged::Bundle { there, .. } => *there = made,
        }
        self
    }

    /// The folder path created on the target machine before the freeze.
    pub(super) fn there(&self) -> &str {
        match self {
            Staged::Plain { there, .. }
            | Staged::Worktree { there, .. }
            | Staged::Bundle { there, .. } => there,
        }
    }
}

/// The most entries a plain folder's tree is read for: a larger one is not staged.
const MAX_ENTRIES: usize = 100_000;

/// The folders a pack never carries (`session_move_files.rs` `PACK_SCRIPT`), not read here.
const NOT_PACKED: [&str; 7] =
    ["node_modules", ".venv", ".next", "__pycache__", ".gradle", ".cache", ".wt-mirrors"];

/// What `git bundle create --branches --tags` of the checkout `top` carries, by name: its HEAD,
/// its branch, and every branch and tag with its commit. `None`: git did not say.
pub(super) fn refs_print(top: &Path) -> Option<String> {
    let head = git(top, &["rev-parse", "HEAD"])?;
    let branch = git(top, &["symbolic-ref", "-q", "--short", "HEAD"]).unwrap_or_default();
    let refs = git(
        top,
        &["for-each-ref", "--format=%(objectname) %(refname)", "refs/heads", "refs/tags"],
    )?;
    Some(format!("{head}\n{branch}\n{refs}"))
}

/// The commit the checkout `top` is at.
pub(super) fn head_of(top: &Path) -> Option<String> {
    git(top, &["rev-parse", "HEAD"])
}

/// An entry's mode, size and modified time, as a print row carries them.
#[cfg(unix)]
fn stamp(meta: &std::fs::Metadata) -> String {
    use std::os::unix::fs::MetadataExt as _;
    format!("{:o}\0{}\0{}.{}", meta.mode(), meta.len(), meta.mtime(), meta.mtime_nsec())
}

/// Windows has no mode bits: the read-only flag stands in, and the modified time is read
/// through std.
#[cfg(not(unix))]
fn stamp(meta: &std::fs::Metadata) -> String {
    let modified = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .unwrap_or_default();
    format!(
        "{}\0{}\0{}.{}",
        u8::from(meta.permissions().readonly()),
        meta.len(),
        modified.as_secs(),
        modified.subsec_nanos()
    )
}

/// The tree under `dir`, one line per entry: its path, mode, size, modification time and (a
/// symlink) where it points. Two reads that print the same found the same files to pack. `None`:
/// an entry did not read, or the tree has more than [`MAX_ENTRIES`].
pub(super) fn files_print(dir: &Path) -> Option<String> {
    let mut rows = Vec::new();
    let mut pending = vec![dir.to_path_buf()];
    while let Some(folder) = pending.pop() {
        for entry in std::fs::read_dir(&folder).ok()? {
            let entry = entry.ok()?;
            let meta = entry.metadata().ok()?;
            let path = entry.path();
            let name = path.strip_prefix(dir).ok()?.to_string_lossy().into_owned();
            let link = if meta.file_type().is_symlink() {
                std::fs::read_link(&path).ok()?.to_string_lossy().into_owned()
            } else {
                String::new()
            };
            rows.push(format!("{name}\0{}\0{link}", stamp(&meta)));
            if rows.len() > MAX_ENTRIES {
                return None;
            }
            let skipped = entry.file_name().to_str().is_some_and(|n| NOT_PACKED.contains(&n));
            if meta.is_dir() && !skipped {
                pending.push(path);
            }
        }
    }
    rows.sort_unstable();
    Some(rows.join("\n"))
}

/// Brings the checkout a move made in `there` to `at`: `ref` fetched from origin, then a
/// fast-forward of its branch, or (`detach`, a snapshot of a shared branch) a detached checkout.
/// Prints the chat's folder; exit 4 when the checkout is not at `at` after it.
const UPDATE_WORKTREE_SCRIPT: &str = r#"read -r d || exit 2; read -r ref || exit 2; read -r at || exit 2; read -r detach
case "$d" in /*) ;; *) exit 2;; esac
top=$(git -C "$d" rev-parse --show-toplevel) || exit 1
git -C "$top" fetch -q origin "$ref" || exit 1
if [ -n "$detach" ]; then
  git -C "$top" -c advice.detachedHead=false checkout -q --detach "$at" || exit 1
else
  git -C "$top" merge -q --ff-only "$at" || exit 1
fi
[ "$(git -C "$top" rev-parse HEAD)" = "$at" ] || exit 4
cd -- "$d" && pwd -P"#;

/// Brings the repository a move unbundled in `there` to a newer bundle of the same checkout: its
/// folder, branch and commit on three lines of stdin, then the bundle's bytes. Prints the
/// chat's folder; exit 4 when the repository is not at the commit after it.
const UPDATE_BUNDLE_SCRIPT: &str = r#"read -r d || exit 2; read -r branch || exit 2; read -r at || exit 2
case "$d" in /*) ;; *) exit 2;; esac
case "$branch" in -*) exit 2;; esac
top=$(git -C "$d" rev-parse --show-toplevel) || exit 1
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
git -C "$top" fetch -q --update-head-ok "$b" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' || exit 1
if [ -n "$branch" ]; then git -C "$top" symbolic-ref HEAD "refs/heads/$branch" && git -C "$top" reset -q --hard || exit 1
else git -C "$top" fetch -q "$b" HEAD && git -C "$top" -c advice.detachedHead=false checkout -q --detach "$at" || exit 1; fi
[ "$(git -C "$top" rev-parse HEAD)" = "$at" ] || exit 4
cd -- "$d" && pwd -P"#;

/// Unpacks a newer pack over the folder this move unpacked a moment ago: the folder on line 1,
/// then the `tar.gz` bytes. What the folder held goes first, so a file deleted on the source
/// since is gone there too. Never the home folder or `/`.
const REFRESH_PLAIN_SCRIPT: &str = r#"read -r d || exit 2
case "$d" in /*) ;; *) exit 2;; esac
[ -d "$d" ] || exit 2
real=$(cd -- "$d" && pwd -P) || exit 2
home=$(cd -- "$HOME" && pwd -P) || exit 2
if [ "$real" = / ] || [ "$real" = "$home" ]; then exit 2; fi
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
find "$real" -mindepth 1 -delete || exit 1
tar -xzf "$b" -C "$real" || exit 1
cd -- "$real" && pwd -P"#;

/// One of the scripts above on the ssh host `host` (this machine when empty): the folder it
/// prints, or why it did not.
fn run_update(host: &str, script: &str, input: &[u8]) -> Result<String> {
    let out = if host.is_empty() {
        run_here(script, input)?
    } else {
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(input))?
    };
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("the folder made before the freeze was not brought up to date: {last}");
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::hosts::plain_path(&path)) {
        bail!("the target answered no plain folder path for the chat");
    }
    Ok(path)
}

/// [`UPDATE_WORKTREE_SCRIPT`]: the checkout in `there` on `host` at `commit`, fetched as `dest`.
pub(super) fn update_worktree(
    host: &str,
    there: &str,
    dest: &str,
    commit: &str,
    detach: bool,
) -> Result<String> {
    let input = format!("{there}\n{dest}\n{commit}\n{}\n", if detach { "detach" } else { "" });
    run_update(host, UPDATE_WORKTREE_SCRIPT, input.as_bytes())
}

/// [`UPDATE_BUNDLE_SCRIPT`]: the repository in `there` on `host` on `branch` at `commit`.
pub(super) fn update_bundle(
    host: &str,
    there: &str,
    branch: &str,
    commit: &str,
    bundle: &[u8],
) -> Result<String> {
    let mut input = format!("{there}\n{branch}\n{commit}\n").into_bytes();
    input.extend_from_slice(bundle);
    run_update(host, UPDATE_BUNDLE_SCRIPT, &input)
}

/// [`REFRESH_PLAIN_SCRIPT`]: the folder `there` on `host` holding `pack`'s files and no other.
pub(super) fn refresh_plain(host: &str, there: &str, pack: &[u8]) -> Result<String> {
    let mut input = format!("{there}\n").into_bytes();
    input.extend_from_slice(pack);
    run_update(host, REFRESH_PLAIN_SCRIPT, &input)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_prestage_tests.rs"]
mod tests;
