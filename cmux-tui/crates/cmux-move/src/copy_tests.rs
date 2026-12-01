use super::*;

fn write(p: &Path, s: &str) {
    if let Some(d) = p.parent() {
        fs::create_dir_all(d).expect("mkdir");
    }
    fs::write(p, s).expect("write");
}

#[test]
fn a_first_pass_copies_and_a_second_is_the_delta() {
    let t = tempfile::tempdir().expect("tmp");
    let (src, dst) = (t.path().join("src"), t.path().join("dst"));
    write(&src.join("a/one.txt"), "one");
    write(&src.join("two.txt"), "two!");
    write(&src.join("gone.txt"), "x");
    std::os::unix::fs::symlink("a/one.txt", src.join("link")).expect("symlink");
    fs::create_dir_all(src.join("mnt/live")).expect("mkdir");
    write(&src.join("mnt/live/inside"), "never copied");
    fs::set_permissions(src.join("two.txt"), fs::Permissions::from_mode(0o640)).expect("chmod");

    let skip = vec![src.join("mnt/live")];
    let s1 = sync_tree(&src, &dst, &skip).expect("pass 1");
    assert_eq!(s1.files, 3);
    assert_eq!(s1.bytes_copied + s1.bytes_cloned, 8);
    assert_eq!(fs::read_to_string(dst.join("a/one.txt")).expect("read"), "one");
    assert_eq!(fs::read_link(dst.join("link")).expect("link"), PathBuf::from("a/one.txt"));
    assert!(dst.join("mnt/live").is_dir());
    assert!(!dst.join("mnt/live/inside").exists());
    assert_eq!(fs::metadata(dst.join("two.txt")).expect("md").mode() & 0o777, 0o640);

    // The delta: one change, one removal, one addition; the rest untouched.
    write(&src.join("two.txt"), "two, longer");
    fs::remove_file(src.join("gone.txt")).expect("rm");
    write(&src.join("new.txt"), "new");
    let s2 = sync_tree(&src, &dst, &skip).expect("pass 2");
    assert_eq!(s2.files, 2, "{s2:?}");
    assert_eq!(s2.removed, 1);
    assert_eq!(s2.unchanged, 2);
    assert_eq!(fs::read_to_string(dst.join("two.txt")).expect("read"), "two, longer");
    assert!(!dst.join("gone.txt").exists());

    let s3 = sync_tree(&src, &dst, &skip).expect("pass 3");
    assert_eq!((s3.files, s3.removed, s3.bytes_copied + s3.bytes_cloned), (0, 0, 0), "{s3:?}");
}
