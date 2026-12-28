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

#[cfg(target_os = "linux")]
#[test]
fn scan_dir_linux_matches_portable_on_nested_tree() {
    let root = crate::store::care_tests::short_scratch("linux-parity");
    std::fs::create_dir_all(root.join("sub_a")).unwrap();
    std::fs::create_dir_all(root.join("sub_b")).unwrap();
    std::fs::write(root.join("top.bin"), vec![1u8; 8192]).unwrap();
    std::fs::write(root.join("sub_a/nested.bin"), vec![2u8; 4096]).unwrap();
    std::os::unix::fs::symlink(root.join("top.bin"), root.join("link.bin")).unwrap();

    let mut wanted = HashMap::new();
    wanted.insert(root.join("sub_a"), 0);
    let timed_out = AtomicBool::new(false);
    let ctx = WalkCtx {
        wanted: &wanted,
        wanted_names: wanted.keys().filter_map(|p| p.file_name()).collect(),
        max_wanted_depth: 1,
        device: device(&root),
        deadline: Instant::now() + Duration::from_secs(30),
        timed_out: &timed_out,
    };
    let mut parts_linux = vec![0u64; 1];
    let mut parts_port = vec![0u64; 1];
    let mut res_linux = scan_dir_linux(&root, None, 0, &ctx, &mut parts_linux);
    let mut res_port = scan_dir_portable(&root, None, 0, &ctx, &mut parts_port);
    res_linux.subdirs.sort();
    res_port.subdirs.sort();

    assert_eq!(res_linux.total, res_port.total);
    assert_eq!(res_linux.stats, res_port.stats);
    assert_eq!(res_linux.dirs, res_port.dirs);
    assert_eq!(res_linux.subdirs, res_port.subdirs);
    assert_eq!(parts_linux, parts_port);
}

#[test]
fn reflog_time_handles_small_large_trailing_blank_and_long_lines() {
    let dir = crate::store::care_tests::short_scratch("reflog");

    // 1. Small file (< 4 KiB)
    let small = dir.join("small");
    std::fs::write(
        &small,
        "0000 1111 Alice <a@b> 1700000100 +0000\tcommit: first\n\
         1111 2222 Alice <a@b> 1700000200 -0500\tcommit: second\n",
    )
    .unwrap();
    assert_eq!(crate::inventory::reflog_time(&small), Some(1_700_000_200_000));

    // 2. Large file (> 64 KiB) with trailing blank lines
    let large = dir.join("large");
    let mut body = String::with_capacity(80 * 1024);
    for i in 0..1000u64 {
        body.push_str(&format!(
            "0000 1111 Alice <a@b> {} +0000\tcommit: entry {i:04} padding padding padding\n",
            1_700_000_000 + i
        ));
    }
    body.push_str("\n   \n");
    std::fs::write(&large, &body).unwrap();
    assert_eq!(crate::inventory::reflog_time(&large), Some(1_700_000_999_000));

    // 3. Single line > 4 KiB (exercises full-read fallback)
    let long_line = dir.join("long");
    let msg = "x".repeat(6000);
    std::fs::write(&long_line, format!("0000 1111 Alice <a@b> 1700005555 +0000\tcommit: {msg}\n"))
        .unwrap();
    assert_eq!(crate::inventory::reflog_time(&long_line), Some(1_700_005_555_000));
}
