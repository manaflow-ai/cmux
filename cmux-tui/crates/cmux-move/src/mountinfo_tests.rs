use super::*;

const SAMPLE: &str = "\
29 1 252:1 / / rw,relatime shared:1 - ext4 /dev/root rw
900 29 7:0 / /mnt/lane-data rw,relatime shared:400 - xfs /dev/loop0 rw,attr2,inode64
901 900 0:77 / /mnt/lane-data/checkouts/cmux/lane\\040one rw,nosuid,nodev - fuse.cmux cmux-projection rw,user_id=1000
902 900 0:78 / /mnt/lane-data/checkouts/cmux/x rw master:7 - overlay overlay rw,lowerdir=/mnt/lane-data/seed:/opt/b,upperdir=/mnt/lane-data/checkouts/cmux/.wt-overlay/x/u,workdir=/mnt/lane-data/checkouts/cmux/.wt-overlay/x/w
";

#[test]
fn parses_fields_escapes_and_propagation() {
    let m = parse(SAMPLE).expect("parse");
    assert_eq!(m.len(), 4);
    assert_eq!(m[1].source, "/dev/loop0");
    assert_eq!(m[1].propagation, Propagation::Shared);
    assert_eq!(m[2].mount_point, PathBuf::from("/mnt/lane-data/checkouts/cmux/lane one"));
    assert_eq!(m[2].propagation, Propagation::Private);
    assert_eq!(m[2].fstype, "fuse.cmux");
    assert_eq!(m[3].propagation, Propagation::Slave);
}

#[test]
fn overlay_dirs_from_super_options() {
    let m = parse(SAMPLE).expect("parse");
    let d = m[3].overlay_dirs();
    assert_eq!(
        d,
        vec![
            ("lowerdir", PathBuf::from("/mnt/lane-data/seed")),
            ("lowerdir", PathBuf::from("/opt/b")),
            ("upperdir", PathBuf::from("/mnt/lane-data/checkouts/cmux/.wt-overlay/x/u")),
            ("workdir", PathBuf::from("/mnt/lane-data/checkouts/cmux/.wt-overlay/x/w")),
        ]
    );
    assert!(m[2].overlay_dirs().is_empty());
}

#[test]
fn unescape_handles_every_kernel_escape_and_leaves_the_rest() {
    assert_eq!(unescape("a\\040b\\011c\\012d\\134e"), OsString::from("a b\tc\nd\\e"));
    assert_eq!(unescape("trailing\\04"), OsString::from("trailing\\04"));
    assert_eq!(unescape("\\999"), OsString::from("\\999"));
    assert_eq!(unescape("\\777"), OsString::from("\\777"));
}

#[test]
fn rejects_a_line_without_a_separator() {
    assert_eq!(parse("1 2 3:4 / /x rw").unwrap_err().why, "no '-' separator");
}
