use super::*;

fn make_snapshot(seq: u64, files: usize, touched_idx: usize) -> Snapshot {
    let mut paths = BTreeMap::new();
    for i in 0..files {
        let sha = if i == touched_idx { format!("{seq:064x}") } else { format!("{i:064x}") };
        paths.insert(
            format!("crates/pkg/src/module_{i:04}.rs"),
            Held::File { sha256: sha, permissions: 0o644 },
        );
    }
    let mut touched = BTreeSet::new();
    touched.insert(format!("crates/pkg/src/module_{touched_idx:04}.rs"));
    Snapshot {
        version: 1,
        seq,
        at: 1_700_000_000 + seq,
        action: "push".into(),
        restored: None,
        paths,
        git: None,
        touched,
        moved_git: false,
    }
}

#[test]
fn hex_lut_newest_single_file_and_undo_has_changes_match_baseline() {
    let sample = [0x00u8, 0x0f, 0x10, 0xab, 0xcd, 0xef, 0x55, 0xff];
    let expected: String = sample.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex(&sample), expected);

    // Canonical seq filenames -> fast single-file read_newest_snapshot matches full list.
    let dir = tempfile::tempdir().expect("tempdir");
    for seq in 1..=8u64 {
        let snap = make_snapshot(seq, 16, (seq as usize) % 16);
        let bytes = serde_json::to_vec(&snap).expect("json");
        std::fs::write(dir.path().join(format!("{seq:016}.json")), bytes).expect("write");
    }
    let fast = read_newest_snapshot(dir.path()).expect("fast").expect("some");
    let full = read_dir_snapshots(dir.path()).expect("full");
    assert_eq!(Some(&fast), full.last());

    // Fallback when a non-seq .json file exists with a higher seq inside.
    let extra = make_snapshot(42, 16, 3);
    std::fs::write(dir.path().join("custom.json"), serde_json::to_vec(&extra).expect("json"))
        .expect("write custom");
    let fallback = read_newest_snapshot(dir.path()).expect("fallback").expect("some");
    assert_eq!(fallback.seq, 42);

    // Fallback when highest canonical filename is corrupt JSON.
    std::fs::remove_file(dir.path().join("custom.json")).expect("rm");
    std::fs::write(dir.path().join("0000000000000099.json"), b"{corrupt").expect("corrupt");
    let after_corrupt = read_newest_snapshot(dir.path()).expect("after_corrupt").expect("some");
    assert_eq!(after_corrupt.seq, 8);

    // Verify has_changes and plan parity across all pairs.
    let newest_snap = full.last().expect("last");
    for snap in &full {
        let (changing, git) = plan(&full, snap);
        assert_eq!(has_changes(&full, newest_snap, snap), !changing.is_empty() || git);
        assert!(changing.windows(2).all(|w| w[0] < w[1]), "plan paths must be strictly sorted");
    }
}
