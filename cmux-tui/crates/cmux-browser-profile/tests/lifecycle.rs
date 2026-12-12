//! The lifecycle on real Chromium stores in temporary folders: upgrade, rollback, a crash mid-migration, a channel
//! switch, two processes, a downgrade, a changed key, a corrupt store and the cookie-drop detector.

mod common;

use cmux_browser_profile::plan::RecoveryReason;
use cmux_browser_profile::{AcquireError, LaunchPlan, OpenMode, ProfileRoot, ProfileState, stamp};
use common::*;
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};
use std::time::Duration;

const BUNDLE: &str = "com.cmuxterm.app.next.nightly";

/// Opens and cleanly closes `root` with `engine` (a previous app version's whole session).
fn session(root: &std::path::Path, version: &str, major: u32, tag: &str, check: &str) {
    let mut locked =
        ProfileRoot::new(root, BUNDLE, version).acquire().map_err(|e| e.error).unwrap();
    let mut plan = locked.plan(engine(major, tag, check));
    if let LaunchPlan::Migrate { .. } = plan {
        locked =
            locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
        plan = locked.last_plan().unwrap().clone();
    }
    assert_eq!(plan, LaunchPlan::Open);
    let open = locked.open().map_err(|e| e.1).unwrap();
    let (_closed, written) = open.close(None);
    written.unwrap();
}

#[test]
fn fresh_root_plans_open_and_keeps_its_files_outside_the_root() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("Chromium");
    let mut locked = ProfileRoot::new(&root, BUNDLE, "1").acquire().map_err(|e| e.error).unwrap();
    assert_eq!(locked.plan(engine(CR159, "v10", "k1")), LaunchPlan::Open);
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert_eq!(open.state(), ProfileState::Open);
    open.close(None).1.unwrap();
    assert!(dir.path().join("Chromium Lifecycle/stamp.json").is_file());
    assert!(dir.path().join("Chromium Lifecycle/lifecycle.lock").is_file());
    assert!(
        !root.exists() || std::fs::read_dir(&root).unwrap().next().is_none(),
        "nothing written into the root"
    );
}

#[test]
fn upgrade_plans_migrate_snapshots_every_byte_and_commit_keeps_counts() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a", "Profile-b"], CR154, "v10", 120);
    session(&root, "2.0.0.100", CR154, "v10", "k1");
    let before = tree(&root);

    let mut locked =
        ProfileRoot::new(&root, BUNDLE, "2.0.0.200").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR159, "v10", "k1"));
    assert_eq!(
        plan,
        LaunchPlan::Migrate {
            from_major: CR154,
            to_major: CR159,
            from_key_tag: "v10".into(),
            to_key_tag: "v10".into()
        }
    );
    let migrating = locked.begin_migration().map_err(|e| e.1).unwrap();
    let snap = migrating.snapshot().unwrap().clone();
    assert!(snap.name.ends_with("-before-2.0.0.200-cr159"), "{}", snap.name);
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&snap.path).unwrap().permissions().mode() & 0o777, 0o700);
    // Every store, byte for byte; nothing else (Preferences, Local State) copied.
    let copied = tree(&snap.path);
    for profile in ["Profile-a", "Profile-b"] {
        for file in ["Network/Cookies", "Login Data"] {
            let rel = format!("{profile}/{file}");
            assert_eq!(copied.get(&rel), before.get(&rel), "{rel}");
        }
    }
    assert!(copied.contains_key("snapshot.json"));
    assert!(!copied.keys().any(|k| k.ends_with("Preferences") || k == "Local State"));

    let locked = migrating.commit().map_err(|e| e.1).unwrap();
    assert_eq!(
        locked.last_plan(),
        Some(&LaunchPlan::Open),
        "a committed, not yet opened migration plans open"
    );
    let stamp = locked.stamp().unwrap();
    assert_eq!(stamp.chromium_major, CR159);
    assert_eq!(stamp.app_version, "2.0.0.200");
    assert_eq!(stamp.profiles["Profile-a"].persistent_cookies, Some(120));
    assert_eq!(stamp.profiles["Profile-a"].cookie_db.unwrap().version, 24);
    assert_eq!(stamp.profiles["Profile-a"].login_db.unwrap().last_compatible_version, 40);
    assert_eq!(persistent(&root.join("Profile-a/Network/Cookies")), 120);
    assert_eq!(tree(&root), before, "commit wrote nothing into the root");
}

#[test]
fn failed_migration_rolls_back_to_byte_identical_stores() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR154, "v10", 80);
    session(&root, "1", CR154, "v10", "k1");
    let before = tree(&root);

    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    locked.plan(engine(CR159, "v11", "k1"));
    let migrating = locked.begin_migration().map_err(|e| e.1).unwrap();
    // The migration half-ran: rows re-encrypted and dropped, a WAL left behind.
    drop_cookies_to(&root.join("Profile-a/Network/Cookies"), 10);
    std::fs::write(root.join("Profile-a/Network/Cookies-wal"), b"partial").unwrap();
    std::fs::write(root.join("Profile-a/Login Data-journal"), b"partial").unwrap();

    let locked = migrating.rollback().map_err(|e| e.1).unwrap();
    assert_eq!(tree(&root), before, "byte-identical after rollback");
    assert!(matches!(locked.last_plan(), Some(LaunchPlan::Refused { .. })));
    assert_eq!(locked.state(), ProfileState::Refused);
    // The stamp still names the engine that wrote the stores.
    assert_eq!(locked.stamp().unwrap().chromium_major, CR154);
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert_eq!(open.mode(), OpenMode::Refused);
}

#[test]
fn crash_mid_migration_is_recovered_at_the_next_acquire() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR154, "v10", 60);
    session(&root, "1", CR154, "v10", "k1");
    let before = tree(&root);

    {
        let mut locked =
            ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
        locked.plan(engine(CR159, "v11", "k1"));
        let migrating = locked.begin_migration().map_err(|e| e.1).unwrap();
        // The fault: stores changed after the snapshot, then the process "dies" (no commit, no rollback).
        drop_cookies_to(&root.join("Profile-a/Network/Cookies"), 5);
        drop(migrating);
    }
    assert_ne!(tree(&root), before);

    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR159, "v11", "k1"));
    let LaunchPlan::CorruptRecovering {
        reason: RecoveryReason::InterruptedMigration,
        snapshot: Some(_),
        ..
    } = plan
    else {
        panic!("{plan:?}")
    };
    assert_eq!(locked.state(), ProfileState::CorruptRecovering);
    assert!(
        locked.open().is_err_and(|(_, e)| e.to_string().contains("recover")),
        "no open before recovery"
    );
    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    locked.plan(engine(CR159, "v11", "k1"));
    let restored = locked.recover().unwrap();
    assert!(restored.contains(&"Profile-a/Network/Cookies".to_string()));
    assert_eq!(tree(&root), before);
    // Planned again: the migration runs once more, from a whole store.
    assert!(matches!(locked.last_plan(), Some(LaunchPlan::Migrate { from_major: CR154, .. })));
}

#[test]
fn crash_after_commit_inside_chromiums_own_migration_is_recovered_with_its_stamp() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR154, "v10", 60);
    session(&root, "1", CR154, "v10", "k1");
    let before = tree(&root);
    let stamp_path = dir.path().join("Chromium Lifecycle/stamp.json");
    let journal = dir.path().join("Chromium Lifecycle/migration.json");
    {
        let mut locked =
            ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
        locked.plan(engine(CR159, "v11", "k1"));
        let locked =
            locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
        assert!(journal.is_file(), "kept past commit");
        let open = locked.open().map_err(|e| e.1).unwrap();
        // Chromium loads the stores and dies inside its own schema migration: no check_after_open, no close.
        drop_cookies_to(&root.join("Profile-a/Network/Cookies"), 3);
        drop(open);
    }
    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR159, "v11", "k1"));
    assert!(
        matches!(
            plan,
            LaunchPlan::CorruptRecovering { reason: RecoveryReason::InterruptedMigration, .. }
        ),
        "{plan:?}"
    );
    locked.recover().unwrap();
    assert_eq!(tree(&root), before, "stores back");
    let stamp::StampRead::Read(stamp) = stamp::read(&stamp_path) else { panic!("stamp") };
    assert_eq!(
        (stamp.chromium_major, stamp.key_tag.as_str()),
        (CR154, "v10"),
        "stamp back with them"
    );
    assert!(matches!(locked.last_plan(), Some(LaunchPlan::Migrate { from_major: CR154, .. })));
    // This time the first check after open ends the migration.
    let locked =
        locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert!(open.check_after_open(&BTreeMap::from([("Profile-a".to_string(), 60)])).is_none());
    assert!(!journal.exists(), "ended by the first check");
}

#[test]
fn channel_switch_two_bundles_have_independent_roots_locks_and_stamps() {
    let dir = tempfile::tempdir().unwrap();
    let nightly = seed_root(
        &dir.path().join("com.cmuxterm.app.next.nightly"),
        &["Profile-a"],
        CR159,
        "v10",
        40,
    );
    let stable =
        seed_root(&dir.path().join("com.cmuxterm.app.next"), &["Profile-a"], CR154, "v10", 40);
    let stable_before = tree(&stable);

    let mut n = ProfileRoot::new(&nightly, "com.cmuxterm.app.next.nightly", "9")
        .acquire()
        .map_err(|e| e.error)
        .unwrap();
    // The other channel's root is free while this one is held.
    let s = ProfileRoot::new(&stable, "com.cmuxterm.app.next", "1")
        .acquire()
        .map_err(|e| e.error)
        .unwrap();
    assert!(matches!(
        n.plan(engine(CR159, "v10", "kn")),
        LaunchPlan::Migrate { from_major: 0, .. }
    ));
    let n = n.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
    let n = n.open().map_err(|e| e.1).unwrap();
    n.close(None).1.unwrap();
    drop(s);

    let n_stamp = match stamp::read(
        &dir.path().join("com.cmuxterm.app.next.nightly/Chromium Lifecycle/stamp.json"),
    ) {
        stamp::StampRead::Read(s) => s,
        other => panic!("{other:?}"),
    };
    assert_eq!(n_stamp.bundle_id, "com.cmuxterm.app.next.nightly");
    assert_eq!(n_stamp.key_check, "kn");
    assert_eq!(tree(&stable), stable_before, "the other channel's root untouched");
    assert!(!dir.path().join("com.cmuxterm.app.next/Chromium Lifecycle/stamp.json").exists());
}

/// Not a test by itself: the child process of `a_second_process_gets_held_elsewhere_until_the_first_dies`.
#[test]
fn lock_holder_child() {
    let Ok(root) = std::env::var("CMUX_BROWSER_PROFILE_HOLD_ROOT") else { return };
    let _locked =
        ProfileRoot::new(root, "com.child", "child-1").acquire().map_err(|e| e.error).unwrap();
    println!("HELD");
    std::thread::sleep(Duration::from_secs(120));
}

#[test]
fn a_second_process_gets_held_elsewhere_until_the_first_dies() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR159, "v10", 5);
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "lock_holder_child", "--nocapture", "--test-threads=1"])
        .env("CMUX_BROWSER_PROFILE_HOLD_ROOT", &root)
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    assert!(lines.any(|l| l.unwrap().contains("HELD")), "the child took the lock");

    let err = ProfileRoot::new(&root, BUNDLE, "2").acquire().unwrap_err();
    let AcquireError::HeldElsewhere(other) = err.error else { panic!("{:?}", err.error) };
    assert_eq!(other.holder.pid, child.id());
    assert_eq!(other.holder.bundle_id, "com.child");
    assert_eq!(other.holder.app_version, "child-1");
    // Still held after a short wait.
    let err = err.root.wait_for_release(Duration::from_millis(100)).unwrap_err();
    assert!(matches!(err.error, AcquireError::HeldElsewhere(_)));

    child.kill().unwrap(); // SIGKILL: no destructor runs; the kernel drops the flock.
    child.wait().unwrap();
    let locked = err.root.wait_for_release(Duration::from_secs(10)).map_err(|e| e.error).unwrap();
    drop(locked);
}

#[test]
fn handoff_wait_for_release_takes_the_root_when_the_holder_closes() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR159, "v10", 5);
    let mut first = ProfileRoot::new(&root, BUNDLE, "1").acquire().map_err(|e| e.error).unwrap();
    first.plan(engine(CR159, "v10", "k"));
    let first =
        first.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
    let open = first.open().map_err(|e| e.1).unwrap();
    let waiter = std::thread::spawn(move || {
        ProfileRoot::new(&root, BUNDLE, "2")
            .wait_for_release(Duration::from_secs(10))
            .map(|_| ())
            .map_err(|e| format!("{:?}", e.error))
    });
    std::thread::sleep(Duration::from_millis(150));
    open.close(None).1.unwrap();
    waiter.join().unwrap().unwrap();
}

#[test]
fn downgrade_runs_on_a_copy_and_leaves_the_original_byte_identical() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR159, "v10", 50);
    session(&root, "2", CR159, "v10", "k1");
    let before = tree(&root);
    let stamp_before = std::fs::read(dir.path().join("Chromium Lifecycle/stamp.json")).unwrap();

    let mut locked = ProfileRoot::new(&root, BUNDLE, "1").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR154, "v10", "k1"));
    let LaunchPlan::DowngradeCopy { path, stamp_major: CR159, engine_major: CR154, .. } = plan
    else {
        panic!("{plan:?}")
    };
    assert_eq!(path, dir.path().join("Chromium Lifecycle/downgrade-154"));
    assert!(locked.begin_migration().is_err(), "a downgrade never migrates");
    let mut locked = ProfileRoot::new(&root, BUNDLE, "1").acquire().map_err(|e| e.error).unwrap();
    locked.plan(engine(CR154, "v10", "k1"));
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert_eq!(open.state(), ProfileState::DowngradeCopy);
    assert_eq!(open.chromium_root(), path);
    // The old engine writes into its copy.
    drop_cookies_to(&path.join("Profile-a/Network/Cookies"), 1);
    open.close(None).1.unwrap();
    assert_eq!(tree(&path).len(), before.len());
    assert_eq!(tree(&root), before, "original byte-identical");
    assert_eq!(
        std::fs::read(dir.path().join("Chromium Lifecycle/stamp.json")).unwrap(),
        stamp_before
    );

    // A store too new for the engine, whatever the stamp says, is a downgrade too.
    let dir2 = tempfile::tempdir().unwrap();
    let root2 = seed_root(dir2.path(), &[], CR159, "v10", 0);
    write_cookies_versioned(&root2.join("Default/Cookies"), 26, 25, "v10", 30);
    let mut locked = ProfileRoot::new(&root2, BUNDLE, "1").acquire().map_err(|e| e.error).unwrap();
    assert!(matches!(locked.plan(engine(CR159, "v10", "")), LaunchPlan::DowngradeCopy { .. }));
}

#[test]
fn a_changed_key_is_refused_and_snapshotted() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR159, "v10", 50);
    session(&root, "1", CR159, "v10", "key-check-A");
    let before = tree(&root);

    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR159, "v10", "key-check-B"));
    assert!(matches!(plan, LaunchPlan::Refused { .. }), "{plan:?}");
    assert_eq!(locked.state(), ProfileState::Refused);
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert_eq!(open.mode(), OpenMode::Refused);
    assert_eq!(open.state(), ProfileState::Refused);
    let snaps =
        cmux_browser_profile::snapshot::list(&dir.path().join("Chromium Lifecycle/snapshots"));
    assert_eq!(snaps.len(), 2, "the migration's and the refusal's");
    assert_eq!(
        tree(&snaps[0].path).get("Profile-a/Network/Cookies"),
        before.get("Profile-a/Network/Cookies")
    );
    open.close(None).1.unwrap();
    // The old key's verifier stays: the right key opens normally next time.
    let mut locked = ProfileRoot::new(&root, BUNDLE, "3").acquire().map_err(|e| e.error).unwrap();
    assert_eq!(locked.plan(engine(CR159, "v10", "key-check-A")), LaunchPlan::Open);
}

#[test]
fn the_detector_fires_on_a_half_drop_and_not_after_a_recorded_clear() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a", "Profile-b"], CR154, "v10", 100);
    session(&root, "1", CR154, "v10", "k");

    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    locked.plan(engine(CR159, "v11", "k"));
    let locked =
        locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
    let mut open = locked.open().map_err(|e| e.1).unwrap();
    let counts = BTreeMap::from([("Profile-a".to_string(), 50), ("Profile-b".to_string(), 99)]);
    let drop = open.check_after_open(&counts).expect("a 50 % drop");
    assert_eq!((drop.profile.as_str(), drop.before, drop.after), ("Profile-a", 100, 50));
    assert_eq!((drop.from_version.as_str(), drop.to_version.as_str()), ("1", "2"));
    assert_eq!((drop.from_major, drop.to_major), (CR154, CR159));
    assert!(drop.key_tag_changed);
    // Small or slight drops are not reported.
    assert!(open.check_after_open(&BTreeMap::from([("Profile-a".to_string(), 81)])).is_none());

    open.record_clear("Profile-a").unwrap();
    assert!(open.check_after_open(&counts).is_none(), "the person cleared it");
    assert!(
        open.check_after_open(&BTreeMap::from([("Profile-b".to_string(), 10)])).is_some(),
        "others still watched"
    );
    open.close(Some(&BTreeMap::from([
        ("Profile-a".to_string(), 0),
        ("Profile-b".to_string(), 99),
    ])))
    .1
    .unwrap();

    // Next launch compares with the clean close after the clear: 0 -> 0 is no drop.
    let mut locked = ProfileRoot::new(&root, BUNDLE, "3").acquire().map_err(|e| e.error).unwrap();
    assert_eq!(locked.plan(engine(CR159, "v11", "k")), LaunchPlan::Open);
    let open = locked.open().map_err(|e| e.1).unwrap();
    assert!(
        open.check_after_open(&BTreeMap::from([
            ("Profile-a".to_string(), 0),
            ("Profile-b".to_string(), 99)
        ]))
        .is_none()
    );
}

#[test]
fn a_corrupt_store_after_an_unclean_close_is_restored_from_the_newest_snapshot() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR154, "v10", 40);
    session(&root, "1", CR154, "v10", "k");
    // Upgrade (takes a snapshot), open, then "crash": no close.
    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    locked.plan(engine(CR159, "v10", "k"));
    let locked =
        locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
    let good = std::fs::read(root.join("Profile-a/Network/Cookies")).unwrap();
    let open = locked.open().map_err(|e| e.1).unwrap();
    // Chromium loaded the stores (the first check ends the migration), then the app crashed: no close.
    assert!(open.check_after_open(&BTreeMap::from([("Profile-a".to_string(), 40)])).is_none());
    drop(open);
    // The crash tore the cookie file.
    let mut torn = good.clone();
    for b in torn.iter_mut().skip(100).take(4000) {
        *b = 0x5A;
    }
    std::fs::write(root.join("Profile-a/Network/Cookies"), &torn).unwrap();

    let mut locked = ProfileRoot::new(&root, BUNDLE, "2").acquire().map_err(|e| e.error).unwrap();
    let plan = locked.plan(engine(CR159, "v10", "k"));
    let LaunchPlan::CorruptRecovering { reason: RecoveryReason::QuickCheckFailed, stores, .. } =
        plan
    else {
        panic!("{plan:?}")
    };
    assert_eq!(stores, vec!["Profile-a/Network/Cookies".to_string()]);
    let restored = locked.recover().unwrap();
    assert_eq!(restored, vec!["Profile-a/Network/Cookies".to_string()]);
    assert_eq!(std::fs::read(root.join("Profile-a/Network/Cookies")).unwrap(), good);
    assert_eq!(locked.last_plan(), Some(&LaunchPlan::Open));
    let aside = tree(&dir.path().join("Chromium Lifecycle/corrupt"));
    assert_eq!(aside.values().next(), Some(&torn), "the damaged file kept aside");
}

#[test]
fn a_stamp_in_the_root_would_be_a_profile_so_it_never_goes_there() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR159, "v10", 5);
    session(&root, "1", CR159, "v10", "k");
    let names: Vec<_> = std::fs::read_dir(&root)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    let mut names = names;
    names.sort();
    assert_eq!(names, vec!["Local State".to_string(), "Profile-a".to_string()]);
}
