//! Merge-back (RFD 0168, Building row 7): when a chat that runs on a fork of its parent's Cloud
//! machine is done, what it changed comes back to the parent's checkout as its own branch, and a
//! change the parent also made meanwhile shows as a merge with conflict markers, never as a silent
//! overwrite of either side.
//!
//! Three steps, each a plain function over a checkout path so the tests run on real git:
//! 1. [`take_base`] on the parent, before the fork: the checkout as it is (uncommitted and
//!    untracked files included) as a commit, kept under `refs/cmux/fork-base/<child>`. The fork's
//!    disk is copied after it, so both machines hold that commit.
//! 2. [`pack`] on the child, when it reports: its checkout as one commit on top of the base, on
//!    the branch `fork/<parent-session>/<child-session>` ([`branch_name`]), as a git bundle of
//!    only what the base does not have.
//! 3. [`merge_back`] on the parent: the bundle's branch fetched into the parent's repository, then
//!    a three-way merge of (base, the parent's checkout now, the child's commit) by
//!    `git merge-tree`, and the difference written to the parent's files. The parent's index and
//!    `HEAD` are not touched; the branch stays, so the child's version is always one ref away.
//!
//! [`note`] is the line the parent chat gets. Off unless `cloud.autoCloud` is on: the callers check
//! [`super::auto_cloud_on`]; nothing here reads a setting.

use super::sub_fork::{git, snapshot};
use serde::Serialize;
use std::path::Path;

/// Where the base commit of a fork is kept so `git gc` keeps it until the fork merges back.
pub const BASE_REF_PREFIX: &str = "refs/cmux/fork-base/";

/// The branch a fork's work lands on in both repositories: `fork/<parent-session>/<child-session>`,
/// each id cut to the characters a ref name always accepts.
pub fn branch_name(parent_session: &str, child_session: &str) -> String {
    format!("fork/{}/{}", ref_part(parent_session), ref_part(child_session))
}

fn ref_part(id: &str) -> String {
    let cleaned: String = id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .take(80)
        .collect();
    let cleaned = cleaned.trim_matches('-');
    if cleaned.is_empty() { "unnamed".to_owned() } else { cleaned.to_owned() }
}

/// A branch [`branch_name`] could have made; anything else is refused before git sees it.
fn valid_branch(branch: &str) -> Result<(), String> {
    let mut parts = branch.split('/');
    let ok = parts.next() == Some("fork")
        && parts.clone().count() == 2
        && parts.all(|p| {
            !p.is_empty()
                && !p.starts_with('-')
                && p.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        });
    if ok {
        Ok(())
    } else {
        Err(format!("{branch:?} is not a fork branch (fork/<parent>/<child>)"))
    }
}

/// Commits are made by cmux, with no user setting needed on a fresh machine.
const IDENTITY: [&str; 4] = ["-c", "user.name=cmux", "-c", "user.email=fork@cmux.invalid"];

fn text(bytes: Vec<u8>) -> String {
    String::from_utf8_lossy(&bytes).trim().to_owned()
}

fn head(checkout: &Path) -> Option<String> {
    git(checkout, None, &["rev-parse", "--verify", "-q", "HEAD^{commit}"], None).ok().map(text)
}

/// `tree` as a commit on `parent` (none: a root commit), with `message`.
fn commit(
    checkout: &Path,
    tree: &str,
    parent: Option<&str>,
    message: &str,
) -> Result<String, String> {
    let mut args: Vec<&str> = IDENTITY.to_vec();
    args.extend(["commit-tree", tree, "-m", message]);
    if let Some(p) = parent {
        args.extend(["-p", p]);
    }
    git(checkout, None, &args, None).map(text)
}

/// Step 1, on the parent before the fork: the checkout's files now as a commit on `HEAD`, kept
/// under [`BASE_REF_PREFIX`]`<child>`. Answers the commit id, which the child is told.
pub fn take_base(checkout: &Path, child_session: &str) -> Result<String, String> {
    let tree = snapshot(checkout)?;
    let base = commit(checkout, &tree, head(checkout).as_deref(), "cmux fork base")?;
    let keep = format!("{BASE_REF_PREFIX}{}", ref_part(child_session));
    git(checkout, None, &["update-ref", &keep, &base], None)?;
    Ok(base)
}

/// Step 2, on the child: its checkout now as one commit on `base`, on `branch`, as a bundle of
/// what `base` lacks. `None` when the child changed nothing.
pub fn pack(checkout: &Path, base: &str, branch: &str) -> Result<Option<Vec<u8>>, String> {
    valid_branch(branch)?;
    let base =
        git(checkout, None, &["rev-parse", "--verify", "-q", &format!("{base}^{{commit}}")], None)
            .map(text)
            .map_err(|_| format!("the fork base {base} is not in this checkout's repository"))?;
    let tree = snapshot(checkout)?;
    let base_tree =
        git(checkout, None, &["rev-parse", &format!("{base}^{{tree}}")], None).map(text)?;
    if tree == base_tree {
        return Ok(None);
    }
    let work = commit(checkout, &tree, Some(&base), &format!("cmux fork {branch}"))?;
    let full = format!("refs/heads/{branch}");
    git(checkout, None, &["update-ref", &full, &work], None)?;
    let file = tempfile::NamedTempFile::new().map_err(|e| format!("fork bundle: {e}"))?;
    let path = file.path().to_string_lossy().into_owned();
    git(checkout, None, &["bundle", "create", "-q", &path, &full, &format!("^{base}")], None)?;
    std::fs::read(file.path()).map(Some).map_err(|e| format!("fork bundle: {e}"))
}

/// What [`merge_back`] did to the parent's checkout.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Merged {
    /// The fork's branch, now also in the parent's repository.
    pub branch: String,
    /// Files the merge wrote in the parent's checkout.
    pub files: usize,
    /// Files left with conflict markers: both sides changed the same lines. Empty on a clean merge.
    pub conflicts: Vec<String>,
}

/// Step 3, on the parent: fetch `branch` from `bundle`, merge it three-way with the checkout as it
/// is now, and write the result to the checkout's files (conflicts with markers). The index and
/// `HEAD` stay as they were. Changes nothing when the bundle or the merge fails.
pub fn merge_back(checkout: &Path, bundle: &[u8], branch: &str) -> Result<Merged, String> {
    valid_branch(branch)?;
    let mut file = tempfile::NamedTempFile::new().map_err(|e| format!("fork bundle: {e}"))?;
    std::io::Write::write_all(&mut file, bundle).map_err(|e| format!("fork bundle: {e}"))?;
    let path = file.path().to_string_lossy().into_owned();
    let full = format!("refs/heads/{branch}");
    git(checkout, None, &["fetch", "-q", "--no-tags", &path, &format!("+{full}:{full}")], None)?;
    let theirs =
        git(checkout, None, &["rev-parse", &format!("{full}^{{commit}}")], None).map(text)?;
    let base = git(checkout, None, &["rev-parse", &format!("{theirs}^1")], None)
        .map(text)
        .map_err(|_| format!("{branch} has no fork base under it"))?;
    let ours_tree = snapshot(checkout)?;
    let ours =
        commit(checkout, &ours_tree, head(checkout).as_deref(), "cmux parent at merge-back")?;
    let (tree, conflicts) = merge_tree(checkout, &base, &ours, &theirs)?;
    let patch = git(
        checkout,
        None,
        &["diff", "--binary", "--full-index", "--no-color", "--no-ext-diff", &ours_tree, &tree],
        None,
    )?;
    let files = patch.split(|b| *b == b'\n').filter(|l| l.starts_with(b"diff --git ")).count();
    if !patch.is_empty() {
        git(checkout, None, &["apply", "--binary", "-"], Some(&patch))?;
    }
    let keep = format!("{BASE_REF_PREFIX}{}", branch.rsplit('/').next().unwrap_or_default());
    let _ = git(checkout, None, &["update-ref", "-d", &keep], None);
    Ok(Merged { branch: branch.to_owned(), files, conflicts })
}

/// `git merge-tree --write-tree` of `ours` and `theirs` over `base`: the merged tree (conflicted
/// files written with markers) and the conflicted paths. Exit 1 is a merge with conflicts, not a
/// failure.
fn merge_tree(
    checkout: &Path,
    base: &str,
    ours: &str,
    theirs: &str,
) -> Result<(String, Vec<String>), String> {
    let merge_base = format!("--merge-base={base}");
    let args = [
        "merge-tree",
        "--write-tree",
        "--name-only",
        "--no-messages",
        "-z",
        merge_base.as_str(),
        ours,
        theirs,
    ];
    let mut cmd = cmux_process::Command::new("git");
    cmd.arg("-C").arg(checkout).args(IDENTITY).args(args);
    cmd.env("GIT_CONFIG_NOSYSTEM", "1").env_remove("GIT_DIR").env_remove("GIT_WORK_TREE");
    cmd.env_remove("GIT_INDEX_FILE").stdin(cmux_process::Stdio::null());
    let out = cmd.output().map_err(|e| format!("git merge-tree: {e}"))?;
    match out.status.code() {
        Some(0 | 1) => {}
        _ => {
            return Err(format!(
                "git merge-tree failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
    }
    // `-z --name-only`: the tree id, then each conflicted path, NUL-terminated.
    let mut fields = out.stdout.split(|b| *b == 0).map(|f| String::from_utf8_lossy(f).into_owned());
    let tree = fields.next().filter(|t| !t.is_empty()).ok_or("git merge-tree wrote no tree")?;
    let mut conflicts: Vec<String> = fields.filter(|f| !f.is_empty()).collect();
    conflicts.dedup();
    Ok((tree, conflicts))
}

/// The line the parent chat shows (and its agent reads) after a merge-back.
pub fn note(merged: &Merged) -> String {
    let Merged { branch, files, conflicts } = merged;
    if conflicts.is_empty() {
        return match files {
            0 => {
                format!("The fork's work ({branch}) was already in this checkout; nothing changed.")
            }
            1 => format!(
                "Brought the fork's work back from {branch}: 1 file changed in this checkout."
            ),
            n => format!(
                "Brought the fork's work back from {branch}: {n} files changed in this checkout."
            ),
        };
    }
    let shown: Vec<&str> = conflicts.iter().take(5).map(String::as_str).collect();
    let more = conflicts.len().saturating_sub(shown.len());
    let list =
        if more > 0 { format!("{} and {more} more", shown.join(", ")) } else { shown.join(", ") };
    format!(
        "Merged the fork's work from {branch} into this checkout with conflicts in {} {}: {list}. \
         Both versions are in the files between conflict markers; resolve them. The fork's own \
         version stays on branch {branch}.",
        conflicts.len(),
        if conflicts.len() == 1 { "file" } else { "files" },
    )
}

// Real git on temporary checkouts: unix only, as sub_fork's.
#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "fork_merge_tests.rs"]
mod tests;
