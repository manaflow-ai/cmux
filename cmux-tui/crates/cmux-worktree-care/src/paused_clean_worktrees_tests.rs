use crate::never_delete::NeverDelete;
use crate::paused_clean::{Options, Why, plan};
use crate::paused_clean_apply::{ApplyOptions, apply};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const DAY_MS: u64 = 24 * 60 * 60 * 1000;

fn sh(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?}");
}

/// A checkout whose repository has a remote and one linked worktree, `wt`, on a pushed branch.
fn repo() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let tmp = tempfile::tempdir().unwrap();
    let base = fs::canonicalize(tmp.path()).unwrap();
    let (remote, root, wt) = (base.join("remote.git"), base.join("repo"), base.join("wt"));
    fs::create_dir_all(&root).unwrap();
    sh(&base, &["init", "-q", "--bare", "remote.git"]);
    sh(&root, &["init", "-q", "-b", "main"]);
    fs::write(root.join("a.txt"), "a").unwrap();
    sh(&root, &["add", "-A"]);
    sh(&root, &["commit", "-qm", "init"]);
    sh(&root, &["remote", "add", "origin", remote.to_str().unwrap()]);
    sh(&root, &["push", "-q", "origin", "main"]);
    sh(&root, &["worktree", "add", "-q", "-b", "sub", wt.to_str().unwrap()]);
    sh(&wt, &["push", "-q", "-u", "origin", "sub"]);
    (tmp, root, wt)
}

/// Options that see the worktree as `days` unused.
fn after(days: u64) -> Options {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()
            as u64;
    Options { ended_worktrees: true, now_ms: now + days * DAY_MS, ..Options::default() }
}

fn planned(root: &Path, options: &Options) -> Vec<PathBuf> {
    plan(root, options)
        .items
        .into_iter()
        .filter(|i| i.why == Why::EndedWorktree)
        .map(|i| i.path)
        .collect()
}

#[test]
fn off_by_default_no_worktree_is_planned() {
    let (_tmp, root, _wt) = repo();
    let options = Options { ended_worktrees: false, ..after(8) };
    assert!(planned(&root, &options).is_empty());
}

#[test]
fn an_unused_pushed_worktree_is_planned_and_applied_and_the_checkout_stays() {
    let (tmp, root, wt) = repo();
    assert_eq!(planned(&root, &after(8)), vec![wt.clone()]);
    let on = ApplyOptions {
        enabled: true,
        home: tmp.path().to_path_buf(),
        never_delete: NeverDelete::default(),
    };
    let applied = apply(&root, &after(8), &on);
    assert!(!wt.exists(), "{applied:?}");
    assert!(root.join("a.txt").exists());
    assert!(applied.notice.unwrap().contains("1 unused worktree"));
}

#[test]
fn a_worktree_used_this_week_stays() {
    let (_tmp, root, _wt) = repo();
    assert!(planned(&root, &after(0)).is_empty());
}

#[test]
fn an_untracked_file_or_an_unpushed_commit_keeps_it() {
    let (_tmp, root, wt) = repo();
    fs::write(wt.join("note.txt"), "mine").unwrap();
    assert!(planned(&root, &after(8)).is_empty(), "untracked");
    sh(&wt, &["add", "note.txt"]);
    sh(&wt, &["commit", "-qm", "note"]);
    assert!(planned(&root, &after(8)).is_empty(), "unpushed");
}

#[test]
fn recheck_refuses_one_that_changed_after_the_plan() {
    let (_tmp, root, wt) = repo();
    assert_eq!(planned(&root, &after(8)), vec![wt.clone()]);
    fs::write(wt.join("late.txt"), "late").unwrap();
    let why = super::recheck(&root, &after(8), &wt).unwrap_err();
    assert!(why.contains("only here"), "{why}");
    assert!(super::remove(&root, &wt).is_err(), "git refuses too");
    assert!(wt.join("late.txt").exists());
}

/// `git worktree remove` looks for changes first, with a `git status` in the worktree: no filter
/// the repository names may run for it, and git still refuses the changed worktree.
#[test]
fn removing_a_worktree_runs_no_filter_of_the_repository() {
    let (tmp, root, wt) = repo();
    let marker = tmp.path().join("ran");
    fs::write(root.join(".git/info/attributes"), "* filter=planted\n").unwrap();
    let program = format!("touch '{}'; cat", marker.display());
    sh(&root, &["config", "filter.planted.clean", &program]);
    fs::write(wt.join("a.txt"), "b").unwrap();
    assert!(super::remove(&root, &wt).is_err(), "it holds a change");
    assert!(!marker.exists(), "a program the repository names ran");
}
