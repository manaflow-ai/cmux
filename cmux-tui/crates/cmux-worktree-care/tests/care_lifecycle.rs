//! A worktree's whole life in real repositories: read, decided, archived,
//! removed and put back, with nothing lost.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};

use cmux_worktree_care::inventory::{self, Facts, FinishedMemo, Guarded, Repo};
use cmux_worktree_care::pass::{self, Options};
use cmux_worktree_care::policy::{Action, Pressure, Settings};
use cmux_worktree_care::procs::{Open, Uses};
use cmux_worktree_care::restore::restore;
use cmux_worktree_care::store::Manifest;
use cmux_worktree_care::{Store, archive};

/// Nothing registered as working anywhere.
fn nothing() -> Arc<Uses> {
    Arc::new(|| Ok(Vec::new()))
}

fn closed() -> Arc<Open> {
    Arc::new(|_| Ok(None))
}

/// No folder is privacy-protected.
fn unguarded() -> Arc<Guarded> {
    Arc::new(|_| false)
}

/// The folders under `dir` stand in for the Desktop: privacy-protected.
fn guarded_under(dir: &Path) -> Arc<Guarded> {
    let dir = dir.to_path_buf();
    Arc::new(move |path: &Path| path.starts_with(&dir))
}

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "care-lifecycle-{name}-{}-{}",
        std::process::id(),
        inventory::now_ms()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .args(["-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"])
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

/// A main checkout pushed to a bare origin, with `.gitignore` naming build
/// output and a secrets file.
fn repository(name: &str) -> (PathBuf, PathBuf) {
    let base = scratch(name);
    let origin = base.join("origin.git");
    git(&base, &["init", "-q", "--bare", origin.to_str().unwrap()]);
    let main = base.join("main");
    git(&base, &["clone", "-q", origin.to_str().unwrap(), "main"]);
    write(&main.join(".gitignore"), "node_modules/\n.env\n");
    write(&main.join("src/lib.txt"), "one\n");
    write(&main.join("README"), "readme\n");
    write(&main.join("package.json"), "{}\n");
    git(&main, &["add", "."]);
    git(&main, &["commit", "-qm", "first"]);
    git(&main, &["push", "-q", "origin", "HEAD:main"]);
    git(&main, &["remote", "set-head", "origin", "main"]);
    (base, main)
}

/// This test process's finished answers, shared by its scans as the
/// library's own memo is. Their merge-tree lock is in this process's own
/// folder: with the library's in-memory memo it is the host-wide lock in
/// `Store::default_dir()`, and while another test's merge-tree or the
/// person's cleanup daemon held it, a squash check was "busy, unknown" and a
/// finished branch read as unfinished.
static FINISHED: LazyLock<Arc<FinishedMemo>> =
    LazyLock::new(|| Arc::new(FinishedMemo::load(scratch("finished").join("finished.json"))));

/// The library runs one merge-tree at a time in a process and answers
/// "busy, unknown" (never a remembered "no") when another is running. The
/// tests of this file are threads of one process and most of them scan,
/// archive or run a pass, each of which can run a merge-tree: a test that
/// asserts a squash answer lost the slot to a sibling's merge-tree and read
/// `None`. Every test holds this for its whole body, so no two of them
/// scan at once. A test that failed while holding it poisons it; the next
/// test takes it anyway, as nothing it guards can be left half done.
static MERGE_TREE_SLOT: Mutex<()> = Mutex::new(());

fn merge_tree_slot() -> MutexGuard<'static, ()> {
    MERGE_TREE_SLOT.lock().unwrap_or_else(PoisonError::into_inner)
}

fn scan(main: &Path) -> Repo {
    let common =
        PathBuf::from(git(main, &["rev-parse", "--path-format=absolute", "--git-common-dir"]));
    inventory::scan_with_memo(&common, &[], Arc::clone(&FINISHED)).unwrap()
}

fn facts_of<'a>(repo: &'a Repo, path: &Path) -> (&'a inventory::Worktree, &'a Facts) {
    let worktree = repo.worktrees.iter().find(|w| w.path == path).expect("listed");
    (worktree, worktree.facts.as_ref().expect("readable"))
}

#[test]
fn care_unpushed_and_uncommitted_work_survives_reclaim_and_restore() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("archive");
    let wt = base.join("wt-a");
    git(&main, &["worktree", "add", "-q", "-b", "feat/a", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "two\n");
    git(&wt, &["commit", "-qam", "local only"]);
    write(&wt.join("src/lib.txt"), "three\n");
    write(&wt.join("README"), "staged\n");
    git(&wt, &["add", "README"]);
    std::fs::remove_file(wt.join("src/lib.txt")).unwrap();
    write(&wt.join("notes/todo.md"), "untracked\n");
    write(&wt.join(".env"), "SECRET=1\n");
    write(&wt.join("node_modules/pkg/index.js"), "x");
    let head = git(&wt, &["rev-parse", "HEAD"]);
    let status_before = git(&wt, &["status", "--porcelain"]);

    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    assert_eq!(worktree.branch.as_deref(), Some("feat/a"));
    assert_eq!(facts.unpushed, 1);
    assert_eq!(facts.changed, 2);
    assert_eq!(facts.untracked, vec!["notes/todo.md".to_string()]);
    assert_eq!(facts.build_output, vec!["node_modules/".to_string()]);
    assert_eq!(facts.ignored_data, vec![".env".to_string()]);
    assert!(facts.unarchivable.is_none(), "{:?}", facts.unarchivable);
    assert!(!facts.is_clean_and_pushed());

    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    assert!(!wt.exists(), "the folder is gone");
    let reference = manifest.archive_ref.clone().unwrap();
    assert_eq!(git(&main, &["rev-parse", &reference]), manifest.archive_commit.clone().unwrap());
    assert!(manifest.bundle.as_ref().is_some_and(|b| b.exists()));
    assert_eq!(git(&main, &["rev-parse", "feat/a"]), head, "the branch stays");

    let restored = restore(&store, &store.find("feat/a").unwrap(), None).unwrap();
    assert!(restored.archive && restored.notes.is_empty(), "{:?}", restored.notes);
    assert_eq!(restored.branch.as_deref(), Some("feat/a"));
    assert_eq!(git(&wt, &["rev-parse", "HEAD"]), head);
    assert_eq!(git(&wt, &["status", "--porcelain"]), status_before);
    assert_eq!(std::fs::read_to_string(wt.join(".env")).unwrap(), "SECRET=1\n");
    assert_eq!(std::fs::read_to_string(wt.join("notes/todo.md")).unwrap(), "untracked\n");
    assert!(!wt.join("node_modules").exists(), "build output is not archived");
    assert!(store.find("feat/a").is_none(), "the manifest is marked restored");
}

#[test]
fn care_a_restore_takes_the_archive_from_its_bundle_when_the_ref_is_gone() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("bundle");
    let wt = base.join("wt-b");
    git(&main, &["worktree", "add", "-q", "-b", "feat/b", wt.to_str().unwrap()]);
    write(&wt.join("new.txt"), "only here\n");
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    let reference = manifest.archive_ref.clone().unwrap();
    git(&main, &["update-ref", "-d", &reference]);
    git(&main, &["reflog", "expire", "--expire=now", "--all"]);
    git(&main, &["gc", "-q", "--prune=now"]);

    restore(&store, &manifest, None).unwrap();
    assert_eq!(std::fs::read_to_string(wt.join("new.txt")).unwrap(), "only here\n");
}

#[test]
fn care_a_pushed_clean_worktree_goes_without_an_archive() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("pushed");
    let wt = base.join("wt-c");
    git(&main, &["worktree", "add", "-q", "-b", "feat/c", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "pushed\n");
    git(&wt, &["commit", "-qam", "c"]);
    git(&wt, &["push", "-q", "origin", "feat/c"]);
    write(&wt.join("node_modules/x"), "build");
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    assert!(facts.is_clean_and_pushed());
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Reclaim,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    assert!(manifest.archive_ref.is_none() && !wt.exists());
    restore(&store, &manifest, None).unwrap();
    assert_eq!(std::fs::read_to_string(wt.join("src/lib.txt")).unwrap(), "pushed\n");
}

#[test]
fn care_a_worktree_a_program_has_open_stays() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("held");
    let wt = base.join("wt-h");
    git(&main, &["worktree", "add", "-q", "-b", "feat/h", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "pushed\n");
    git(&wt, &["commit", "-qam", "h"]);
    git(&wt, &["push", "-q", "origin", "feat/h"]);
    write(&wt.join("notes.txt"), "not pushed\n");
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    let store = Store::open(base.join("store")).unwrap();
    let held: Arc<Open> = Arc::new(|_| Ok(Some(4242)));
    let error = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*held,
    )
    .unwrap_err();
    assert!(error.contains("4242"), "{error}");
    let failing: Arc<Open> = Arc::new(|_| Err("lsof: timed out".into()));
    let error = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*failing,
    )
    .unwrap_err();
    assert!(error.contains("could not check"), "{error}");
    // The folder, its work and no archive: both checks left it as it was.
    assert_eq!(std::fs::read_to_string(wt.join("notes.txt")).unwrap(), "not pushed\n");
    assert!(store.list().is_empty());
    assert_eq!(git(&main, &["for-each-ref", "refs/cmux/archive"]).trim(), "");
}

#[test]
fn care_a_squash_merged_branch_is_finished() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("squash");
    let wt = base.join("wt-d");
    git(&main, &["worktree", "add", "-q", "-b", "feat/d", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "feature\n");
    git(&wt, &["commit", "-qam", "d1"]);
    write(&wt.join("extra.txt"), "more\n");
    git(&wt, &["add", "extra.txt"]);
    git(&wt, &["commit", "-qm", "d2"]);
    // The PR lands as one squashed commit on main, and main moves on.
    git(&main, &["merge", "-q", "--squash", "feat/d"]);
    git(&main, &["commit", "-qm", "squash d"]);
    write(&main.join("README"), "later\n");
    git(&main, &["commit", "-qam", "later"]);
    git(&main, &["push", "-q", "origin", "HEAD:main"]);
    git(&main, &["fetch", "-q", "origin"]);
    let repo = scan(&main);
    let (_, facts) = facts_of(&repo, &wt);
    assert_eq!(facts.unpushed, 2);
    assert!(
        facts.finished.as_deref().is_some_and(|f| f.contains("origin/main")),
        "{:?}",
        facts.finished
    );
}

/// Loose objects in the repository's object folder.
fn loose_objects(main: &Path) -> String {
    git(main, &["count-objects", "-v"])
        .lines()
        .find(|line| line.starts_with("count:"))
        .unwrap_or_default()
        .to_string()
}

#[test]
fn care_a_scan_writes_no_object_into_the_repository() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("no-objects");
    let wt = base.join("wt-e");
    git(&main, &["worktree", "add", "-q", "-b", "feat/e", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "feature\n");
    git(&wt, &["commit", "-qam", "e1"]);
    // main moves on elsewhere: merging feat/e into it makes trees neither has.
    write(&main.join("docs/later.txt"), "later\n");
    git(&main, &["add", "."]);
    git(&main, &["commit", "-qm", "later"]);
    git(&main, &["push", "-q", "origin", "HEAD:main"]);
    git(&main, &["fetch", "-q", "origin"]);
    git(&main, &["repack", "-qad"]);
    let before = loose_objects(&main);
    for _ in 0..2 {
        // The second scan answers from what the first found.
        let repo = scan(&main);
        let (_, facts) = facts_of(&repo, &wt);
        assert_eq!(facts.finished, None, "the work is not on main");
    }
    assert_eq!(loose_objects(&main), before, "merge-tree's trees went to a scratch folder");
}

#[test]
fn care_a_nested_repository_is_never_archived() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("nested");
    let wt = base.join("wt-e");
    git(&main, &["worktree", "add", "-q", "-b", "feat/e", wt.to_str().unwrap()]);
    git(&wt, &["init", "-q", "vendor/inner"]);
    write(&wt.join("vendor/inner/file"), "inner work\n");
    let repo = scan(&main);
    let (_, facts) = facts_of(&repo, &wt);
    assert!(
        facts.unarchivable.as_deref().is_some_and(|w| w.contains("nested repository")),
        "{facts:?}"
    );
}

#[test]
fn care_a_sparse_worktree_comes_back_sparse() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("sparse");
    let wt = base.join("wt-f");
    git(&main, &["worktree", "add", "-q", "-b", "feat/f", wt.to_str().unwrap()]);
    git(&wt, &["sparse-checkout", "set", "src"]);
    write(&wt.join("src/new.txt"), "n\n");
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    assert!(facts.sparse.as_ref().is_some_and(|s| s.cone));
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    restore(&store, &manifest, None).unwrap();
    assert_eq!(git(&wt, &["sparse-checkout", "list"]), "src");
    assert_eq!(git(&wt, &["status", "--porcelain"]), "?? src/new.txt");
}

#[test]
fn care_a_pass_reclaims_idle_work_and_keeps_an_open_session_s() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("pass");
    let idle = base.join("wt-idle");
    let open = base.join("wt-open");
    git(&main, &["worktree", "add", "-q", "-b", "feat/idle", idle.to_str().unwrap()]);
    git(&main, &["worktree", "add", "-q", "-b", "feat/open", open.to_str().unwrap()]);
    write(&idle.join("wip.txt"), "wip\n");
    let zero = [0, 0, 0];
    let options = Options {
        roots: vec![base.clone()],
        sessions: vec![cmux_worktree_care::policy::Session {
            name: "lane".into(),
            cwd: open.clone(),
            open: true,
            archived_checkout: None,
            updated_ms: 0,
            ids: Vec::new(),
        }],
        settings: Settings {
            recent_hours: zero,
            idle_pushed_hours: zero,
            idle_unpushed_hours: zero,
            trim_hours: zero,
            ..Settings::default()
        },
        uses: nothing(),
        open: closed(),
        guarded: unguarded(),
        made: None,
        apply: true,
        pressure: Some(Pressure::Critical),
        only: Vec::new(),
        measure: true,
    };
    let store = Store::open(base.join("store")).unwrap();
    let report = pass::run(&options, &store).unwrap();
    let action = |path: &Path| report.items.iter().find(|i| i.path == path).unwrap().verdict.action;
    assert_eq!(action(&idle), Action::Archive);
    assert_eq!(action(&open), Action::Keep);
    assert!(!idle.exists() && open.exists());
    assert!(store.find("feat/idle").is_some());
    assert!(report.reclaimable > 0, "the idle worktree was measured before it went");
}

#[test]
fn care_a_restore_over_a_branch_that_moved_on_detaches_at_the_archive() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("moved");
    let wt = base.join("wt-g");
    git(&main, &["worktree", "add", "-q", "-b", "feat/g", wt.to_str().unwrap()]);
    write(&wt.join("wip.txt"), "wip\n");
    let head = git(&wt, &["rev-parse", "HEAD"]);
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    // Someone commits on the branch while the worktree is archived.
    git(&main, &["branch", "-f", "feat/g", "main"]);
    git(&main, &["switch", "-q", "feat/g"]);
    write(&main.join("later.txt"), "later\n");
    git(&main, &["add", "later.txt"]);
    git(&main, &["commit", "-qm", "later"]);
    git(&main, &["switch", "-q", "main"]);
    let tip = git(&main, &["rev-parse", "feat/g"]);

    let restored = restore(&store, &manifest, None).unwrap();
    assert_eq!(restored.branch, None, "{:?}", restored.notes);
    assert!(restored.notes.iter().any(|n| n.contains("moved")), "{:?}", restored.notes);
    assert_eq!(git(&wt, &["rev-parse", "HEAD"]), head);
    assert_eq!(git(&wt, &["status", "--porcelain"]), "?? wip.txt");
    assert_eq!(git(&main, &["rev-parse", "feat/g"]), tip, "the branch is untouched");
}

#[test]
fn care_a_restore_that_cannot_find_its_archive_adds_nothing() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("lost");
    let wt = base.join("wt-h");
    git(&main, &["worktree", "add", "-q", "-b", "feat/h", wt.to_str().unwrap()]);
    write(&wt.join("wip.txt"), "wip\n");
    let repo = scan(&main);
    let (worktree, facts) = facts_of(&repo, &wt);
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archive::reclaim(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &*nothing(),
        &*closed(),
    )
    .unwrap();
    git(&main, &["update-ref", "-d", manifest.archive_ref.as_deref().unwrap()]);
    git(&main, &["reflog", "expire", "--expire=now", "--all"]);
    git(&main, &["gc", "-q", "--prune=now"]);
    std::fs::remove_file(manifest.bundle.as_ref().unwrap()).unwrap();

    assert!(restore(&store, &manifest, None).is_err());
    assert!(!wt.exists(), "no half-restored folder");
    assert!(!git(&main, &["worktree", "list"]).contains("wt-h"));
    assert!(store.find("feat/h").is_some(), "still there to try again");
}

#[test]
fn care_a_file_marked_assume_unchanged_keeps_its_worktree() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("assume");
    let wt = base.join("wt-i");
    git(&main, &["worktree", "add", "-q", "-b", "feat/i", wt.to_str().unwrap()]);
    git(&wt, &["update-index", "--assume-unchanged", "README"]);
    write(&wt.join("README"), "hidden edit\n");
    let repo = scan(&main);
    let (_, facts) = facts_of(&repo, &wt);
    assert!(facts.unarchivable.is_some(), "{facts:?}");
}

const DAY_MS: u64 = 24 * 60 * 60 * 1000;

/// Archives a new worktree of `main` after `change`, its manifest dated 15 days back.
fn archived_15_days_ago(
    store: &Store,
    main: &Path,
    branch: Option<&str>,
    name: &str,
    change: impl FnOnce(&Path),
) -> Manifest {
    let wt = main.parent().unwrap().join(name);
    match branch {
        Some(branch) => git(main, &["worktree", "add", "-q", "-b", branch, wt.to_str().unwrap()]),
        None => git(main, &["worktree", "add", "-q", "--detach", wt.to_str().unwrap()]),
    };
    change(&wt);
    let repo = scan(main);
    let (worktree, facts) = facts_of(&repo, &wt);
    let action = if facts.is_clean_and_pushed() { Action::Reclaim } else { Action::Archive };
    let mut manifest =
        archive::reclaim(&repo, worktree, facts, action, "test", store, &*nothing(), &*closed())
            .unwrap();
    assert!(!wt.exists());
    manifest.created_ms -= 15 * DAY_MS;
    store.save(&manifest).unwrap();
    manifest
}

/// A whole acting pass over `base`.
fn whole_pass(base: &Path, store: &Store, guarded: Arc<Guarded>) -> pass::Report {
    let options = Options {
        roots: vec![base.to_path_buf()],
        sessions: Vec::new(),
        settings: Settings::default(),
        uses: nothing(),
        open: closed(),
        guarded,
        made: None,
        apply: true,
        pressure: Some(Pressure::Critical),
        only: Vec::new(),
        measure: false,
    };
    pass::run(&options, store).unwrap()
}

#[test]
fn care_an_old_archive_with_the_only_copy_of_something_stays() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("only-copy");
    let store = Store::open(base.join("store")).unwrap();
    let old = |branch, name: &str, change: &dyn Fn(&Path)| {
        archived_15_days_ago(&store, &main, branch, name, change)
    };
    let commit = |wt: &Path| {
        write(&wt.join("src/lib.txt"), &format!("{}\n", wt.display()));
        git(wt, &["commit", "-qam", "local only"]);
    };
    let changed = old(Some("feat/changed"), "wt-changed", &|wt| write(&wt.join("README"), "x\n"));
    // Staged, then undone in the folder: only the index has it.
    let staged = old(Some("feat/staged"), "wt-staged", &|wt| {
        write(&wt.join("README"), "staged\n");
        git(wt, &["add", "README"]);
        write(&wt.join("README"), "readme\n");
    });
    let untracked = old(Some("feat/new"), "wt-new", &|wt| write(&wt.join("notes.md"), "mine\n"));
    let ignored = old(Some("feat/env"), "wt-env", &|wt| write(&wt.join(".env"), "SECRET=1\n"));
    let detached = old(None, "wt-detached", &commit);
    let unbranched = old(Some("feat/deleted"), "wt-deleted", &commit);
    git(&main, &["branch", "-q", "-D", "feat/deleted"]);
    // A manifest that cannot be read: its bundle and ref are all there is.
    let unreadable = old(Some("feat/broken"), "wt-broken", &|wt| write(&wt.join("a.md"), "a\n"));
    std::fs::write(store.manifest_path(&unreadable.id), "{\"id\": 1").unwrap();
    // One from before a field was recorded: its ref says there is more.
    let mut partial = old(Some("feat/partial"), "wt-partial", &|wt| write(&wt.join("b.md"), "b\n"));
    (partial.archive_commit, partial.archive_ref) = (None, None);
    let bundle = partial.bundle.take().unwrap();
    std::fs::remove_file(bundle).unwrap();
    store.save(&partial).unwrap();
    // All in git without the archive.
    let branched = old(Some("feat/branched"), "wt-branched", &commit);
    assert!(branched.archive_ref.is_some());
    let pushed = old(Some("feat/pushed"), "wt-pushed", &|_| {});
    assert!(pushed.archive_ref.is_none());

    let mut expired = whole_pass(&base, &store, unguarded()).expired;
    expired.sort();
    let mut gone = vec![branched.id.clone(), pushed.id];
    gone.sort();
    assert_eq!(expired, gone);
    assert!(!branched.bundle.as_ref().unwrap().exists());
    assert!(git(&main, &["log", "-1", "--format=%s", "feat/branched"]).contains("local only"));
    assert!(whole_pass(&base, &store, unguarded()).expired.is_empty(), "nothing more goes later");

    let refs = git(&main, &["for-each-ref", "--format=%(refname)", "refs/cmux/archive"]);
    for kept in [&changed, &staged, &untracked, &ignored, &detached, &unbranched, &unreadable] {
        assert!(kept.bundle.as_ref().unwrap().exists(), "{}", kept.path.display());
        assert!(refs.contains(kept.archive_ref.as_deref().unwrap()), "{}", kept.path.display());
    }
    assert!(refs.contains(&partial.id) && store.manifest_path(&partial.id).exists());
    for kept in [&changed, &staged, &untracked, &ignored, &detached, &unbranched] {
        restore(&store, &store.load(&kept.id).unwrap(), None).unwrap();
    }
    assert_eq!(std::fs::read_to_string(changed.path.join("README")).unwrap(), "x\n");
    assert_eq!(git(&staged.path, &["show", ":README"]), "staged");
    assert_eq!(std::fs::read_to_string(untracked.path.join("notes.md")).unwrap(), "mine\n");
    assert_eq!(std::fs::read_to_string(ignored.path.join(".env")).unwrap(), "SECRET=1\n");
    assert_eq!(git(&detached.path, &["log", "-1", "--format=%s"]), "local only");
    assert_eq!(git(&unbranched.path, &["log", "-1", "--format=%s"]), "local only");
}

#[test]
fn care_an_old_archive_stays_while_its_repository_cannot_be_asked() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("unasked");
    let store = Store::open(base.join("store")).unwrap();
    let archived = archived_15_days_ago(&store, &main, Some("feat/m"), "wt-m", |wt| {
        write(&wt.join("src/lib.txt"), "m\n");
        git(wt, &["commit", "-qam", "m"]);
    });
    let bundle = archived.bundle.clone().unwrap();
    // The repository is away (an unmounted volume, a moved folder).
    let away = base.join("away");
    std::fs::rename(&main, &away).unwrap();
    assert!(whole_pass(&base, &store, unguarded()).expired.is_empty());
    assert!(bundle.exists() && store.load(&archived.id).is_ok());
    std::fs::rename(&away, &main).unwrap();
    // A privacy-protected one is not asked at all.
    assert!(whole_pass(&base, &store, guarded_under(&main)).expired.is_empty());
    assert!(bundle.exists());
    // Asked at last: the branch has the commit.
    assert_eq!(whole_pass(&base, &store, unguarded()).expired, vec![archived.id]);
    assert!(!bundle.exists());
}

#[test]
fn care_an_archive_git_has_everything_of_goes_after_its_keep_time() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("expire");
    let store = Store::open(base.join("store")).unwrap();
    let manifest = archived_15_days_ago(&store, &main, Some("feat/j"), "wt-j", |wt| {
        write(&wt.join("src/lib.txt"), "j\n");
        git(wt, &["commit", "-qam", "j"]);
    });
    let expire = |days: u64| {
        archive::expire(&store, manifest.created_ms + days * DAY_MS, 14 * DAY_MS, &|_| false)
    };
    assert!(expire(1).unwrap().is_empty());
    assert_eq!(expire(15).unwrap(), vec![manifest.id.clone()]);
    assert!(store.list().is_empty());
    assert!(!manifest.bundle.as_ref().unwrap().exists());
    assert!(git(&main, &["for-each-ref", "refs/cmux/archive"]).is_empty());
}

#[test]
fn care_a_worktree_whose_folder_is_missing_keeps_its_git_state() {
    let _slot = merge_tree_slot();
    // An unmounted volume, or a folder moved with mv: its HEAD, index and
    // reflog stay until git gc's own 3 months.
    let (base, main) = repository("missing");
    let wt = base.join("wt-k");
    git(&main, &["worktree", "add", "-q", "--detach", wt.to_str().unwrap()]);
    write(&wt.join("README"), "local\n");
    git(&wt, &["commit", "-qam", "detached, local only"]);
    let moved = base.join("moved-k");
    std::fs::rename(&wt, &moved).unwrap();
    let options = Options {
        roots: vec![base.clone()],
        sessions: Vec::new(),
        settings: Settings::default(),
        uses: nothing(),
        open: closed(),
        guarded: unguarded(),
        made: None,
        apply: true,
        pressure: Some(Pressure::Critical),
        only: Vec::new(),
        measure: false,
    };
    let store = Store::open(base.join("store")).unwrap();
    pass::run(&options, &store).unwrap();
    std::fs::rename(&moved, &wt).unwrap();
    assert!(git(&wt, &["log", "-1", "--format=%s"]).contains("detached, local only"));
}

#[test]
fn care_a_claude_session_registered_in_a_worktree_keeps_it() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("claude");
    let wt = base.join("wt-l");
    git(&main, &["worktree", "add", "-q", "-b", "feat/l", wt.to_str().unwrap()]);
    write(&wt.join("wip.txt"), "wip\n");
    // Claude Code's own registry, as a terminal agent outside acpmux leaves it.
    let claude = base.join("claude-home");
    std::fs::create_dir_all(claude.join("sessions")).unwrap();
    let cwd = wt.join("src");
    std::fs::write(
        claude.join("sessions/1.json"),
        format!(r#"{{"pid":{},"cwd":{:?}}}"#, std::process::id(), cwd.to_str().unwrap()),
    )
    .unwrap();
    let zero = [0, 0, 0];
    let registry = claude;
    let options = Options {
        roots: vec![base.clone()],
        sessions: Vec::new(),
        uses: Arc::new(move || {
            // This test process stands in for the session's: `inside` skips
            // its own pid, so the record names its parent.
            cmux_worktree_care::procs::claude_sessions(std::slice::from_ref(&registry)).map(
                |found| {
                    found
                        .into_iter()
                        .map(|p| cmux_worktree_care::procs::Process { pid: p.pid + 1_000_000, ..p })
                        .collect()
                },
            )
        }),
        open: closed(),
        guarded: unguarded(),
        made: None,
        settings: Settings {
            recent_hours: zero,
            idle_pushed_hours: zero,
            idle_unpushed_hours: zero,
            trim_hours: zero,
            ..Settings::default()
        },
        apply: true,
        pressure: Some(Pressure::Critical),
        only: Vec::new(),
        measure: false,
    };
    let store = Store::open(base.join("store")).unwrap();
    let report = pass::run(&options, &store).unwrap();
    let item = report.items.iter().find(|i| i.path == wt).unwrap();
    assert_eq!(item.verdict.action, Action::Keep, "{}", item.verdict.reason);
    assert!(wt.exists());
}

#[test]
fn pr_archive_preserves_late_writes_and_restores_the_linked_checkout() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("pr-archive");
    let wt = base.join("pr");
    git(&main, &["worktree", "add", "-qb", "cmux/pr", wt.to_str().unwrap()]);
    let store = Store::open(base.join("store")).unwrap();
    let session = cmux_worktree_care::policy::Session {
        name: "chat".into(),
        cwd: wt.clone(),
        open: true,
        updated_ms: 0,
        archived_checkout: Some(cmux_worktree_care::policy::ArchivedCheckout {
            root: wt.clone(),
            common_dir: main.join(".git"),
            branch: "cmux/pr".into(),
            head: git(&wt, &["rev-parse", "HEAD"]),
        }),
        ids: Vec::new(),
    };
    let mut options = Options {
        roots: vec![main],
        sessions: vec![session.clone()],
        settings: Settings { recent_hours: [0; 3], ..Settings::default() },
        uses: nothing(),
        open: Arc::new(|root| {
            write(&root.join(".env"), "written after the scan");
            Ok(None)
        }),
        guarded: unguarded(),
        made: None,
        apply: true,
        pressure: Some(Pressure::Normal),
        only: vec![wt.clone()],
        measure: false,
    };
    options.sessions.push(session);
    assert_eq!(pass::run(&options, &store).unwrap().items[0].verdict.action, Action::Keep);
    options.sessions.pop();
    write(&wt.join("node_modules/local"), "user content");
    assert_eq!(pass::run(&options, &store).unwrap().items[0].verdict.action, Action::Keep);
    std::fs::remove_file(wt.join("node_modules/local")).unwrap();
    std::fs::remove_dir(wt.join("node_modules")).unwrap();
    let report = pass::run(&options, &store).unwrap();
    let item = &report.items[0];
    assert_eq!(item.verdict.action, Action::Park, "{:?}", item.verdict);
    assert!(item.outcome.as_ref().unwrap().ok, "{:?}", item.outcome);
    assert!(!wt.exists());
    let manifest = store.find("cmux/pr").unwrap();
    assert!(archive::expire(&store, u64::MAX, 0, &|_| false).unwrap().is_empty());
    std::fs::create_dir(&wt).unwrap();
    assert!(restore(&store, &manifest, None).is_err());
    std::fs::remove_dir(&wt).unwrap();
    restore(&store, &manifest, None).unwrap();
    assert_eq!(std::fs::read_to_string(wt.join(".env")).unwrap(), "written after the scan");
    assert_eq!(git(&wt, &["branch", "--show-current"]), "cmux/pr");
}

/// `git` in `dir` as if run `hours` ago: its commits and reflog entries
/// carry that time.
#[cfg(unix)]
fn git_ago(dir: &Path, hours: u64, args: &[&str]) {
    let then = inventory::now_ms() / 1000 - hours * 3600;
    let out = Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgSign=false"])
        .args(["-c", "core.hooksPath=/dev/null"])
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_COMMITTER_DATE", format!("@{then} +0000"))
        .env("GIT_AUTHOR_DATE", format!("@{then} +0000"))
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// Every file and folder under `path` (it too) last changed `hours` ago.
#[cfg(unix)]
fn age(path: &Path, hours: u64) {
    let then = std::time::SystemTime::now() - std::time::Duration::from_secs(hours * 3600);
    let mut stack = vec![path.to_path_buf()];
    while let Some(path) = stack.pop() {
        let meta = std::fs::symlink_metadata(&path).unwrap();
        if meta.is_symlink() {
            continue;
        }
        if meta.is_dir() {
            stack.extend(std::fs::read_dir(&path).unwrap().map(|e| e.unwrap().path()));
        }
        std::fs::File::open(&path).unwrap().set_modified(then).unwrap();
    }
}

/// A checkout of a bare mirror as `wt new` makes them, everything about
/// it 25 h old: `<base>/checkouts/lane--x` on branch `lane/x`, one commit
/// of its own pushed to origin, reflogs on (as the mirrors keep them).
#[cfg(unix)]
fn mirror_checkout(name: &str) -> (PathBuf, PathBuf, PathBuf) {
    let (base, main) = repository(name);
    let mirror = base.join("mirror.git");
    git(&base, &["clone", "-q", "--bare", "origin.git", "mirror.git"]);
    git(&mirror, &["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"]);
    git(&mirror, &["config", "core.logAllRefUpdates", "true"]);
    git_ago(&mirror, 25, &["fetch", "-q", "origin"]);
    let checkout = base.join("checkouts/lane--x");
    let at = checkout.to_str().unwrap();
    git_ago(&mirror, 25, &["worktree", "add", "-q", "-b", "lane/x", at, "origin/main"]);
    write(&checkout.join("src/lib.txt"), "lane\n");
    git_ago(&base, 25, &["-C", at, "commit", "-qam", "lane"]);
    git_ago(&base, 25, &["-C", at, "push", "-q", "origin", "HEAD:lane/x"]);
    git(&main, &["fetch", "-q", "origin"]);
    age(&base, 25);
    (base, mirror, checkout)
}

/// A pass over `<base>/checkouts` with the default waits at high pressure
/// (pushed work goes after 24 h idle), acting or not.
#[cfg(unix)]
fn high_pressure(base: &Path, apply: bool) -> Options {
    Options {
        roots: vec![base.join("checkouts")],
        sessions: Vec::new(),
        uses: nothing(),
        open: closed(),
        settings: Settings::default(),
        apply,
        pressure: Some(Pressure::High),
        only: Vec::new(),
        measure: false,
        guarded: unguarded(),
        made: None,
    }
}

/// The verdict a pass gave `path`.
#[cfg(unix)]
fn verdict_of(report: &pass::Report, path: &Path) -> cmux_worktree_care::Verdict {
    report.items.iter().find(|i| i.path == path).expect("listed").verdict.clone()
}

/// hq#13316 (detector `vanished-owned-checkout`): on 2026-11-18 a loop
/// whose folder was elsewhere used its checkout only through `git -C`,
/// and the pass removed it as "everything pushed; idle 25 h". The
/// mirror's refs of its branch count as use: a checkout whose folder,
/// index and HEAD are 25 h old stays once its owner's work moves
/// `lane/x` there.
#[cfg(unix)]
#[test]
fn care_a_checkout_its_owner_uses_only_through_git_c_stays_after_25_h_idle() {
    let _slot = merge_tree_slot();
    let (base, mirror, checkout) = mirror_checkout("git-c");
    let store = Store::open(base.join("store")).unwrap();
    // Untouched for 25 h: it would go.
    let before = verdict_of(&pass::run(&high_pressure(&base, false), &store).unwrap(), &checkout);
    assert_eq!(before.action, Action::Reclaim, "{}", before.reason);
    assert_eq!(before.reason, "everything pushed; idle 25 h");

    // The owner's job pushes more of `lane/x` from elsewhere and fetches
    // it through `git -C <checkout>`; its own HEAD does not move.
    let main = base.join("main");
    git(&main, &["switch", "-q", "-c", "lane/x", "origin/lane/x"]);
    write(&main.join("src/lib.txt"), "loop\n");
    git(&main, &["commit", "-qam", "loop"]);
    git(&main, &["push", "-q", "origin", "lane/x"]);
    git(&base, &["-C", checkout.to_str().unwrap(), "fetch", "-q", "origin"]);
    // Only the mirror's refs of `lane/x` show it: the folder and its
    // private git folder are 25 h old again.
    age(&checkout, 25);
    age(&mirror.join("worktrees"), 25);
    let after = verdict_of(&pass::run(&high_pressure(&base, true), &store).unwrap(), &checkout);
    assert_eq!(after.action, Action::Keep, "{}", after.reason);
    assert!(after.reason.starts_with("used "), "{}", after.reason);
    assert!(checkout.exists());
}

/// hq#13316: a checkout whose `wt-owner.json` (as `wt new` writes it)
/// names a process that runs is in use, however idle; one naming a
/// process that is gone is judged by its other signals.
#[cfg(unix)]
#[test]
fn care_a_checkout_whose_wt_owner_runs_stays_after_25_h_idle() {
    let _slot = merge_tree_slot();
    let (base, mirror, checkout) = mirror_checkout("wt-owner");
    let store = Store::open(base.join("store")).unwrap();
    let owner_file = mirror.join("worktrees/lane--x/wt-owner.json");
    let record = |pid: u32| {
        serde_json::json!({
            "branch": "lane/x",
            "created_at": "2026-11-17T02:00:00Z",
            "owner": {
                "callsign": null,
                "harness": "claude",
                "host": null,
                "ids": ["01a1e717-2364-7022-b435-b2ba9f4ad05c"],
                "pid": pid,
                "proc_start": "217810655",
                "session_id": "01a1e717-2364-7022-b435-b2ba9f4ad05c",
                "user": "t"
            },
            "repo": "o/r",
            "sparse": null,
            "start": "origin/main",
            "v": 1
        })
        .to_string()
    };
    // Far above any pid_max: never running, so the other signals decide.
    write(&owner_file, &record(2_000_000_000));
    age(&base, 25);
    let gone = verdict_of(&pass::run(&high_pressure(&base, false), &store).unwrap(), &checkout);
    assert_eq!(gone.action, Action::Reclaim, "{}", gone.reason);

    write(&owner_file, &record(std::process::id()));
    age(&base, 25);
    let kept = verdict_of(&pass::run(&high_pressure(&base, true), &store).unwrap(), &checkout);
    assert_eq!(kept.action, Action::Keep, "{}", kept.reason);
    let pid = std::process::id();
    assert_eq!(
        kept.reason,
        format!("owner 01a1e717-2364-7022-b435-b2ba9f4ad05c's process {pid} runs")
    );
    assert!(checkout.exists());
}

/// LAUNCH-NO-TCC-PROMPTS (2026-11-22, air-blue): a daemon's start-up pass ran
/// `git rev-parse --git-common-dir` in a recorded session's folder on the
/// Desktop, and a fresh copy of the app got the Desktop privacy prompt with
/// nobody asking. A guarded session folder is never handed to git.
#[test]
fn care_a_session_folder_in_a_guarded_location_is_never_read() {
    let base = scratch("guarded-session");
    let desk = base.join("Desktop");
    let session = desk.join("videos");
    std::fs::create_dir_all(&session).unwrap();
    git(&session, &["init", "-q"]);
    let extra = vec![session];
    // Unguarded, the session's repository is found (by a git run in it).
    assert_eq!(inventory::repositories(&[], &extra, &*unguarded()).len(), 1);
    assert!(
        inventory::repositories(&[], &extra, &*guarded_under(&desk)).is_empty(),
        "a guarded session folder reached git"
    );
}

/// A worktree under a scanned root whose repository lives in a guarded
/// folder: its `.git` file is read in the process, and no git runs (git would
/// read the guarded git folder first).
#[test]
fn care_a_worktree_of_a_repository_in_a_guarded_location_is_skipped() {
    let (base, main) = repository("guarded-repo");
    let desk = base;
    let roots = scratch("guarded-repo-roots");
    let wt = roots.join("wt-g");
    git(&main, &["worktree", "add", "-q", "-b", "feat/g", wt.to_str().unwrap()]);
    assert_eq!(inventory::repositories(std::slice::from_ref(&roots), &[], &*unguarded()).len(), 1);
    assert!(inventory::repositories(&[roots], &[], &*guarded_under(&desk)).is_empty());
}

/// A linked worktree someone put in a guarded folder is neither read nor
/// acted on, even by a pass that removes every idle worktree.
#[test]
fn care_a_linked_worktree_in_a_guarded_location_is_left_alone() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("guarded-wt");
    let desk = base.join("Desktop");
    std::fs::create_dir_all(&desk).unwrap();
    let wt = desk.join("wt-d");
    git(&main, &["worktree", "add", "-q", "-b", "feat/d", wt.to_str().unwrap()]);
    let common = std::fs::canonicalize(main.join(".git")).unwrap();
    let all =
        inventory::scan_guarded(&common, &[], Arc::new(FinishedMemo::memory()), &*unguarded())
            .unwrap();
    assert!(all.worktrees.iter().any(|w| w.path == wt));
    let repo = inventory::scan_guarded(
        &common,
        &[],
        Arc::new(FinishedMemo::memory()),
        &*guarded_under(&desk),
    )
    .unwrap();
    assert!(repo.worktrees.iter().all(|w| w.path != wt), "a guarded worktree was read");
    let zero = [0, 0, 0];
    let options = Options {
        roots: vec![base.clone()],
        sessions: Vec::new(),
        settings: Settings {
            recent_hours: zero,
            idle_pushed_hours: zero,
            idle_unpushed_hours: zero,
            trim_hours: zero,
            ..Settings::default()
        },
        uses: nothing(),
        open: closed(),
        guarded: guarded_under(&desk),
        made: None,
        apply: true,
        pressure: Some(Pressure::Critical),
        only: Vec::new(),
        measure: false,
    };
    let store = Store::open(base.join("store")).unwrap();
    let report = pass::run(&options, &store).unwrap();
    assert!(report.items.iter().all(|i| i.path != wt));
    assert!(wt.join("README").exists(), "the pass removed a guarded worktree");
}

/// What cmux leaves when it makes the worktree at `path` on `branch`.
fn record_made(main: &Path, path: &Path, branch: &str) {
    git(main, &["config", &format!("branch.{branch}.cmuxBase"), "main"]);
    let git_dir = git(path, &["rev-parse", "--absolute-git-dir"]);
    cmux_git::worktree_made::record(Path::new(&git_dir)).unwrap();
}

/// cmux#87766: a worktree cmux made, removed and made again by hand at the same place on the
/// same branch, is the person's. The branch and its `cmuxBase` are still cmux's.
#[cfg(unix)]
#[test]
fn care_an_automatic_pass_keeps_a_worktree_made_again_by_hand() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("made-again");
    let in_repo = main.join(".claude/worktrees");
    let paths = [in_repo.join("removed"), in_repo.join("deleted")];
    for path in &paths {
        let (at, name) = (path.to_str().unwrap(), path.file_name().unwrap().to_str().unwrap());
        let branch = format!("cmux/{name}");
        git_ago(&main, 25, &["worktree", "add", "-q", "-b", &branch, at, "origin/main"]);
        record_made(&main, path, &branch);
    }
    age(&base, 25);
    let store = Store::open(base.join("store")).unwrap();
    let options = |apply| Options {
        roots: vec![base.clone()],
        pressure: Some(Pressure::Critical),
        made: Some(cmux_worktree_care::made::MadeIn {
            own: base.join(".cmux/worktrees"),
            location: None,
        }),
        ..high_pressure(&base, apply)
    };
    let before = pass::run(&options(false), &store).unwrap();
    for path in &paths {
        let verdict = verdict_of(&before, path);
        assert_eq!(verdict.action, Action::Reclaim, "{}: {}", path.display(), verdict.reason);
    }

    git(&main, &["worktree", "remove", paths[0].to_str().unwrap()]);
    git_ago(&main, 25, &["worktree", "add", "-q", paths[0].to_str().unwrap(), "cmux/removed"]);
    // Its folder deleted instead, and the new one put over the registration left behind.
    std::fs::remove_dir_all(&paths[1]).unwrap();
    let again = ["worktree", "add", "-q", "--force", paths[1].to_str().unwrap(), "cmux/deleted"];
    git_ago(&main, 25, &again);
    age(&base, 25);
    let report = pass::run(&options(true), &store).unwrap();
    for path in &paths {
        let verdict = verdict_of(&report, path);
        assert_eq!(verdict.action, Action::Keep, "{}: {}", path.display(), verdict.reason);
        assert!(verdict.reason.starts_with("not known to be made by cmux"), "{}", verdict.reason);
        assert!(path.join("README").exists(), "{} was removed", path.display());
    }
    let _ = std::fs::remove_dir_all(&base);
}

/// cmux#85944: right after an update, automatic passes on a 97% full disk
/// removed 58 worktrees their owner had made by hand or with Claude Code. A
/// pass nobody asked for acts only on those cmux made, at any pressure.
#[cfg(unix)]
#[test]
fn care_an_automatic_pass_removes_only_worktrees_cmux_made() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("made");
    let add = |path: PathBuf, branch: &str, recorded: bool| {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let at = path.to_str().unwrap();
        git_ago(&main, 25, &["worktree", "add", "-q", "-b", branch, at, "origin/main"]);
        if recorded {
            record_made(&main, &path, branch);
        }
        path
    };
    let own = base.join(".cmux/worktrees");
    let projects = base.join("Projects");
    let in_repo = main.join(".claude/worktrees");
    let theirs = [
        add(projects.join("app-wt"), "topic", false),
        // Claude Code's own, beside one cmux made for a chat.
        add(in_repo.join("theirs"), "worktree-theirs", false),
        // Where cmux makes some, but not one of them.
        add(projects.join("main/by-hand"), "by-hand", false),
        // On a branch cmux made, in a folder it did not.
        add(projects.join("ours-too"), "cmux/ours-too", true),
        // Made by something else inside one of cmux's.
        add(own.join("main/kept/.claude/worktrees/deep"), "worktree-deep", false),
        // By a cmux that left no record in the worktree yet: not known.
        add(in_repo.join("older"), "cmux/older", false),
    ];
    git(&main, &["config", "branch.cmux/older.cmuxBase", "main"]);
    let ours = [
        // On whatever branch its agent switched to.
        add(own.join("main/lane"), "fix/other-name", false),
        add(in_repo.join("ours"), "cmux/ours", true),
        add(projects.join("main/named"), "cmux/named", true),
    ];
    age(&base, 25);
    let store = Store::open(base.join("store")).unwrap();
    let mut options = Options {
        roots: vec![base.clone()],
        apply: false,
        pressure: Some(Pressure::Critical),
        ..high_pressure(&base, false)
    };

    // Asked for, a pass considers every one: they are all finished and idle.
    let asked = pass::run(&options, &store).unwrap();
    for path in theirs.iter().chain(&ours) {
        let verdict = verdict_of(&asked, path);
        assert_eq!(verdict.action, Action::Reclaim, "{}: {}", path.display(), verdict.reason);
    }

    options.apply = true;
    options.made = Some(cmux_worktree_care::made::MadeIn { own, location: Some(projects) });
    let report = pass::run(&options, &store).unwrap();
    for path in &theirs {
        let verdict = verdict_of(&report, path);
        assert_eq!(verdict.action, Action::Keep, "{}: {}", path.display(), verdict.reason);
        assert!(verdict.reason.starts_with("not known to be made by cmux"), "{}", verdict.reason);
        assert!(path.join("README").exists(), "{} was removed", path.display());
    }
    for path in &ours {
        let item = report.items.iter().find(|i| &i.path == path).unwrap();
        assert!(!path.exists(), "{} stayed: {item:?}", path.display());
    }
    let _ = std::fs::remove_dir_all(&base);
}

/// The build output of a worktree cmux did not make stays too, and so does one
/// with work only in it.
#[cfg(unix)]
#[test]
fn care_an_automatic_pass_neither_trims_nor_archives_a_worktree_made_by_hand() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("made-trim");
    let wt = base.join("wt-hand");
    git_ago(&main, 25, &["worktree", "add", "-q", "-b", "topic", wt.to_str().unwrap()]);
    write(&wt.join("node_modules/pkg/index.js"), "x");
    write(&wt.join("wip.txt"), "wip\n");
    let store = Store::open(base.join("store")).unwrap();
    // Idle long enough to trim, then long enough to archive.
    for (hours, action) in [(12, Action::Trim), (30, Action::Archive)] {
        age(&base, hours);
        let mut options = Options {
            roots: vec![base.clone()],
            pressure: Some(Pressure::Critical),
            ..high_pressure(&base, false)
        };
        let asked = verdict_of(&pass::run(&options, &store).unwrap(), &wt);
        assert_eq!(asked.action, action, "{}", asked.reason);
        options.apply = true;
        options.made = Some(cmux_worktree_care::made::MadeIn {
            own: base.join(".cmux/worktrees"),
            location: None,
        });
        let kept = verdict_of(&pass::run(&options, &store).unwrap(), &wt);
        assert_eq!(kept.action, Action::Keep, "{}", kept.reason);
        assert!(wt.join("node_modules/pkg/index.js").exists() && wt.join("wip.txt").exists());
    }
    let _ = std::fs::remove_dir_all(&base);
}

/// Programs that only one linked worktree's settings, or a submodule of it, name. The clean-up
/// lists the names in the main checkout, and these are not there.
#[test]
fn care_no_program_that_only_one_worktree_names_runs() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("own-settings");
    let marker = base.join("ran");
    let program = format!("touch '{}'; cat", marker.display());
    let wt = base.join("wt-own");
    git(&main, &["worktree", "add", "-q", "-b", "feat/own", wt.to_str().unwrap()]);
    std::fs::write(main.join(".git/info/attributes"), "* filter=planted\n").unwrap();
    git(&main, &["config", "extensions.worktreeConfig", "true"]);
    let on_branch = base.join("on-branch");
    std::fs::write(&on_branch, format!("[filter \"branch\"]\n\tclean = \"{program}\"\n")).unwrap();
    git(&main, &["config", "includeIf.onbranch:feat/own.path", on_branch.to_str().unwrap()]);
    let store = Store::open(base.join("store")).unwrap();
    for (case, attributes) in [("planted", "* filter=planted\n"), ("branch", "* filter=branch\n")] {
        std::fs::write(main.join(".git/info/attributes"), attributes).unwrap();
        if case == "planted" {
            git(&wt, &["config", "--worktree", "filter.planted.clean", &program]);
        }
        write(&wt.join("src/lib.txt"), "changed\n");
        let _ = std::fs::remove_file(&marker);
        let repo = scan(&main);
        assert!(!marker.exists(), "{case}: the scan ran a program that the worktree names");
        let (worktree, facts) = facts_of(&repo, &wt);
        assert_eq!(facts.changed, 1, "{case}");
        let late = |_: &Path| Err("it stays".to_string());
        let _ = archive::reclaim_guarded(
            &repo,
            worktree,
            facts,
            Action::Archive,
            "test",
            &store,
            &*nothing(),
            &*closed(),
            &late,
        );
        assert!(!marker.exists(), "{case}: the archive ran a program that the worktree names");
        assert!(wt.exists());
    }
}

/// `git status` reads each checked-out submodule with that submodule's own settings.
#[test]
fn care_no_program_that_a_submodule_names_runs() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("module-settings");
    let marker = base.join("ran");
    let wt = base.join("wt-module");
    git(&main, &["worktree", "add", "-q", "-b", "feat/module", wt.to_str().unwrap()]);
    let sub = wt.join("sub");
    git(&wt, &["init", "-q", "sub"]);
    write(&sub.join("a.txt"), "one\n");
    write(&sub.join(".gitattributes"), "* filter=planted\n");
    git(&sub, &["add", "."]);
    git(&sub, &["commit", "-qm", "one"]);
    git(&wt, &["-c", "advice.addEmbeddedRepo=false", "add", "sub"]);
    git(&wt, &["commit", "-qm", "sub"]);
    let program = format!("touch '{}'; cat", marker.display());
    git(&sub, &["config", "filter.planted.clean", &program]);
    write(&sub.join("a.txt"), "two\n");
    let _ = std::fs::remove_file(&marker);
    let _ = scan(&main);
    assert!(!marker.exists(), "the scan ran a program that the submodule names");
}

/// A merge driver that the repository names decides what the merged file is. One that keeps the
/// base's file made unmerged work look merged, and the clean-up then takes it for finished.
#[test]
fn care_a_merge_driver_of_the_repository_neither_runs_nor_finishes_work() {
    let _slot = merge_tree_slot();
    let (base, main) = repository("merge-driver");
    let marker = base.join("ran");
    let wt = base.join("wt-driver");
    git(&main, &["worktree", "add", "-q", "-b", "feat/driver", wt.to_str().unwrap()]);
    write(&wt.join("src/lib.txt"), "work\n");
    git(&wt, &["commit", "-qam", "work"]);
    write(&main.join("src/lib.txt"), "later\n");
    git(&main, &["commit", "-qam", "later"]);
    git(&main, &["push", "-q", "origin", "HEAD:main"]);
    git(&main, &["fetch", "-q", "origin"]);
    std::fs::write(main.join(".git/info/attributes"), "* merge=planted\n").unwrap();
    let program = format!("touch '{}'; true", marker.display());
    git(&main, &["config", "merge.planted.driver", &program]);
    let repo = scan(&main);
    let (_, facts) = facts_of(&repo, &wt);
    assert!(!marker.exists(), "a program the repository names ran");
    assert_eq!(facts.finished, None, "the work is not on main");
}
