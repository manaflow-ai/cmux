use super::*;

fn file(path: &str, size: u64) -> Item {
    Item { path: path.into(), kind: Kind::File, mode: 0o644, size, mtime_ns: 7, link: None }
}

#[test]
fn a_manifest_resolves_every_path_and_lists_folders_in_name_order() {
    let manifest = Manifest::build(
        1,
        vec![
            file("src/b.rs", 3),
            file("src/a.rs", 2),
            file("README.md", 10),
            Item {
                path: "link".into(),
                kind: Kind::Link,
                mode: 0o777,
                size: 0,
                mtime_ns: 1,
                link: Some("README.md".into()),
            },
        ],
    )
    .unwrap();
    let src = manifest.resolve("src").unwrap();
    assert_eq!(manifest.entry(src).unwrap().kind, Kind::Dir);
    let (_, children) = manifest.children(src);
    let names: Vec<&str> = children.iter().map(|entry| entry.name.as_str()).collect();
    assert_eq!(names, ["a.rs", "b.rs"]);
    let b = manifest.resolve("src/b.rs").unwrap();
    assert_eq!(manifest.path_of(b), "src/b.rs");
    assert_eq!(manifest.entry(b).unwrap().size, 3);
    assert_eq!(manifest.entry(manifest.resolve("link").unwrap()).unwrap().size, 9);
    assert_eq!(manifest.resolve("src/c.rs"), None);
    assert_eq!(manifest.totals(), (3, 15));
}

#[test]
fn a_manifest_survives_the_wire_and_a_tampered_one_is_refused() {
    let manifest = Manifest::build(1, vec![file("a/b/c", 1), file("a/d", 2)]).unwrap();
    let bytes = manifest.encode().unwrap();
    assert_eq!(Manifest::decode(&bytes).unwrap(), manifest);

    let mut bad = manifest.clone();
    bad.entries[1].children = 99;
    assert!(Manifest::decode(&bad.encode().unwrap()).is_err());
    let mut bad = manifest.clone();
    bad.entries.last_mut().unwrap().name = "..".into();
    assert!(Manifest::decode(&bad.encode().unwrap()).is_err());
    let mut bad = manifest;
    bad.entries[2].parent = 0;
    assert!(Manifest::decode(&bad.encode().unwrap()).is_err());
}

#[test]
fn a_compressed_manifest_is_bounded_before_deserialization() {
    let compressed = zstd::encode_all(vec![0_u8; 4097].as_slice(), 1).unwrap();
    assert!(Manifest::decode_with_limit(&compressed, 4096).is_err());
}

#[test]
fn a_bad_or_doubled_path_is_refused() {
    assert!(Manifest::build(1, vec![file("../x", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("a//b", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("a", 1), file("a", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("a", 1), file("a/b", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("a/b", 1), file("a", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("Foo", 1), file("foo", 1)]).is_err());
    assert!(Manifest::build(1, vec![file("Dir/Foo", 1), file("dir/foo", 1)]).is_err());
}

#[test]
fn wire_manifests_cannot_bypass_case_collision_checks() {
    let mut manifest = Manifest::build(1, vec![file("A", 1), file("b", 2)]).unwrap();
    manifest.entries[2].name = "a".into();
    assert!(Manifest::decode(&manifest.encode().unwrap()).is_err());
}

#[test]
#[ignore = "large acceptance fixture; run on the Linux fleet"]
fn a_manifest_accepts_one_point_five_million_files() {
    // A flat directory must also scale: case checks used to scan every sibling for each insert.
    for flat in [false, true] {
        let started = std::time::Instant::now();
        let items = (0..1_500_000)
            .map(|index| {
                let path = if flat {
                    format!("{index:07}.dat")
                } else {
                    format!("files/{:04}/{index:07}.dat", index / 150)
                };
                file(&path, 1)
            })
            .collect();
        let manifest = Manifest::build(1, items).unwrap();
        assert_eq!(manifest.totals(), (1_500_000, 1_500_000));
        let encoded = manifest.encode().unwrap();
        let expected = if flat { 1_500_001 } else { 1_510_002 };
        assert_eq!(Manifest::decode(&encoded).unwrap().len(), expected);
        eprintln!("1.5M files flat={flat}: {:?}, {} wire bytes", started.elapsed(), encoded.len());
    }
}

/// RFD 0007, "Tracked files the skip rules keep home": a kept file is listed with its stat and
/// why, and the mark crosses the wire both ways between builds.
#[test]
fn a_file_kept_on_the_mac_keeps_its_stat_and_reason_across_the_wire_and_builds() {
    let mut manifest =
        Manifest::build(1, vec![file("k8s/test/key.pem", 1704), file("k8s/a", 2)]).unwrap();
    let key = manifest.resolve("k8s/test/key.pem").unwrap();
    manifest.keep_home(key, "secret: key files are shared only on purpose").unwrap();
    assert!(manifest.keep_home(manifest.resolve("k8s").unwrap(), "x").is_err(), "a folder");
    assert!(manifest.keep_home(key, "").is_err(), "no reason");
    assert_eq!(manifest.entry(key).unwrap().size, 1704);

    let decoded = Manifest::decode(&manifest.encode().unwrap()).unwrap();
    assert_eq!(decoded, manifest);
    assert_eq!(decoded.kept(key), Some("secret: key files are shared only on purpose"));
    assert_eq!(decoded.kept(manifest.resolve("k8s/a").unwrap()), None);
    assert_eq!(decoded.kept_count(), 1);

    // An older Mac sends the entries alone: they decode, nothing kept.
    #[derive(Serialize, Deserialize)]
    struct Older {
        entries: Vec<Entry>,
    }
    let older = Older { entries: manifest.entries.clone() };
    let raw = bincode::serialize(&older).unwrap();
    let decoded = Manifest::decode(&zstd::encode_all(raw.as_slice(), 3).unwrap()).unwrap();
    assert_eq!(decoded.entries, manifest.entries);
    assert_eq!(decoded.kept_count(), 0);
    // An older machine reads a newer manifest's entries and leaves the rest.
    let raw = bincode::serialize(&manifest).unwrap();
    let older: Older = bincode::deserialize(&raw).unwrap();
    assert_eq!(older.entries, manifest.entries);

    // A kept mark on a folder is refused at decode.
    let mut bad = manifest;
    bad.kept.insert(ROOT, "x".into());
    assert!(Manifest::decode(&bad.encode().unwrap()).is_err());
}

#[test]
fn case_collisions_follow_the_source_filesystem() {
    let mac = Manifest::build_with(
        1,
        vec![file("Foo", 1), file("foo", 2), file("Dir/a", 3), file("dir/a", 4)],
        Case::Insensitive,
    );
    assert!(mac.is_err());
    let linux = Manifest::build_with(
        1,
        vec![file("Foo", 1), file("foo", 2), file("Dir/a", 3), file("dir/a", 4)],
        Case::Sensitive,
    )
    .unwrap();
    for (path, size) in [("Foo", 1), ("foo", 2), ("Dir/a", 3), ("dir/a", 4)] {
        let entry = linux.entry(linux.resolve(path).unwrap()).unwrap();
        assert_eq!(entry.size, size, "{path}");
    }
}

/// The case check keeps a lowercase form only for names that are not lowercase (cmux#74045): a
/// collision is refused whichever of the two names comes first, in a folder above too, and the
/// same name again (a folder holding two items) is no collision.
#[test]
fn a_case_collision_is_refused_in_either_order_and_a_repeated_name_is_not() {
    let pairs = [("Foo", "foo"), ("foo", "Foo"), ("FOO", "Foo"), ("Foo", "FOO"), ("ÄB", "äb")];
    for (first, second) in pairs {
        let flat = Manifest::build(1, vec![file(first, 1), file(second, 2)]);
        assert!(flat.is_err(), "{first} then {second}");
        let above = Manifest::build(
            1,
            vec![file(&format!("{first}/a"), 1), file(&format!("{second}/b"), 2)],
        );
        assert!(above.is_err(), "{first}/ then {second}/");
    }
    let repeated = Manifest::build(1, vec![file("Src/a", 1), file("Src/b", 2), file("src2/A", 3)]);
    assert_eq!(repeated.unwrap().len(), 6);
}

/// Each item's entry, by its place among the items: what the Mac maps its served files by.
#[test]
fn an_indexed_build_says_where_each_item_went() {
    let items = vec![
        file("z", 1),
        file("a/b/c", 2),
        Item { path: "a".into(), kind: Kind::Dir, mode: 0o755, size: 0, mtime_ns: 1, link: None },
        file("a/0", 3),
    ];
    let paths: Vec<String> = items.iter().map(|item| item.path.clone()).collect();
    let (manifest, placed) = Manifest::build_indexed(1, items.clone(), Case::Insensitive).unwrap();
    assert_eq!(placed.len(), paths.len());
    for (path, index) in paths.iter().zip(&placed) {
        assert_eq!(manifest.path_of(*index), *path);
    }
    assert_eq!(manifest, Manifest::build(1, items).unwrap());
}

/// The encode streams through the compressor: the bytes decode to the same manifest.
#[test]
fn a_streamed_encode_decodes_to_the_manifest() {
    let items: Vec<Item> =
        (0..5_000).map(|n| file(&format!("dir_{}/file_{n}.txt", n % 37), n)).collect();
    let manifest = Manifest::build(1, items).unwrap();
    assert_eq!(Manifest::decode(&manifest.encode().unwrap()).unwrap(), manifest);
}
