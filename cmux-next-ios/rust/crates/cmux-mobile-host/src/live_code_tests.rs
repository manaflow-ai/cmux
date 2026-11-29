use super::*;

#[test]
fn only_patches_and_undo_requests_are_entries() {
    assert!(is_entry("patch-1-2.dylib"));
    assert!(is_entry("undo-1.rollback"));
    assert!(is_entry("undo-1.rollback-all"));
    assert!(!is_entry(".patch-1-2.dylib"), "a hidden name is still being written");
    assert!(!is_entry("patch-1-2.json"), "a sidecar stays on the Mac");
    assert!(!is_entry("live-code.log"));
    assert!(!is_entry("a/b.dylib"));
}

#[test]
fn entries_are_in_name_order_and_seen_once() {
    let dir = tempfile::tempdir().unwrap();
    for name in ["patch-2.dylib", "patch-1.dylib", ".patch-3.dylib", "patch-1.json", "undo-9.rollback"] {
        std::fs::write(dir.path().join(name), b"x").unwrap();
    }
    std::fs::create_dir(dir.path().join("folder.dylib")).unwrap();
    let mut seen = HashSet::from(["patch-1.dylib".to_owned()]);
    assert_eq!(fresh(&mut seen, entries(dir.path())), vec!["patch-2.dylib", "undo-9.rollback"]);
    assert!(fresh(&mut seen, entries(dir.path())).is_empty());
    std::fs::rename(dir.path().join(".patch-3.dylib"), dir.path().join("patch-3.dylib")).unwrap();
    assert_eq!(fresh(&mut seen, entries(dir.path())), vec!["patch-3.dylib"]);
}

#[test]
fn a_patch_carries_its_size_and_digest() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("p.dylib"), b"abc").unwrap();
    let entry = read_entry(dir.path(), "p.dylib").unwrap();
    assert_eq!(entry.body, b"abc");
    let header: serde_json::Value = serde_json::from_str(&entry.header).unwrap();
    assert_eq!(header["name"], "p.dylib");
    assert_eq!(header["bytes"], 3);
    assert_eq!(header["sha256"], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    std::fs::write(dir.path().join("u.rollback"), b"ignored").unwrap();
    let undo = read_entry(dir.path(), "u.rollback").unwrap();
    assert!(undo.body.is_empty());
}

#[cfg(unix)]
#[test]
fn a_linked_patch_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("real"), b"abc").unwrap();
    std::os::unix::fs::symlink(dir.path().join("real"), dir.path().join("p.dylib")).unwrap();
    assert!(read_entry(dir.path(), "p.dylib").is_err());
}

#[test]
fn a_log_line_is_one_line() {
    assert_eq!(log_line(b"live code: applied p.dylib\n").as_deref(), Some("live code: applied p.dylib"));
    assert_eq!(log_line(b"a\nb\x1b[31m").as_deref(), Some("a b [31m"));
    assert_eq!(log_line(b"  \n"), None);
    assert_eq!(log_line(&vec![b'x'; MAX_LINE + 10]).map(|l| l.len()), Some(MAX_LINE));
}

#[test]
fn the_log_appends() {
    let dir = tempfile::tempdir().unwrap();
    append_log(dir.path(), "one");
    append_log(dir.path(), "two");
    assert_eq!(std::fs::read_to_string(dir.path().join("live-code.log")).unwrap(), "one\ntwo\n");
}
