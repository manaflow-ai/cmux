use super::*;
use cmux_projection::manifest::Item;

fn file(path: &str) -> Item {
    Item { path: path.into(), kind: Kind::File, mode: 0o644, size: 1, mtime_ns: 1, link: None }
}

#[test]
fn a_new_path_belongs_to_the_nearest_repository_the_manifest_lists() {
    let manifest = Manifest::build(
        1,
        vec![file("top.txt"), file("app/.git/HEAD"), file("app/src/a.rs"), file(".git/HEAD")],
    )
    .unwrap();
    assert_eq!(repository_of(&manifest, "app/src/new.rs").as_deref(), Some("app"));
    assert_eq!(repository_of(&manifest, "app/target/x.o").as_deref(), Some("app"));
    assert_eq!(repository_of(&manifest, "notes/n.md").as_deref(), Some(""));
    let plain = Manifest::build(1, vec![file("notes/n.md")]).unwrap();
    assert_eq!(repository_of(&plain, "notes/new.md"), None);
}

#[test]
fn ignored_new_paths_stay_on_the_machine_and_edits_of_listed_files_never_do() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path().join("app");
    std::fs::create_dir_all(&repo).unwrap();
    let init = std::process::Command::new("git").arg("-C").arg(&repo).args(["init", "-q"]).status();
    assert!(init.unwrap().success());
    std::fs::write(repo.join(".gitignore"), "target/\n*.log\n").unwrap();
    let manifest = Manifest::build(
        1,
        vec![file("app/.git/HEAD"), file("app/.gitignore"), file("app/debug.log")],
    )
    .unwrap();
    let write = |path: &str, kind: Kind, replaces: Option<Kind>| way_back::Write {
        path: path.into(),
        kind,
        mode: 0o644,
        link: None,
        replaces,
    };
    let mut plan = Plan {
        writes: vec![
            write("app/target", Kind::Dir, None),
            write("app/target/debug/x.o", Kind::File, None),
            write("app/new.log", Kind::File, None),
            write("app/src/new.rs", Kind::File, None),
            // A file the manifest listed comes back even when git would ignore it now.
            write("app/debug.log", Kind::File, Some(Kind::File)),
        ],
        ..Plan::default()
    };
    let ignored = keep_ignored_home(root.path(), &manifest, &mut plan).unwrap();
    // The outermost ignored paths: a file under an ignored folder goes with it.
    assert_eq!(ignored, ["app/new.log", "app/target"]);
    let kept: Vec<&str> = plan.writes.iter().map(|write| write.path.as_str()).collect();
    assert_eq!(kept, ["app/src/new.rs", "app/debug.log"]);
}

#[test]
fn detach_record_preserves_manual_names_and_disambiguates_shared_folders() {
    let record = |name: &str| Recorded {
        name: name.to_owned(),
        remote: "/remote/shared".into(),
        local: "/local/shared".into(),
        listed_at_ns: None,
    };
    let manual = record("manual");
    assert_eq!(detach_record([manual.clone()].into_iter(), None).unwrap(), manual);
    let other = record("chat-page-key");
    let records = [manual.clone(), other.clone()];
    assert!(detach_record(records.clone().into_iter(), None).is_err());
    assert!(detach_record(records.clone().into_iter(), Some("chat-removing")).is_err());
    assert_eq!(detach_record(records.into_iter(), Some(&other.name)).unwrap(), other);
}

#[test]
fn detach_reports_server_cleanup_failure_without_losing_the_detached_state() {
    let detached = json!({"data": {"mark": "retained-edits", "was_mounted": true}});
    let failure = anyhow::anyhow!("permission denied").context("opening the registration lock");
    let answer = detached_answer(&detached, Err(failure));
    assert_eq!(answer["ok"], false);
    assert_eq!(answer["detached"], true);
    assert_eq!(answer["mark"], "retained-edits");
    assert_eq!(answer["was_mounted"], true);
    assert_eq!(answer["server_stopped"], false);
    assert_eq!(answer["error_code"], "projection.stop_failed");
    assert_eq!(
        answer["error"],
        "the folder detached, but its server could not be stopped: opening the registration lock: permission denied"
    );
}

#[test]
fn detach_distinguishes_stopping_its_server_from_leaving_a_replacement_running() {
    let detached = json!({"data": {"mark": "retained-edits", "was_mounted": false}});
    for stopped in [false, true] {
        let answer = detached_answer(&detached, Ok(stopped));
        assert_eq!(answer["ok"], true);
        assert_eq!(answer["detached"], true);
        assert_eq!(answer["server_stopped"], stopped);
        assert_eq!(answer["was_mounted"], false);
        assert!(answer.get("error").is_none());
    }
}

#[test]
fn files_come_over_in_bounded_batches_in_order() {
    let paths: Vec<String> = (0..10_000).map(|n| format!("f{n:05}")).collect();
    let runs = batches(&paths, |_| 1);
    assert_eq!(runs.iter().map(|run| run.len()).collect::<Vec<_>>(), [4096, 4096, 1808]);
    assert_eq!(runs.concat(), paths);

    // Bytes cut too, and a file past the byte bound goes alone rather than never.
    let paths: Vec<String> = ["a", "huge", "b", "c"].map(String::from).to_vec();
    let size = |path: &str| if path == "huge" { BATCH_BYTES * 2 } else { BATCH_BYTES / 2 };
    let runs = batches(&paths, size);
    assert_eq!(runs, [&paths[0..1], &paths[1..2], &paths[2..4]]);
    assert!(batches(&[], |_| 0).is_empty());
}

#[test]
fn a_folder_moved_more_than_once_comes_back_from_the_projection_it_serves_else_the_newest() {
    let record = |name: &str| Recorded {
        name: name.to_owned(),
        remote: "/remote/probe".into(),
        local: "/local/probe".into(),
        listed_at_ns: None,
    };
    // A move whose machine was deleted before Bring Back left its record (oldest first here).
    let stale = record("chat-move-p153e26cb1e2512a6-18ecb371360a72a0");
    let newer = record("chat-move-p153e26cb1e2512a6-18ecd0aa00000000");
    let newest = record("chat-move-p153e26cb1e2512a6-18ecd5ff00000000");
    let all = vec![stale.clone(), newer.clone(), newest.clone()];
    assert_eq!(pick(all.clone(), None), Some(newest.clone()));
    assert_eq!(pick(all.clone(), Some(&newer.name)), Some(newer));
    assert_eq!(pick(all.clone(), Some("chat-move-gone")), Some(newest));
    assert_eq!(pick(vec![stale.clone()], None), Some(stale));
    assert_eq!(pick(Vec::new(), Some("x")), None);
}

/// Bring Back's three-way per file (Leo: "what else do we need for moving to cloud and back to
/// work?"): the base is the listing Move to Cloud took, the Mac's file now and the machine's
/// upper layer now. Changed only on the machine: the machine's comes back. Changed only here:
/// this Mac's stays. Changed on both (a delete counts): a conflict, this Mac's file kept where it
/// is and the machine's beside it as `NAME.cmux-sync-conflict`; never an overwrite.
mod three_way {
    use std::os::unix::fs::MetadataExt as _;
    use std::path::Path;
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    use cmux_projection::manifest::Item;
    use cmux_projection::way_back::{Upper, Why};

    use super::*;

    fn now_ns() -> i64 {
        let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        i64::try_from(since.as_nanos()).unwrap()
    }

    /// Writes `files` in `root`, then lists them as Move to Cloud does: the manifest, and when the
    /// listing began.
    fn listed(root: &Path, files: &[(&str, &str)]) -> (Manifest, i64) {
        for (path, text) in files {
            std::fs::write(root.join(path), text).unwrap();
        }
        // Every file's change time is before the listing began.
        std::thread::sleep(Duration::from_millis(20));
        let at = now_ns();
        let items = files
            .iter()
            .map(|(path, _)| {
                let meta = std::fs::metadata(root.join(path)).unwrap();
                Item {
                    path: (*path).into(),
                    kind: Kind::File,
                    mode: local::permissions_of(meta.mode()),
                    size: meta.len(),
                    mtime_ns: meta.mtime() * 1_000_000_000 + meta.mtime_nsec(),
                    link: None,
                }
            })
            .collect();
        std::thread::sleep(Duration::from_millis(20));
        (Manifest::build(1, items).unwrap(), at)
    }

    /// An edit on this Mac that keeps the file's size and modification time (a tool that
    /// restores times; `cp -p`; a disk that keeps whole seconds).
    fn edit_keeping_size_and_time(path: &Path, text: &str) {
        let before = std::fs::metadata(path).unwrap();
        assert_eq!(before.len(), text.len() as u64, "the edit keeps the size");
        std::fs::write(path, text).unwrap();
        let file = std::fs::File::options().write(true).open(path).unwrap();
        file.set_modified(before.modified().unwrap()).unwrap();
        drop(file);
        let after = std::fs::metadata(path).unwrap();
        assert_eq!(
            (after.len(), after.modified().unwrap()),
            (before.len(), before.modified().unwrap())
        );
    }

    /// Bring Back of the machine's upper layer (`cloud`: each file it wrote, and the paths it
    /// deleted) into `root`, planned and applied as `run` does, with no machine to dial.
    fn bring_back_offline(
        root: &Path,
        manifest: &Manifest,
        listed_at: i64,
        cloud: &[(&str, &str)],
        deleted: &[&str],
    ) -> (Plan, Applied) {
        let written_at = now_ns();
        let upper: Vec<Upper> = cloud
            .iter()
            .map(|(path, text)| Upper {
                path: (*path).into(),
                kind: Kind::File,
                size: text.len() as u64,
                mode: 0o644,
                mtime_ns: written_at,
                link: None,
            })
            .collect();
        let whiteouts: Vec<String> = deleted.iter().map(|path| (*path).to_owned()).collect();
        let touched = way_back::touched(manifest, &upper, &whiteouts);
        let (mac, _) = mac_now(root, manifest, &touched, Some(listed_at)).unwrap();
        let plan = way_back::plan(manifest, &upper, &whiteouts, &mac, &names::folded_path);
        let scratch = tempfile::tempdir().unwrap();
        let received = scratch.path().join("upper");
        std::fs::create_dir_all(&received).unwrap();
        for (path, text) in cloud {
            std::fs::write(received.join(path), text).unwrap();
        }
        let staging = Staging::make(scratch.path()).unwrap();
        let applied = apply(root, &staging, &received, manifest, &plan).unwrap();
        (plan, applied)
    }

    fn read(root: &Path, path: &str) -> String {
        std::fs::read_to_string(root.join(path)).unwrap()
    }

    fn whys(plan: &Plan) -> Vec<(&str, Why)> {
        plan.conflicts.iter().map(|c| (c.path.as_str(), c.why.clone())).collect()
    }

    #[test]
    fn a_mac_edit_keeping_size_and_time_and_a_cloud_edit_is_a_conflict_and_both_are_kept() {
        let folder = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(folder.path()).unwrap();
        let (manifest, listed_at) = listed(&root, &[("a.txt", "base!")]);
        edit_keeping_size_and_time(&root.join("a.txt"), "MAC!!");

        let (plan, applied) =
            bring_back_offline(&root, &manifest, listed_at, &[("a.txt", "cloud")], &[]);

        assert_eq!(read(&root, "a.txt"), "MAC!!", "this Mac's edit is never overwritten");
        assert_eq!(whys(&plan), [("a.txt", Why::ChangedOnMac)]);
        assert_eq!(applied.beside["a.txt"].as_deref(), Some("a.txt.cmux-sync-conflict"));
        assert_eq!(read(&root, "a.txt.cmux-sync-conflict"), "cloud");
        assert_eq!(applied.written, 0);
    }

    #[test]
    fn a_change_made_only_on_the_cloud_comes_back() {
        let folder = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(folder.path()).unwrap();
        let (manifest, listed_at) = listed(&root, &[("b.txt", "base"), ("same.txt", "same")]);

        let (plan, applied) =
            bring_back_offline(&root, &manifest, listed_at, &[("b.txt", "cloud edit")], &[]);

        assert!(plan.conflicts.is_empty(), "{plan:?}");
        assert_eq!(applied.written, 1);
        assert_eq!(read(&root, "b.txt"), "cloud edit");
        assert_eq!(read(&root, "same.txt"), "same");
        assert!(!root.join("b.txt.cmux-sync-conflict").exists());
    }

    #[test]
    fn a_change_made_only_on_the_mac_stays() {
        let folder = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(folder.path()).unwrap();
        let (manifest, listed_at) =
            listed(&root, &[("c.txt", "base"), ("kept.txt", "base"), ("other.txt", "base")]);
        std::fs::write(root.join("c.txt"), "a longer mac edit").unwrap();
        edit_keeping_size_and_time(&root.join("kept.txt"), "MAC!");

        let (plan, _) =
            bring_back_offline(&root, &manifest, listed_at, &[("other.txt", "cloud")], &[]);

        assert!(plan.conflicts.is_empty(), "{plan:?}");
        assert_eq!(read(&root, "c.txt"), "a longer mac edit");
        assert_eq!(read(&root, "kept.txt"), "MAC!");
        assert_eq!(read(&root, "other.txt"), "cloud");
    }

    #[test]
    fn a_delete_on_one_side_and_an_edit_on_the_other_is_a_conflict_never_a_lost_edit() {
        let folder = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(folder.path()).unwrap();
        let (manifest, listed_at) = listed(
            &root,
            &[("gone-here.txt", "base"), ("gone-there.txt", "base"), ("gone-there2.txt", "base")],
        );
        // Deleted on this Mac, edited on the machine.
        std::fs::remove_file(root.join("gone-here.txt")).unwrap();
        // Edited on this Mac (one keeping its size and time), deleted on the machine.
        edit_keeping_size_and_time(&root.join("gone-there.txt"), "MAC!");
        std::fs::write(root.join("gone-there2.txt"), "a longer mac edit").unwrap();

        let (plan, applied) = bring_back_offline(
            &root,
            &manifest,
            listed_at,
            &[("gone-here.txt", "cloud edit")],
            &["gone-there.txt", "gone-there2.txt"],
        );

        assert!(plan.deletes.is_empty(), "{plan:?}");
        assert_eq!(
            whys(&plan),
            [
                ("gone-here.txt", Why::GoneOnMac),
                ("gone-there.txt", Why::DeletedHereChangedThere),
                ("gone-there2.txt", Why::DeletedHereChangedThere),
            ]
        );
        assert_eq!(read(&root, "gone-there.txt"), "MAC!");
        assert_eq!(read(&root, "gone-there2.txt"), "a longer mac edit");
        // The machine's edit of what this Mac deleted is kept beside, never dropped.
        assert_eq!(
            applied.beside["gone-here.txt"].as_deref(),
            Some("gone-here.txt.cmux-sync-conflict")
        );
        assert_eq!(read(&root, "gone-here.txt.cmux-sync-conflict"), "cloud edit");
        assert!(!root.join("gone-here.txt").exists());
    }
}
