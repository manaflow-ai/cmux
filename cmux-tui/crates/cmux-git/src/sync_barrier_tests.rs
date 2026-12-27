use super::*;

/// A creation lease another holder keeps (a stuck producer) holds a probe only until the
/// caller's deadline, for all ancestors together, and the error says it decided nothing.
/// Before, each ancestor's wait took a fixed 30 s past any deadline.
#[test]
fn a_held_creation_lease_ends_the_probe_at_the_callers_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().canonicalize().unwrap().join("repo");
    // A description of its own, as another process has: flock excludes the probe's.
    let held = open(&creation_lock_path(&repo), true).unwrap();
    let _held = try_take(held, Kind::Exclusive).unwrap().expect("the lease is free");
    let started = Instant::now();
    let result = probe_within(&repo, started + Duration::from_millis(200));
    let took = started.elapsed();
    let Err(error) = result else { panic!("the held lease ends the probe") };
    assert!(lock_wait_elapsed(&error), "a wait that ran out, not a verdict: {error}");
    assert!(took < Duration::from_secs(2), "the probe took {took:?} past its 200 ms");
    let started = Instant::now();
    let error = wait_ready(&repo, Duration::from_millis(200)).unwrap_err();
    assert!(lock_wait_elapsed(&error));
    assert!(started.elapsed() < Duration::from_secs(2));
}

/// The window review F1 (cmux#38084, 8843ee22f76) found: the reader saw the marker locked,
/// then the producer failed and dropped both locks. The head lock is free now, but the
/// producer never marked its head, so the folder is not past its head.
#[test]
fn a_producer_that_failed_between_the_reads_is_never_past_its_head() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-unit-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    let sync = Sync::begin(&repo).unwrap();
    let marker = open(&marker(&repo).unwrap(), false).unwrap();
    let marker =
        try_take(marker, Kind::Shared).unwrap().expect_err("the reader sees the marker locked");
    drop(sync);
    assert!(matches!(syncing_state(&repo, marker).unwrap(), Syncing::Ended(_)));
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    let _ = std::fs::remove_dir_all(&dir);
}

/// Review F1 (cmux#38084, 9efddcbb52a): a producer from before head locks holds only the
/// marker. The head sidecar an earlier sync left is free, and that must not read as this
/// producer's head.
#[test]
fn an_older_producer_beside_a_left_head_sidecar_is_short_of_its_head() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-legacy-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    let mut sync = Sync::begin(&repo).unwrap();
    sync.head_ready();
    sync.complete().unwrap();
    assert!(head_marker(&repo).unwrap().exists() && owner_marker(&repo).unwrap().exists());
    let legacy = open(&marker(&repo).unwrap(), true).unwrap();
    let legacy = try_take(legacy, Kind::Exclusive).unwrap().expect("the marker is free");
    assert!(matches!(probe(&repo).unwrap(), Probe::Syncing));
    drop(legacy);
    assert!(matches!(probe(&repo).unwrap(), Probe::Ready(_)));
    let _ = std::fs::remove_dir_all(&dir);
}

/// A sync that ended frees its locks at once, also while a child forked meanwhile (any
/// thread of a process that runs git, as the seed job's does) still has copies of its
/// descriptors: a lock belongs to the open file description, which a close alone leaves
/// held until the child execs or exits. Before, the next reader saw the ended sync as still
/// running and the next sync was refused "repository is in use" (LOCK-AUDIT, c-conc's
/// symptom: a lock refused after a wait proved it free).
#[test]
fn an_ended_sync_frees_its_locks_while_a_forked_child_still_has_its_descriptors() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-forked-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    let mut sync = Sync::begin(&repo).unwrap();
    sync.head_ready();
    // SAFETY: the child calls only pause, which is async-signal-safe, until SIGKILL ends it.
    let child = unsafe { libc::fork() };
    assert!(child >= 0, "fork failed");
    if child == 0 {
        loop {
            // SAFETY: as above.
            unsafe { libc::pause() };
        }
    }
    sync.complete().unwrap();
    let ready = matches!(probe(&repo), Ok(Probe::Ready(_)));
    let again = Sync::begin(&repo).map(drop);
    let mut status = 0;
    // SAFETY: `child` is this test's own child and `status` outlives the call.
    unsafe {
        libc::kill(child, libc::SIGKILL);
        libc::waitpid(child, &mut status, 0);
    }
    let _ = std::fs::remove_dir_all(&dir);
    assert!(ready, "an ended sync read as running while a forked child kept its descriptors");
    again.expect("an ended sync's locks are free while a forked child keeps its descriptors");
}

/// What a ledger line holds: `**` everything, `a/**` a folder whole, `a/` (and `/` for the
/// root) a folder's own files only, and a plain line that one file.
#[test]
fn a_ledger_line_holds_its_file_its_folders_own_files_or_its_folder_whole() {
    let ledger = "/\na/\nb/**\nc/d.rs\n";
    for (path, is_dir, held) in [
        ("README.md", false, true),
        ("a/x.rs", false, true),
        ("a/sub/x.rs", false, false),
        ("a/sub", true, false),
        ("a", true, false),
        ("b", true, true),
        ("b/deep/x.rs", false, true),
        ("bb/x.rs", false, false),
        ("c/d.rs", false, true),
        ("c/e.rs", false, false),
        ("c/d.rs", true, false),
        ("", true, false),
    ] {
        assert_eq!(ledger_holds(ledger, path, is_dir), held, "{path} dir={is_dir}");
    }
    assert!(ledger_holds("**\n", "anything/at/all", true));
    assert!(!ledger_holds("", "a.rs", false));
}

/// A read-only tool runs on a filling checkout once the ledger holds its path, asks the
/// producer for one it does not hold, and a path not there yet (a folder still to come)
/// waits for a whole folder's line, not its parent's own files.
#[test]
fn a_reader_runs_on_what_the_ledger_holds_and_asks_for_the_rest() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-ledger-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    let mut sync = Sync::begin(&repo).unwrap();
    std::fs::create_dir_all(repo.join("a")).unwrap();
    std::fs::write(repo.join("a/x.rs"), "x").unwrap();
    sync.head_ready();
    sync.filled(&["a/"]).unwrap();
    let short = Duration::from_millis(50);
    wait_filled(&repo.join("a/x.rs"), short).expect("a filled file reads at once");
    let waited = wait_filled(&repo.join("a/sub"), short).unwrap_err();
    assert_eq!(waited.kind(), io::ErrorKind::TimedOut, "a folder still to come waits");
    assert_eq!(sync.wants(), vec![String::from("a/sub")], "the reader asked for it");
    assert!(sync.wants().is_empty(), "wants are emptied once read");
    sync.filled(&["a/sub/**"]).unwrap();
    wait_filled(&repo.join("a/sub"), short).expect("a whole folder's line holds it");
    let waited = wait_ready(&repo, short).unwrap_err();
    assert_eq!(waited.kind(), io::ErrorKind::TimedOut, "every other tool still waits");
    sync.complete().unwrap();
    wait_filled(&repo.join("elsewhere"), short).expect("a whole checkout holds everything");
    let mut again = Sync::begin(&repo).unwrap();
    again.head_ready();
    let waited = wait_filled(&repo.join("a/x.rs"), short).unwrap_err();
    assert_eq!(waited.kind(), io::ErrorKind::TimedOut, "a new sync starts an empty ledger");
    drop(again);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Leo, 2026-11-25 (#17): "what if the user deletes the folders that were on their source of
/// truth machines? ... say genshin. it can go partial and resume whenever." A copy whose source
/// went away past its head ends ready with a note of why, so tools run on what landed; one
/// short of its head may not; the sync that completes it later takes the note away.
#[test]
fn a_partial_sync_reads_ready_with_its_note_until_a_whole_sync_completes_it() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-partial-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    // Short of its head: refused, and dropping it leaves the folder failed as before.
    let early = Sync::begin(&repo).unwrap();
    assert!(early.complete_partial("source_missing").is_err());
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert_eq!(partial(&repo), None);

    let mut sync = Sync::begin(&repo).unwrap();
    sync.head_ready();
    sync.complete_partial("source_missing").unwrap();
    assert!(matches!(probe(&repo).unwrap(), Probe::Ready(_)));
    wait_ready(&repo, Duration::from_secs(1)).unwrap();
    assert_eq!(partial(&repo).as_deref(), Some("source_missing"));

    // The resume: a whole sync of the same folder.
    let mut again = Sync::begin(&repo).unwrap();
    again.head_ready();
    again.complete().unwrap();
    assert!(matches!(probe(&repo).unwrap(), Probe::Ready(_)));
    assert_eq!(partial(&repo), None);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A head sync whose process died before its extend (a Cloud machine paused, its daemon
/// restarted) left the marker at `0`: every turn in that chat was refused "repository sync did
/// not complete" for good. Mounted whole again, the folder is marked ready; a live producer's
/// sync, a ready marker and a folder with no sync are left alone.
#[test]
fn an_ended_head_sync_is_marked_ready_by_the_whole_remount() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().canonicalize().unwrap().join("repo");

    // No sync ever ran: nothing is made beside the folder.
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Nothing);
    assert!(!marker(&repo).unwrap().exists());

    // A head sync that ended before its extend.
    let mut sync = Sync::begin(&repo).unwrap();
    sync.head_ready();
    drop(sync);
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Marked);
    assert!(matches!(probe(&repo).unwrap(), Probe::Ready(_)));
    // Ready already: nothing to do.
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Nothing);

    // A live producer keeps its sync.
    // A live producer (an old daemon still draining in a handover) keeps its sync, and once it
    // ends short of ready the whole remount's next ask marks the folder.
    let live = Sync::begin(&repo).unwrap();
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Held);
    assert!(matches!(probe(&repo).unwrap(), Probe::Syncing));
    drop(live);
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Marked);
}

/// A Cloud chat on a folder of the person's Mac, after the machine paused: the daemon that held
/// its head sync restarted at the resume before the Mac's whole listing, and every turn was
/// refused "retry syncing the repository" (9 of 15 machines, 2026-12-03). A projected sync that
/// ended short of ready says it is the Mac's to mount again; a failed git seed, a live sync and a
/// ready folder do not, and the whole remount clears it.
#[test]
fn a_projected_head_that_ended_before_its_extend_waits_for_the_mac_not_a_retry() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().canonicalize().unwrap().join("repo");
    let inside = repo.join("src/main.rs");

    // No sync: nothing to wait for.
    assert!(!ended_projection(&repo));

    // A failed git seed (no projection): refused as before.
    drop(Sync::begin(&repo).unwrap());
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert!(!ended_projection(&repo));

    // A projected head, live: still syncing, not ended.
    let mut sync = Sync::begin(&repo).unwrap();
    sync.projected().unwrap();
    sync.head_ready();
    assert!(!ended_projection(&repo));
    // Its daemon ends before the extend: the folder and a path inside it wait for the Mac.
    drop(sync);
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert!(ended_projection(&repo));
    assert!(ended_projection(&inside));

    // The Mac's whole remount marks it ready: nothing ended any more.
    assert_eq!(reopen_ended(&repo).unwrap(), Reopen::Marked);
    assert!(matches!(probe(&repo).unwrap(), Probe::Ready(_)));
    assert!(!ended_projection(&repo));

    // A git seed after it starts with no projection note left over.
    drop(Sync::begin(&repo).unwrap());
    assert!(matches!(probe(&repo).unwrap(), Probe::Incomplete));
    assert!(!ended_projection(&repo));
}

/// A probe leases every folder of a path, and the path itself unless it is a regular file: no
/// producer begins at a file. Each tool call's probe made one lease file per file it named.
#[test]
fn a_probe_leases_no_file_only_its_folders() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let full = root.join("full");
    std::fs::create_dir(&full).unwrap();
    let file = full.join("lib.rs");
    std::fs::write(&file, "fn main() {}").unwrap();
    let absent = full.join("new.rs");
    let lease = |path: &Path| creation_lock_path(path);
    for path in [&full, &file, &absent] {
        let _ = std::fs::remove_file(lease(path));
    }
    for path in [&file, &absent] {
        assert!(matches!(probe(path).unwrap(), Probe::Ready(_)));
    }
    assert!(!lease(&file).exists(), "a regular file gets no lease");
    assert!(lease(&full).exists(), "its folder is leased: a sync may begin on a folder with files");
    assert!(lease(&absent).exists(), "a path not there yet is leased: a producer may begin there");
    for path in [&full, &absent] {
        let _ = std::fs::remove_file(lease(path));
    }
}

/// RFD 0206: a path below a partial folder finds it and its note; a count in the note reads as
/// "N files missing", none leaves the count out.
#[test]
fn a_path_below_a_partial_folder_finds_its_note() {
    let dir = std::env::temp_dir().join(format!("cmux-sync-partial-within-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.canonicalize().unwrap().join("repo");
    assert_eq!(partial_within(&repo.join("a/b.rs")), None, "no sync: nothing");
    let mut sync = Sync::begin(&repo).unwrap();
    sync.head_ready();
    sync.complete_partial("source_missing").unwrap();
    let (folder, note) = partial_within(&repo.join("a/b.rs")).unwrap();
    assert_eq!((folder.as_path(), note.as_str()), (repo.as_path(), "source_missing"));
    assert!(!crate::native_hook::partial_line(&folder, &note).contains("missing;"));
    assert!(
        crate::native_hook::partial_line(&folder, "source_missing 12")
            .starts_with("this folder is partial: its source was deleted; 12 files missing (")
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Non-retaining pre-tool waits (`wait_ready`, `wait_filled`, `wait_filled_shallow`) and
/// `observe` must not leak `/tmp/cmux-repo-sync-*.lock` files for unsynced folders or
/// non-existent paths, while still honoring an existing held creation lease and active syncs.
#[test]
fn non_retaining_waits_and_observe_do_not_leak_creation_lock_files() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nested = root.join("worktree/crates/acpmux/src");
    std::fs::create_dir_all(&nested).unwrap();
    let absent = nested.join("brand_new_file.rs");

    let locks: Vec<PathBuf> = [
        root.join("worktree"),
        root.join("worktree/crates"),
        root.join("worktree/crates/acpmux"),
        nested.clone(),
        absent.clone(),
    ]
    .iter()
    .map(|p| creation_lock_path(p))
    .collect();
    for lock in &locks {
        let _ = std::fs::remove_file(lock);
    }

    wait_ready(&absent, Duration::from_secs(1)).unwrap();
    wait_filled(&absent, Duration::from_secs(1)).unwrap();
    wait_filled_shallow(&nested, Duration::from_secs(1)).unwrap();
    assert_eq!(observe(&absent).unwrap(), BarrierState::Ready);

    for lock in &locks {
        assert!(!lock.exists(), "non-retaining wait/observe must not create {}", lock.display());
    }

    // An active Sync::begin is still caught immediately by observe and waited on by wait_ready.
    let repo = root.join("synced-repo");
    let sync = Sync::begin(&repo).unwrap();
    assert_eq!(observe(&repo.join("src/lib.rs")).unwrap(), BarrierState::Syncing);
    let err = wait_ready(&repo.join("src/lib.rs"), Duration::from_millis(40)).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::TimedOut);
    sync.complete().unwrap();
    assert_eq!(observe(&repo.join("src/lib.rs")).unwrap(), BarrierState::Ready);
    wait_ready(&repo.join("src/lib.rs"), Duration::from_secs(1)).unwrap();

    // An existing held creation lease is still honored up to deadline.
    let held_repo = root.join("held-repo");
    let held_path = creation_lock_path(&held_repo);
    let held = open(&held_path, true).unwrap();
    let _guard = try_take(held, Kind::Exclusive).unwrap().expect("free");
    let err = wait_ready(&held_repo, Duration::from_millis(80)).unwrap_err();
    assert!(lock_wait_elapsed(&err), "expected LockWaitElapsed, got {err}");
    drop(_guard);
    let _ = std::fs::remove_file(&held_path);
    let _ = std::fs::remove_file(creation_lock_path(&repo));
}

#[test]
#[ignore = "micro-benchmark: wait_ready vs leasing probe across 200 unique paths"]
fn bench_wait_ready_vs_leasing_probe_creation_locks() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut paths = Vec::with_capacity(200);
    for i in 0..200 {
        let p = root.join(format!("tree-{i}/a/b"));
        std::fs::create_dir_all(&p).unwrap();
        paths.push(p.join("new.rs"));
    }
    let count_locks = |paths: &[PathBuf]| -> usize {
        let mut seen = std::collections::HashSet::new();
        for p in paths {
            for anc in p.ancestors().take(4) {
                let l = creation_lock_path(anc);
                if l.exists() {
                    seen.insert(l);
                }
            }
        }
        seen.len()
    };

    let t0 = Instant::now();
    for p in &paths {
        wait_ready(p, Duration::from_secs(1)).unwrap();
    }
    let wait_us = t0.elapsed().as_micros();
    let wait_locks = count_locks(&paths);

    let t1 = Instant::now();
    for p in &paths {
        assert!(matches!(probe(p).unwrap(), Probe::Ready(_)));
    }
    let probe_us = t1.elapsed().as_micros();
    let probe_locks = count_locks(&paths);

    // Clean up temporary lock files created by the leasing probe baseline.
    for p in &paths {
        for anc in p.ancestors().take(4) {
            let _ = std::fs::remove_file(creation_lock_path(anc));
        }
    }
    eprintln!(
        "BENCH sync_barrier n=200: leasing_probe={probe_us}us ({probe_locks} /tmp locks) vs wait_ready={wait_us}us ({wait_locks} /tmp locks) speedup={:.2}x",
        probe_us as f64 / wait_us.max(1) as f64
    );
    assert_eq!(wait_locks, 0);
    assert!(probe_locks >= 600);
}
