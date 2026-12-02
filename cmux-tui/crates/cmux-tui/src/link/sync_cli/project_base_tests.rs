use super::*;

const LISTED: i64 = 1_700_000_000_500_000_000;

#[test]
fn a_change_time_after_the_listing_began_or_within_coarse_slack_is_touched() {
    assert!(touched_since(Some(LISTED), 1_700_000_000, 500_000_001));
    assert!(touched_since(Some(LISTED), 1_700_000_000, 500_000_000));
    // Within 100 ms coarse kernel clock slack: still counts as touched.
    assert!(touched_since(Some(LISTED), 1_700_000_000, 450_000_000));
    // Well before listing started: untouched.
    assert!(!touched_since(Some(LISTED), 1_700_000_000, 300_000_000));
    assert!(!touched_since(Some(LISTED), 1_600_000_000, 7));
}

#[test]
fn a_listing_time_that_is_not_known_makes_every_file_touched() {
    assert!(touched_since(None, 0, 0));
    assert!(touched_since(None, 1_600_000_000, 7));
}

#[test]
fn a_disk_that_keeps_whole_seconds_counts_the_listings_own_second() {
    assert!(touched_since(Some(LISTED), 1_700_000_000, 0));
    assert!(touched_since(Some(LISTED), 1_699_999_999, 0));
    assert!(!touched_since(Some(LISTED), 1_699_999_998, 0));
}

fn mac_file(size: u64, mtime_ns: i64, touched: bool) -> MacStat {
    MacStat { kind: Kind::File, size, mode: 0o644, mtime_ns, link: None, touched }
}

fn manifest(size: u64) -> Manifest {
    use cmux_projection::manifest::Item;
    Manifest::build(
        1,
        vec![Item {
            path: "a.txt".into(),
            kind: Kind::File,
            mode: 0o644,
            size,
            mtime_ns: 5,
            link: None,
        }],
    )
    .unwrap()
}

#[test]
fn only_a_touched_file_with_the_listed_size_and_time_gets_the_second_look() {
    let folder = tempfile::tempdir().unwrap();
    let nowhere = folder.path().join("no-socket");
    let manifest = manifest(3);
    let mut mac = BTreeMap::from([
        ("a.txt".to_owned(), mac_file(3, 9, true)),
        ("new.txt".to_owned(), mac_file(3, 5, true)),
    ]);
    let (looked, _) = recheck(&nowhere, "p", folder.path(), &manifest, &mut mac).unwrap();
    assert_eq!(looked, Rechecked::default());
    assert!(mac.values().all(|now| !now.touched));
}

#[test]
fn a_touched_file_stays_touched_when_no_base_digest_is_known() {
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("a.txt"), b"abc").unwrap();
    let nowhere = folder.path().join("no-socket");
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let (looked, _) = recheck(&nowhere, "p", folder.path(), &manifest(3), &mut mac).unwrap();
    assert_eq!((looked.files, looked.bytes, looked.changed, looked.no_base), (1, 3, 1, 1));
    assert!(mac["a.txt"].touched);
}

#[test]
fn a_touched_file_uses_manifest_hash_without_dialing_the_machine() {
    use sha2::Digest as _;
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("a.txt"), b"abc").unwrap();
    let nowhere = folder.path().join("no-socket");
    let mut m = manifest(3);
    let digest: [u8; 32] = sha2::Sha256::digest(b"abc").into();
    m.set_hash(m.resolve("a.txt").unwrap(), digest).unwrap();

    // Same bytes: touched cleared.
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let (looked, _) = recheck(&nowhere, "p", folder.path(), &m, &mut mac).unwrap();
    assert_eq!((looked.files, looked.changed, looked.no_base), (1, 0, 0));
    assert!(!mac["a.txt"].touched);

    // Different bytes of same length: touched stays set (conflict).
    std::fs::write(folder.path().join("a.txt"), b"xyz").unwrap();
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(3, 5, true))]);
    let (looked, _) = recheck(&nowhere, "p", folder.path(), &m, &mut mac).unwrap();
    assert_eq!((looked.files, looked.changed, looked.no_base), (1, 1, 0));
    assert!(mac["a.txt"].touched);
}

#[test]
fn an_empty_file_is_never_looked_at_again() {
    let folder = tempfile::tempdir().unwrap();
    let nowhere = folder.path().join("no-socket");
    let mut mac = BTreeMap::from([("a.txt".to_owned(), mac_file(0, 5, true))]);
    let (looked, _) = recheck(&nowhere, "p", folder.path(), &manifest(0), &mut mac).unwrap();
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
    let kept = Recorded { listed_at_ns: Some(7), ..found.clone() };
    assert_eq!(listed_at(&kept, records.path()), Some(7));
    let ahead = Recorded { listed_at_ns: Some(i64::MAX), ..found };
    assert_eq!(listed_at(&ahead, records.path()), None);
}
