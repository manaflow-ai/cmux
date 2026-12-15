use super::{
    BranchHeaders, LineCounts, NameStatus, blob_fingerprints, branch_headers, file_list, find_byte,
    name_status, numstat, patches, patches_and_fingerprints, truncate_patch,
};

#[test]
fn blob_fingerprints_cover_hunk_and_binary_sections() {
    let patch = concat!(
        "diff --git a/src/a.txt b/src/a.txt\n",
        "index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644\n",
        "--- a/src/a.txt\n+++ b/src/a.txt\n",
        "@@ -1 +1 @@\n-old\n+new\n",
        "diff --git a/assets/logo.png b/assets/logo.png\n",
        "index aaaaaaa..bbbbbbb 100644\n",
        "Binary files a/assets/logo.png and b/assets/logo.png differ\n",
    );
    let values = blob_fingerprints(patch.as_bytes());
    assert_eq!(values.len(), 2);
    assert_eq!(values[0].0, "src/a.txt");
    assert_eq!(values[1].0, "assets/logo.png");
    assert_eq!(values[0].1, "blob:8df14ed8");
    assert!(values.iter().all(|(_, fingerprint)| fingerprint.starts_with("blob:")));
    assert_ne!(values[0].1, values[1].1);
}

#[test]
fn patches_and_fingerprints_match_individual_parsers_across_edge_cases() {
    let patch = concat!(
        "diff --git a/src/mod.rs b/src/mod.rs\n",
        "old mode 100644\n",
        "new mode 100755\n",
        "index 1111111..2222222 100755\n",
        "--- a/src/mod.rs\n",
        "+++ b/src/mod.rs\n",
        "@@ -1,2 +1,3 @@\n",
        " context\n",
        "+diff --git a/fake b/fake\n",
        "+++ b/not-a-header\n",
        "diff --git a/removed.txt b/removed.txt\n",
        "deleted file mode 100644\n",
        "index 3333333..0000000\n",
        "--- a/removed.txt\n",
        "+++ /dev/null\n",
        "@@ -1 +0,0 @@\n",
        "-bye\n",
        "diff --git \"a/dir/quote\\040name.txt\" \"b/dir/quote\\040name.txt\"\n",
        "new file mode 100644\n",
        "index 0000000..4444444\n",
        "--- /dev/null\n",
        "+++ \"b/dir/quote\\040name.txt\"\n",
        "@@ -0,0 +1 @@\n",
        "+hi\n",
        "diff --git a/bin/pic.png b/bin/pic.png\n",
        "index 5555555..6666666 100644\n",
        "Binary files a/bin/pic.png and b/bin/pic.png differ\n",
        "diff --cc merge.rs\n",
        "index 7777777,8888888..9999999\n",
        "--- a/merge.rs\n",
        "+++ b/merge.rs\n",
        "@@@ -1,1 -1,1 +1,1 @@@\n",
        "++merged\n",
    );
    let parsed = patches_and_fingerprints(patch.as_bytes());
    let (both_patches, both_fps) = (parsed.patches, parsed.fingerprints);
    assert_eq!(both_patches, patches(patch.as_bytes()));
    assert_eq!(both_fps, blob_fingerprints(patch.as_bytes()));

    let patch_paths: Vec<&str> = both_patches.iter().map(|(p, _)| p.as_str()).collect();
    assert_eq!(patch_paths, vec!["src/mod.rs", "removed.txt", "dir/quote name.txt", "merge.rs"]);
    assert!(both_patches[0].1.starts_with("@@ -1,2 +1,3 @@\n"));
    assert!(both_patches[0].1.contains("+diff --git a/fake b/fake\n"));

    let fp_paths: Vec<&str> = both_fps.iter().map(|(p, _)| p.as_str()).collect();
    assert_eq!(
        fp_paths,
        vec!["src/mod.rs", "removed.txt", "dir/quote name.txt", "bin/pic.png", "merge.rs"]
    );
}

#[test]
fn name_status_numstat_branch_headers_and_file_list_parse_nul_records() {
    let ns = b"M\0a.rs\0A\0b.rs\0D\0c.rs\0R100\0old.rs\0new.rs\0C090\0src.rs\0dst.rs\0";
    assert_eq!(
        name_status(ns),
        vec![
            NameStatus { path: "a.rs".into(), previous_path: None, status: "modified" },
            NameStatus { path: "b.rs".into(), previous_path: None, status: "added" },
            NameStatus { path: "c.rs".into(), previous_path: None, status: "deleted" },
            NameStatus {
                path: "new.rs".into(),
                previous_path: Some("old.rs".into()),
                status: "renamed",
            },
            NameStatus { path: "dst.rs".into(), previous_path: None, status: "added" },
        ]
    );

    let num = b"10\t2\ta.rs\0-\t-\tbin.png\x003\t1\t\0old.rs\0new.rs\0";
    let counts = numstat(num);
    assert_eq!(counts.get("a.rs"), Some(&Some(LineCounts { additions: 10, deletions: 2 })));
    assert_eq!(counts.get("bin.png"), Some(&None));
    assert_eq!(counts.get("new.rs"), Some(&Some(LineCounts { additions: 3, deletions: 1 })));

    let status = concat!(
        "# branch.oid deadbeef\0",
        "# branch.head main\0",
        "# branch.upstream origin/main\0",
        "# branch.ab +4 -2\0",
        "? untracked.txt\0",
    );
    assert_eq!(
        branch_headers(status.as_bytes()),
        BranchHeaders {
            head: Some("deadbeef".into()),
            branch: Some("main".into()),
            upstream: Some("origin/main".into()),
            ahead: 4,
            behind: 2,
        }
    );

    assert_eq!(file_list(b"a.rs\0sub/\0\0dir/b.rs\0"), vec!["a.rs", "dir/b.rs"]);

    let mut cut = String::from("line1\nline2\nline3\n");
    assert!(truncate_patch(&mut cut, 10));
    assert_eq!(cut, "line1\n");
}

#[test]
fn swar_find_byte_matches_position_at_every_lane() {
    for needle in [0u8, b'\n', b'\t'] {
        for pos in 0..20 {
            let mut buf = vec![b'x'; 24];
            buf[pos] = needle;
            assert_eq!(find_byte(&buf, needle), Some(pos), "needle={needle} pos={pos}");
        }
        assert_eq!(find_byte(&[b'x'; 24], needle), None);
        assert_eq!(find_byte(&[], needle), None);
    }
}

#[test]
fn numstat_counts_parse_like_str_parse() {
    // `str::parse::<u64>`, which numstat used before the SWAR rewrite, takes one leading `+`.
    let counts = numstat(b"+7\t+0\ta\0+\t1\tb\0++1\t1\tc\0");
    assert_eq!(counts.get("a"), Some(&Some(LineCounts { additions: 7, deletions: 0 })));
    assert_eq!(counts.get("b"), Some(&None));
    assert_eq!(counts.get("c"), Some(&None));
}

#[test]
fn a_header_line_that_names_no_path_does_not_stop_the_path_search() {
    // The first `+++` line has no `b/` prefix; the path is the next `+++` line's, as the
    // per-line parsers found it before the single-pass rewrite.
    let patch = concat!(
        "diff --git a/src/mod.rs b/src/mod.rs\n",
        "index 1111111..2222222 100644\n",
        "+++ --- a/src/mod.rs\n",
        "+++ b/src/mod.rs\n",
        "@@ -1 +1 @@\n",
        "-a\n",
        "+b\n",
        "diff --git a/bin.png b/bin.png\n",
        "index 3333333..4444444 100644\n",
        "Binary files a/bin.png and c/bin.png differ\n",
        "Binary files a/bin.png and b/bin.png differ\n",
    );
    let parsed = patches_and_fingerprints(patch.as_bytes());
    let patch_paths: Vec<&str> = parsed.patches.iter().map(|(p, _)| p.as_str()).collect();
    assert_eq!(patch_paths, vec!["src/mod.rs"]);
    let fp_paths: Vec<&str> = parsed.fingerprints.iter().map(|(p, _)| p.as_str()).collect();
    assert_eq!(fp_paths, vec!["src/mod.rs", "bin.png"]);
    assert_eq!(parsed.patches, patches(patch.as_bytes()));
    assert_eq!(parsed.fingerprints, blob_fingerprints(patch.as_bytes()));
}

#[test]
fn index_and_mode_lines_trim_like_str_trim_end() {
    // The fingerprint hashes the index and mode lines without trailing whitespace, as
    // `str::trim_end` defines it: a vertical tab is whitespace there.
    let plain =
        "diff --git a/x b/x\nindex 1111111..2222222 100644\nold mode 100644\nnew mode 100755\n";
    let padded = "diff --git a/x b/x\nindex 1111111..2222222 100644\x0b \nold mode 100644\x0b\nnew mode 100755\x0c\r\n";
    assert_eq!(blob_fingerprints(padded.as_bytes()), blob_fingerprints(plain.as_bytes()));
    assert_eq!(blob_fingerprints(plain.as_bytes()).len(), 1);
}
