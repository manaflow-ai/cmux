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

#[test]
fn wave156_hex_helpers_match_format_across_boundaries() {
    let all: Vec<u8> = (0u8..=255).collect();
    for len in [0usize, 1, 8, 12, 16, 32, 63, 64, 65, 127, 128, 129, 256] {
        let slice = all.get(..len).unwrap();
        let expected: String = slice.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(crate::hex_lower(slice), expected);
        let mut buf = String::from("pre:");
        crate::push_hex_lower(&mut buf, slice);
        assert_eq!(buf, format!("pre:{expected}"));
    }
    let dig: [u8; 32] = std::array::from_fn(|i| (i as u8).wrapping_mul(13).wrapping_add(7));
    let expected: String = dig.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(crate::hex_lower_32(&dig).as_slice(), expected.as_bytes());
}

#[test]
fn wave156_credential_scan_matches_case_and_non_utf8_edges() {
    use crate::git_ops::checkpoint::scan::credential;

    for yes in [
        b".env".as_slice(),
        b"dir/.ENV",
        b"dir/.env.local",
        b"dir/.ENV.PROD",
        b".ssh/ID_ED25519",
        b"certs/server.PEM",
        b"a/\xff.pem",
        b".env.\xff",
        b"id_rsa\xff",
    ] {
        assert!(credential(yes), "expected credential: {yes:?}");
    }
    for no in [
        b"src/main.rs".as_slice(),
        b".env.example",
        b".ENV.TEMPLATE",
        b".ssh/id_ed25519.pub",
        b".ssh/ID_RSA.PUB",
        b"\xff.env",
        b"README.md",
    ] {
        assert!(!credential(no), "unexpected credential: {no:?}");
    }
}

#[test]
fn wave156_list_entries_matches_unicode_and_partial_limits() {
    use serde_json::json;

    let sample = vec![
        ("zebra.rs", false),
        ("Alpha", true),
        ("alpha", true),
        ("beta.txt", false),
        ("Äpfel.txt", false),
        ("äpfel.txt", false),
        ("apfel.txt", false),
        ("Straße.md", false),
        ("ΟΣ", false),
        ("οσ", false),
        ("ος", false),
        ("dir_b", true),
        ("Dir_A", true),
    ];
    let reference = |mut ch: Vec<(&str, bool)>, lim: usize| -> Vec<serde_json::Value> {
        ch.sort_by(|l, r| {
            r.1.cmp(&l.1)
                .then_with(|| l.0.to_lowercase().cmp(&r.0.to_lowercase()))
                .then_with(|| l.0.cmp(r.0))
        });
        ch.iter()
            .take(lim)
            .map(|(n, d)| json!({"name": n, "kind": if *d { "directory" } else { "file" }}))
            .collect()
    };
    for lim in [0usize, 1, 3, 5, sample.len(), sample.len() + 5] {
        assert_eq!(
            crate::git_ops::list::entries(sample.clone(), lim),
            reference(sample.clone(), lim),
            "mismatch at limit={lim}"
        );
    }
}

#[test]
fn wave156_pr_remote_marker_and_fsname_edges() {
    use crate::git_ops::pr_review_github::{PullRef, marker};
    use sha2::{Digest as _, Sha256};

    let pr = PullRef { owner: "Manaflow-AI".to_owned(), repo: "Cmux".to_owned(), number: 7 };
    assert!(pr.is_remote("https://github.com/manaflow-ai/cmux.git"));
    assert!(pr.is_remote("  HTTPS://GITHUB.COM/Manaflow-AI/CMUX.GIT/  "));
    assert!(pr.is_remote("git@github.com:manaflow-ai/cmux"));
    assert!(pr.is_remote("ssh://git@github.com/manaflow-ai/cmux.git"));
    assert!(!pr.is_remote("https://gitlab.com/manaflow-ai/cmux.git"));
    assert!(!pr.is_remote("https://github.com/manaflow-ai/cmux/extra"));

    let digest = Sha256::digest(b"my-key");
    let expected_id: String = digest.iter().take(12).map(|b| format!("{b:02x}")).collect();
    assert_eq!(marker("my-key"), format!("<!-- cmux-review:{expected_id} -->"));

    assert_eq!(
        crate::projection::fsname_for(Some("/Users/dev/My Repo (1)/café~_+-.")),
        "cmux-projection:/Users/dev/My%20Repo%20%281%29/caf%C3%A9~_+-."
    );
    assert_eq!(crate::projection::fsname_for(Some("bad\npath")), "cmux-projection");
}
