use super::removal::{guard_of, may_hold_checkout, still_an_entry};
use super::*;
use crate::procs::Process;
use crate::store::care_tests::scratch;
use std::time::Instant;

const DAY_MS: u64 = 24 * HOUR_MS;

fn families(home: &Path) -> Vec<Family> {
    default_families(home).into_iter().filter(|f| f.source == Source::Fixed).collect()
}

fn no_uses() -> Result<Vec<Process>, String> {
    Ok(Vec::new())
}

fn not_open(_: &Path) -> Result<Option<u32>, String> {
    Ok(None)
}

fn options<'a>(
    home: &'a Path,
    pressure: Pressure,
    now_ms: u64,
    apply: bool,
    uses: &'a Uses,
    open: &'a Open,
) -> Options<'a> {
    Options {
        families: families(home),
        pressure,
        now_ms,
        apply,
        uses,
        open,
        measure: true,
        home,
        never: &crate::never_delete::NONE,
        store: None,
        off: &[],
        automatic: false,
    }
}

fn derived(home: &Path, name: &str) -> PathBuf {
    let path = home.join("Library/Developer/Xcode/DerivedData").join(name);
    std::fs::create_dir_all(path.join("Build/Products")).unwrap();
    std::fs::write(path.join("Build/Products/app.o"), vec![0u8; 4096]).unwrap();
    path
}

#[test]
fn default_families_never_remove_agent_transcripts() {
    let home = scratch("caches-transcripts-default");
    let old_claude = home.join(".claude/projects/-w-app/old.jsonl");
    let old_codex = home.join(".codex/sessions/2026/01/02/rollout-old.jsonl");
    for path in [&old_claude, &old_codex] {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, vec![b'x'; 128]).unwrap();
    }
    age(&home.join(".claude"), 120);
    age(&home.join(".codex"), 120);
    let store = Store::open(home.join("store")).unwrap();
    let families = default_families(&home)
        .into_iter()
        .filter(|f| f.source == Source::Fixed || matches!(f.source, Source::Transcripts { .. }))
        .collect();
    let report = run(&Options {
        families,
        pressure: Pressure::Critical,
        now_ms: crate::inventory::now_ms(),
        apply: true,
        uses: &no_uses,
        open: &not_open,
        measure: true,
        home: &home,
        never: &crate::never_delete::NONE,
        store: Some(&store),
        off: &[],
        automatic: false,
    });
    assert!(old_claude.exists(), "{report:?}");
    assert!(old_codex.exists(), "{report:?}");
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn opted_in_transcript_families_still_remove_old_transcripts() {
    let home = scratch("caches-transcripts-optin");
    let old_claude = home.join(".claude/projects/-w-app/old.jsonl");
    std::fs::create_dir_all(old_claude.parent().unwrap()).unwrap();
    std::fs::write(&old_claude, vec![b'x'; 128]).unwrap();
    age(&home.join(".claude"), 120);
    let store = Store::open(home.join("store")).unwrap();
    let families: Vec<Family> = super::families(&Layout {
        home: &home,
        worktree_roots: &[],
        clone_roots: &[],
        clean_old_transcripts: true,
    })
    .into_iter()
    .filter(|family| matches!(family.source, Source::Transcripts { .. }))
    .collect();
    assert!(families.iter().any(|family| family.name == "claude-transcripts"));
    let report = run(&Options {
        families,
        pressure: Pressure::Critical,
        now_ms: crate::inventory::now_ms(),
        apply: true,
        uses: &no_uses,
        open: &not_open,
        measure: true,
        home: &home,
        never: &crate::never_delete::NONE,
        store: Some(&store),
        off: &[],
        automatic: false,
    });
    assert!(!old_claude.exists(), "{report:?}");
    assert!(
        store.dir.join("transcripts/claude-transcripts/-w-app/old.jsonl.gz").exists(),
        "{report:?}"
    );
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn derived_data_waits_shrink_with_pressure() {
    let family = &default_families(Path::new("/h"))[0];
    let now = 30 * DAY_MS;
    let three_days = Some(now - 3 * DAY_MS);
    assert_eq!(decide(family, three_days, Pressure::Normal, now).action, Action::Keep);
    assert_eq!(decide(family, three_days, Pressure::High, now).action, Action::Reclaim);
    assert_eq!(
        decide(family, Some(now - 8 * DAY_MS), Pressure::Normal, now).action,
        Action::Reclaim
    );
    assert_eq!(
        decide(family, Some(now - 6 * HOUR_MS), Pressure::Critical, now).action,
        Action::Keep
    );
    assert_eq!(
        decide(family, Some(now - 13 * HOUR_MS), Pressure::Critical, now).action,
        Action::Reclaim
    );
}

#[test]
fn a_package_cache_goes_only_under_pressure() {
    let npm = &default_families(Path::new("/h"))[2];
    let now = 300 * DAY_MS;
    let old = Some(now - 100 * DAY_MS);
    assert_eq!(decide(npm, old, Pressure::Normal, now).action, Action::Keep);
    assert_eq!(decide(npm, old, Pressure::High, now).action, Action::Reclaim);
    assert_eq!(decide(npm, Some(now - HOUR_MS), Pressure::Critical, now).action, Action::Keep);
}

#[test]
fn unknown_activity_and_future_times_keep() {
    let family = &default_families(Path::new("/h"))[0];
    assert_eq!(decide(family, None, Pressure::Critical, DAY_MS).action, Action::Keep);
    assert_eq!(decide(family, Some(10 * DAY_MS), Pressure::Critical, DAY_MS).action, Action::Keep);
}

#[test]
fn a_report_only_pass_removes_nothing() {
    let home = scratch("caches-report");
    let project = derived(&home, "App-abc");
    let later = crate::inventory::now_ms() + 30 * DAY_MS;
    let report = run(&options(&home, Pressure::Normal, later, false, &no_uses, &not_open));
    assert!(project.exists());
    assert_eq!(report.items.len(), 1);
    assert_eq!(report.items[0].family, "xcode-derived-data");
    assert_eq!(report.items[0].verdict.action, Action::Reclaim);
    assert!(report.reclaimable > 0);
    assert_eq!(report.freed, 0);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn apply_rechecks_the_clock_and_keeps_a_fresh_folder() {
    // The pass is told it is a month later, so the verdict is Reclaim;
    // the check right before removal reads the real clock and keeps it.
    let home = scratch("caches-recheck");
    let project = derived(&home, "App-abc");
    let later = crate::inventory::now_ms() + 30 * DAY_MS;
    let report = run(&options(&home, Pressure::Normal, later, true, &no_uses, &not_open));
    assert!(project.exists());
    assert_eq!(report.items[0].verdict.action, Action::Keep);
    assert_eq!(report.freed, 0);
    let _ = std::fs::remove_dir_all(&home);
}

fn age(path: &Path, days: u64) {
    let when = std::time::SystemTime::now() - Duration::from_millis(days * DAY_MS);
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            let child = entry.path();
            if std::fs::symlink_metadata(&child).unwrap().is_dir() {
                stack.push(child.clone());
            }
            let file = std::fs::File::options().read(true).open(&child).unwrap();
            file.set_modified(when).unwrap();
        }
    }
    std::fs::File::open(path).unwrap().set_modified(when).unwrap();
}

#[test]
fn apply_removes_an_idle_project_and_keeps_a_used_one() {
    let home = scratch("caches-apply");
    let idle = derived(&home, "Old-abc");
    let used = derived(&home, "New-def");
    age(&idle, 10);
    let now = crate::inventory::now_ms();
    let report = run(&options(&home, Pressure::Normal, now, true, &no_uses, &not_open));
    assert!(!idle.exists());
    assert!(used.exists());
    assert!(report.freed > 0);
    let gone = report.items.iter().find(|item| item.path == idle).unwrap();
    assert!(gone.outcome.as_ref().unwrap().ok);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn a_held_folder_stays() {
    let home = scratch("caches-held");
    let idle = derived(&home, "Old-abc");
    age(&idle, 10);
    let now = crate::inventory::now_ms();
    let held = idle.clone();
    let uses = move || Ok(vec![Process { pid: 1, cwd: held.join("Build"), session_id: None }]);
    let report = run(&options(&home, Pressure::Normal, now, true, &uses, &not_open));
    assert!(idle.exists());
    assert!(report.items[0].verdict.reason.contains("in use"));
    let open = |_: &Path| Ok(Some(42));
    let report = run(&options(&home, Pressure::Normal, now, true, &no_uses, &open));
    assert!(idle.exists());
    assert!(report.items[0].verdict.reason.contains("open in pid 42"));
    let failing = |_: &Path| Err("lsof: timed out".to_string());
    run(&options(&home, Pressure::Normal, now, true, &no_uses, &failing));
    assert!(idle.exists());
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn a_link_is_never_an_entry() {
    let home = scratch("caches-link");
    let elsewhere = scratch("caches-link-target");
    std::fs::write(elsewhere.join("keep"), b"x").unwrap();
    age(&elsewhere, 30);
    let root = home.join("Library/Developer/Xcode/DerivedData");
    std::fs::create_dir_all(&root).unwrap();
    std::os::unix::fs::symlink(&elsewhere, root.join("Linked-abc")).unwrap();
    std::fs::create_dir_all(home.join(".npm")).unwrap();
    std::os::unix::fs::symlink(&elsewhere, home.join(".npm/_cacache")).unwrap();
    let report = run(&options(
        &home,
        Pressure::Critical,
        crate::inventory::now_ms(),
        true,
        &no_uses,
        &not_open,
    ));
    assert!(report.items.is_empty());
    assert!(elsewhere.join("keep").exists());
    let _ = std::fs::remove_dir_all(&home);
    let _ = std::fs::remove_dir_all(&elsewhere);
}

#[test]
fn absent_roots_report_nothing() {
    let home = scratch("caches-absent");
    let report = run(&options(
        &home,
        Pressure::Critical,
        crate::inventory::now_ms(),
        true,
        &no_uses,
        &not_open,
    ));
    assert!(report.items.is_empty());
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn a_command_family_is_still_its_entry_with_nothing_on_disk() {
    let home = scratch("caches-command");
    let opts = options(&home, Pressure::Critical, 1, true, &no_uses, &not_open);
    for family in default_families(&home)
        .into_iter()
        .filter(|f| matches!(f.source, Source::Docker | Source::Simulators))
    {
        assert!(still_an_entry(&opts, &family, &family.root.clone()).is_ok(), "{}", family.name);
        assert!(still_an_entry(&opts, &family, &home.join("x")).is_err());
    }
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn a_folder_holding_a_never_delete_child_stays() {
    let home = scratch("caches-never-child");
    let idle = derived(&home, "Old-abc");
    std::fs::create_dir_all(idle.join("Logs/keep-this")).unwrap();
    age(&idle, 10);
    let never = NeverDelete::from_globs(["keep-this".to_string()]);
    let mut opts =
        options(&home, Pressure::Normal, crate::inventory::now_ms(), true, &no_uses, &not_open);
    opts.never = &never;
    let report = run(&opts);
    assert!(idle.join("Logs/keep-this").exists());
    assert!(report.items[0].verdict.reason.contains("never-delete"), "{:?}", report.items[0]);
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn a_clone_reached_through_a_link_out_of_home_is_not_an_entry() {
    let home = scratch("caches-clone-link");
    let elsewhere = scratch("caches-clone-link-target");
    std::fs::create_dir_all(elsewhere.join("repo/.git")).unwrap();
    let root = home.join(".wt/checkouts");
    std::fs::create_dir_all(&root).unwrap();
    std::os::unix::fs::symlink(&elsewhere, root.join("linked")).unwrap();
    let mine = root.join("mine");
    std::fs::create_dir_all(mine.join(".git")).unwrap();
    assert!(really_under_home(&home, &mine));
    assert!(!really_under_home(&home, &root.join("linked/repo")));
    assert!(!really_under_home(&home, &home));
    // A clone root that is itself a link is skipped.
    let mut found = Vec::new();
    clone_entries(0, &[root.join("linked")], &mut found);
    assert!(found.is_empty());
    let family = Family {
        name: "lane-clones",
        root: root.clone(),
        per_child: true,
        idle_hours: [Some(1), Some(1), Some(1)],
        kind: Kind::Unique,
        source: Source::Clones { roots: vec![root.clone()] },
    };
    let opts = options(&home, Pressure::Critical, 1, true, &no_uses, &not_open);
    assert!(still_an_entry(&opts, &family, &root.join("linked/repo")).is_err());
    assert!(elsewhere.join("repo/.git").exists());
    let _ = std::fs::remove_dir_all(&home);
    let _ = std::fs::remove_dir_all(&elsewhere);
}

/// Idle, clean, pushed clones in `<home>/src` (one a folder down), and in a stand-in for `/tmp`:
/// a clone, folders holding one directly and far down, a linked worktree and a folder that is
/// none of these. With the two families that act on them.
fn checkouts(home: &Path) -> (Vec<PathBuf>, PathBuf, Vec<Family>) {
    let git = |dir: &Path, args: &[&str]| {
        let out = std::process::Command::new("git")
            .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
            .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
            .args(args)
            .current_dir(dir)
            .output()
            .unwrap();
        assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
    };
    let origin = home.join("origin");
    std::fs::create_dir_all(&origin).unwrap();
    git(&origin, &["init", "-q", "-b", "main"]);
    git(&origin, &["commit", "-q", "--allow-empty", "-m", "one"]);
    let (src, tmp) = (home.join("src"), home.join("tmp"));
    let mut kept = Vec::new();
    for (entry, below) in [
        (src.join("app"), ""),
        (src.join("group/lib"), ""),
        (tmp.join("clone"), ""),
        (tmp.join("holder"), "r"),
        (tmp.join("job"), "group/repo"),
        (tmp.join("deep"), "a/b/c/d/e/repo"),
    ] {
        let clone = if below.is_empty() { entry.clone() } else { entry.join(below) };
        std::fs::create_dir_all(clone.parent().unwrap()).unwrap();
        git(home, &["clone", "-q", "origin", clone.to_str().unwrap()]);
        kept.push(entry);
    }
    kept.push(tmp.join("linked"));
    git(&origin, &["worktree", "add", "-q", "-b", "side", tmp.join("linked").to_str().unwrap()]);
    let plain = tmp.join("plain");
    std::fs::create_dir_all(&plain).unwrap();
    std::fs::write(plain.join("f"), "x").unwrap();
    age(&src, 30);
    age(&tmp, 30);
    let family = |name, root: &Path, kind, source| Family {
        name,
        root: root.to_path_buf(),
        per_child: true,
        idle_hours: [Some(1); 3],
        kind,
        source,
    };
    let families = vec![
        family("lane-clones", &src, Kind::Unique, Source::Clones { roots: vec![src.clone()] }),
        family("tmp-files", &tmp, Kind::Regenerable, Source::TmpEntries),
    ];
    (kept, plain, families)
}

/// cmux#85944: a pass nobody asked for removes no clone, and no `/tmp` folder with a checkout,
/// at any pressure; one someone asked for still does.
#[cfg(unix)]
#[test]
fn an_automatic_pass_keeps_every_checkout_and_a_requested_one_does_not() {
    let home = scratch("caches-checkouts");
    let (clones, plain, families) = checkouts(&home);
    let store = Store::open(home.join("store")).unwrap();
    let now = crate::inventory::now_ms();
    let mut opts = options(&home, Pressure::Critical, now, true, &no_uses, &not_open);
    opts.families = families;
    opts.store = Some(&store);
    opts.automatic = true;
    let planned = scan(&opts).items;
    let goes: Vec<_> = planned.iter().filter(|i| i.verdict.action != Action::Keep).collect();
    assert!(goes.len() == 1 && goes[0].path == plain, "the scan already keeps them: {goes:?}");
    let report = run(&opts);
    for path in &clones {
        let item = report.items.iter().find(|i| &i.path == path).expect("listed");
        assert_eq!(item.verdict.action, Action::Keep, "{item:?}");
        assert!(item.verdict.reason.contains("not known to be made by cmux"), "{item:?}");
        assert!(path.exists(), "{} was removed", path.display());
    }
    assert!(!plain.exists(), "an idle folder with no checkout still goes: {report:?}");

    opts.automatic = false;
    let report = run(&opts);
    for path in &clones {
        assert!(!path.exists(), "{} stayed: {report:?}", path.display());
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// A look for a checkout that ran out of time found nothing out, so the folder may have one.
#[test]
fn a_folder_not_looked_through_in_time_may_hold_a_checkout() {
    let home = scratch("caches-checkouts-late");
    std::fs::create_dir_all(home.join("a/b")).unwrap();
    std::fs::write(home.join("a/b/f"), "x").unwrap();
    let now = Instant::now();
    assert!(!may_hold_checkout(&home, now + Duration::from_secs(600)));
    assert!(may_hold_checkout(&home, now));
    let _ = std::fs::remove_dir_all(&home);
}

/// The check runs again right before the removal, whatever the scan said.
#[cfg(unix)]
#[test]
fn an_automatic_pass_checks_for_a_checkout_again_before_it_removes() {
    let home = scratch("caches-checkouts-again");
    let (clones, plain, families) = checkouts(&home);
    let store = Store::open(home.join("store")).unwrap();
    let now = crate::inventory::now_ms();
    let mut opts = options(&home, Pressure::Critical, now, true, &no_uses, &not_open);
    opts.families = families;
    opts.store = Some(&store);
    let mut report = scan(&opts);
    assert!(report.items.iter().all(|i| i.verdict.action == Action::Reclaim), "{report:?}");
    // A clone made there after the scan.
    std::fs::create_dir_all(plain.join("late/.git")).unwrap();
    age(&plain, 30);
    opts.automatic = true;
    for index in 0..report.items.len() {
        apply(&opts, &mut report, index);
    }
    for path in clones.iter().chain([&plain]) {
        assert!(path.exists(), "{} was removed: {report:?}", path.display());
    }
    assert!(!store.dir.join("clones").exists(), "nothing was archived");
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn protected_descendants_keep_their_parent_even_after_scan() {
    for pattern in ["~/Library/Developer/Xcode/DerivedData/Old/keep.txt", "keep.*", "**/keep.txt"] {
        let home = scratch("caches-descendant-preserve");
        let parent = derived(&home, "Old");
        let sibling = derived(&home, "Disposable");
        age(&parent, 10);
        age(&sibling, 10);
        let never = NeverDelete::from_globs([pattern.to_string()]);
        let mut opts =
            options(&home, Pressure::Normal, crate::inventory::now_ms(), true, &no_uses, &not_open);
        opts.never = &never;
        let mut report = scan(&opts);
        std::fs::write(parent.join("keep.txt"), "preserve this").unwrap();
        age(&parent, 10);
        for index in 0..report.items.len() {
            apply(&opts, &mut report, index);
        }
        assert_eq!(std::fs::read_to_string(parent.join("keep.txt")).unwrap(), "preserve this");
        assert!(!sibling.exists());
    }
}

/// A Rust checkout at `dir` with a build folder.
fn checkout_with_target(dir: &Path) -> PathBuf {
    std::fs::create_dir_all(dir.join(".git")).unwrap();
    std::fs::write(dir.join("Cargo.toml"), "[package]\n").unwrap();
    let target = dir.join("target");
    std::fs::create_dir_all(target.join("debug")).unwrap();
    std::fs::write(target.join("debug/app"), b"bin").unwrap();
    target
}

/// First-run findings, new row (clean macOS 26 VM): the daemon's startup cleanup pass listed
/// every folder in the home folder and read inside each, so a new Mac's first launch raised
/// macOS's Desktop, Documents and Downloads prompts one after another, "A program running within
/// cmux would like to access files in your Desktop folder", before the person did anything
/// (LAUNCH-NO-TCC-PROMPTS). The build-folder search never reads inside a folder macOS guards
/// (data/protected-folders.json in acpmux), nor treats one as a checkout; a checkout elsewhere
/// in the home folder is still found.
#[test]
fn the_build_folder_search_never_reads_inside_a_folder_macos_guards() {
    let home = scratch("caches-guarded");
    let found = checkout_with_target(&home.join("code/app"));
    let top = checkout_with_target(&home.join("site"));
    let mut guarded = Vec::new();
    for name in ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"] {
        guarded.push(checkout_with_target(&home.join(name).join("app")));
    }
    // A guarded folder that is itself a checkout, and one two levels down in Library.
    guarded.push(checkout_with_target(&home.join("Documents")));
    guarded.push(checkout_with_target(&home.join("Library/Mobile Documents/app")));
    let families = default_families(&home);
    let build = families.iter().position(|f| f.name == "checkout-build-dirs").unwrap();
    let paths: Vec<PathBuf> =
        entries(&families).into_iter().filter(|e| e.family == build).map(|e| e.path).collect();
    assert!(paths.contains(&found), "{paths:?}");
    assert!(paths.contains(&top), "{paths:?}");
    for path in &guarded {
        assert!(!paths.contains(path), "read inside a guarded folder: {path:?}");
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// The guarded folders are acpmux's one list, read whole: a folder in it and one inside it are
/// guarded, the home folder's other folders are not, and a name that only starts like one is not.
#[test]
fn guarded_folders_follow_the_one_protected_folder_list() {
    let home = Path::new("/Users/someone");
    for guarded in [
        "Desktop",
        "Documents/app",
        "Downloads",
        "Library/Mobile Documents",
        "Library/Containers/x",
    ] {
        assert!(guarded_folder(home, &home.join(guarded)), "{guarded}");
    }
    for open in ["code", "Library", "Desktopper", "site/Documents"] {
        assert!(!guarded_folder(home, &home.join(open)), "{open}");
    }
    assert!(!guarded_folder(home, Path::new("/elsewhere/Desktop")));
}

fn projected_target(home: &Path, checkout: &str, sub: &str) -> PathBuf {
    let target =
        home.join(".cache/cmux-projection/wt/owner/repo").join(checkout).join("real").join(sub);
    std::fs::create_dir_all(target.join("debug")).unwrap();
    std::fs::write(target.join("CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n").unwrap();
    std::fs::write(target.join("debug/.cargo-lock"), "").unwrap();
    target
}

/// a lane VM, 2026-11-28: four projected checkouts' `real/*/target` held 16 GiB and
/// `care why` named none of them. Their Cargo targets are entries of `projected-build-dirs`,
/// found at any depth up to three below `real`; a folder without cargo's tag is not one.
#[test]
fn projected_checkouts_cargo_targets_are_a_family() {
    let home = scratch("caches-projected");
    let tui = projected_target(&home, "lane--a-1", "cmux-tui/target");
    let top = projected_target(&home, "lane--b-2", "target");
    let plain = home.join(".cache/cmux-projection/wt/owner/repo/lane--c-3/real/target");
    std::fs::create_dir_all(&plain).unwrap();
    let families = default_families(&home);
    let index = families.iter().position(|f| f.name == "projected-build-dirs").unwrap();
    let found: Vec<Entry> = entries(&families).into_iter().filter(|e| e.family == index).collect();
    let paths: Vec<&PathBuf> = found.iter().map(|e| &e.path).collect();
    assert!(paths.contains(&&tui) && paths.contains(&&top), "{paths:?}");
    assert!(!paths.contains(&&plain), "{paths:?}");
    let a = found.iter().find(|e| e.path == tui).unwrap();
    assert!(a.guard.ends_with("lane--a-1"), "{:?}", a.guard);
    assert_eq!(guard_of(&families[index], &tui), a.guard);
    assert!(family_names().contains(&"projected-build-dirs"));
    let _ = std::fs::remove_dir_all(&home);
}

/// A target cargo did not make itself has no `CACHEDIR.TAG`; `.rustc_info.json` and a
/// profile's `.fingerprint` still mark it. Either alone does not.
#[test]
fn an_untagged_projected_cargo_target_is_found() {
    let home = scratch("caches-projected-untagged");
    let real = home.join(".cache/cmux-projection/wt/owner/repo");
    let untagged = real.join("lane--a-1/real/cmux-tui/target");
    std::fs::create_dir_all(untagged.join("release/.fingerprint")).unwrap();
    std::fs::write(untagged.join(".rustc_info.json"), "{}").unwrap();
    let cross = real.join("lane--b-2/real/target");
    std::fs::create_dir_all(cross.join("aarch64-apple-darwin/debug/.fingerprint")).unwrap();
    std::fs::write(cross.join(".rustc_info.json"), "{}").unwrap();
    let info_only = real.join("lane--c-3/real/target");
    std::fs::create_dir_all(info_only.join("debug")).unwrap();
    std::fs::write(info_only.join(".rustc_info.json"), "{}").unwrap();
    let fingerprint_only = real.join("lane--d-4/real/target");
    std::fs::create_dir_all(fingerprint_only.join("debug/.fingerprint")).unwrap();
    let families = default_families(&home);
    let index = families.iter().position(|f| f.name == "projected-build-dirs").unwrap();
    let found: Vec<PathBuf> =
        entries(&families).into_iter().filter(|e| e.family == index).map(|e| e.path).collect();
    assert!(found.contains(&untagged) && found.contains(&cross), "{found:?}");
    assert!(!found.contains(&info_only) && !found.contains(&fingerprint_only), "{found:?}");
    let _ = std::fs::remove_dir_all(&home);
}

/// A target folder a cargo build is writing (it holds `<profile>/.cargo-lock`) is kept at the
/// last check, whatever its age; once the build lets go it is an entry again.
#[cfg(unix)]
#[test]
fn a_projected_target_a_build_holds_is_kept() {
    let home = scratch("caches-projected-busy");
    let target = projected_target(&home, "lane--a-1", "cmux-tui/target");
    let family =
        default_families(&home).into_iter().find(|f| f.name == "projected-build-dirs").unwrap();
    let opts = options(&home, Pressure::Critical, 0, true, &no_uses, &not_open);
    assert!(still_an_entry(&opts, &family, &target).is_ok());
    let file = std::fs::File::open(target.join("debug/.cargo-lock")).unwrap();
    let lock = cmux_file_lock::FileLock::take(file, cmux_file_lock::Kind::Exclusive).unwrap();
    let kept = still_an_entry(&opts, &family, &target).unwrap_err();
    assert!(kept.reason.contains("debug/.cargo-lock"), "{}", kept.reason);
    drop(lock);
    assert!(still_an_entry(&opts, &family, &target).is_ok());
    let outside = home.join("elsewhere/target");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("CACHEDIR.TAG"), "cargo").unwrap();
    assert!(still_an_entry(&opts, &family, &outside).is_err());
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn a_tmp_folders_one_walk_answers_as_the_socket_check_and_activity_walk_did() {
    let plain = scratch("tmp-one-walk-plain");
    std::fs::create_dir_all(plain.join("a/b")).unwrap();
    std::fs::write(plain.join("a/b/f"), b"x").unwrap();
    let (newest, seen) = tmp_activity(&plain);
    assert_eq!(newest, last_activity(&plain));
    assert!(newest.is_some() && seen >= 3, "{newest:?} {seen}");
    assert!(!holds_socket(&plain));

    let live = crate::store::care_tests::short_scratch("live");
    std::fs::create_dir_all(live.join("run")).unwrap();
    let _listener = std::os::unix::net::UnixListener::bind(live.join("run/s.sock")).unwrap();
    assert!(holds_socket(&live));
    assert_eq!(tmp_activity(&live).0, None);
}

/// The cost of listing a large `/tmp` twice, the second pass from the memo:
/// `cargo test --release -p cmux-worktree-care tmp_listing_cost -- --ignored --nocapture`.
#[test]
#[ignore = "a measurement: builds a tree of tens of thousands of files"]
fn tmp_listing_cost() {
    let entries: usize =
        std::env::var("TMP_LISTING_ENTRIES").ok().and_then(|v| v.parse().ok()).unwrap_or(2_000);
    let root = scratch("tmp-listing-cost");
    let store = scratch("tmp-listing-cost-store");
    for i in 0..entries {
        for j in 0..4 {
            let dir = root.join(format!("e{i}/d{j}/x"));
            std::fs::create_dir_all(&dir).unwrap();
            for k in 0..6 {
                std::fs::write(dir.join(format!("f{k}")), b"x").unwrap();
            }
        }
    }
    let family = Family {
        name: "tmp-files",
        root,
        per_child: true,
        idle_hours: [Some(1), Some(1), Some(1)],
        kind: Kind::Regenerable,
        source: Source::TmpEntries,
    };
    crate::walk_memo::reset_for_test();
    let mut lines = Vec::new();
    for pass in ["cold", "memo"] {
        crate::walk_memo::open(&store);
        let started = Instant::now();
        let mut found = Vec::new();
        tmp_entries(0, &family, &mut found);
        let took = started.elapsed();
        crate::walk_memo::close(crate::inventory::now_ms()).unwrap();
        let cost = crate::walk_memo::take_cost();
        assert_eq!(found.len(), entries);
        lines.push(format!(
            "tmp_listing_cost {pass}: {entries} entries in {took:?}, {} stats, {} walked, {} reused",
            cost.activity_stats, cost.activity_walked, cost.activity_reused
        ));
    }
    eprintln!("{}", lines.join("\n"));
}
