use super::*;

fn folded(path: &Path, max: u64) -> Vec<String> {
    let mut lines = Vec::new();
    fold_newest_lines(path, max, |line| {
        lines.push(String::from_utf8_lossy(line).into_owned());
    })
    .expect("read");
    lines
}

#[test]
fn the_newest_lines_are_read_from_a_whole_line_and_no_further_than_the_file_was() {
    let dir = std::env::temp_dir().join(format!("chat-index-lines-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("dir");
    let path = dir.join("t.jsonl");
    std::fs::write(&path, "first line\nsecond\nthird\n").expect("write");
    let all = |lines: &[&str]| lines.iter().map(|l| (*l).to_owned()).collect::<Vec<_>>();
    // Small enough to hold it all: every line.
    assert_eq!(folded(&path, 1024), all(&["first line", "second", "third"]));
    // The cut falls inside "second": that line is skipped, not read in part.
    assert_eq!(folded(&path, 10), all(&["third"]));
    // The cut falls on the start of "third": that line is whole and read.
    assert_eq!(folded(&path, 6), all(&["third"]));
    // A trailing partial line (still being written) is not read.
    std::fs::write(&path, "a\nb\npartial").expect("write");
    assert_eq!(folded(&path, 1024), all(&["a", "b"]));
    // The cut falls inside a last line that has no end yet: no line at all.
    assert_eq!(folded(&path, 3), Vec::<String>::new());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn contains_finds_needles_anywhere() {
    assert!(contains(b"abc", b"abc"));
    assert!(contains(b"xxabc", b"abc"));
    assert!(contains(b"abcxx", b"bc"));
    assert!(!contains(b"ab", b"abc"));
    assert!(!contains(b"", b"a"));
    assert!(contains(b"abc", b""));
}

/// `cargo test --release -p cmux-chat-index contains_bench -- --ignored --nocapture`
#[test]
#[ignore]
fn contains_bench() {
    // A transcript line with a long run that nearly matches at every offset: the old search's
    // worst case, and what a tool-result line of a real chat is.
    let line = "\"type\":\"user\" ".to_owned() + &"\"type\":\"usex\"".repeat(200_000);
    let (hay, needle) = (line.as_bytes(), br#""type":"assistant""#.as_slice());
    let t = std::time::Instant::now();
    let old = (0..20).filter(|_| hay.windows(needle.len()).any(|w| w == needle)).count();
    let before = t.elapsed();
    let t = std::time::Instant::now();
    let new = (0..20).filter(|_| contains(hay, needle)).count();
    eprintln!("BENCH {} bytes x20: windows {before:?}, memmem {:?}", hay.len(), t.elapsed());
    assert_eq!(old, new);
}

#[test]
fn opened_session_matches_standalone_readers_for_small_and_large_files() {
    let dir = tempfile::tempdir().expect("tempdir");
    for (name, lines_count) in [("small.jsonl", 12usize), ("large.jsonl", 2600usize)] {
        let path = dir.path().join(name);
        let mut content = String::new();
        for i in 0..lines_count {
            content.push_str(&format!("{{\"type\":\"user\",\"idx\":{i},\"pad\":\"{i:060}\"}}\n"));
        }
        std::fs::write(&path, &content).expect("write");
        let meta = std::fs::metadata(&path).expect("meta");
        let stamp = FileStamp::of(&meta);

        let mut sess = OpenedSession::open_head_tail(&path).expect("open_head_tail");
        assert_eq!(sess.first_record().expect("first"), read_first_record(&path).expect("ref"));
        let ref_window = read_head_tail(&path).expect("ref window");
        let got_window = sess.window().expect("window");
        assert_eq!(got_window.head, ref_window.head);
        assert_eq!(got_window.tail, ref_window.tail);

        let mut got_lines = 0usize;
        let got_off = sess.fold_from(0, |_| got_lines += 1).expect("fold");
        let mut ref_lines = 0usize;
        let ref_off = fold_lines(&path, 0, |_| ref_lines += 1).expect("ref fold");
        assert_eq!(got_lines, ref_lines);
        assert_eq!(got_off, ref_off);

        let state = sess.folded_state(stamp, got_off, Tally::default());
        let ref_state = FileState::folded(&path, stamp, ref_off, Tally::default());
        assert_eq!(state.head, ref_state.head);

        // Append one line and verify incremental resume_point matches standalone.
        let mut appended = content.clone();
        appended.push_str("{\"type\":\"assistant\",\"idx\":9999}\n");
        std::fs::write(&path, &appended).expect("append");
        let stamp2 = FileStamp::of(&std::fs::metadata(&path).expect("meta2"));
        let mut sess2 = OpenedSession::open_prefix(&path, true).expect("open_prefix");
        assert_eq!(
            sess2.resume_point(Some(&state), &stamp2),
            FileState::resume_point(Some(&ref_state), &stamp2, &path)
        );
        let (from, _) = sess2.resume_point(Some(&state), &stamp2);
        assert_eq!(from, got_off);
        let mut added = 0usize;
        let off2 = sess2.fold_from(from, |_| added += 1).expect("fold2");
        assert_eq!(added, 1);
        assert_eq!(off2, appended.len() as u64);
    }
}
