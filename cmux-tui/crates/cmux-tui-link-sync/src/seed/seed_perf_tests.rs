use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use crate::seed::lfs::{
    LfsFile, Pointer, ls_tree_candidates, object_path, parse_cat_file_batch, parse_pointer,
    stage_objects,
};
use crate::seed::plan::submodule_entries;
use crate::seed::{hex_json_name, hex_lower_32};

#[test]
fn hex_stack_helpers_match_format_across_all_byte_values() {
    for base in (0u16..256).step_by(32) {
        let mut digest = [0u8; 32];
        for (i, slot) in digest.iter_mut().enumerate() {
            *slot = (base as usize + i) as u8;
        }
        let expected: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(std::str::from_utf8(&hex_lower_32(&digest)).unwrap(), expected);
        assert_eq!(
            std::str::from_utf8(&hex_json_name(&digest)).unwrap(),
            format!("{expected}.json")
        );
    }
}

#[test]
fn parse_pointer_rejects_version_suffix_and_malformed_fields() {
    let oid = "a".repeat(64);
    let good = format!("version https://git-lfs.github.com/spec/v1\noid sha256:{oid}\nsize 42\n");
    assert_eq!(parse_pointer(good.as_bytes()), Some(Pointer { oid: oid.clone(), size: 42 }));
    // Trailing characters on version line must be rejected even though prefix matches.
    let bad_ver =
        format!("version https://git-lfs.github.com/spec/v1-extra\noid sha256:{oid}\nsize 42\n");
    assert_eq!(parse_pointer(bad_ver.as_bytes()), None);
    // Uppercase hex OID rejected.
    let upper = format!(
        "version https://git-lfs.github.com/spec/v1\noid sha256:{}\nsize 42\n",
        "A".repeat(64)
    );
    assert_eq!(parse_pointer(upper.as_bytes()), None);
    // Missing size rejected without panicking.
    let no_size = format!("version https://git-lfs.github.com/spec/v1\noid sha256:{oid}\n");
    assert_eq!(parse_pointer(no_size.as_bytes()), None);
}

#[test]
fn ls_tree_candidates_filters_mode_kind_and_size() {
    let mut listing = Vec::new();
    listing.extend_from_slice(
        b"100644 blob 1111111111111111111111111111111111111111     130\tsmall.bin\0",
    );
    listing.extend_from_slice(
        b"100755 blob 2222222222222222222222222222222222222222    1024\texec.bin\0",
    );
    listing.extend_from_slice(
        b"100644 blob 3333333333333333333333333333333333333333    1025\tbig.bin\0",
    );
    listing.extend_from_slice(
        b"120000 blob 4444444444444444444444444444444444444444      12\tlink.bin\0",
    );
    listing.extend_from_slice(
        b"160000 commit 5555555555555555555555555555555555555555       -\tsubmod\0",
    );
    assert_eq!(
        ls_tree_candidates(&listing),
        vec![
            ("1111111111111111111111111111111111111111".to_string(), "small.bin".to_string()),
            ("2222222222222222222222222222222222222222".to_string(), "exec.bin".to_string()),
        ]
    );
}

#[test]
fn parse_cat_file_batch_handles_missing_and_truncated() {
    let oid = "b".repeat(64);
    let ptr = format!("version https://git-lfs.github.com/spec/v1\noid sha256:{oid}\nsize 9\n");
    let mut batch = Vec::new();
    batch.extend_from_slice(b"deadbeef missing\n");
    batch.extend_from_slice(format!("cafe blob {}\n", ptr.len()).as_bytes());
    batch.extend_from_slice(ptr.as_bytes());
    batch.push(b'\n');
    let cands = vec![
        ("deadbeef".to_string(), "gone.bin".to_string()),
        ("cafe".to_string(), "ok.bin".to_string()),
    ];
    let parsed = parse_cat_file_batch(&batch, cands).unwrap();
    assert_eq!(parsed, vec![("ok.bin".to_string(), Pointer { oid, size: 9 })]);

    let trunc = b"cafe blob 100\nshort";
    assert!(parse_cat_file_batch(trunc, vec![("cafe".into(), "x".into())]).is_err());
}

#[test]
fn object_path_matches_path_join_for_edge_inputs() {
    let oid = "ab12".to_string() + &"0".repeat(60);
    for base in [Path::new("/tmp/lfs"), Path::new("/tmp/lfs/"), Path::new("")] {
        let expected: PathBuf = base.join("objects").join("ab").join("12").join(&oid);
        assert_eq!(object_path(base, &oid), expected);
    }
    assert_eq!(object_path(Path::new("/tmp/lfs"), "xyz"), Path::new("/tmp/lfs/objects/xyz"));
}

#[test]
fn stage_objects_streams_large_blob_and_cleans_up_corrupt_temp() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("src");
    let dst = tmp.path().join("dst");
    // Larger than the 512 KiB streaming buffer to exercise multi-chunk hashing.
    let payload: Vec<u8> = (0..(700 * 1024)).map(|i| (i % 251) as u8).collect();
    let digest: [u8; 32] = Sha256::digest(&payload).into();
    let oid = std::str::from_utf8(&hex_lower_32(&digest)).unwrap().to_owned();
    let src_file = object_path(&src, &oid);
    std::fs::create_dir_all(src_file.parent().unwrap()).unwrap();
    std::fs::write(&src_file, &payload).unwrap();

    let files = vec![LfsFile {
        path: "weights.bin".into(),
        oid: oid.clone(),
        size: payload.len() as u64,
        present: true,
    }];
    assert_eq!(stage_objects(&files, &src, &dst).unwrap(), payload.len() as u64);
    assert_eq!(std::fs::read(object_path(&dst, &oid)).unwrap(), payload);

    // Corrupt object leaves neither destination file nor stray temp file behind.
    let mut corrupt = payload;
    corrupt[0] ^= 0xff;
    std::fs::write(&src_file, &corrupt).unwrap();
    let dst_bad = tmp.path().join("dst_bad");
    assert!(stage_objects(&files, &src, &dst_bad).is_err());
    let bad_to = object_path(&dst_bad, &oid);
    assert!(!bad_to.exists());
    let leftover: Vec<_> = std::fs::read_dir(bad_to.parent().unwrap()).unwrap().collect();
    assert!(leftover.is_empty(), "stray temp files left after mismatch: {leftover:?}");

    // Uppercase OID is rejected even when bytes match lowercase digest.
    let upper_files = vec![LfsFile {
        path: "weights.bin".into(),
        oid: oid.to_uppercase(),
        size: 1,
        present: true,
    }];
    let upper_src = object_path(&src, &upper_files[0].oid);
    std::fs::create_dir_all(upper_src.parent().unwrap()).unwrap();
    std::fs::write(&upper_src, b"x").unwrap();
    assert!(stage_objects(&upper_files, &src, &tmp.path().join("dst_upper")).is_err());
}

#[test]
fn submodule_entries_extracts_only_gitlinks() {
    let staged = concat!(
        "100644 1111111111111111111111111111111111111111 0\tsrc/a.rs\0",
        "160000 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 0\tvendor/sub1\0",
        "120000 2222222222222222222222222222222222222222 0\tlink\0",
        "160000\tno_meta\0",
        "1600000 bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb 0\tnot_gitlink\0",
    );
    let got: Vec<(&[u8], &[u8])> = submodule_entries(staged.as_bytes()).collect();
    assert_eq!(
        got,
        vec![
            (&b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"[..], &b"vendor/sub1"[..]),
            (&b""[..], &b"no_meta"[..]),
        ]
    );
}
