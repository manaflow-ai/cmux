use super::*;

#[test]
fn disk_fits_counts_sparse_growth_and_reserve() {
    const MIB: u64 = 1 << 20;
    assert!(disk_fits(10 * MIB, 4 * MIB, 6).is_ok());
    let full = disk_fits(10 * MIB, 5 * MIB, 6).unwrap_err();
    assert!(full.contains("10 MiB free"), "{full}");
    assert!(disk_fits(0, u64::MAX, u64::MAX).is_err(), "saturates, no overflow");
}

#[test]
fn sparse_owed_is_length_less_allocated() {
    let dir = std::env::temp_dir().join(format!("cmux-vmd-sparse-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let f = dir.join("disk");
    let file = std::fs::File::create(&f).unwrap();
    file.set_len(64 << 20).unwrap();
    let owed = sparse_owed_bytes(&f);
    assert!(owed > 60 << 20 && owed <= 64 << 20, "{owed}");
    assert_eq!(sparse_owed_bytes(&dir.join("missing")), 0);
    std::fs::remove_file(&f).unwrap();
    std::fs::remove_dir(&dir).unwrap();
}
