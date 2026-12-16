use super::*;
use std::time::Duration;

fn ref_sizes(root: &Path, parts: &[PathBuf]) -> Sizes {
    let mut sizes = Sizes::default();
    let wanted: HashMap<PathBuf, ()> = parts.iter().map(|part| (root.join(part), ())).collect();
    let dev = device(root);
    let mut stack = vec![(root.to_path_buf(), None::<PathBuf>)];
    while let Some((dir, owner)) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            let bytes = allocated(&meta);
            let owner = match &owner {
                Some(owner) => Some(owner.clone()),
                None if wanted.contains_key(&path) => {
                    path.strip_prefix(root).ok().map(Path::to_path_buf)
                }
                None => None,
            };
            sizes.total += bytes;
            if let Some(owner) = &owner {
                *sizes.parts.entry(owner.clone()).or_default() += bytes;
            }
            if meta.is_dir() && dev.is_none_or(|d| device_of(&meta) == d) {
                stack.push((path, owner));
            }
        }
    }
    sizes
}

#[test]
fn a_listed_folder_is_summed_inside_the_total() {
    let root = crate::store::care_tests::scratch("sizes");
    std::fs::create_dir_all(root.join("node_modules/a")).unwrap();
    std::fs::write(root.join("node_modules/a/big"), vec![1u8; 64 * 1024]).unwrap();
    std::fs::write(root.join("small"), b"x").unwrap();
    let part = PathBuf::from("node_modules");
    let sizes = sizes(&root, std::slice::from_ref(&part), Instant::now() + Duration::from_secs(10));
    let modules = sizes.parts.get(&part).copied().unwrap_or(0);
    assert!(modules >= 64 * 1024, "{modules}");
    assert!(sizes.total > modules);
    assert!(!sizes.partial);
}

#[test]
fn fast_walk_matches_reference_sizes_across_multi_subdir_tree() {
    let root = crate::store::care_tests::scratch("sizes_parity");
    for sub in ["a/deep", "b/sub", "c", "node_modules/pkg", "target/debug"] {
        std::fs::create_dir_all(root.join(sub)).unwrap();
    }
    std::fs::write(root.join("top.bin"), vec![1u8; 10_000]).unwrap();
    std::fs::write(root.join("a/deep/f1.bin"), vec![2u8; 65_536]).unwrap();
    std::fs::write(root.join("b/sub/empty.bin"), b"").unwrap();
    std::fs::write(root.join("node_modules/pkg/index.js"), vec![3u8; 32_768]).unwrap();
    std::fs::write(root.join("target/debug/app"), vec![4u8; 131_072]).unwrap();
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(root.join("a/deep/f1.bin"), root.join("c/link_to_file"))
            .unwrap();
        std::os::unix::fs::symlink(&root, root.join("c/link_loop")).unwrap();
    }

    let parts = vec![PathBuf::from("node_modules"), PathBuf::from("target")];
    let expected = ref_sizes(&root, &parts);
    let actual = sizes(&root, &parts, Instant::now() + Duration::from_secs(30));

    assert!(!actual.partial);
    assert_eq!(actual.total, expected.total);
    for p in &parts {
        assert_eq!(actual.parts.get(p), expected.parts.get(p), "part mismatch for {p:?}");
    }
}

#[test]
fn activity_walk_detects_mtime_limits_and_sockets() {
    let root = crate::store::care_tests::short_scratch("walk");
    std::fs::create_dir_all(root.join("a/b")).unwrap();
    std::fs::write(root.join("a/b/file.txt"), b"hello").unwrap();

    let (ms, seen) = activity_walk(&root, 4, 100, true);
    assert!(ms.is_some());
    assert_eq!(seen, 3); // "a", "b", "file.txt"

    // Limit exceeded returns None
    let (over, _) = activity_walk(&root, 4, 1, true);
    assert!(over.is_none());

    #[cfg(unix)]
    {
        use std::os::unix::net::UnixListener;
        let sock_path = root.join("a/live.sock");
        let _listener = UnixListener::bind(&sock_path).unwrap();
        let (rejected, _) = activity_walk(&root, 4, 100, true);
        assert!(rejected.is_none());
        let (allowed, _) = activity_walk(&root, 4, 100, false);
        assert!(allowed.is_some());
    }
}

#[test]
fn a_short_scratch_folder_goes_when_its_guard_drops() {
    let scratch = crate::store::care_tests::short_scratch("drop");
    let dir = scratch.to_path_buf();
    std::fs::create_dir_all(dir.join("a")).unwrap();
    std::fs::write(dir.join("a/f"), b"x").unwrap();
    assert!(dir.is_dir());
    drop(scratch);
    assert!(!dir.exists(), "{dir:?} left behind");
}

#[test]
fn the_disk_of_a_folder_has_a_size() {
    let usage = usage(Path::new("/")).unwrap();
    assert!(usage.total > 0 && usage.available <= usage.total);
    assert!((0.0..=1.0).contains(&usage.used_fraction()));
}
