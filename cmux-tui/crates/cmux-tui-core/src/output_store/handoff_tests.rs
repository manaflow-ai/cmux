use super::*;

fn directory(name: &str) -> PathBuf {
    let stamp =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let directory = std::env::temp_dir()
        .join(format!("cmux-output-handoff-{name}-{}-{stamp}", std::process::id()));
    fs::create_dir_all(&directory).unwrap();
    directory
}

fn id() -> TerminalPublicId {
    TerminalPublicId::parse("term_0123456789abcdef0123456789abcdef").unwrap()
}

#[test]
fn handed_bytes_are_read_once_and_continue_only_a_stream_resuming_at_their_end() {
    let directory = directory("once");
    let id = id();
    write(&directory, &id, "g1", 100, b"L00000001\nL00000002\n").unwrap();
    fs::write(directory.join(format!("{}.{STAGED_SUFFIX}", id.as_str())), b"cut").unwrap();
    let mut handed = take_all(&directory);
    assert_eq!(fs::read_dir(&directory).unwrap().count(), 0, "every handed file is removed");
    assert!(take_all(&directory).is_empty());
    let read = handed.remove(&id).unwrap();
    assert_eq!(
        continuing(read.clone(), "g1", 120),
        Some((100, b"L00000001\nL00000002\n".to_vec()))
    );
    assert_eq!(continuing(read.clone(), "g1", 130), None, "a stream that went on without them");
    assert_eq!(continuing(read, "g2", 120), None, "another incarnation");
    let _ = fs::remove_dir_all(&directory);
}

#[test]
fn a_foreign_or_cut_file_is_dropped() {
    let directory = directory("foreign");
    let id = id();
    fs::write(path(&directory, &id, SUFFIX), b"CMUXHAND1\nnot json").unwrap();
    assert!(take_all(&directory).is_empty());
    assert_eq!(fs::read_dir(&directory).unwrap().count(), 0);
    let _ = fs::remove_dir_all(&directory);
}
