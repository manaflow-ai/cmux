use super::*;
use std::fs;
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

fn sh(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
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

fn write(path: &Path, bytes: usize) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, vec![b'x'; bytes]).unwrap();
}

/// A checkout with an ignored `target/`, a tracked source file and an untracked note.
fn checkout() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    sh(dir.path(), &["init", "-q"]);
    fs::write(dir.path().join(".gitignore"), "target/\n").unwrap();
    write(&dir.path().join("Cargo.toml"), 10);
    write(&dir.path().join("src/main.rs"), 20);
    sh(dir.path(), &["add", "-A"]);
    sh(dir.path(), &["commit", "-qm", "init"]);
    write(&dir.path().join("target/debug/big"), 4096);
    write(&dir.path().join("notes.txt"), 5);
    dir
}

fn old(path: &Path) {
    let t = SystemTime::now() - Duration::from_secs(8 * 24 * 60 * 60);
    fs::File::options().write(true).open(path).unwrap().set_modified(t).unwrap();
}

fn on(home: &Path) -> ApplyOptions {
    ApplyOptions { enabled: true, home: home.to_path_buf(), never_delete: NeverDelete::default() }
}

#[test]
fn off_by_default_removes_nothing() {
    let dir = checkout();
    let out = apply(dir.path(), &Options::default(), &ApplyOptions::default());
    assert!(!out.enabled);
    assert_eq!(out.plan.items.len(), 1, "{:?}", out.plan);
    assert!(out.removed.is_empty());
    assert!(out.notice.is_none());
    assert!(dir.path().join("target/debug/big").exists());
}

#[test]
fn on_removes_build_output_and_stale_cache_and_keeps_the_rest() {
    let dir = checkout();
    let cache = tempfile::tempdir().unwrap();
    write(&cache.path().join("stale/blob"), 2048);
    old(&cache.path().join("stale/blob"));
    write(&cache.path().join("fresh/blob"), 100);
    // A folder's own time counts as a change too; age the stale folder after writing into it.
    let t = SystemTime::now() - Duration::from_secs(8 * 24 * 60 * 60);
    fs::File::open(cache.path().join("stale")).unwrap().set_modified(t).unwrap();

    let options = Options { cache_roots: vec![cache.path().to_path_buf()], ..Options::default() };
    let out = apply(dir.path(), &options, &on(dir.path()));
    assert_eq!(out.removed.len(), 2, "{out:?}");
    assert!(!dir.path().join("target").exists());
    assert!(!cache.path().join("stale").exists());
    assert!(cache.path().join("fresh/blob").exists());
    assert!(dir.path().join("src/main.rs").exists());
    assert!(dir.path().join("notes.txt").exists());
    assert_eq!(out.freed_bytes, 4096 + 2048);
    let notice = out.notice.unwrap();
    assert!(notice.contains("1 build folder, 1 cache unused for a week"), "{notice}");
    assert!(notice.contains("the checkout was not touched"), "{notice}");
}

#[test]
fn apply_keeps_incomplete_cache_trees_and_later_entries() {
    let dir = checkout();
    let initial = crate::paused_clean::plan(dir.path(), &Options::default());
    let cache = tempfile::tempdir().unwrap();
    let stale = cache.path().join("a-old");
    let mixed = cache.path().join("b-old-folder");
    let later = cache.path().join("c-fresh");
    write(&stale, 16);
    old(&stale);
    write(&mixed.join("fresh"), 32);
    let t = SystemTime::now() - Duration::from_secs(8 * 24 * 60 * 60);
    fs::File::open(&mixed).unwrap().set_modified(t).unwrap();
    write(&later, 64);

    // Sorted cache entries. Only the stale file and the old folder's own
    // timestamp fit. Its fresh child and the last entry lie beyond the limit.
    let opts = Options {
        cache_roots: vec![cache.path().to_path_buf()],
        max_entries: initial.entries + 2,
        ..Options::default()
    };
    let out = apply(dir.path(), &opts, &on(dir.path()));
    assert!(out.plan.partial);
    assert!(!stale.exists(), "the completed stale entry remains eligible");
    assert_eq!(fs::read(mixed.join("fresh")).unwrap(), vec![b'x'; 32]);
    assert_eq!(fs::read(&later).unwrap(), vec![b'x'; 64]);
    assert_eq!(out.freed_bytes, initial.reclaim_bytes + 16);
    assert_eq!(out.plan.reclaim_bytes, out.freed_bytes);
}

#[test]
fn never_delete_keeps_a_planned_item() {
    let dir = checkout();
    let mut options = on(dir.path());
    options.never_delete = NeverDelete::from_globs([format!("{}/target", dir.path().display())]);
    let out = apply(dir.path(), &Options::default(), &options);
    assert!(out.removed.is_empty(), "{out:?}");
    assert_eq!(out.kept.len(), 1);
    assert!(out.kept[0].why.starts_with("never-delete"), "{:?}", out.kept);
    assert!(dir.path().join("target/debug/big").exists());
    assert!(out.notice.is_none());
}

#[test]
fn an_item_outside_its_folders_or_a_link_is_kept() {
    let dir = checkout();
    let elsewhere = tempfile::tempdir().unwrap();
    write(&elsewhere.path().join("x"), 1);
    let options = Options::default();
    let stray = Item { path: elsewhere.path().join("x"), bytes: 1, why: Why::BuildOutput };
    assert!(check(dir.path(), &options, &on(dir.path()), &stray).is_err());
    let link = dir.path().join("target/link");
    std::os::unix::fs::symlink(elsewhere.path(), &link).unwrap();
    let linked = Item { path: link, bytes: 0, why: Why::BuildOutput };
    assert_eq!(check(dir.path(), &options, &on(dir.path()), &linked), Err("a link".to_owned()));
    let root = Item { path: dir.path().to_path_buf(), bytes: 0, why: Why::BuildOutput };
    assert!(check(dir.path(), &options, &on(dir.path()), &root).is_err());
    assert!(elsewhere.path().join("x").exists());
}

#[test]
fn notice_names_the_disk_past_its_included_size() {
    let plan = Plan {
        items: Vec::new(),
        reclaim_bytes: 0,
        checkout_bytes: 0,
        included_bytes: 20 << 30,
        cap_bytes: 64 << 30,
        over_included_after: 3 << 30,
        entries: 0,
        partial: false,
        build_output_skipped: None,
        elapsed_ms: 0,
    };
    let removed = vec![Item { path: "/x".into(), bytes: 1 << 30, why: Why::BuildOutput }];
    let line = notice(&removed, 1 << 30, &plan).unwrap();
    assert_eq!(
        line,
        "Auto-clean freed 1.0 GiB on the paused disk (1 build folder); the checkout was not \
         touched. It still uses 3.0 GiB past the 20.0 GiB included."
    );
}
