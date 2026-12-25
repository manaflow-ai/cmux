use super::*;

#[test]
fn the_worktree_list_names_each_worktree_with_its_state() {
    let listing = b"worktree /r\0HEAD 1111111111111111111111111111111111111111\0branch refs/heads/main\0\0worktree /w/a\0HEAD 2222222222222222222222222222222222222222\0detached\0locked\0\0worktree /w/b\0HEAD 3333333333333333333333333333333333333333\0branch refs/heads/feat/x\0prunable gitdir file points to non-existent location\0\0";
    let entries = parse_worktree_list(listing);
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0].branch.as_deref(), Some("main"));
    assert!(entries[1].locked && entries[1].branch.is_none());
    assert!(entries[2].prunable);
    assert_eq!(entries[2].branch.as_deref(), Some("feat/x"));
}

#[test]
fn build_output_needs_its_name_and_its_marker() {
    let root = crate::store::care_tests::scratch("markers");
    std::fs::create_dir_all(root.join("webviews")).unwrap();
    std::fs::write(root.join("webviews/package.json"), "{}").unwrap();
    std::fs::create_dir_all(root.join("cmux-tui")).unwrap();
    std::fs::write(root.join("cmux-tui/Cargo.toml"), "").unwrap();
    assert!(is_build_output_at(&root, "webviews/node_modules/"));
    assert!(is_build_output_at(&root, "cmux-tui/target/"));
    assert!(is_build_output_at(&root, "cmux-tui/target/debug/x"));
    assert!(is_build_output_at(&root, "a/b/__pycache__/"));
    assert!(!is_build_output_at(&root, "node_modules/"), "no package.json beside it");
    assert!(!is_build_output_at(&root, "docs/target/"), "a target/ that is not cargo's");
    assert!(!is_build_output_at(&root, ".env"));
    assert!(!is_build_output_at(&root, "webviews/src/generated/"));
    assert!(!is_build_output_at(&root, "targets.txt"));
}

#[test]
fn the_reflog_time_is_the_last_entry_s() {
    let dir = crate::store::care_tests::scratch("reflog");
    let log = dir.join("HEAD");
    std::fs::write(
        &log,
        "0000 1111 A <a@b> 1700000000 +0000\tclone\n1111 2222 A <a@b> 1700000500 -0700\tcommit: x\n",
    )
    .unwrap();
    assert_eq!(reflog_time(&log), Some(1_700_000_500_000));
}

#[test]
fn persisted_finished_answers_survive_a_restart() {
    let path = crate::store::care_tests::scratch("finished-memo").join("answers.json");
    let memo = FinishedMemo::load(path.clone());
    let root = Path::new("/worktrees/a");
    memo.remember(
        root,
        "1111111111111111111111111111111111111111",
        "2222222222222222222222222222222222222222",
        Some(Finish::Squashed),
    );
    memo.flush();
    drop(memo);
    let restarted = FinishedMemo::load(path);
    assert_eq!(
        restarted.remembered(
            root,
            "1111111111111111111111111111111111111111",
            "2222222222222222222222222222222222222222"
        ),
        Some(Some(Finish::Squashed))
    );
}

#[test]
fn an_oversized_pair_skips_merge_tree() {
    assert!(within_squash_limit("128"));
    assert!(!within_squash_limit("129"));
    assert!(!within_squash_limit("not-a-count"));
}

/// A merge check lets go of the host's merge-tree lock, also while a child the daemon
/// forked meanwhile has the descriptor: else the next squash check reads "unknown".
#[cfg(unix)]
#[test]
fn a_dropped_merge_tree_claim_is_free_while_a_forked_child_keeps_its_descriptor() {
    let dir = crate::store::care_tests::scratch("forked-merge-tree");
    let claim = merge_tree_claim(Some(&dir)).expect("a free merge-tree lock");
    let keeper = crate::test_fork::Keeper::fork();
    drop(claim);
    let next = merge_tree_claim(Some(&dir));
    drop(keeper);
    assert!(next.is_some(), "a dropped merge-tree claim left the lock held");
    drop(next);
    std::fs::remove_dir_all(dir).unwrap();
}

fn git_in(root: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

/// A fetch into the shared common folder (any lane's, all day on a lane
/// host) must not void every worktree's memoized facts, yet what it moved
/// (commits only here) is read afresh.
#[test]
fn a_fetch_keeps_memoized_facts_and_rereads_what_it_moved() {
    crate::walk_memo::reset_for_test();
    let root = crate::store::care_tests::scratch("memo-fetch");
    let origin = root.join("origin.git");
    let main = root.join("main");
    std::fs::create_dir_all(&main).unwrap();
    git_in(&root, &["init", "-q", "--bare", "-b", "main", origin.to_str().unwrap()]);
    git_in(&main, &["init", "-q", "-b", "main"]);
    std::fs::write(main.join("data"), "one").unwrap();
    git_in(&main, &["add", "data"]);
    git_in(&main, &["commit", "-qm", "initial"]);
    git_in(&main, &["remote", "add", "origin", origin.to_str().unwrap()]);
    git_in(&main, &["push", "-q", "origin", "main"]);
    git_in(&main, &["fetch", "-q", "origin"]);
    let path = root.join("wt");
    git_in(&main, &["worktree", "add", "-q", "-b", "local", path.to_str().unwrap()]);
    std::fs::write(path.join("data"), "two").unwrap();
    git_in(&path, &["commit", "-qam", "local work"]);

    let store = root.join("store");
    std::fs::create_dir_all(&store).unwrap();
    let scan_once = || {
        crate::walk_memo::open(&store);
        let _ = crate::walk_memo::take_cost();
        let repo = scan(&main.join(".git"), &[]).unwrap();
        let cost = crate::walk_memo::take_cost();
        crate::walk_memo::close(now_ms()).unwrap();
        let wt = repo.worktrees.into_iter().find(|wt| same_path(&wt.path, &path)).unwrap();
        (wt.facts.unwrap(), cost)
    };
    let (first, cost) = scan_once();
    assert_eq!((first.unpushed, cost.facts_read, cost.facts_reused), (1, 1, 0));

    // Another lane pushes and fetches: FETCH_HEAD and the remote refs move.
    git_in(&path, &["push", "-q", "origin", "local"]);
    git_in(&main, &["fetch", "-q", "origin"]);
    let (second, cost) = scan_once();
    assert_eq!((cost.facts_read, cost.facts_reused), (0, 1), "a fetch voided the memo");
    assert_eq!(second.unpushed, 0, "what the fetch moved was not read again");
    crate::walk_memo::reset_for_test();
}

/// A scan read each candidate folder's common git folder with a run of git, and a fork of the
/// daemon takes every allocator lock in it. The folders here hold no real repository, so a git
/// run would find none: a folder answered at all was answered from its files.
#[test]
fn the_common_git_folder_is_read_from_files_with_no_git_run() {
    let root = crate::store::care_tests::scratch("common-dir-files");
    let main = root.join("main");
    std::fs::create_dir_all(main.join(".git/objects")).unwrap();
    std::fs::create_dir_all(main.join(".git/worktrees/w")).unwrap();
    std::fs::write(main.join(".git/worktrees/w/commondir"), "../..\n").unwrap();
    let linked = root.join("linked");
    std::fs::create_dir_all(&linked).unwrap();
    std::fs::write(
        linked.join(".git"),
        format!("gitdir: {}\n", main.join(".git/worktrees/w").display()),
    )
    .unwrap();
    let want = std::fs::canonicalize(main.join(".git")).unwrap();
    assert_eq!(common_dir(&main), Some(want.clone()));
    assert_eq!(common_dir(&linked), Some(want));
    // Neither a folder with no `.git` nor a `.git` folder with no object store is guessed at:
    // those go to git, which finds no repository here.
    let bare = root.join("bare");
    std::fs::create_dir_all(bare.join(".git")).unwrap();
    assert_eq!(common_dir_from_files(&bare), None);
    assert_eq!(common_dir_from_files(&root.join("nothing")), None);
}

/// The cost the scan paid per candidate: the files, against a process. Printed, never asserted
/// as a time (`cargo test -- --nocapture`).
#[test]
fn the_common_git_folder_read_costs_microseconds_not_a_fork() {
    let root = crate::store::care_tests::scratch("common-dir-cost");
    let main = root.join("main");
    std::fs::create_dir_all(main.join(".git/objects")).unwrap();
    let started = Instant::now();
    for _ in 0..1000 {
        assert!(common_dir_from_files(&main).is_some());
    }
    eprintln!("common_dir_from_files: {:?} per folder", started.elapsed() / 1000);
}

#[test]
fn parallel_scan_preserves_order_dedups_shared_heads_and_reuses_walk_memo() {
    use std::process::Command;

    let run = |dir: &Path, args: &[&str]| {
        let out = Command::new("git")
            .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
            .current_dir(dir)
            .args(args)
            .output()
            .expect("git must run");
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    };

    let root = crate::store::care_tests::scratch("parallel-scan");
    let remote = root.join("remote.git");
    std::fs::create_dir_all(&remote).unwrap();
    run(&remote, &["init", "--bare", "--initial-branch=main"]);

    let main = root.join("main");
    std::fs::create_dir_all(&main).unwrap();
    run(&main, &["init", "--initial-branch=main"]);
    run(&main, &["config", "user.email", "care@test"]);
    run(&main, &["config", "user.name", "Care Test"]);
    run(&main, &["remote", "add", "origin", &remote.display().to_string()]);
    std::fs::write(main.join("base.txt"), "hello\n").unwrap();
    run(&main, &["add", "base.txt"]);
    run(&main, &["commit", "-m", "init"]);
    run(&main, &["push", "-u", "origin", "main"]);

    // Four linked worktrees: 3 sharing origin/main HEAD, 1 with an unpushed commit + dirty file.
    let mut wt_paths = Vec::new();
    for i in 0..4 {
        let wt = root.join(format!("wt-{i}"));
        run(&main, &["worktree", "add", "-b", &format!("b-{i}"), &wt.display().to_string()]);
        wt_paths.push(wt);
    }
    std::fs::write(wt_paths[2].join("local.txt"), "unpushed\n").unwrap();
    run(&wt_paths[2], &["add", "local.txt"]);
    run(&wt_paths[2], &["commit", "-m", "local work"]);
    std::fs::write(wt_paths[2].join("dirty.txt"), "dirty\n").unwrap();

    let common = common_dir(&main).expect("common dir");
    let finished = Arc::new(FinishedMemo::memory());

    // Pass 1: fresh parallel scan via `scan_repos` with `walk_memo` open.
    crate::walk_memo::reset_for_test();
    let memo_dir = root.join("memo-store");
    std::fs::create_dir_all(&memo_dir).unwrap();
    crate::walk_memo::open(&memo_dir);
    let repos_in = vec![(common, Vec::new())];
    let out1 =
        scan_repos(&repos_in, &finished, &|_| false, Instant::now() + Duration::from_secs(60));
    assert_eq!(out1.len(), 1);
    let RepoScanOutcome::Ready(repo1) = &out1[0] else {
        panic!("expected Ready repo outcome");
    };
    assert_eq!(repo1.worktrees.len(), 4);
    for (idx, wt) in repo1.worktrees.iter().enumerate() {
        let expected_branch = format!("b-{idx}");
        assert_eq!(wt.branch.as_deref(), Some(expected_branch.as_str()));
        let f = wt.facts.as_ref().expect("facts ok");
        assert!(f.has_remotes);
        if idx == 2 {
            assert_eq!(f.unpushed, 1);
            assert_eq!(f.untracked, vec!["dirty.txt".to_string()]);
        } else {
            assert_eq!(f.unpushed, 0);
            assert!(f.untracked.is_empty());
        }
    }
    let cost1 = crate::walk_memo::take_cost();
    assert_eq!(cost1.facts_read, 4);
    assert_eq!(cost1.facts_reused, 0);

    // Pass 2: unchanged worktrees reuse `walk_memo` facts while refreshing `remote_facts` in parallel.
    let out2 =
        scan_repos(&repos_in, &finished, &|_| false, Instant::now() + Duration::from_secs(60));
    let RepoScanOutcome::Ready(repo2) = &out2[0] else {
        panic!("expected Ready repo outcome on pass 2");
    };
    assert_eq!(repo2.worktrees.len(), 4);
    for (a, b) in repo1.worktrees.iter().zip(repo2.worktrees.iter()) {
        assert_eq!(a.path, b.path);
        assert_eq!(a.branch, b.branch);
        let fa = a.facts.as_ref().expect("fa");
        let fb = b.facts.as_ref().expect("fb");
        assert_eq!(fa.unpushed, fb.unpushed);
        assert_eq!(fa.untracked, fb.untracked);
        assert_eq!(fa.has_remotes, fb.has_remotes);
    }
    let cost2 = crate::walk_memo::take_cost();
    assert_eq!(cost2.facts_read, 0);
    assert_eq!(cost2.facts_reused, 4);
    crate::walk_memo::reset_for_test();
}

#[test]
fn ignored_output_keeps_a_nested_checkout_and_archives_a_regular_build_name() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("main");
    let outer = temp.path().join("outer");
    std::fs::create_dir(&root).unwrap();
    git_in(&root, &["init", "-q"]);
    std::fs::write(root.join(".gitignore"), "/target/\n/.build\n").unwrap();
    for name in ["Cargo.toml", "Package.swift", "lib.rs"] {
        std::fs::write(root.join(name), "").unwrap();
    }
    git_in(&root, &["add", "-A"]);
    git_in(&root, &["commit", "-qm", "base"]);
    git_in(&root, &["worktree", "add", "--detach", outer.to_str().unwrap()]);
    std::fs::write(outer.join(".build"), "local configuration").unwrap();
    let repo = scan(&root.join(".git"), &[]).unwrap();
    let before = rescan(&repo, &outer).unwrap().facts.unwrap();
    assert_eq!(before.ignored_data, vec![".build".to_string()]);
    assert!(before.build_output.is_empty());
    assert!(before.unarchivable.is_none());

    let inner = outer.join("target/inner");
    git_in(&root, &["worktree", "add", "--detach", inner.to_str().unwrap()]);
    std::fs::write(inner.join("lib.rs"), "only here").unwrap();
    let after = rescan(&repo, &outer).unwrap().facts.unwrap();
    assert!(after.unarchivable.is_some());
    assert!(after.build_output.is_empty(), "trim must leave the child alone");
}
