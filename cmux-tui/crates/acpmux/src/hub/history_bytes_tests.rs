use super::*;
use std::io::Write;

fn segment(dir: &Path, index: u32, len: usize) {
    std::fs::write(dir.join(format!("{index:06}.ndjson")), vec![b'x'; len]).unwrap();
}

/// A folder's sum is the sum of its `.ndjson` files, whatever else it holds.
#[test]
fn the_sum_is_the_segments_alone() {
    let dir = tempfile::tempdir().unwrap();
    segment(dir.path(), 1, 100);
    segment(dir.path(), 2, 50);
    std::fs::write(dir.path().join("000001.idx"), vec![0u8; 999]).unwrap();
    assert_eq!(of(dir.path()), Some(150));
    assert_eq!(of(&dir.path().join("none")), None);
}

/// The open segment's growth shows on the next read with no change to the folder, and a new
/// segment shows at once. A kept listing is not what answers a changed folder.
#[test]
fn appends_and_new_segments_show_on_the_next_read() {
    let dir = tempfile::tempdir().unwrap();
    segment(dir.path(), 1, 100);
    segment(dir.path(), 2, 10);
    // Calm: the folder's modify time is older than RACY, so the listing is kept.
    std::thread::sleep(RACY + Duration::from_millis(30));
    assert_eq!(of(dir.path()), Some(110));
    let mut open =
        std::fs::OpenOptions::new().append(true).open(dir.path().join("000002.ndjson")).unwrap();
    open.write_all(&[b'y'; 25]).unwrap();
    assert_eq!(of(dir.path()), Some(135));
    segment(dir.path(), 3, 7);
    assert_eq!(of(dir.path()), Some(142));
    std::fs::remove_file(dir.path().join("000001.ndjson")).unwrap();
    assert_eq!(of(dir.path()), Some(42));
}

/// A repeated read of a chat with many segments makes two `stat`s, not one per segment: it
/// lists the folder once. Counted by the listing the kept sum would otherwise redo: a segment
/// removed behind the folder's modify time (restored here) is not seen until [`REUSE`].
#[test]
fn a_calm_folder_is_not_listed_again() {
    let dir = tempfile::tempdir().unwrap();
    for i in 1..=50 {
        segment(dir.path(), i, 10);
    }
    std::thread::sleep(RACY + Duration::from_millis(30));
    assert_eq!(of(dir.path()), Some(500));
    // Change a lower segment in place: the folder's modify time does not move.
    let before = std::fs::metadata(dir.path()).unwrap().modified().unwrap();
    std::fs::write(dir.path().join("000001.ndjson"), vec![b'z'; 1000]).unwrap();
    assert_eq!(std::fs::metadata(dir.path()).unwrap().modified().unwrap(), before);
    assert_eq!(of(dir.path()), Some(500), "the kept sum answers while the folder is unchanged");
}

/// Same harness before and after: 250 segments, 2,000 reads. Run with
/// `cargo test -p acpmux --release history_bytes_bench -- --ignored --nocapture`.
#[test]
#[ignore]
fn history_bytes_bench() {
    let dir = tempfile::tempdir().unwrap();
    for i in 1..=250 {
        segment(dir.path(), i, 4096);
    }
    std::thread::sleep(RACY + Duration::from_millis(30));
    let rounds = 2000;
    let t = Instant::now();
    for _ in 0..rounds {
        assert_eq!(list(dir.path()).map(|(_, a, b)| a + b), Some(250 * 4096));
    }
    let list_each = t.elapsed();
    let t = Instant::now();
    for _ in 0..rounds {
        assert_eq!(of(dir.path()), Some(250 * 4096));
    }
    let kept = t.elapsed();
    eprintln!(
        "history_bytes 250 segments: list every read {:.1} us/read, kept {:.1} us/read",
        list_each.as_secs_f64() * 1e6 / rounds as f64,
        kept.as_secs_f64() * 1e6 / rounds as f64
    );
}
