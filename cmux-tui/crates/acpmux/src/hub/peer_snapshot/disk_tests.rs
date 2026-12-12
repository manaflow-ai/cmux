//! `disk.rs`: names, a copy written and read back whole, and what a scan leaves out.

use super::*;
use serde_json::json;
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

thread_local! {
    static RECORD_BYTES_ALLOCS: Cell<Option<usize>> = const { Cell::new(None) };
    /// While [`thread_peak_bytes`] runs on this thread: the bytes it holds now and at most.
    static PEAK_BYTES: Cell<Option<(isize, isize)>> = const { Cell::new(None) };
}

/// Counts `delta` bytes against this thread's peak, when one is measured.
fn note_bytes(delta: isize) {
    let _ = PEAK_BYTES.try_with(|peak| {
        if let Some((live, most)) = peak.get() {
            let live = live + delta;
            peak.set(Some((live, most.max(live))));
        }
    });
}

struct AllocationCounter;

// Test-only allocator: counting is enabled per thread, so unrelated tests do not
// affect the record-size assertion while the old `to_vec` implementation allocates.
unsafe impl GlobalAlloc for AllocationCounter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = RECORD_BYTES_ALLOCS.try_with(|count| {
            if let Some(value) = count.get() {
                count.set(Some(value.saturating_add(1)));
            }
        });
        note_bytes(layout.size() as isize);
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let _ = RECORD_BYTES_ALLOCS.try_with(|count| {
            if let Some(value) = count.get() {
                count.set(Some(value.saturating_add(1)));
            }
        });
        note_bytes(layout.size() as isize);
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        note_bytes(-(layout.size() as isize));
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        let _ = RECORD_BYTES_ALLOCS.try_with(|count| {
            if let Some(value) = count.get() {
                count.set(Some(value.saturating_add(1)));
            }
        });
        note_bytes(size as isize - layout.size() as isize);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: AllocationCounter = AllocationCounter;

/// `run`'s result and how many allocations it made on this thread (Linux scale tests only).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn thread_allocations<T>(run: impl FnOnce() -> T) -> (T, usize) {
    let outer = RECORD_BYTES_ALLOCS.with(|count| count.replace(Some(0)));
    let value = run();
    let made = RECORD_BYTES_ALLOCS.with(|count| count.replace(outer)).unwrap_or(0);
    (value, made)
}

/// `run`'s result and the most bytes it held at once on this thread above what it started with
/// (Linux benches only).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn thread_peak_bytes<T>(run: impl FnOnce() -> T) -> (T, usize) {
    let outer = PEAK_BYTES.with(|peak| peak.replace(Some((0, 0))));
    let value = run();
    let most = PEAK_BYTES.with(|peak| peak.replace(outer)).map_or(0, |(_, most)| most);
    (value, most.max(0) as usize)
}

/// Starts counting this thread's bytes from zero, unless they are counted already; whether it
/// started. For a measure that spans calls (a source on an actor's thread), where
/// [`thread_peak_bytes`]'s closure cannot.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn thread_peak_start() -> bool {
    PEAK_BYTES.with(|peak| peak.get().is_none() && peak.replace(Some((0, 0))).is_none())
}

/// The most bytes this thread held at once, over where [`thread_peak_start`] began, since the
/// last call; the next call counts from the bytes held now. `None` when not counting.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn thread_peak_take() -> Option<usize> {
    PEAK_BYTES.with(|peak| {
        let (live, most) = peak.get()?;
        peak.set(Some((live, live)));
        Some(most.max(0) as usize)
    })
}

fn key(mux: &str) -> Key {
    ("huge-blue".to_owned(), mux.to_owned())
}

fn head(mux: &str) -> Head {
    Head {
        peer: "huge-blue".into(),
        session_id: mux.into(),
        generation: Some(7),
        ..Head::default()
    }
}

#[cfg(acpmux_tests_hub)]
#[test]
fn record_size_includes_its_line_terminator_without_building_a_vec() {
    let value = json!({"sessionId": "m1", "seq": 1, "msg": "🙂"});
    let expected = serde_json::to_vec(&value).unwrap().len() as u64 + 1;
    RECORD_BYTES_ALLOCS.with(|count| count.set(Some(0)));
    assert_eq!(record_bytes(&value), expected);
    let allocations = RECORD_BYTES_ALLOCS.with(|count| count.replace(None).unwrap_or(0));
    assert_eq!(allocations, 0, "record_bytes allocated {allocations} times");
}

#[cfg(acpmux_tests_hub)]
#[test]
fn names_are_lowercase_hex_so_ids_that_differ_in_case_never_share_a_file() {
    let root = Path::new("/r");
    let (lower, upper) = (path(root, &key("m1")).unwrap(), path(root, &key("M1")).unwrap());
    assert_ne!(lower.to_string_lossy().to_lowercase(), upper.to_string_lossy().to_lowercase());
    assert_eq!(unhex(&hex("M1/../x").unwrap()).as_deref(), Some("M1/../x"));
    assert_eq!(unhex("4D31"), None, "uppercase hex is not a name this writes");
    assert!(path(root, &key(&"x".repeat(ID_BYTES + 1))).is_none());
    // The longest id kept still names a file once `write_atomic` swaps `.json` for its longest
    // temporary suffix.
    let longest = path(root, &key(&"x".repeat(ID_BYTES))).unwrap();
    let stem = longest.file_stem().unwrap().len();
    assert!(stem + TMP_SUFFIX_BYTES <= 255, "{stem}");
    assert!(path(root, &key("")).is_none());
}

#[cfg(acpmux_tests_hub)]
#[test]
fn a_copy_reads_back_whole_or_not_at_all() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-psd");
    let root = dir.path().join(".snapshots");
    let records: BTreeMap<u64, Rec> = (1..=3)
        .map(|s| (s, Rec::new(&json!({"sessionId": "m1", "seq": s, "kind": "k"}))))
        .collect();
    let bytes = encode(&head("m1"), &records);
    write(crate::config::write_atomic, &root, &key("m1"), &bytes).unwrap();
    let file = path(&root, &key("m1")).unwrap();
    let (got, read_back) = read(&file, &key("m1")).unwrap().unwrap();
    assert_eq!((got, read_back), (head("m1"), records));
    assert_eq!(read_head(&file, &key("m1")).unwrap(), Some(head("m1")));
    // Another session's head under this name is not this session's copy.
    assert!(read(&file, &key("m2")).is_err());
    // A cut copy, or one with a line that does not parse, is not a copy.
    std::fs::write(&file, &bytes[..bytes.len() - 3]).unwrap();
    assert!(read(&file, &key("m1")).is_err());
    let mut bad = bytes.clone();
    bad.extend_from_slice(b"{not json\n");
    std::fs::write(&file, &bad).unwrap();
    assert!(read(&file, &key("m1")).is_err());
    // A record of another session in this session's copy.
    let mut other = bytes.clone();
    other.extend_from_slice(b"{\"sessionId\":\"m2\",\"seq\":4}\n");
    std::fs::write(&file, &other).unwrap();
    assert!(read(&file, &key("m1")).is_err());
    assert!(read(&path(&root, &key("m9")).unwrap(), &key("m9")).unwrap().is_none());
}

// Symlinks are made with the Unix call; the scan's code is the same on Windows.
#[cfg(unix)]
#[cfg(acpmux_tests_hub)]
#[test]
fn a_scan_finds_copies_and_reports_everything_else_as_stray() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-psd");
    let root = dir.path().join(".snapshots");
    let records = BTreeMap::new();
    write(crate::config::write_atomic, &root, &key("m1"), &encode(&head("m1"), &records)).unwrap();
    let peer = peer_dir(&root, "huge-blue").unwrap();
    std::fs::write(peer.join("6d31.tmp-1-2"), b"left by a crash").unwrap();
    std::fs::write(root.join("not-hex"), b"x").unwrap();
    std::os::unix::fs::symlink("/etc/hosts", peer.join("6d32.json")).unwrap();
    // A peer directory that is a symlink to a directory elsewhere, and an empty peer directory.
    let elsewhere = dir.path().join("elsewhere");
    std::fs::create_dir(&elsewhere).unwrap();
    std::fs::write(elsewhere.join("6d31.json"), b"not ours").unwrap();
    std::os::unix::fs::symlink(&elsewhere, peer_dir(&root, "other").unwrap()).unwrap();
    std::fs::create_dir(peer_dir(&root, "gone").unwrap()).unwrap();
    let found = scan(&root).unwrap();
    assert_eq!(found.copies.len(), 1);
    assert_eq!(found.copies[0].0, key("m1"));
    assert_eq!(found.stray.len(), 4, "{:?}", found.stray);
    assert_eq!(found.empty, vec![peer_dir(&root, "gone").unwrap()]);
    for (path, _) in &found.stray {
        remove(path).unwrap();
    }
    assert!(std::fs::metadata("/etc/hosts").is_ok(), "a symlink's target is never touched");
    assert!(elsewhere.join("6d31.json").exists(), "nor what a symlinked directory holds");
    assert!(scan(&root).unwrap().stray.is_empty());
    assert!(scan(&dir.path().join("missing")).unwrap().copies.is_empty());
}

#[cfg(acpmux_tests_hub)]
#[test]
fn a_file_or_head_past_its_bound_is_not_written_scanned_or_read() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-psd");
    let root = dir.path().join(".snapshots");
    // As another program (or an earlier, larger build) could leave them.
    let put = |mux: &str, bytes: &[u8]| {
        let file = path(&root, &key(mux)).unwrap();
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, bytes).unwrap();
        file
    };
    let mut bytes = encode(&head("m1"), &BTreeMap::new());
    bytes.extend(std::iter::repeat_n(b' ', super::super::FILE_BYTES as usize));
    assert!(write(crate::config::write_atomic, &root, &key("m1"), &bytes).is_err());
    let big = put("m1", &bytes);
    assert!(read(&big, &key("m1")).is_err());
    assert!(read_head(&big, &key("m1")).is_err(), "a whole head does not make it a copy");
    // A cut line is never written.
    assert!(write(crate::config::write_atomic, &root, &key("m3"), b"{}").is_err());
    let found = scan(&root).unwrap();
    assert!(found.copies.is_empty() && found.stray.iter().any(|(p, _)| *p == big));
    // A head with no end within its bound.
    let endless = vec![b'{'; super::super::HEAD_BYTES as usize * 2];
    assert!(write(crate::config::write_atomic, &root, &key("m2"), &endless).is_err());
    assert!(read_head(&put("m2", &endless), &key("m2")).is_err());
    // A seq past what a client's number holds is no seq.
    assert_eq!(seq_of(&json!({"seq": 1u64 << 53})), None);
    assert_eq!(seq_of(&json!({"seq": (1u64 << 53) - 1})), Some((1 << 53) - 1));
}

#[cfg(acpmux_tests_hub)]
#[test]
fn a_head_reads_only_within_the_bound_the_writer_holds_it_to() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-psd");
    let root = dir.path().join(".snapshots");
    let padded = |n: u64| Head { summary: Value::String("x".repeat(n as usize)), ..head("m1") };
    let bare = serde_json::to_vec(&padded(0)).unwrap().len() as u64;
    // A head whose line and newline are exactly the bound reads; one byte more does not.
    for (extra, fits) in [(0, true), (1, false)] {
        let h = padded(super::super::HEAD_BYTES - 1 - bare + extra);
        let line = serde_json::to_vec(&h).unwrap().len() as u64;
        assert_eq!(head_fits(line), fits);
        let bytes = encode(&h, &BTreeMap::new());
        assert_eq!(write(crate::config::write_atomic, &root, &key("m1"), &bytes).is_ok(), fits);
        let file = path(&root, &key("m1")).unwrap();
        std::fs::write(&file, &bytes).unwrap();
        assert_eq!(read_head(&file, &key("m1")).is_ok(), fits);
        assert_eq!(read(&file, &key("m1")).is_ok(), fits);
    }
}

/// What 1,000 streaming records (the commonest kind on a fleet host: a chunk of an agent's
/// message, 600 bytes of text) cost held as trees and as text: the number behind `Rec`.
#[cfg(acpmux_tests_hub)]
#[test]
fn a_record_held_as_text_costs_about_its_text_not_eight_times_it() {
    let texts: Vec<String> = (1..=1000u64)
        .map(|seq| {
            json!({
                "at": 1_796_198_549_476u64 + seq, "dir": "mux", "kind": "agent_message_chunk",
                "seq": seq, "sessionId": "01a1e3f0-e8a7-7488-a4c1-0eb969d4bbc0",
                "msg": {"jsonrpc": "2.0", "method": "session/update", "params": {
                    "_meta": {"acpmux": {"subagent": "01a1e3f0-e8a7-7488-a4c1-0eb969d4bbc0/toolu_01"}},
                    "sessionId": "01a1e3f0-e8a7-7488-a4c1-0eb969d4bbc0",
                    "update": {
                        "content": {"text": "x".repeat(131), "type": "text"},
                        "messageId": "01a1e3f0-e8a7-7488-a4c1-0eb969d4bbc0",
                        "sessionUpdate": "agent_message_chunk"}}}
            })
            .to_string()
        })
        .collect();
    let text: usize = texts.iter().map(String::len).sum();
    let (trees, as_trees) = thread_peak_bytes(|| {
        texts.iter().map(|t| serde_json::from_str::<Value>(t).unwrap()).collect::<Vec<_>>()
    });
    drop(trees);
    let (held, as_text) = thread_peak_bytes(|| {
        let recs: BTreeMap<u64, Rec> = texts
            .iter()
            .map(|t| serde_json::from_str::<Value>(t).unwrap())
            .map(|v| (seq_of(&v).unwrap(), Rec::new(&v)))
            .collect();
        recs
    });
    let kept: usize = held.values().map(|r| r.text().len()).sum();
    eprintln!("1000 records, {text} bytes of text: trees {as_trees} B, text {as_text} B");
    assert_eq!(kept, text, "the text is the record, byte for byte");
    assert!(as_trees > text * 5, "a tree is several times its text: {as_trees} for {text}");
    assert!(as_text < text * 2, "the text costs about itself: {as_text} for {text}");
}
