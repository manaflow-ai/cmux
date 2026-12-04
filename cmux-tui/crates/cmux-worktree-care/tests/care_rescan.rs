//! A worktree read again before a pass acts on it costs the same however
//! many worktrees the repository has: `inventory::rescan` reads that one
//! worktree's files and never lists them all (`git worktree list`), and
//! gives what the listing gives.

#![cfg(unix)]

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use cmux_worktree_care::inventory::{self, FinishedMemo};

// PATH is process-global: one test at a time puts its shim in front.
static ENV_LOCK: Mutex<()> = Mutex::new(());

fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .args(["-c", "user.name=test", "-c", "user.email=test@example.com"])
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

/// A repository with `count` linked worktrees: every third detached, every
/// fifth locked, the rest on a branch of their own.
fn repository(count: usize) -> (tempfile::TempDir, PathBuf, Vec<PathBuf>) {
    let root = tempfile::tempdir().unwrap();
    let main = root.path().join("main");
    std::fs::create_dir(&main).unwrap();
    git(&main, &["init", "-q", "-b", "main"]);
    std::fs::write(main.join("file"), "base\n").unwrap();
    git(&main, &["add", "file"]);
    git(&main, &["commit", "-qm", "base"]);
    let mut paths = Vec::with_capacity(count);
    for index in 0..count {
        let path = root.path().join(format!("wt-{index:04}"));
        let path_arg = path.to_str().unwrap();
        if index % 3 == 2 {
            git(&main, &["worktree", "add", "-q", "--detach", path_arg]);
        } else {
            git(&main, &["worktree", "add", "-q", "-b", &format!("b-{index}"), path_arg]);
        }
        if index % 5 == 4 {
            git(&main, &["worktree", "lock", path_arg]);
        }
        paths.push(path);
    }
    let common =
        PathBuf::from(git(&main, &["rev-parse", "--path-format=absolute", "--git-common-dir"]));
    (root, common, paths)
}

/// A `git` in front of PATH that writes each run's arguments to a trace.
fn shim(dir: &Path) -> PathBuf {
    let real = Command::new("git").arg("--exec-path").output().unwrap();
    let real = PathBuf::from(String::from_utf8_lossy(&real.stdout).trim()).join("git");
    let trace = dir.join("git.trace");
    let script = format!(
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}'\nexec '{}' \"$@\"\n",
        trace.display(),
        real.display()
    );
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(bin.join("git"), script).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(bin.join("git"), std::fs::Permissions::from_mode(0o755)).unwrap();
    trace
}

fn listings(trace: &Path) -> usize {
    std::fs::read_to_string(trace)
        .unwrap_or_default()
        .lines()
        .filter(|line| line.contains("worktree list"))
        .count()
}

#[test]
fn rescan_gives_what_the_listing_gives_and_never_lists() {
    let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let (root, common, paths) = repository(12);
    let repo = inventory::scan_with_memo(&common, &[], Arc::new(FinishedMemo::memory())).unwrap();
    assert_eq!(repo.worktrees.len(), paths.len());

    let trace = shim(root.path());
    let old_path = std::env::var_os("PATH").unwrap_or_default();
    let mut path = root.path().join("bin").into_os_string();
    path.push(":");
    path.push(&old_path);
    // SAFETY: ENV_LOCK keeps the other test of this binary from reading PATH meanwhile.
    unsafe { std::env::set_var("PATH", &path) };
    let mut again = Vec::new();
    for listed in &repo.worktrees {
        again.push(inventory::rescan(&repo, &listed.path));
    }
    unsafe { std::env::set_var("PATH", &old_path) };

    for (listed, again) in repo.worktrees.iter().zip(again) {
        let again = again.unwrap();
        assert_eq!(again.path, listed.path);
        assert_eq!(again.branch, listed.branch, "{}", listed.path.display());
        assert_eq!(again.head, listed.head, "{}", listed.path.display());
        assert_eq!(again.locked, listed.locked, "{}", listed.path.display());
        assert_eq!(again.prunable, listed.prunable, "{}", listed.path.display());
    }
    assert!(
        repo.worktrees.iter().any(|w| w.locked)
            && repo.worktrees.iter().any(|w| w.branch.is_none())
    );
    assert_eq!(listings(&trace), 0, "a rescan listed every worktree");
}

#[test]
fn rescan_of_a_removed_worktree_still_says_so() {
    let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, common, paths) = repository(3);
    let repo = inventory::scan_with_memo(&common, &[], Arc::new(FinishedMemo::memory())).unwrap();
    let main = common.parent().unwrap();
    git(main, &["worktree", "remove", "--force", paths[0].to_str().unwrap()]);
    let error = inventory::rescan(&repo, &paths[0]).unwrap_err();
    assert!(error.contains("no longer a worktree"), "{error}");
    // A folder moved by hand keeps its registration but is not where it says.
    std::fs::rename(&paths[1], paths[1].with_extension("moved")).unwrap();
    let moved = inventory::rescan(&repo, &paths[1]);
    assert!(moved.map(|w| w.prunable || w.facts.is_err()).unwrap_or(true));
}

/// The time of one rescan with 20 and with 400 linked worktrees, printed;
/// the larger repository may take at most twice as long (it took 20 times
/// as long while every rescan listed them all).
#[test]
#[ignore = "measurement: cargo test -p cmux-worktree-care --test care_rescan -- --ignored --nocapture"]
fn rescan_cost_is_flat_in_the_worktree_count() {
    let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut medians = Vec::new();
    for count in [20, 400] {
        let (_root, common, _paths) = repository(count);
        let repo =
            inventory::scan_with_memo(&common, &[], Arc::new(FinishedMemo::memory())).unwrap();
        let target = repo.worktrees[0].path.clone();
        let mut times: Vec<u128> = (0..9)
            .map(|_| {
                let start = Instant::now();
                inventory::rescan(&repo, &target).unwrap();
                start.elapsed().as_micros()
            })
            .collect();
        times.sort_unstable();
        println!("rescan_us worktrees={count} median={}", times[4]);
        medians.push(times[4]);
    }
    assert!(medians[1] <= medians[0] * 2 + 5_000, "rescan grew with the count: {medians:?}");
}
