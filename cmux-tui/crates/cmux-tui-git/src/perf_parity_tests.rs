//! Parity tests for Wave 91 fast paths across `fs_ops::frame_command`,
//! `fs_ops` directory listing/filtering/natural sort/stat, `git_ops::fingerprint`,
//! and `git_ops::worktree_include::copy`.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;

use serde_json::json;

use crate::fs_ops::{self, FsService, Roots};
use crate::git_ops::worktree_include;

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "cmux-tui-git-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn frame_command_zero_dom_parity() {
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read","path":"/a"}"#), Some("fs.read"));
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.\u0073tat","path":"/a"}"#), Some("fs.stat"));
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.symlink","path":"/a"}"#), Some("fs.symlink"));
    // Non-fs fast-path reject
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"git.status","data":"hello"}"#), None);
    // Protocol frames are never fs adapter frames (even with null value)
    assert_eq!(fs_ops::frame_command(r#"{"protocol":null,"cmd":"fs.read"}"#), None);
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read","protocol":"v2"}"#), None);
    // Duplicate cmd keys: last key wins, matching serde_json::Value
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read","cmd":"fs.write"}"#), Some("fs.write"));
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read","cmd":123}"#), None);
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read","cmd":null}"#), None);
    // Non-object and malformed JSON
    assert_eq!(fs_ops::frame_command(r#"["fs.read"]"#), None);
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read"} trailing"#), None);
    assert_eq!(fs_ops::frame_command(r#"{"cmd":"fs.read""#), None);
}

#[test]
fn fs_list_natural_sort_filter_and_cached_stat_parity() {
    let dir = temp_dir("fs-list-parity");
    fs::write(dir.join(".hidden_dot"), b"h").unwrap();
    fs::write(dir.join("item_2.txt"), b"a").unwrap();
    fs::write(dir.join("item_10.txt"), b"b").unwrap();
    fs::write(dir.join("Item_02.txt"), b"c").unwrap();
    fs::write(dir.join("café_2.txt"), b"d").unwrap();
    fs::write(dir.join("café_10.txt"), b"e").unwrap();

    let svc = FsService::new(Roots::new(vec![dir.clone()]));
    let dir_str = dir.to_string_lossy().to_string();

    // Hidden=false skips dotfiles; natural sort orders 2 before 10 with raw tie-break.
    let res = svc
        .call(
            "owner-1",
            "fs.list",
            json!({
                "path": dir_str,
                "limit": 100,
                "sort": { "key": "name", "dir": "asc" },
                "filter": { "hidden": false }
            }),
        )
        .unwrap();
    let names: Vec<&str> =
        res["entries"].as_array().unwrap().iter().map(|e| e["name"].as_str().unwrap()).collect();
    assert_eq!(
        names,
        vec!["café_2.txt", "café_10.txt", "Item_02.txt", "item_2.txt", "item_10.txt"]
    );

    // Case-insensitive query matches both ASCII and Unicode names cleanly.
    let filtered = svc
        .call(
            "owner-1",
            "fs.list",
            json!({
                "path": dir_str,
                "limit": 100,
                "sort": { "key": "name", "dir": "asc" },
                "filter": { "hidden": true, "query": "ITEM_" }
            }),
        )
        .unwrap();
    let fnames: Vec<&str> = filtered["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert_eq!(fnames, vec!["Item_02.txt", "item_2.txt", "item_10.txt"]);

    // Repeated stat calls return identical owner_display (cached user_name).
    let file_path = dir.join("item_2.txt").to_string_lossy().to_string();
    let s1 = svc.stat(&file_path).unwrap();
    let s2 = svc.stat(&file_path).unwrap();
    assert_eq!(s1.owner_display, s2.owner_display);
    assert_eq!(s1.entry.size, Some(1));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn worktree_include_cached_parent_copy_preserves_modes_negations_and_existing() {
    let base = temp_dir("wt-copy-parity");
    let src = base.join("src");
    let dst = base.join("dst");
    fs::create_dir_all(src.join("nested/sub")).unwrap();
    fs::create_dir_all(&dst).unwrap();

    fs::write(src.join("nested/keep.env"), b"A=1\n").unwrap();
    fs::write(src.join("nested/drop.env"), b"SECRET=1\n").unwrap();
    fs::write(src.join("nested/sub/run.sh"), b"#!/bin/sh\n").unwrap();
    fs::set_permissions(src.join("nested/sub/run.sh"), fs::Permissions::from_mode(0o755)).unwrap();

    // Existing file in dst must be kept (not overwritten)
    fs::create_dir_all(dst.join("nested")).unwrap();
    fs::write(dst.join("nested/keep.env"), b"EXISTING\n").unwrap();

    let patterns = worktree_include::parse(["nested/", "!nested/drop.env"]);
    let report = worktree_include::copy(&src, &dst, &patterns, &|| false);
    assert_eq!(report.copied, 1);
    assert_eq!(report.kept, 1);
    assert!(report.problems.is_empty());
    assert_eq!(fs::read_to_string(dst.join("nested/keep.env")).unwrap(), "EXISTING\n");
    assert!(!dst.join("nested/drop.env").exists());
    assert_eq!(
        fs::metadata(dst.join("nested/sub/run.sh")).unwrap().permissions().mode() & 0o111,
        0o111
    );

    let _ = fs::remove_dir_all(&base);
}
