use super::*;

fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("cmux-rd-clipboard-test-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch");
    dir
}

#[test]
fn staged_files_land_in_a_fresh_folder_and_old_folders_go() {
    let root = scratch("stage");
    let mut stage = Stage::at(root.clone());
    let files = vec![
        ClipboardFile { name: "a b.txt".into(), data: b"one".to_vec() },
        ClipboardFile { name: "c".into(), data: vec![] },
    ];
    let first = stage.write(&files).expect("write");
    assert_eq!(std::fs::read(&first[0]).expect("read"), b"one");
    assert_eq!(first[0].file_name().and_then(|n| n.to_str()), Some("a b.txt"));
    for _ in 0..KEEP {
        stage.write(&files).expect("write");
    }
    assert!(!first[0].exists(), "the oldest copy's folder is removed");
    assert_eq!(std::fs::read_dir(&root).expect("root").count(), KEEP);
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn a_copy_of_files_reads_regular_files_within_the_bound() {
    let dir = scratch("read");
    let a = dir.join("a.txt");
    std::fs::write(&a, b"hello").expect("a");
    let sub = dir.join("folder");
    std::fs::create_dir_all(&sub).expect("folder");
    let read = read_paths(&[a.clone(), sub.clone()], 100);
    assert_eq!(
        read,
        MediaRead::Item(ClipboardItem::Files(vec![ClipboardFile {
            name: "a.txt".into(),
            data: b"hello".to_vec()
        }]))
    );
    assert_eq!(read_paths(&[sub], 100), MediaRead::None);
    assert_eq!(read_paths(&[a], 4), MediaRead::TooLarge(5));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn file_urls_round_trip() {
    let path = PathBuf::from("/tmp/a b/é%.png");
    let url = file_url(&path);
    assert_eq!(url, "file:///tmp/a%20b/%C3%A9%25.png");
    assert_eq!(url_path(&url), Some(path));
    assert_eq!(url_path("file://localhost/x"), Some(PathBuf::from("/x")));
    assert_eq!(url_path("https://x/y"), None);
    assert_eq!(url_path("file:///bad%2"), None);
}

#[test]
fn staged_copies_are_this_users_alone() {
    use std::os::unix::fs::PermissionsExt;
    let base = scratch("private");
    let root = base.join("root");
    let mut stage = Stage::at(root.clone());
    let paths =
        stage.write(&[ClipboardFile { name: "x".into(), data: b"1".to_vec() }]).expect("write");
    let mode = |p: &Path| std::fs::metadata(p).expect("meta").permissions().mode() & 0o777;
    assert_eq!(mode(&root), 0o700, "the root");
    assert_eq!(mode(paths[0].parent().expect("folder")), 0o700, "the copy's folder");
    assert_eq!(mode(&paths[0]), 0o600, "the file");
    let _ = std::fs::remove_dir_all(base);
}

#[test]
fn a_loose_root_is_tightened() {
    use std::os::unix::fs::PermissionsExt;
    let base = scratch("loose");
    let root = base.join("root");
    std::fs::create_dir(&root).expect("root");
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o777)).expect("chmod");
    Stage::at(root.clone())
        .write(&[ClipboardFile { name: "x".into(), data: vec![] }])
        .expect("write");
    assert_eq!(std::fs::metadata(&root).expect("meta").permissions().mode() & 0o777, 0o700);
    let _ = std::fs::remove_dir_all(base);
}

#[test]
fn a_symlinked_root_is_refused() {
    let base = scratch("symlink");
    let elsewhere = base.join("elsewhere");
    std::fs::create_dir(&elsewhere).expect("elsewhere");
    let root = base.join("root");
    std::os::unix::fs::symlink(&elsewhere, &root).expect("symlink");
    let err = Stage::at(root)
        .write(&[ClipboardFile { name: "x".into(), data: b"secret".to_vec() }])
        .expect_err("a symlink in the root's place is refused");
    assert!(err.to_string().contains("not this user's own folder"), "{err}");
    assert_eq!(std::fs::read_dir(&elsewhere).expect("dir").count(), 0, "nothing lands there");
    let _ = std::fs::remove_dir_all(base);
}

#[test]
fn a_folder_already_there_is_not_reused() {
    let base = scratch("reuse");
    let root = base.join("root");
    let mut stage = Stage::at(root.clone());
    std::fs::create_dir_all(root.join(format!("{}-1", std::process::id()))).expect("planted");
    assert!(stage.write(&[ClipboardFile { name: "x".into(), data: vec![] }]).is_err());
    let _ = std::fs::remove_dir_all(base);
}

#[cfg(target_os = "linux")]
#[test]
fn the_linux_root_is_per_user() {
    let root = default_root();
    let shared = std::env::temp_dir().join("cmux-rd-clipboard");
    assert_ne!(root, shared, "never the shared /tmp folder every user can make");
}
