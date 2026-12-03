use super::*;

const LISTED: i64 = 1_700_000_000_500_000_000;

#[test]
fn a_change_time_after_the_listing_began_is_touched_and_one_before_it_is_not() {
    assert!(touched_since(Some(LISTED), 1_700_000_000, 500_000_001));
    assert!(!touched_since(Some(LISTED), 1_700_000_000, 500_000_000));
    assert!(!touched_since(Some(LISTED), 1_600_000_000, 7));
}

#[test]
fn a_listing_time_that_is_not_known_makes_every_file_touched() {
    assert!(touched_since(None, 0, 0));
    assert!(touched_since(None, 1_600_000_000, 7));
}

#[test]
fn a_disk_that_keeps_whole_seconds_counts_the_listings_own_second() {
    // Changed 0.4 s after the listing began, stamped at the start of that second.
    assert!(touched_since(Some(LISTED), 1_700_000_000, 0));
    assert!(touched_since(Some(LISTED), 1_699_999_999, 0));
    assert!(!touched_since(Some(LISTED), 1_699_999_998, 0));
}

fn mac_file(size: u64, mtime_ns: i64, touched: bool) -> MacStat {
    MacStat { kind: Kind::File, size, mode: 0o644, mtime_ns, link: None, touched }
}

/// A manifest of one file, `a.txt`, of `size` bytes at time 5.
fn manifest(size: u64) -> Manifest {
    use cmux_projection::manifest::Item;
    let item =
        Item { path: "a.txt".into(), kind: Kind::File, mode: 0o644, size, mtime_ns: 5, link: None };
    Manifest::build(1, vec![item]).unwrap()
}

#[test]
fn only_a_touched_file_with_the_listed_size_and_time_gets_the_second_look() {
    let folder = tempfile::tempdir().unwrap();
    let manifest = manifest(3);
    // Its time differs: the plan sees that by itself. A new path: nothing was listed.
    let mut mac = BTreeMap::from([
        ("a.txt".to_owned(), mac_file(3, 9, true)),
        ("new.txt".to_owned(), mac_file(3, 5, true)),
    ]);
    let looked = recheck(folder.path(), &manifest, &mut mac).unwrap();
    assert_eq!((looked.files, looked.changed), (0, 0));
    assert!(mac.values().all(|now| !now.touched));
}

#[test]
fn a_touched_file_with_the_listed_bytes_is_unchanged_and_one_with_other_bytes_is_not() {
    use sha2::Digest as _;
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("a.txt"), b"abc").unwrap();
    let mut listed = manifest(3);
    let index = listed.resolve("a.txt").unwrap();
    listed.set_hash(index, sha2::Sha256::digest(b"abc").into()).unwrap();
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let looked = recheck(folder.path(), &listed, &mut mac).unwrap();
    assert_eq!((looked.files, looked.bytes, looked.changed), (1, 3, 0));
    assert!(!mac["a.txt"].touched);

    std::fs::write(folder.path().join("a.txt"), b"xyz").unwrap();
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let looked = recheck(folder.path(), &listed, &mut mac).unwrap();
    assert_eq!((looked.files, looked.changed, looked.no_base), (1, 1, 0));
    assert!(mac["a.txt"].touched);
}

#[test]
fn a_touched_file_stays_touched_when_the_listing_has_no_hash_of_it() {
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("a.txt"), b"abc").unwrap();
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let looked = recheck(folder.path(), &manifest(3), &mut mac).unwrap();
    assert_eq!((looked.files, looked.bytes, looked.changed, looked.no_base), (1, 3, 1, 1));
    assert!(mac["a.txt"].touched);
}

#[test]
fn an_empty_file_is_never_looked_at_again() {
    let folder = tempfile::tempdir().unwrap();
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(0, 5, true))]);
    let looked = recheck(folder.path(), &manifest(0), &mut mac).unwrap();
    assert_eq!(looked.files, 0);
    assert!(!mac["a.txt"].touched);
}

#[test]
fn a_record_from_before_the_listing_time_was_kept_reads_its_manifests_time() {
    let records = tempfile::tempdir().unwrap();
    std::fs::write(records.path().join("p.manifest"), b"x").unwrap();
    let found =
        Recorded { name: "p".into(), remote: "/r".into(), local: "/l".into(), listed_at_ns: None };
    let at = listed_at(&found, records.path()).unwrap();
    assert!(at > 1_600_000_000_000_000_000 && at <= now_ns().unwrap());
    // A record with the time says it; one from a clock now behind it is not trusted.
    let kept = Recorded { listed_at_ns: Some(7), ..found.clone() };
    assert_eq!(listed_at(&kept, records.path()), Some(7));
    let ahead = Recorded { listed_at_ns: Some(i64::MAX), ..found };
    assert_eq!(listed_at(&ahead, records.path()), None);
}
