use super::*;

const PANEL: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";

fn write(home: &Path, contents: &[u8]) -> PathBuf {
    let path = file(home, PANEL).unwrap();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, contents).unwrap();
    path
}

#[test]
fn classic_names_the_file_for_the_upper_case_surface_id() {
    let home = Path::new("/Users/me");
    assert_eq!(
        file(home, PANEL).unwrap(),
        Path::new(
            "/Users/me/Library/Application Support/cmux/terminal-history/surface-AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.history"
        )
    );
}

#[test]
fn an_id_that_is_not_a_uuid_names_no_file() {
    let home = Path::new("/Users/me");
    for id in
        ["", "../../etc/passwd", "aaaaaaaa-bbbb-cccc-dddd", "zzzzzzzz-bbbb-cccc-dddd-eeeeeeeeeeee"]
    {
        assert_eq!(file(home, id), None, "{id}");
    }
}

#[test]
fn reads_the_classic_lines() {
    let home = tempfile::tempdir().unwrap();
    write(home.path(), b"echo one\necho two");
    assert_eq!(read(home.path(), PANEL).unwrap(), b"echo one\necho two\n");
}

#[test]
fn no_file_or_an_empty_one_reads_nothing() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(read(home.path(), PANEL), None);
    write(home.path(), b"");
    assert_eq!(read(home.path(), PANEL), None);
}

#[test]
fn a_large_file_reads_its_newest_whole_lines() {
    let home = tempfile::tempdir().unwrap();
    let line = b"echo 0123456789abcdef\n";
    let count = (MAX_HISTORY_BYTES as usize / line.len()) + 10;
    let mut contents = Vec::new();
    for _ in 0..count {
        contents.extend_from_slice(line);
    }
    contents.extend_from_slice(b"echo newest\n");
    write(home.path(), &contents);
    let read = read(home.path(), PANEL).unwrap();
    assert!(read.len() as u64 <= MAX_HISTORY_BYTES);
    assert!(read.starts_with(b"echo 0123456789abcdef\n"));
    assert!(read.ends_with(b"echo newest\n"));
}

#[cfg(unix)]
#[test]
fn a_link_is_not_followed() {
    let home = tempfile::tempdir().unwrap();
    let target = home.path().join("secret");
    fs::write(&target, b"not history\n").unwrap();
    let path = file(home.path(), PANEL).unwrap();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(&target, &path).unwrap();
    assert_eq!(read(home.path(), PANEL), None);
}
