use super::*;

fn put(key: &str, version: u64, bytes: &[u8]) -> Record {
    Record::Put { key: key.into(), version, bytes: bytes.to_vec() }
}

fn writer(dir: &Path) -> DiskWriter {
    let (contents, file, len) = open(dir).unwrap();
    DiskWriter::spawn(dir, file, len, contents).unwrap()
}

#[test]
fn a_write_reads_back_after_reopen() {
    let dir = tempfile::tempdir().unwrap();
    {
        let disk = writer(dir.path());
        disk.write(vec![put("a", 1, b"one"), put("b", 1, b"bee")]);
        disk.write(vec![put("a", 2, b"two")]);
        disk.flush();
    }
    let contents = read(dir.path()).unwrap();
    assert_eq!(contents.get("a"), Some((2, &b"two"[..])));
    assert_eq!(contents.get("b"), Some((1, &b"bee"[..])));
}

#[test]
fn an_older_version_never_replaces_a_newer_one() {
    let dir = tempfile::tempdir().unwrap();
    let disk = writer(dir.path());
    disk.write(vec![put("a", 5, b"five")]);
    disk.flush();
    // Out of order: an older record queued later is not the value.
    disk.write(vec![put("a", 3, b"three")]);
    disk.write(vec![Record::Delete { key: "a".into(), version: 4 }]);
    disk.flush();
    drop(disk);
    assert_eq!(read(dir.path()).unwrap().get("a"), Some((5, &b"five"[..])));
}

#[test]
fn a_delete_keeps_an_older_put_from_coming_back() {
    let dir = tempfile::tempdir().unwrap();
    let disk = writer(dir.path());
    disk.write(vec![put("a", 1, b"one")]);
    disk.write(vec![Record::Delete { key: "a".into(), version: 2 }]);
    disk.flush();
    disk.write(vec![put("a", 1, b"one again")]);
    disk.flush();
    drop(disk);
    assert_eq!(read(dir.path()).unwrap().get("a"), None);
}

#[test]
fn a_torn_tail_is_cut_at_the_last_whole_record() {
    let dir = tempfile::tempdir().unwrap();
    {
        let disk = writer(dir.path());
        disk.write(vec![put("a", 1, b"one")]);
        disk.flush();
        disk.write(vec![put("b", 1, b"bee")]);
        disk.flush();
    }
    let log = dir.path().join(LOG);
    let bytes = fs::read(&log).unwrap();
    // Every cut inside the second record reads as the first record alone.
    let whole = bytes.len();
    for cut in (MAGIC.len() + 1)..whole {
        fs::write(&log, &bytes[..cut]).unwrap();
        let contents = read(dir.path()).unwrap();
        assert!(contents.get("b").is_none() || cut == whole, "cut {cut}");
    }
    // Reopening cuts the file to its whole records, and appends after them.
    fs::write(&log, &bytes[..whole - 2]).unwrap();
    {
        let disk = writer(dir.path());
        disk.write(vec![put("c", 1, b"sea")]);
        disk.flush();
    }
    let contents = read(dir.path()).unwrap();
    assert_eq!(contents.get("a"), Some((1, &b"one"[..])));
    assert_eq!(contents.get("b"), None);
    assert_eq!(contents.get("c"), Some((1, &b"sea"[..])));
}

#[test]
fn a_flipped_byte_ends_the_log_there() {
    let dir = tempfile::tempdir().unwrap();
    {
        let disk = writer(dir.path());
        disk.write(vec![put("a", 1, b"one")]);
        disk.flush();
        disk.write(vec![put("b", 1, b"bee")]);
        disk.flush();
    }
    let log = dir.path().join(LOG);
    let mut bytes = fs::read(&log).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 0xff;
    fs::write(&log, &bytes).unwrap();
    let contents = read(dir.path()).unwrap();
    assert_eq!(contents.get("a"), Some((1, &b"one"[..])));
    assert_eq!(contents.get("b"), None);
}

#[test]
fn another_format_starts_empty() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join(LOG), b"something else entirely").unwrap();
    let disk = writer(dir.path());
    disk.write(vec![put("a", 1, b"one")]);
    disk.flush();
    drop(disk);
    assert_eq!(read(dir.path()).unwrap().get("a"), Some((1, &b"one"[..])));
}

#[test]
fn compaction_keeps_the_newest_values_and_bounds_the_file() {
    let dir = tempfile::tempdir().unwrap();
    let disk = writer(dir.path());
    let value = vec![7u8; 4096];
    // 600 versions of 8 rows: about 20 MB appended without compaction.
    for version in 1..=600u64 {
        let batch = (0..8).map(|row| put(&format!("row{row}"), version, &value)).collect();
        disk.write(batch);
        disk.flush();
    }
    disk.write(vec![Record::Delete { key: "row0".into(), version: 601 }]);
    disk.flush();
    drop(disk);
    let len = fs::metadata(dir.path().join(LOG)).unwrap().len();
    assert!(len <= 2 * COMPACT_FLOOR, "log is {len} bytes");
    let contents = read(dir.path()).unwrap();
    assert_eq!(contents.get("row0"), None);
    for row in 1..8 {
        assert_eq!(contents.get(&format!("row{row}")).map(|(v, _)| v), Some(600));
    }
}

#[test]
fn clear_empties_the_log() {
    let dir = tempfile::tempdir().unwrap();
    let disk = writer(dir.path());
    disk.write(vec![put("a", 1, b"one")]);
    disk.clear();
    disk.write(vec![put("b", 1, b"bee")]);
    disk.flush();
    drop(disk);
    let contents = read(dir.path()).unwrap();
    assert_eq!(contents.get("a"), None);
    assert_eq!(contents.get("b"), Some((1, &b"bee"[..])));
}

#[test]
fn a_burst_to_one_key_is_one_record() {
    let dir = tempfile::tempdir().unwrap();
    let (contents, file, len) = open(dir.path()).unwrap();
    let mut writer = Writer { dir: dir.path().to_path_buf(), file, len, contents };
    let before = writer.len;
    writer.write((1..=50).map(|v| put("a", v, b"x")).collect()).unwrap();
    assert_eq!(writer.len - before, put("a", 50, b"x").size());
}
