use super::*;
use std::fs;
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

fn sh(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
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

fn old_tree(root: &Path) {
    let t = SystemTime::now() - Duration::from_secs(30 * 24 * 60 * 60);
    let mut stack = vec![root.to_path_buf()];
    let mut all = Vec::new();
    while let Some(path) = stack.pop() {
        if fs::symlink_metadata(&path).unwrap().is_dir() {
            for entry in fs::read_dir(&path).unwrap().flatten() {
                stack.push(entry.path());
            }
        }
        all.push(path);
    }
    all.sort_by_key(|path| std::cmp::Reverse(path.components().count()));
    for path in all {
        fs::File::open(&path).unwrap().set_modified(t).unwrap();
    }
}

#[test]
fn cache_roots_never_remove_agent_transcripts() {
    let dir = checkout();
    let home = tempfile::tempdir().unwrap();
    let claude = home.path().join(".claude/projects/-p/session.jsonl");
    let codex = home.path().join(".codex/sessions/2026/01/02/rollout.jsonl");
    write(&claude, 256);
    write(&codex, 256);
    old_tree(&home.path().join(".claude"));
    old_tree(&home.path().join(".codex"));
    let options = Options {
        cache_roots: vec![home.path().join(".claude"), home.path().join(".codex")],
        ..Options::default()
    };
    let out = apply(dir.path(), &options, &on(home.path()));
    assert!(claude.exists(), "{out:?}");
    assert!(codex.exists(), "{out:?}");
    assert!(!dir.path().join("target").exists(), "{out:?}");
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
fn cache_roots_overlapping_the_checkout_keep_personal_files() {
    let dir = checkout();
    let root = dir.path();
    let outside = tempfile::tempdir().unwrap();
    assert!(!crate::paused_clean::separate_cache(root, root.parent().unwrap()));
    let alias = outside.path().join("alias");
    std::os::unix::fs::symlink(root.join("src"), &alias).unwrap();
    let separate = outside.path().join("cache");
    write(&separate.join("old"), 32);
    old(&separate.join("old"));
    old(&root.join("src/main.rs"));
    old(&root.join("notes.txt"));
    let options = Options {
        cache_roots: vec![root.to_path_buf(), root.join("src"), alias, separate.clone()],
        ..Options::default()
    };
    let result = apply(root, &options, &on(root));
    let caches: Vec<_> = result.plan.items.iter().filter(|i| i.why == Why::StaleCache).collect();
    assert_eq!(caches.len(), 1, "{result:?}");
    assert!(!separate.join("old").exists());
    assert!(root.join("notes.txt").exists());
    assert!(root.join("src/main.rs").exists());
    assert!(!root.join("target").exists(), "ordinary ignored output stays eligible");
}

#[test]
fn cache_overlap_is_checked_again_at_removal() {
    let dir = checkout();
    let root = dir.path();
    let outside = tempfile::tempdir().unwrap();
    let cache = outside.path().join("cache");
    write(&cache.join("main.rs"), 1);
    let options = Options { cache_roots: vec![cache.clone()], ..Options::default() };
    let item = Item { path: cache.join("main.rs"), bytes: 1, why: Why::StaleCache };
    assert!(check(root, &options, &on(root), &item).is_ok());
    fs::rename(&cache, outside.path().join("previous")).unwrap();
    std::os::unix::fs::symlink(root.join("src"), &cache).unwrap();
    assert!(check(root, &options, &on(root), &item).is_err());
    assert!(root.join("src/main.rs").exists());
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

#[test]
fn paused_cleanup_keeps_both_sides_of_a_nested_repository_boundary() {
    let dir = checkout();
    let root = dir.path();
    fs::write(root.join(".gitignore"), "target/\n.vendor/\n").unwrap();
    let nested = root.join(".vendor/app");
    fs::create_dir_all(&nested).unwrap();
    sh(&nested, &["init", "-q"]);
    write(&nested.join("Cargo.toml"), 1);
    write(&nested.join("target/source"), 5);
    sh(&nested, &["add", "-f", "target/source"]);
    let child = root.join("target/child");
    sh(root, &["worktree", "add", "--detach", child.to_str().unwrap()]);
    fs::write(child.join("src/main.rs"), "draft").unwrap();
    write(&root.join("other/Cargo.toml"), 1);
    write(&root.join("other/target/debug/big"), 4096);

    let out = apply(root, &Options::default(), &on(root));
    assert_eq!(out.plan.items.len(), 1, "{out:?}");
    assert!(!root.join("other/target").exists());
    assert_eq!(fs::read_to_string(child.join("src/main.rs")).unwrap(), "draft");
    assert!(nested.join("target/source").is_file());
}

#[test]
fn paused_cleanup_rechecks_the_output_before_removal() {
    let dir = checkout();
    let root = dir.path();
    let options = Options::default();
    let item = plan(root, &options).items.pop().unwrap();
    assert!(check(root, &options, &on(root), &item).is_ok());
    fs::create_dir_all(root.join("target/new/.git")).unwrap();
    assert!(check(root, &options, &on(root), &item).is_err());
}
