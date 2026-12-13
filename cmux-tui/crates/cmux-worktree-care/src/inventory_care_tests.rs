use super::*;

#[test]
fn the_remotes_stamp_moves_when_a_remote_ref_is_written_or_deleted() {
    let common = crate::store::care_tests::scratch("remotes-stamp");
    assert_eq!(remotes_stamp(&common), 0, "no remote refs: no stamp, no reuse");
    std::fs::create_dir_all(common.join("refs/remotes/origin")).unwrap();
    std::fs::write(common.join("refs/remotes/origin/main"), "1\n").unwrap();
    let first = remotes_stamp(&common);
    assert_ne!(first, 0);
    assert_eq!(remotes_stamp(&common), first, "nothing moved");
    std::thread::sleep(std::time::Duration::from_millis(20));
    std::fs::write(common.join("refs/remotes/origin/lane"), "2\n").unwrap();
    let second = remotes_stamp(&common);
    assert!(second > first, "a ref written");
    std::thread::sleep(std::time::Duration::from_millis(20));
    std::fs::remove_file(common.join("refs/remotes/origin/lane")).unwrap();
    let third = remotes_stamp(&common);
    assert!(third > second, "a ref deleted");
    std::thread::sleep(std::time::Duration::from_millis(20));
    std::fs::write(common.join("packed-refs"), "# pack-refs\n").unwrap();
    assert!(remotes_stamp(&common) > third, "packed-refs rewritten");
}

#[test]
fn an_unpushed_count_is_reused_only_under_the_same_head_and_stamp() {
    crate::walk_memo::reset_for_test();
    let dir = crate::store::care_tests::scratch("unpushed-memo");
    crate::walk_memo::open(&dir);
    let wt = Path::new("/worktrees/a");
    assert_eq!(crate::walk_memo::unpushed(wt, 1, "h1", 5), None);
    crate::walk_memo::keep_unpushed(wt, 1, "h1", 5, 3);
    assert_eq!(crate::walk_memo::unpushed(wt, 2, "h1", 5), Some(3));
    assert_eq!(crate::walk_memo::unpushed(wt, 2, "h2", 5), None, "HEAD moved");
    assert_eq!(crate::walk_memo::unpushed(wt, 2, "h1", 6), None, "a remote ref moved");
    crate::walk_memo::keep_unpushed(wt, 3, "h1", 0, 4);
    assert_eq!(crate::walk_memo::unpushed(wt, 3, "h1", 0), None, "no stamp: never reused");
    crate::walk_memo::close(4).unwrap();
    crate::walk_memo::open(&dir);
    assert_eq!(crate::walk_memo::unpushed(wt, 5, "h1", 5), Some(3), "kept across passes");
    crate::walk_memo::reset_for_test();
}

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
