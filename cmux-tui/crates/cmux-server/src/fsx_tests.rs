use std::collections::HashSet;
use std::fs;
use std::path::Path;
use std::time::Duration;

use super::*;

#[test]
fn write_if_changed_skips_identical_and_updates_mode_or_symlink() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("unit.service");
    let body = vec![0x41u8; 10_000];

    assert!(write_if_changed(&path, &body, 0o600).expect("initial create"));
    assert_eq!(fs::read(&path).expect("read"), body);
    #[cfg(unix)]
    assert_eq!(mode_of(&fs::symlink_metadata(&path).expect("meta")), 0o600);

    // Same bytes, same mode -> false (no rewrite).
    assert!(!write_if_changed(&path, &body, 0o600).expect("unchanged"));

    // Same bytes, different mode -> false, mode fixed via fchmod.
    assert!(!write_if_changed(&path, &body, 0o644).expect("mode fix"));
    #[cfg(unix)]
    assert_eq!(mode_of(&fs::symlink_metadata(&path).expect("meta")), 0o644);

    // Same length, different byte at end -> true, updated.
    let mut modified = body.clone();
    if let Some(last) = modified.last_mut() {
        *last = 0x42;
    }
    assert!(write_if_changed(&path, &modified, 0o644).expect("same len edit"));
    assert_eq!(fs::read(&path).expect("read modified"), modified);

    // Different length -> true, updated.
    assert!(write_if_changed(&path, "short".as_bytes(), 0o644).expect("short edit"));
    assert_eq!(fs::read(&path).expect("read short"), "short".as_bytes());

    // Symlink pointing to a file with identical bytes must still be replaced, never followed.
    #[cfg(unix)]
    {
        let target = dir.path().join("target.txt");
        fs::write(&target, "short".as_bytes()).expect("write target");
        let link = dir.path().join("link.service");
        std::os::unix::fs::symlink(&target, &link).expect("symlink");
        assert!(write_if_changed(&link, "short".as_bytes(), 0o600).expect("replace symlink"));
        let meta = fs::symlink_metadata(&link).expect("link meta");
        assert!(meta.is_file() && !meta.file_type().is_symlink());
        assert_eq!(fs::read(&target).expect("target untouched"), "short".as_bytes());
    }
}

#[test]
fn make_read_only_and_remove_tree_preserve_exec_and_ignore_symlinks() {
    let dir = tempfile::tempdir().expect("tempdir");
    let tree = dir.path().join("pkg");
    let sub = tree.join("bin");
    fs::create_dir_all(&sub).expect("mkdir");
    let exe = sub.join("tool");
    let dat = tree.join("data.txt");
    atomic_write(&exe, b"#!/bin/sh\n", 0o755).expect("write exe");
    atomic_write(&dat, "hello".as_bytes(), 0o644).expect("write dat");
    let outside = dir.path().join("outside.txt");
    fs::write(&outside, "keep".as_bytes()).expect("write outside");
    #[cfg(unix)]
    std::os::unix::fs::symlink(&outside, tree.join("ext")).expect("symlink");

    make_read_only(&tree).expect("make_read_only");
    // Second call is idempotent (skips already read-only chmods).
    make_read_only(&tree).expect("make_read_only again");
    #[cfg(unix)]
    {
        assert_eq!(mode_of(&fs::symlink_metadata(&exe).expect("exe meta")), 0o555);
        assert_eq!(mode_of(&fs::symlink_metadata(&dat).expect("dat meta")), 0o444);
        assert_eq!(mode_of(&fs::symlink_metadata(&sub).expect("sub meta")), 0o555);
        assert_eq!(mode_of(&fs::symlink_metadata(&tree).expect("tree meta")), 0o555);
    }

    remove_tree(&tree).expect("remove_tree");
    assert!(!exists_no_follow(&tree));
    assert_eq!(fs::read(&outside).expect("outside preserved"), "keep".as_bytes());
}

#[test]
fn temp_sibling_and_prune_pins_behave_cleanly() {
    let dir = tempfile::tempdir().expect("tempdir");
    let base = dir.path().join("current");
    let mut names = HashSet::new();
    for _ in 0..64 {
        let sib = temp_sibling(&base, "tmp");
        assert!(names.insert(sib), "temp_sibling must generate unique names");
    }

    let keep = dir.path().join("unrelated.txt");
    fs::write(&keep, "stay".as_bytes()).expect("write unrelated");
    #[cfg(unix)]
    {
        swap_symlink(&base, Path::new("profiles/0")).expect("init link");
        for i in 1..=6u64 {
            swap_symlink_pinned(&base, Path::new(&format!("profiles/{i}"))).expect("pin swap");
        }
        prune_pins(&base, Duration::from_secs(3600), 2).expect("prune");
        let pin_count = fs::read_dir(dir.path())
            .expect("read_dir")
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().starts_with(".current.pin."))
            .count();
        assert_eq!(pin_count, 2);
        assert!(keep.is_file());
    }
}
