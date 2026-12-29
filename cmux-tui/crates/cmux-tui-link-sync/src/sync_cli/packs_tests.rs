use super::{index_ids, loose_id};

#[test]
fn only_a_loose_objects_path_names_one() {
    let sha1 = format!(".git/objects/ab/{}", "c".repeat(38));
    let sha256 = format!(".git/objects/ab/{}", "c".repeat(62));
    assert_eq!(loose_id(&sha1), Some(format!("ab{}", "c".repeat(38))));
    assert_eq!(loose_id(&sha256), Some(format!("ab{}", "c".repeat(62))));
    for not in [
        ".git/objects/pack/pack-1.pack".to_string(),
        ".git/objects/info/packs".to_string(),
        format!(".git/objects/AB/{}", "c".repeat(38)),
        format!("src/objects/ab/{}", "c".repeat(38)),
        format!(".git/objects/ab/{}", "c".repeat(37)),
    ] {
        assert_eq!(loose_id(&not), None, "{not}");
    }
}

#[test]
fn a_bad_index_names_nothing() {
    assert_eq!(index_ids(b"", 20), None);
    assert_eq!(index_ids(&[0u8; 2000], 20), None);
    let mut header = b"\xfftOc\x00\x00\x00\x02".to_vec();
    header.extend(std::iter::repeat_n(0u8, 1024));
    // No objects: just the two trailing SHA-1 hashes.
    let mut empty = header.clone();
    empty.extend([0u8; 40]);
    assert_eq!(index_ids(&empty, 20), Some(Vec::new()));
    // Says one object, holds none.
    let mut short = header;
    if let Some(last) = short.get_mut(8 + 1023) {
        *last = 1;
    }
    assert_eq!(index_ids(&short, 20), None);
}

#[test]
fn index_ids_decodes_sha1_and_sha256_tables() {
    for width in [20usize, 32] {
        let mut idx = Vec::new();
        idx.extend_from_slice(&[0xff, b't', b'O', b'c']);
        idx.extend_from_slice(&2u32.to_be_bytes());
        for _ in 0..255 {
            idx.extend_from_slice(&0u32.to_be_bytes());
        }
        idx.extend_from_slice(&2u32.to_be_bytes());
        let a: Vec<u8> = (0..width).map(|i| (i as u8).wrapping_mul(17)).collect();
        let b: Vec<u8> = (0..width).map(|i| 0xffu8.wrapping_sub(i as u8)).collect();
        idx.extend_from_slice(&a);
        idx.extend_from_slice(&b);
        idx.resize(idx.len() + 2 * 8 + 2 * width, 0);

        let expected: Vec<String> = [a, b]
            .into_iter()
            .map(|id| id.iter().map(|byte| format!("{byte:02x}")).collect())
            .collect();
        assert_eq!(index_ids(&idx, width), Some(expected));
    }
}

#[test]
fn loose_id_validates_and_joins_sha1_and_sha256() {
    let sha1 = format!(".git/objects/ab/{}", "cd".repeat(19));
    assert_eq!(loose_id(&sha1).as_deref(), Some(format!("ab{}", "cd".repeat(19)).as_str()));
    let sha256 = format!(".git/objects/09/{}", "ef".repeat(31));
    assert_eq!(loose_id(&sha256).as_deref(), Some(format!("09{}", "ef".repeat(31)).as_str()));
    assert_eq!(loose_id(".git/objects/AB/cdef0123456789abcdef0123456789abcdef01"), None);
    assert_eq!(loose_id(".git/objects/ab/short"), None);
    assert_eq!(loose_id("other/ab/cdef0123456789abcdef0123456789abcdef01"), None);
}

#[test]
fn stand_in_matches_values_handles_edge_cases() {
    use super::super::project::{stand_in, stand_in_matches_values};

    for (size, mtime) in [
        (0u64, 0i64),
        (1, -1),
        (u64::MAX, i64::MAX),
        (u64::MAX, i64::MIN),
        (4096, 1_735_000_123_456_789_000),
    ] {
        let token = stand_in(size, mtime);
        assert!(stand_in_matches_values(&token, size, mtime));
        assert!(!stand_in_matches_values(&token, size.wrapping_add(1), mtime));
        assert!(!stand_in_matches_values(&token, size, mtime.wrapping_add(1)));
    }
    assert!(!stand_in_matches_values("projected:s01-n0", 1, 0));
    assert!(!stand_in_matches_values("projected:s1-n+0", 1, 0));
    assert!(!stand_in_matches_values("projected:s1-n0extra", 1, 0));
    assert!(!stand_in_matches_values("not-projected", 0, 0));
}

#[test]
fn base_stage_write_json_handles_escaping_and_negative_mtime() {
    use sha2::{Digest as _, Sha256};
    use std::collections::BTreeMap;

    let weird = "weird/\"quote\"\\tab\t.txt";
    let mut writer = super::super::project::base::BaseStageWriter::new().unwrap();
    writer.push_file("plain/path.rs", 0o644, 128, 1_735_000_000_000_000_000).unwrap();
    writer.push_file(weird, 0o755, 0, -5_000_000).unwrap();
    writer.push_file("min/mtime.bin", 0o600, u64::MAX, i64::MIN).unwrap();
    let mut stage = writer.finish().unwrap();

    let mut json_bytes = Vec::new();
    let hex = stage.write_json(&mut json_bytes, None, &BTreeMap::new()).unwrap();
    let digest = Sha256::digest(&json_bytes);
    let expected_hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex, expected_hex);

    let parsed: serde_json::Value = serde_json::from_slice(&json_bytes).unwrap();
    assert_eq!(parsed["projected"], serde_json::Value::Bool(true));
    assert_eq!(
        parsed["files"]["plain/path.rs"]["sha256"],
        serde_json::Value::String(super::super::project::stand_in(128, 1_735_000_000_000_000_000))
    );
    assert_eq!(
        parsed["files"][weird]["revision"],
        serde_json::Value::String(cmux_tui_git::fs_ops::revision(0, None))
    );
    assert_eq!(
        parsed["files"]["min/mtime.bin"]["sha256"],
        serde_json::Value::String(super::super::project::stand_in(u64::MAX, i64::MIN))
    );
}
