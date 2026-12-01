use super::*;

#[test]
fn a_fresh_file_is_the_count() {
    let now = 1_000_000;
    assert_eq!(fresh(&encode(2, now - 1_000), now), Some(2));
    assert_eq!(fresh(&encode(0, now), now), Some(0));
    assert_eq!(fresh(br#"{"localTurns":3,"at":999000}"#, now), Some(3));
}

#[test]
fn a_stale_future_or_broken_file_is_no_answer() {
    let now = 1_000_000;
    assert_eq!(fresh(&encode(1, now - FRESH.as_millis() as u64 - 1), now), None);
    assert_eq!(fresh(&encode(1, now + 6_000), now), None);
    assert_eq!(fresh(b"{\"localTurns\":", now), None);
    assert_eq!(fresh(b"", now), None);
}

#[test]
fn the_file_is_one_line() {
    assert_eq!(encode(4, 7), b"{\"localTurns\":4,\"at\":7}\n".to_vec());
}

/// The heartbeat is rewritten 720 times an hour at idle, so it must cost no sync: before, each
/// write was a file sync and a directory sync (`F_FULLFSYNC` on macOS, about 7 MB/h of physical
/// writes on an idle Mac). Several writes in a row leave the newest bytes, whole.
#[test]
fn the_heartbeat_is_written_whole_and_never_synced() {
    let dir = std::env::temp_dir().join(format!(
        "acpmux-turns-file-{}-{}",
        std::process::id(),
        crate::store::now_ms()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("turns.json");
    let syncs = crate::config::startup_seams::Count::syncs(&dir);
    for n in 0..50 {
        write_later(path.clone(), encode(n, 1_000 + n));
    }
    assert!(crate::disk_writer::flush(Duration::from_secs(10)));
    assert_eq!(std::fs::read(&path).unwrap(), encode(49, 1_049));
    assert_eq!(syncs.get(), 0, "the turns heartbeat synced the disk");
    let _ = std::fs::remove_dir_all(&dir);
}
