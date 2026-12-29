use super::*;

fn build_catalog(root: &Path, dirs: u32, files_per_dir: u32) -> (Catalog, Vec<u32>, Vec<String>) {
    let made = tempfile::tempfile().expect("made");
    let mut w = CatalogWriter::new(root, made, Vec::new()).expect("writer");
    let first_dir = 1u32;
    w.push(
        &Entry {
            name: String::new(),
            parent: ROOT,
            kind: Kind::Dir,
            mode: 0o755,
            size: 0,
            mtime_ns: 0,
            first_child: first_dir,
            children: dirs,
            link: None,
        },
        false,
        ServeOrigin::None,
    )
    .expect("root");
    let mut next_child = first_dir + dirs;
    for d in 0..dirs {
        w.push(
            &Entry {
                name: format!("pkg_{d:03}"),
                parent: ROOT,
                kind: Kind::Dir,
                mode: 0o755,
                size: 0,
                mtime_ns: 100,
                first_child: next_child,
                children: files_per_dir,
                link: None,
            },
            false,
            ServeOrigin::None,
        )
        .expect("dir");
        next_child += files_per_dir;
    }
    let mut indices = Vec::new();
    let mut paths = Vec::new();
    let mut idx = first_dir + dirs;
    for d in 0..dirs {
        let parent = first_dir + d;
        for f in 0..files_per_dir {
            let fname = format!("file_{f:04}.rs");
            w.push(
                &Entry {
                    name: fname.clone(),
                    parent,
                    kind: Kind::File,
                    mode: 0o644,
                    size: 64,
                    mtime_ns: 1_700_000_000 + i64::from(f),
                    first_child: 0,
                    children: 0,
                    link: None,
                },
                false,
                ServeOrigin::Root { dev: 7, ino: 1000 + u64::from(idx), has_id: true },
            )
            .expect("file");
            indices.push(idx);
            paths.push(format!("pkg_{d:03}/{fname}"));
            idx += 1;
        }
    }
    (w.finish().expect("finish"), indices, paths)
}

#[test]
fn word_codec_batched_lookup_path_of_and_relist_match() {
    let sample = DiskRecord {
        parent: 0x1234_5678,
        first_child: 0x9abc_def0,
        children: 0x1122_3344,
        mode: 0o100644,
        size: 0xdead_beef_cafe_babe,
        mtime_ns: -1_700_000_000_123_456_789,
        ino: 0x0102_0304_0506_0708,
        name_off: 0x0000_1234_5678_9abc,
        name_len: 0x1357,
        manifest_kind: KIND_LINK,
        serve_kind: SERVE_ALT,
        dev_idx: 0x2468,
        flags: FLAG_HAS_ID | FLAG_KEPT_HOME,
        extra: 0xfedc_ba98_7654_3210,
    };
    let encoded = sample.encode();
    let decoded = DiskRecord::decode(&encoded).expect("decode");
    assert_eq!(decoded.encode(), encoded);
    assert_eq!(decoded.parent, sample.parent);
    assert_eq!(decoded.first_child, sample.first_child);
    assert_eq!(decoded.children, sample.children);
    assert_eq!(decoded.mode, sample.mode);
    assert_eq!(decoded.size, sample.size);
    assert_eq!(decoded.mtime_ns, sample.mtime_ns);
    assert_eq!(decoded.ino, sample.ino);
    assert_eq!(decoded.name_off, sample.name_off);
    assert_eq!(decoded.name_len, sample.name_len);
    assert_eq!(decoded.manifest_kind, sample.manifest_kind);
    assert_eq!(decoded.serve_kind, sample.serve_kind);
    assert_eq!(decoded.dev_idx, sample.dev_idx);
    assert_eq!(decoded.flags, sample.flags);
    assert_eq!(decoded.extra, sample.extra);

    let dir = tempfile::tempdir().expect("tempdir");
    // Cover both small dirs (<= 32 children, single batched pread) and large dirs (> 32).
    let (cat, indices, paths) = build_catalog(dir.path(), 4, 80);
    for (&idx, expected) in indices.iter().zip(paths.iter()) {
        assert_eq!(cat.resolve(expected), Some(idx));
        assert_eq!(cat.path_of(idx).expect("path_of"), *expected);
    }
    assert_eq!(cat.resolve("pkg_000/file_9999.rs"), None);
    assert_eq!(cat.resolve("pkg_000/file_0000.rs/child"), None);
    // Verify identity_of steady-state fast path and post-relist override.
    let first = indices[0];
    let rec = cat.read_record(first).expect("rec").expect("some");
    assert_eq!(cat.identity_of(first, &rec), Some((7, 1000 + u64::from(first))));
    cat.record_relist(first, (99, 8888));
    assert_eq!(cat.identity_of(first, &rec), Some((99, 8888)));
}
