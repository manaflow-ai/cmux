use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

fn git_repo() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let ok = std::process::Command::new("git")
        .args(["init", "-q"])
        .current_dir(dir.path())
        .status()
        .unwrap()
        .success();
    assert!(ok);
    dir
}

#[test]
fn the_switch_beats_the_setting_and_defaults_off() {
    let on = json!({"agents": {"collate": {"enabled": true}}});
    let off = json!({"agents": {"collate": {"enabled": false}}});
    assert!(enabled_with(Some(&on), None));
    assert!(!enabled_with(Some(&off), None));
    assert!(!enabled_with(Some(&on), Some("0")));
    assert!(enabled_with(None, Some("1")));
    assert!(!enabled_with(None, None), "off by default");
}

#[test]
fn a_fetch_is_keyed_by_its_repository_and_words_not_its_noise() {
    let repo = git_repo();
    let a = classify("git", &words("fetch -q origin main"), repo.path(), "git");
    let b = classify(
        "git",
        &words("fetch origin main --progress"),
        repo.path(),
        "git",
    );
    let c = classify("git", &words("fetch origin other"), repo.path(), "git");
    let (
        Intent::Fetch {
            key: ka, common, ..
        },
        Intent::Fetch { key: kb, .. },
        Intent::Fetch { key: kc, .. },
    ) = (a, b, c)
    else {
        panic!("fetches")
    };
    assert_eq!(ka, kb);
    assert_ne!(ka, kc);
    assert!(common.ends_with(".git"), "{common:?}");
}

#[test]
fn a_worktree_shares_its_main_checkouts_fetches() {
    let repo = git_repo();
    let run = |args: &[&str]| {
        assert!(
            std::process::Command::new("git")
                .args(args)
                .current_dir(repo.path())
                .status()
                .unwrap()
                .success()
        )
    };
    run(&[
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "x",
    ]);
    let wt = repo.path().join("wt");
    run(&["worktree", "add", "-q", wt.to_str().unwrap()]);
    let key = |w: &str, at: &std::path::Path| match classify("git", &words(w), at, "git") {
        Intent::Fetch { key, git_dir, .. } => (key, git_dir),
        other => panic!("{w}: {other:?}"),
    };
    let (main, _) = key("fetch origin main", repo.path());
    let (other, git_dir) = key("fetch origin main", &wt);
    assert_eq!(main, other, "a named refspec: one repository, one key");
    assert!(
        git_dir.to_string_lossy().contains("worktrees"),
        "own FETCH_HEAD: {git_dir:?}"
    );
    // With no refspec, a fetch's FETCH_HEAD merge marks follow the branch's upstream: branches
    // with none (an agent's own branch) share it, ...
    let (plain_main, _) = key("fetch origin", repo.path());
    let (plain_wt, _) = key("fetch origin", &wt);
    assert_eq!(plain_main, plain_wt, "no upstream on either branch: shared");
    // ... and a branch tracking something else does not.
    run(&["config", "branch.wt.remote", "origin"]);
    run(&["config", "branch.wt.merge", "refs/heads/feature"]);
    let (tracking, _) = key("fetch origin", &wt);
    assert_ne!(
        plain_main, tracking,
        "another upstream: its own FETCH_HEAD marks"
    );
    assert_eq!(
        tracking,
        key("fetch -q origin", &wt).0,
        "but shared on that upstream"
    );
}

/// Ten agents' worktrees of one clone, each on its own branch tracking `origin/main` (what
/// `git worktree add -b agentN PATH origin/main` makes), fetch the same remote together: one
/// remote read answers all ten, and each gets its own FETCH_HEAD. This is the bench's path
/// (`scripts/measure/collate-agents.py`): real worktrees, the key `classify` builds, the fetch the
/// shim runs, and reads counted by the remote.
#[test]
fn ten_worktrees_on_their_own_branches_fetching_one_remote_within_50_ms_make_one_read() {
    let root = tempfile::tempdir().unwrap();
    let r = root.path();
    let git = |at: &std::path::Path, args: &[&str]| {
        let ok = std::process::Command::new("git")
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .current_dir(at)
            .env(DONE_ENV, "1")
            .status()
            .unwrap()
            .success();
        assert!(ok, "git {args:?}");
    };
    let seed = r.join("seed");
    std::fs::create_dir(&seed).unwrap();
    git(&seed, &["init", "-q", "-b", "main"]);
    git(&seed, &["commit", "-q", "--allow-empty", "-m", "one"]);
    git(r, &["clone", "-q", "--bare", "seed", "remote.git"]);
    git(r, &["clone", "-q", "remote.git", "clone"]);
    let clone = r.join("clone");
    // Every read of the remote leaves a line here.
    let reads = r.join("reads");
    let counter = r.join("count-upload-pack");
    std::fs::write(
        &counter,
        format!(
            "#!/bin/sh\necho x >> '{}'\nexec git-upload-pack \"$@\"\n",
            reads.display()
        ),
    )
    .unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&counter, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    git(
        &clone,
        &[
            "config",
            "remote.origin.uploadpack",
            counter.to_str().unwrap(),
        ],
    );
    let wts: Vec<PathBuf> = (0..10)
        .map(|a| {
            let wt = r.join(format!("wt{a}"));
            let b = format!("agent{a}");
            git(
                &clone,
                &[
                    "worktree",
                    "add",
                    "-q",
                    "-b",
                    &b,
                    wt.to_str().unwrap(),
                    "origin/main",
                ],
            );
            wt
        })
        .collect();
    // The remote moves, so the fetch has something to bring.
    git(&seed, &["commit", "-q", "--allow-empty", "-m", "two"]);
    git(
        &seed,
        &["push", "-q", r.join("remote.git").to_str().unwrap(), "main"],
    );
    let intents: Vec<(PathBuf, PathBuf, PathBuf, String)> = wts
        .iter()
        .map(
            |wt| match classify("git", &words("fetch -q origin"), wt, "git") {
                Intent::Fetch {
                    common,
                    git_dir,
                    key,
                } => (wt.clone(), common, git_dir, key),
                other => panic!("{other:?}"),
            },
        )
        .collect();
    for (wt, _, _, key) in &intents {
        assert_eq!(
            key, &intents[0].3,
            "{wt:?}: one upstream, one key, whatever the branch"
        );
    }
    let state = r.join("state");
    std::fs::create_dir(&state).unwrap();
    let path_env = std::env::var("PATH").unwrap_or_default();
    let handles: Vec<_> = intents
        .into_iter()
        .enumerate()
        .map(|(i, (wt, common, git_dir, key))| {
            let (state, path_env) = (state.clone(), path_env.clone());
            std::thread::spawn(move || {
                // They ask within 50 ms of each other, as agents polling together do.
                std::thread::sleep(Duration::from_millis(5 * i as u64));
                let code = shared::fetch(
                    &state,
                    "git",
                    &words("fetch -q origin"),
                    &wt,
                    &path_env,
                    &common,
                    &git_dir,
                    &key,
                );
                (
                    code,
                    std::fs::read_to_string(git_dir.join("FETCH_HEAD")).unwrap_or_default(),
                )
            })
        })
        .collect();
    for h in handles {
        let (code, head) = h.join().unwrap();
        assert_eq!(code, 0);
        assert!(
            head.contains("branch 'main'"),
            "its own FETCH_HEAD: {head:?}"
        );
    }
    let n = std::fs::read_to_string(&reads)
        .unwrap_or_default()
        .lines()
        .count();
    assert_eq!(n, 1, "ten fetches of one remote, one read");
}

#[test]
fn a_fetch_names_a_refspec_only_after_its_remote() {
    for (w, named) in [
        ("origin main", true),
        ("origin", false),
        ("", false),
        ("-j 4 origin", false),
        ("--jobs 4 origin main", true),
        ("--all", false),
        ("--multiple origin upstream", false),
        ("--prune origin +refs/heads/*:refs/remotes/origin/*", true),
    ] {
        let ws: Vec<&str> = w.split_whitespace().collect();
        assert_eq!(super::intent::fetch_names_refspec(&ws), named, "{w}");
    }
}

#[test]
fn the_real_program_is_never_a_collate_shim() {
    let shims = tempfile::tempdir().unwrap();
    let dir = shims.path().join(SHIM_DIR);
    install(&dir, std::path::Path::new("/bin/false")).unwrap();
    let real = tempfile::tempdir().unwrap();
    let git = real.path().join("git");
    std::fs::write(&git, "#!/bin/sh\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&git, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    // A shim folder from another acpmux home first on PATH: still skipped.
    let path = format!("{}:{}", dir.display(), real.path().display());
    assert_eq!(which("git", &path), Some(git));
    assert!(shim_script(std::path::Path::new("/x/acpmux"), &dir, "rg").contains(SHIM_DIR_ENV));
}

#[test]
fn a_fetch_that_changes_the_clone_or_reads_stdin_runs_as_asked() {
    let repo = git_repo();
    for w in [
        "fetch --stdin origin",
        "fetch --depth 1 origin",
        "fetch --unshallow",
        "fetch --refetch origin",
    ] {
        assert_eq!(
            classify("git", &words(w), repo.path(), "git"),
            Intent::Pass,
            "{w}"
        );
    }
    assert_eq!(
        classify("git", &words("status"), repo.path(), "git"),
        Intent::Pass
    );
    assert_eq!(
        classify("git", &words("--bogus fetch"), repo.path(), "git"),
        Intent::Pass
    );
}

#[test]
fn ls_remote_of_a_url_is_shared_from_any_folder() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let url = "ls-remote https://github.com/o/r refs/heads/main";
    let (Intent::LsRemote { key: ka }, Intent::LsRemote { key: kb }) = (
        classify("git", &words(url), a.path(), "git"),
        classify("git", &words(url), b.path(), "git"),
    ) else {
        panic!()
    };
    assert_eq!(ka, kb);
}

#[test]
fn history_scans_are_walks_of_history_without_a_small_limit() {
    for w in [
        "--all -- a.rs",
        "-S needle",
        "-Gfoo",
        "--follow -- a.rs",
        "--all --oneline",
        "main -- path",
    ] {
        assert!(history_scan("log", &words(w)), "{w}");
    }
    for w in [
        "-1",
        "-n 5 --all",
        "--oneline -20 -- a.rs",
        "--max-count=3 -S x",
        "HEAD",
        "origin/main..HEAD",
    ] {
        assert!(!history_scan("log", &words(w)), "{w}");
    }
    assert!(history_scan("rev-list", &words("--all")));
}

#[test]
fn a_history_key_changes_when_a_ref_tip_moves() {
    let repo = git_repo();
    let git = |args: &[&str]| {
        assert!(
            std::process::Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .current_dir(repo.path())
                .status()
                .unwrap()
                .success()
        );
    };
    git(&["commit", "-q", "--allow-empty", "-m", "one"]);
    let first = match classify(
        "git",
        &words("log --all --oneline -- src.rs"),
        repo.path(),
        "git",
    ) {
        Intent::HistoryScan { key, .. } => key,
        other => panic!("{other:?}"),
    };
    git(&["commit", "-q", "--allow-empty", "-m", "two"]);
    let second = match classify(
        "git",
        &words("log --all --oneline -- src.rs"),
        repo.path(),
        "git",
    ) {
        Intent::HistoryScan { key, .. } => key,
        other => panic!("{other:?}"),
    };
    assert_ne!(
        first, second,
        "a moved ref must invalidate the history answer"
    );
    git(&["config", "log.date", "relative"]);
    let third = match classify(
        "git",
        &words("log --all --oneline -- src.rs"),
        repo.path(),
        "git",
    ) {
        Intent::HistoryScan { key, .. } => key,
        other => panic!("{other:?}"),
    };
    assert_ne!(
        second, third,
        "a changed Git config must invalidate the history answer"
    );
    assert_eq!(
        classify("git", &words("log --reflog"), repo.path(), "git"),
        Intent::Pass
    );
}

#[test]
fn a_search_of_a_checkouts_top_is_a_scan_and_of_a_folder_in_it_is_not() {
    let repo = git_repo();
    std::fs::create_dir(repo.path().join("src")).unwrap();
    let top = repo.path();
    // No path: the tree, unless stdin is a pipe or file (it is under the test runner).
    assert_eq!(
        search_walks_tree("rg", &words("needle"), top),
        !stdin_is_data()
    );
    assert!(search_walks_tree("rg", &words("needle ."), top));
    assert!(search_walks_tree(
        "rg",
        &words("-n needle --max-depth 9 ."),
        top
    ));
    assert!(!search_walks_tree("rg", &words("needle src"), top));
    assert!(!search_walks_tree(
        "rg",
        &words("needle --max-depth 2"),
        top
    ));
    assert!(!search_walks_tree("rg", &words("-e needle src"), top));
    assert!(search_walks_tree("rg", &words("--files ."), top));
    // ugrep reads only the files it names unless it recurses.
    assert!(!search_walks_tree("ugrep", &words("needle"), top));
    assert!(search_walks_tree("ugrep", &words("-rn needle ."), top));
    assert!(!search_walks_tree("ugrep", &words("-r -d2 needle ."), top));
}

#[test]
fn find_from_a_checkouts_top_is_a_scan_unless_shallow() {
    let repo = git_repo();
    std::fs::create_dir(repo.path().join("src")).unwrap();
    let top = repo.path();
    assert!(find_walks_tree(&words(". -name x"), top));
    assert!(
        find_walks_tree(&words("-name x"), top),
        "find reads no stdin"
    );
    assert!(!find_walks_tree(&words(". -maxdepth 2 -name x"), top));
    assert!(!find_walks_tree(&words("src -name x"), top));
}

#[test]
fn a_kept_result_answers_only_its_key_and_when_fresh() {
    let kept = Kept {
        key: "k".into(),
        start_ms: 1_000,
        end_ms: 2_000,
        exit: 0,
        stdout: String::new(),
        stderr: String::new(),
        fetch_head: None,
        etag: None,
    };
    assert!(reusable(&kept, "k", 900, 2_100, 0), "began after the ask");
    assert!(reusable(&kept, "k", 1_500, 2_500, 30_000), "fresh success");
    assert!(!reusable(&kept, "k", 1_500, 40_000, 30_000), "stale");
    assert!(!reusable(&kept, "other", 900, 2_100, 30_000));
    let failed = Kept { exit: 1, ..kept };
    assert!(
        reusable(&failed, "k", 900, 2_100, 30_000),
        "a failure seen after the ask is shared"
    );
    assert!(
        !reusable(&failed, "k", 1_500, 2_500, 30_000),
        "an older failure is not"
    );
}

#[test]
fn ten_concurrent_reads_of_one_key_run_once() {
    let dir = tempfile::tempdir().unwrap();
    let runs = Arc::new(AtomicUsize::new(0));
    let dir_path = dir.path().to_path_buf();
    let handles: Vec<_> = (0..10)
        .map(|_| {
            let runs = runs.clone();
            let d = dir_path.clone();
            std::thread::spawn(move || {
                let run = || {
                    runs.fetch_add(1, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(300));
                    (0, b"refs\n".to_vec(), Vec::new())
                };
                let (kept, _) = single_read(
                    &d,
                    "ls-remote",
                    &d.join("k.lock"),
                    &d.join("k.json"),
                    "key",
                    30_000,
                    &run,
                    &|| None,
                );
                kept.stdout
            })
        })
        .collect();
    for h in handles {
        assert_eq!(h.join().unwrap(), "refs\n");
    }
    assert_eq!(runs.load(Ordering::SeqCst), 1);
    let rows: Vec<Value> = std::fs::read_to_string(dir.path().join("ledger.jsonl"))
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    let stats = stats_of(&rows, 0);
    assert_eq!(stats["ls-remote"]["requested"], 10);
    assert_eq!(stats["ls-remote"]["executed"], 1);
}

#[test]
fn a_ttl_of_zero_shares_only_a_run_in_flight() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let runs = AtomicUsize::new(0);
    let run = || {
        runs.fetch_add(1, Ordering::SeqCst);
        (0, Vec::new(), Vec::new())
    };
    for _ in 0..3 {
        single_read(
            d,
            "fetch",
            &d.join("l"),
            &d.join("k"),
            "key",
            0,
            &run,
            &|| None,
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(runs.load(Ordering::SeqCst), 3);
}

#[test]
fn the_scan_budget_holds_its_slots() {
    let dir = tempfile::tempdir().unwrap();
    let (a, _) = take_slot(dir.path(), 2, Duration::from_millis(10));
    let (b, _) = take_slot(dir.path(), 2, Duration::from_millis(10));
    let (c, waited) = take_slot(dir.path(), 2, Duration::from_millis(100));
    assert!(a.is_some() && b.is_some());
    assert!(c.is_none(), "a third waits while two hold");
    assert!(waited >= Duration::from_millis(100));
    drop(a);
    let (d, _) = take_slot(dir.path(), 2, Duration::from_millis(500));
    assert!(d.is_some(), "a freed slot is taken");
}

#[cfg(unix)]
#[test]
fn the_git_shim_starts_acpmux_only_for_its_subcommands() {
    let dir = tempfile::tempdir().unwrap();
    let shims = dir.path().join("shims");
    let bin_dir = dir.path().join("bin");
    std::fs::create_dir_all(&bin_dir).unwrap();
    // A fake acpmux and a fake git that each say who they are.
    let fake = |name: &str, body: &str| {
        let p = bin_dir.join(name);
        std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let acpmux = fake("acpmux", "echo acpmux \"$@\"");
    fake("git", "echo git \"$@\"");
    install(&shims, &acpmux).unwrap();
    let run = |args: &[&str], env: &[(&str, &str)]| {
        let out = std::process::Command::new(shims.join("git"))
            .args(args)
            .env(
                "PATH",
                format!("{}:{}:/usr/bin:/bin", shims.display(), bin_dir.display()),
            )
            .env_remove(DONE_ENV)
            .env_remove(KILL_ENV)
            .envs(env.iter().copied())
            .output()
            .unwrap();
        String::from_utf8(out.stdout).unwrap()
    };
    assert_eq!(run(&["status"], &[]), "git status\n");
    assert_eq!(
        run(&["fetch", "origin"], &[]),
        "acpmux run-vm --shim collate-git -- fetch origin\n"
    );
    assert_eq!(
        run(&["-C", "x", "ls-remote"], &[]),
        "acpmux run-vm --shim collate-git -- -C x ls-remote\n"
    );
    assert_eq!(
        run(&["fetch", "origin"], &[(KILL_ENV, "0")]),
        "git fetch origin\n"
    );
    assert_eq!(
        run(&["fetch", "origin"], &[(DONE_ENV, "1")]),
        "git fetch origin\n"
    );
}

#[test]
fn every_shimmed_git_word_is_one_classify_reads() {
    for w in GIT_WORDS {
        assert!(
            matches!(
                *w,
                "fetch" | "ls-remote" | "log" | "rev-list" | "whatchanged"
            ),
            "{w}"
        );
    }
}

#[test]
fn each_session_sees_what_it_ran_and_what_another_saved_it() {
    let rows = vec![
        json!({"kind": "fetch", "outcome": "ran", "session": "a", "atMs": 10, "waitMs": 5, "runMs": 900, "cpuMs": 40}),
        json!({"kind": "fetch", "outcome": "shared", "session": "b", "atMs": 11, "waitMs": 880}),
        json!({"kind": "ls-remote", "outcome": "cached", "session": "b", "atMs": 12, "waitMs": 1}),
        json!({"kind": "scan", "what": "search", "outcome": "ran", "session": "b", "atMs": 13, "waitMs": 300, "runMs": 2000, "cpuMs": 1500}),
        json!({"kind": "scan", "what": "search", "outcome": "unbudgeted", "atMs": 14, "waitMs": 0, "runMs": 10}),
        json!({"kind": "fetch", "outcome": "ran", "session": "a", "atMs": 1, "waitMs": 0, "runMs": 5}),
    ];
    let all = stats_by_session(&rows, 10, None);
    let a = &all["a"];
    assert_eq!(
        (
            a["requested"].as_u64(),
            a["executed"].as_u64(),
            a["saved"].as_u64()
        ),
        (Some(1), Some(1), Some(0))
    );
    assert_eq!(
        (a["runMs"].as_u64(), a["cpuMs"].as_u64()),
        (Some(900), Some(40))
    );
    let b = &all["b"];
    assert_eq!(
        (
            b["requested"].as_u64(),
            b["executed"].as_u64(),
            b["saved"].as_u64()
        ),
        (Some(3), Some(1), Some(2))
    );
    assert_eq!(
        (b["shared"].as_u64(), b["cached"].as_u64()),
        (Some(1), Some(1))
    );
    assert_eq!(b["waitMs"].as_u64(), Some(1181));
    // A saved call's run cost is the other session's, not this one's.
    assert_eq!(
        (b["runMs"].as_u64(), b["cpuMs"].as_u64()),
        (Some(2000), Some(1500))
    );
    assert_eq!(b["byKind"]["fetch"].as_u64(), Some(1));
    assert_eq!(b["byKind"]["scan"].as_u64(), Some(1));
    // A call from no acpmux session is counted under "-".
    assert_eq!(all["-"]["executed"].as_u64(), Some(1));
    let only = stats_by_session(&rows, 0, Some("a"));
    assert_eq!(only.as_object().map(|m| m.len()), Some(1));
    assert_eq!(only["a"]["requested"].as_u64(), Some(2));
}

#[test]
fn the_ledger_reads_one_sessions_rows_from_both_files() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("ledger.1.jsonl"),
        format!(
            "{}\n",
            json!({"kind": "fetch", "outcome": "ran", "session": "s-1", "atMs": 1})
        ),
    )
    .unwrap();
    std::fs::write(
        dir.path().join("ledger.jsonl"),
        format!(
            "{}\n{}\nnot json\n",
            json!({"kind": "fetch", "outcome": "shared", "session": "s-1", "atMs": 2}),
            json!({"kind": "fetch", "outcome": "ran", "session": "s-10", "atMs": 3}),
        ),
    )
    .unwrap();
    let rows = ledger_rows(dir.path(), Some("s-1"));
    assert_eq!(rows.len(), 2, "{rows:?}");
    assert_eq!(ledger_rows(dir.path(), None).len(), 3);
}

#[test]
fn scan_caps_take_the_switch_then_the_setting_then_the_default() {
    assert_eq!(scan_slots_with(None, None, 16), 4);
    assert_eq!(scan_slots_with(None, None, 4), 2);
    assert_eq!(scan_slots_with(None, Some(6), 16), 6);
    assert_eq!(scan_slots_with(None, Some(0), 16), 4, "0 keeps the default");
    assert_eq!(scan_slots_with(Some("3"), Some(6), 16), 3);
    assert_eq!(scan_slots_with(Some("x"), Some(6), 16), 6);
    assert_eq!(scan_slots_with(Some("0"), None, 16), 1);
    assert_eq!(scan_cpu_with(None, None), 1800);
    assert_eq!(scan_cpu_with(None, Some(0)), 0, "0 is no limit");
    assert_eq!(scan_cpu_with(Some("60"), Some(0)), 60);
}

#[test]
fn a_run_records_its_cpu_when_known() {
    assert_eq!(
        with_cpu(json!({"k": 1}), Some(7))["cpuMs"].as_u64(),
        Some(7)
    );
    assert!(with_cpu(json!({"k": 1}), None).get("cpuMs").is_none());
    #[cfg(unix)]
    {
        let before = children_cpu_ms();
        assert!(before.is_some());
        let _ = std::process::Command::new("sh")
            .args(["-c", "i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done"])
            .status();
        assert!(cpu_since(before).is_some());
    }
}
