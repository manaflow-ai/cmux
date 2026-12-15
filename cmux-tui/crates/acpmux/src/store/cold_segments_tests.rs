//! Cold segments (`store/cold_segments.rs`): every reader reads them as before, and a crash, a
//! full disk or a damaged archive at any point loses nothing.

use super::*;
use std::collections::BTreeSet;

/// The smallest segment a store rolls at (`LocalStore::new`).
pub(super) const SEGMENT: u64 = 64 * 1024;
pub(super) const ID: &str = "c";

pub(super) fn record(seq: u64) -> EventRecord {
    let pad = "x".repeat((seq as usize * 37) % 900);
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: serde_json::json!({"text": format!("{seq} {pad}")}),
        host_seq: None,
    }
}

pub(super) fn store(sessions: &Path) -> LocalStore {
    LocalStore::new(sessions.to_path_buf(), SEGMENT).unwrap()
}

/// A chat of `total` records in a fresh home: the home, its sessions folder and the store.
pub(super) fn chat(total: u64) -> (tempfile::TempDir, PathBuf, LocalStore) {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for seq in 1..=total {
        store.append(ID, &record(seq)).unwrap();
    }
    store.close_log(ID);
    (home, sessions, store)
}

pub(super) fn all(store: &dyn Store) -> Vec<EventRecord> {
    let mut out = Vec::new();
    store
        .scan(ID, 0, &mut |rec| {
            out.push(rec);
            true
        })
        .unwrap();
    out
}

pub(super) fn expected(total: u64) -> Vec<EventRecord> {
    (1..=total).map(record).collect()
}

/// Pages of 400 back from the end (`scan_back`, the paging read).
fn pages(store: &LocalStore) -> Vec<Vec<EventRecord>> {
    let mut out = Vec::new();
    let mut before = u64::MAX;
    loop {
        let mut page = Vec::new();
        store
            .scan_back(ID, 0, before, &|_, _| false, &mut |rec| {
                page.push(rec);
                page.len() < 400
            })
            .unwrap();
        let Some(last) = page.last() else { break };
        before = last.seq;
        out.push(page);
    }
    out
}

/// Every sealed segment moved cold: how many.
pub(super) fn move_all(store: &LocalStore) -> u64 {
    let mut moved = 0;
    while let Some(staged) = store.stage_cold_segments(ID, 2, DEFAULT_LEVEL).unwrap() {
        let done = store.commit_cold_segments(ID, staged).unwrap();
        assert!(done.segments > 0, "a staged segment did not move");
        moved += done.segments;
    }
    moved
}

pub(super) fn names(dir: &Path) -> BTreeSet<String> {
    std::fs::read_dir(dir)
        .map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect())
        .unwrap_or_default()
}

fn flip_byte(path: &Path, at: usize) {
    let mut bytes = std::fs::read(path).unwrap();
    bytes[at] ^= 0x5a;
    std::fs::write(path, &bytes).unwrap();
}

/// Sealed segments moved cold read back through the store as they were: every record by a
/// forward scan, and pages from the end (`scan_back`, the paging read) the same as before. Only
/// the open segment, never `000000` or the newest, stays a `.ndjson`.
#[test]
fn cold_segments_page_back_as_before() {
    let (_home, sessions, store) = chat(1500);
    let local = pages(&store);
    let segs = store.segment_files(ID).unwrap();
    assert!(segs.len() > 4, "{} segments", segs.len());
    assert_eq!(move_all(&store), segs.len() as u64 - 1);
    let listed = store.segment_files(ID).unwrap();
    assert_eq!(listed.len(), segs.len());
    assert!(listed[..listed.len() - 1].iter().all(|(_, p)| is_cold(p)));
    assert!(!is_cold(&listed[listed.len() - 1].1));
    let events = sessions.join(ID).join("events");
    assert_eq!(names(&events).iter().filter(|n| n.ends_with(".ndjson")).count(), 1);
    assert_eq!(all(&store), expected(1500));
    assert_eq!(pages(&store), local);
    // A store opened again lists the same and appends past the newest.
    let reopened = self::store(&sessions);
    reopened.append(ID, &record(1501)).unwrap();
    assert_eq!(all(&reopened), expected(1501));
}

/// A record longer than a chunk may hold goes cold in pieces, reads back whole and pages back as
/// before. 2026-12-09: a 1.6 MB line made segment 30 of a coordinator chat fail its
/// read-back at every pass, and no later segment went cold (28 of 1,151).
#[test]
fn a_record_longer_than_a_chunk_goes_cold_in_pieces() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    let mut want = Vec::new();
    for seq in 1..=600 {
        let mut rec = record(seq);
        if seq == 200 || seq == 201 {
            // Strings each shorter than a blob (`blobs::BLOB_MIN`): the line stays whole, in pieces.
            rec.msg = serde_json::json!({"parts": vec!["y".repeat(4000); 520]});
        }
        store.append(ID, &rec).unwrap();
        want.push(rec);
    }
    store.close_log(ID);
    let local = pages(&store);
    let segs = store.segment_files(ID).unwrap().len() as u64;
    assert_eq!(move_all(&store), segs - 1);
    assert_eq!(all(&store), want);
    assert_eq!(pages(&store), local);
}

/// Segment `000000`, a fork's or moved chat's history, goes cold with the other sealed ones
/// and reads back as it was; written again afterwards, the new one is the log and the next
/// settle sets the old archive aside.
#[test]
fn a_history_segment_goes_cold_and_a_rewrite_of_it_wins() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    let history = |store: &LocalStore, tag: &str| {
        let mut writer = store.history_writer(ID).unwrap().unwrap();
        for seq in 1..=300 {
            let mut rec = record(seq);
            rec.msg["tag"] = serde_json::json!(tag);
            writer.write(&rec).unwrap();
        }
        writer.commit().unwrap();
    };
    history(&store, "first");
    for seq in 301..=900 {
        store.append(ID, &record(seq)).unwrap();
    }
    store.close_log(ID);
    let before = all(&store);
    let segs = store.segment_files(ID).unwrap();
    assert_eq!(segs[0].0, 0);
    assert!(segs.len() > 3, "{} segments", segs.len());
    assert_eq!(move_all(&store), segs.len() as u64 - 1);
    let listed = store.segment_files(ID).unwrap();
    assert!(is_cold(&listed[0].1), "000000 went cold");
    assert!(!sessions.join(ID).join("events").join("000000.ndjson").exists());
    assert_eq!(all(&store), before);
    assert_eq!(pages(&store).concat().len(), before.len());

    history(&store, "second");
    let tag = |recs: &[EventRecord]| recs[0].msg["tag"].as_str().unwrap().to_owned();
    assert_eq!(tag(&all(&store)), "second");
    assert!(!sessions.join(ID).join("events").join("000000.cold.idx").exists());
    store.settle_cold_segments(ID).unwrap();
    let after = all(&store);
    assert_eq!(tag(&after), "second");
    assert_eq!(after.len(), before.len());
    assert!(!is_cold(&store.segment_files(ID).unwrap()[0].1));
    assert!(!sessions.join(ID).join(COLD_DIR).join("000000.zst").exists());

    // A crash between the rename and the index going aside: the settle keeps the rewrite.
    move_all(&store);
    assert!(is_cold(&store.segment_files(ID).unwrap()[0].1));
    let events = sessions.join(ID).join("events");
    let idx = events.join("000000.cold.idx");
    let kept = std::fs::read(&idx).unwrap();
    history(&store, "third");
    std::fs::write(&idx, kept).unwrap();
    store.settle_cold_segments(ID).unwrap();
    assert_eq!(tag(&all(&store)), "third");
    assert!(!idx.exists());
    assert!(!names(&events).iter().any(|n| n.contains(".ndjson.orphan")));
}

/// A chat of `total` records with a `turn_result` every 50th, the rest agent output.
fn chat_with_turns(total: u64) -> (tempfile::TempDir, PathBuf, LocalStore) {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for seq in 1..=total {
        store.append(ID, &turn_record(seq)).unwrap();
    }
    store.close_log(ID);
    (home, sessions, store)
}

fn turn_record(seq: u64) -> EventRecord {
    if seq.is_multiple_of(50) {
        EventRecord {
            seq,
            at: seq,
            dir: "mux".into(),
            kind: "turn_result".into(),
            msg: serde_json::json!({"status": "failed", "turnId": format!("t{seq}")}),
            host_seq: None,
        }
    } else {
        record(seq)
    }
}

/// Every `turn_result` back from the end through the copies (`scan_back_indexed`, a log load's
/// catch-up and rate hold), and the raw bytes of cold chunks the read decoded.
fn results_back(store: &LocalStore) -> (Vec<u64>, u64) {
    DECODED.with(|n| n.set(0));
    let mut seqs = Vec::new();
    store
        .scan_back_indexed(ID, 0, u64::MAX, &|_, kind| kind != b"turn_result", &mut |rec| {
            seqs.push(rec.seq);
            true
        })
        .unwrap();
    (seqs, DECODED.with(std::cell::Cell::get))
}

/// A read back over a chat's history for indexed kinds reads a cold segment's copy, carried over
/// from its `.ndjson` when it went cold, and decodes none of its chunks: each such read (a log
/// load's catch-up, rate hold and resume, on every start) decoded every cold segment of the chat,
/// about 1 GB of allocations on the first start after a 1 GB chat went cold (goal
/// infinite-chats, `restartPeakRss` 1.41x). A segment that lost its copy gets one by the next
/// kinds scan, so only that scan decodes it.
#[test]
fn a_read_back_for_indexed_kinds_reads_cold_segments_copies_not_their_chunks() {
    let (_home, sessions, store) = chat_with_turns(1500);
    let want: Vec<u64> = (1..=1500).rev().filter(|s| s % 50 == 0).collect();
    // The first indexed read makes the copies before the segments go cold.
    assert_eq!(results_back(&store).0, want);
    let moved = move_all(&store);
    assert!(moved > 3, "{moved} segments went cold");
    assert_eq!(results_back(&store), (want.clone(), 0), "a read back decoded cold chunks");
    // A store opened again (a restart) reads the same copies.
    let reopened = self::store(&sessions);
    assert_eq!(results_back(&reopened), (want.clone(), 0));
    // A forward scan for indexed kinds (a log load's) reads them too.
    let forward = |store: &LocalStore| {
        DECODED.with(|n| n.set(0));
        let mut seqs = Vec::new();
        store
            .scan_kinds(ID, &["turn_result"], &mut |rec| {
                seqs.push(rec.seq);
                true
            })
            .unwrap();
        (seqs.len(), DECODED.with(std::cell::Cell::get))
    };
    assert_eq!(forward(&reopened), (30, 0), "a kinds scan decoded cold chunks");
    // A cold segment whose copy is gone: the next kinds scan decodes it once and makes the copy
    // again, as it does a local segment's; the reads after it decode nothing.
    let copy = sessions.join(ID).join(super::kind_index::DIR).join("000001.ndjson");
    std::fs::remove_file(&copy).unwrap();
    let (n, decoded) = forward(&reopened);
    assert_eq!(n, 30);
    assert!(decoded > 0, "the copy was made without reading the segment");
    assert!(copy.exists(), "no copy was made for the cold segment");
    assert_eq!(forward(&reopened), (30, 0));
    assert_eq!(results_back(&reopened), (want, 0));
}

/// `tail_after` reads newest first through every segment, cold ones too.
#[test]
fn tail_after_counts_cold_segments() {
    let (_home, _sessions, store) = chat(1500);
    move_all(&store);
    assert_eq!(store.tail_after(ID, 0).unwrap(), (1500, 1500));
    assert_eq!(store.tail_after(ID, 10).unwrap(), (1490, 1500));
}

/// A crash after each step of a move: the store opened again reads every record once, the next
/// settle leaves no temporary file, stray archive or second copy, and the next pass finishes.
#[test]
fn a_crash_at_every_step_of_a_move_loses_nothing() {
    for step in [Step::Written, Step::Renamed, Step::IndexStaged, Step::Committed, Step::Removed] {
        let (_home, sessions, store) = chat(1200);
        let before = all(&store);
        CRASH_AFTER.with(|c| c.set(Some(step)));
        let crashed =
            store.stage_cold_segments(ID, 1, DEFAULT_LEVEL).and_then(|staged| match staged {
                Some(staged) => store.commit_cold_segments(ID, staged).map(|_| ()),
                None => Ok(()),
            });
        CRASH_AFTER.with(|c| c.set(None));
        let error = crashed.expect_err("the injected crash");
        assert!(error.is::<Crash>(), "{step:?}: {error:#}");
        drop(store);

        let restarted = self::store(&sessions);
        assert_eq!(all(&restarted), before, "{step:?}: read after the crash");
        restarted.settle_cold_segments(ID).unwrap();
        assert_eq!(all(&restarted), before, "{step:?}: read after the settle");
        let events = names(&sessions.join(ID).join("events"));
        let cold = names(&sessions.join(ID).join(COLD_DIR));
        assert!(
            events.iter().chain(&cold).all(|n| !n.contains(".tmp-")),
            "{step:?}: {events:?} {cold:?}"
        );
        for name in &cold {
            let index: u32 = name.trim_end_matches(".zst").parse().unwrap();
            let idx = format!("{index:06}{IDX_SUFFIX}");
            let ndjson = format!("{index:06}.ndjson");
            assert!(events.contains(&idx), "{step:?}: {name} has no index");
            assert!(!events.contains(&ndjson), "{step:?}: {name} beside its segment");
        }
        move_all(&restarted);
        assert_eq!(all(&restarted), before, "{step:?}: read after the next pass");
    }
}

/// A full disk while the archive is written: the segment stays as it was, no part of the
/// archive is left, and the next pass moves it.
#[test]
fn a_full_disk_while_archiving_keeps_the_segment_and_the_next_pass_moves_it() {
    let (_home, sessions, store) = chat(1200);
    let events = sessions.join(ID).join("events");
    let first = events.join("000001.ndjson");
    let bytes = std::fs::read(&first).unwrap();
    DISK_FULL_AFTER.with(|c| c.set(Some(16)));
    let full = store.stage_cold_segments(ID, 1, DEFAULT_LEVEL);
    DISK_FULL_AFTER.with(|c| c.set(None));
    let error = full.err().expect("a full disk fails the move");
    assert!(
        error.chain().any(|e| e
            .downcast_ref::<std::io::Error>()
            .is_some_and(|io| io.kind() == std::io::ErrorKind::StorageFull)),
        "{error:#}"
    );
    assert_eq!(std::fs::read(&first).unwrap(), bytes, "the segment is as it was");
    assert!(names(&sessions.join(ID).join(COLD_DIR)).is_empty());
    assert!(names(&events).iter().all(|n| !n.contains(IDX_SUFFIX)));
    assert_eq!(all(&store), expected(1200));
    assert!(move_all(&store) > 0, "the next pass moves it");
    assert_eq!(all(&store), expected(1200));
}

/// A segment holding a line longer than a chunk's old limit (a prompt with an image inline,
/// megabytes) goes cold and reads back whole, and so do the segments after it. Before, its archive
/// failed its own read-back and every pass stopped at it, so the chat's later segments stayed
/// plain too.
#[test]
fn a_segment_with_a_line_of_megabytes_goes_cold_and_the_next_ones_follow() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    let big = |seq: u64| EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "session/prompt".into(),
        msg: serde_json::json!({"image": "QUJD".repeat(900_000)}),
        host_seq: None,
    };
    let mut want = Vec::new();
    for seq in 1..=1200u64 {
        let rec = if seq == 40 || seq == 41 { big(seq) } else { record(seq) };
        store.append(ID, &rec).unwrap();
        want.push(rec);
    }
    store.close_log(ID);
    let segs = store.segment_files(ID).unwrap();
    assert!(segs.len() > 4, "{} segments", segs.len());
    let line = std::fs::read(&segs[0].1).unwrap().len();
    assert!(line as u64 > CHUNK_RAW as u64 * 4 + (1 << 20), "{line} bytes");
    assert_eq!(move_all(&store), segs.len() as u64 - 1);
    let listed = store.segment_files(ID).unwrap();
    assert!(listed[..listed.len() - 1].iter().all(|(_, p)| is_cold(p)));
    assert_eq!(all(&store), want);
    let comp: u64 = names(&sessions.join(ID).join(COLD_DIR))
        .iter()
        .map(|n| std::fs::metadata(sessions.join(ID).join(COLD_DIR).join(n)).unwrap().len())
        .sum();
    assert!(comp < line as u64, "{comp} compressed bytes for a {line}-byte first segment");
}

/// Before and after on a copy of a real chat's store: `ACPMUX_COLD_COPY=<sessions>/<id>` (a
/// copy, never the live one) moves every sealed segment and prints the `events/` + `cold-segments/`
/// bytes before and after. `cargo test ... a_copied_store -- --ignored --nocapture`.
#[test]
#[ignore = "needs ACPMUX_COLD_COPY, a copy of a chat's folder"]
fn a_copied_store_goes_cold_whole() {
    let Some(dir) = std::env::var_os("ACPMUX_COLD_COPY").map(PathBuf::from) else { return };
    let (sessions, id) = (
        dir.parent().unwrap().to_path_buf(),
        dir.file_name().unwrap().to_string_lossy().into_owned(),
    );
    let bytes = |d: &Path| -> u64 {
        std::fs::read_dir(d)
            .map_or(0, |rd| rd.flatten().map(|e| e.metadata().map_or(0, |m| m.len())).sum())
    };
    let tree = |d: &Path| -> u64 {
        let mut total = bytes(d);
        for shard in std::fs::read_dir(d).into_iter().flatten().flatten() {
            if shard.path().is_dir() {
                total += bytes(&shard.path());
            }
        }
        total
    };
    let size = || {
        bytes(&dir.join("events")) + bytes(&dir.join(COLD_DIR)) + tree(&dir.join(blobs::BLOBS_DIR))
    };
    let store = LocalStore::new(sessions, 8 << 20).unwrap();
    let before = store.segment_files(&id).unwrap();
    let (raw, hot) = (size(), before.iter().filter(|(_, p)| !is_cold(p)).count());
    let mut moved = 0;
    while let Some(staged) = store.stage_cold_segments(&id, 2, DEFAULT_LEVEL).unwrap() {
        moved += store.commit_cold_segments(&id, staged).unwrap().segments;
    }
    let after = size();
    println!(
        "COPY {id}: {} segments, {hot} hot before; moved {moved}; {raw} -> {after} bytes ({:.2}x); \
         blobs {} on (ACPMUX_COLD_BLOBS), {} bytes of them",
        before.len(),
        raw as f64 / after as f64,
        blobs::on(),
        tree(&dir.join(blobs::BLOBS_DIR)),
    );
    let left = store.segment_files(&id).unwrap().iter().filter(|(_, p)| !is_cold(p)).count();
    assert_eq!(left, 1, "every sealed segment went cold");
}

/// An archive whose bytes are wrong before its check never goes in place: the segment stays.
#[test]
fn a_byte_flipped_before_the_check_keeps_the_segment() {
    let (_home, sessions, store) = chat(1200);
    FLIP_BEFORE_CHECK.with(|c| c.set(true));
    let staged = store.stage_cold_segments(ID, 1, DEFAULT_LEVEL);
    FLIP_BEFORE_CHECK.with(|c| c.set(false));
    assert!(staged.is_err(), "a damaged archive is refused before it goes in place");
    assert!(names(&sessions.join(ID).join(COLD_DIR)).is_empty());
    assert!(sessions.join(ID).join("events").join("000001.ndjson").exists());
    assert_eq!(all(&store), expected(1200));
}

/// A crash between the commit and the segment's removal, then the archive damaged: the chat
/// reads from its segment, the settle sets the archive aside and keeps the segment, and the next
/// pass moves it again.
#[test]
fn a_damaged_archive_beside_its_segment_reads_from_the_segment() {
    let (_home, sessions, store) = chat(1200);
    CRASH_AFTER.with(|c| c.set(Some(Step::Committed)));
    let staged = store.stage_cold_segments(ID, 1, DEFAULT_LEVEL).unwrap().unwrap();
    assert!(store.commit_cold_segments(ID, staged).is_err());
    CRASH_AFTER.with(|c| c.set(None));
    let zst = zst_path(&sessions.join(ID), 1);
    flip_byte(&zst, 40);
    assert_eq!(all(&store), expected(1200), "read from the segment");
    store.settle_cold_segments(ID).unwrap();
    assert!(!zst.exists(), "the damaged archive is set aside");
    assert!(sessions.join(ID).join("events").join("000001.ndjson").exists());
    assert!(names(&sessions.join(ID).join(COLD_DIR)).iter().any(|n| n.contains(".damaged-")));
    assert_eq!(all(&store), expected(1200));
    move_all(&store);
    assert!(zst.exists());
    assert_eq!(all(&store), expected(1200));
}

/// A cold segment whose archive or index is damaged with no segment left: a read fails with an
/// error that names it (never a page with records missing), and no settle removes anything.
#[test]
fn a_damaged_archive_or_index_alone_is_a_clear_error_and_nothing_goes() {
    let (_home, sessions, store) = chat(1200);
    move_all(&store);
    let session = sessions.join(ID);
    let zst = zst_path(&session, 2);
    let saved = std::fs::read(&zst).unwrap();
    flip_byte(&zst, saved.len() / 2);
    let error = store.scan(ID, 0, &mut |_| true).expect_err("a damaged archive fails the read");
    assert!(format!("{error:#}").contains("damaged"), "{error:#}");
    let files = (names(&session.join("events")), names(&session.join(COLD_DIR)));
    store.settle_cold_segments(ID).unwrap();
    assert_eq!((names(&session.join("events")), names(&session.join(COLD_DIR))), files);
    std::fs::write(&zst, &saved).unwrap();
    assert_eq!(all(&store), expected(1200));

    let idx = idx_path(&session, 3);
    let text = std::fs::read(&idx).unwrap();
    std::fs::write(&idx, &text[..text.len() / 2]).unwrap();
    let error = store.scan(ID, 0, &mut |_| true).expect_err("a cut index fails the read");
    assert!(format!("{error:#}").contains("does not read"), "{error:#}");
    store.settle_cold_segments(ID).unwrap();
    assert!(idx.exists() && zst_path(&session, 3).exists(), "nothing is removed");
    std::fs::write(&idx, &text).unwrap();
    assert_eq!(all(&store), expected(1200));
}

/// An index whose chunk names a huge compressed length is damage read as an error, never an
/// allocation of that length (#43562 review F4).
#[test]
fn an_index_naming_a_huge_chunk_is_a_clear_error() {
    let (_home, sessions, store) = chat(1200);
    move_all(&store);
    let idx = idx_path(&sessions.join(ID), 2);
    let saved = std::fs::read(&idx).unwrap();
    let mut doc: serde_json::Value = serde_json::from_slice(&saved).unwrap();
    doc["chunks"][0][3] = serde_json::json!(u64::MAX / 2);
    std::fs::write(&idx, serde_json::to_vec(&doc).unwrap()).unwrap();
    let error =
        store.scan(ID, 0, &mut |_| true).expect_err("a chunk past the archive fails the read");
    assert!(format!("{error:#}").contains("damaged"), "{error:#}");
    std::fs::write(&idx, &saved).unwrap();
    assert_eq!(all(&store), expected(1200));
}

/// A warm or settle of a name that is not one chat folder (`..`, a separator, an absolute
/// path) is refused before it touches a file (#43562 review F1).
#[test]
fn a_warm_or_settle_outside_the_chat_tree_is_refused() {
    let (home, sessions, store) = chat(1200);
    move_all(&store);
    let outside = home.path().join("other");
    std::fs::create_dir_all(outside.join(COLD_DIR)).unwrap();
    std::fs::write(outside.join(COLD_DIR).join("000001.zst"), b"not ours").unwrap();
    for id in ["../other", "..", ".", "a/b", "/tmp", "", "a\\b"] {
        assert!(store.warm_cold_segments(id).is_err(), "{id:?} warmed");
        assert!(store.settle_cold_segments(id).is_err(), "{id:?} settled");
    }
    assert!(outside.join(COLD_DIR).join("000001.zst").exists(), "nothing outside sessions/ moved");
    assert_eq!(all(&store), expected(1200));
    let _ = sessions;
}

/// A page-back read that listed the segments before they went cold reads each one whole: the
/// `.ndjson` a move removed under it is read from its archive.
#[test]
fn a_page_back_while_segments_go_cold_reads_every_record() {
    let (_home, _sessions, store) = chat(1500);
    let local = pages(&store);
    let mut moved = false;
    let mut seen = Vec::new();
    store
        .scan_back(ID, 0, u64::MAX, &|_, _| false, &mut |rec| {
            if !moved {
                moved = true;
                assert!(move_all(&store) > 0);
            }
            seen.push(rec);
            true
        })
        .unwrap();
    assert_eq!(seen, local.concat(), "one read across the move");
    // And a forward scan the same way.
    let (_home, _sessions, store) = chat(1500);
    let mut moved = false;
    let mut seen = Vec::new();
    store
        .scan(ID, 0, &mut |rec| {
            if !moved {
                moved = true;
                assert!(move_all(&store) > 0);
            }
            seen.push(rec);
            true
        })
        .unwrap();
    assert_eq!(seen, expected(1500));
}

/// Retention leaves a cold segment as it is (every byte, the same file), and a cut that would
/// leave out a record of one is refused with the log unchanged.
/// A retention pass asked to keep an archive keeps the chat's cold segments in it too, each
/// archive and index byte for byte: the archive holds the whole history (#43562 review P1-F1).
#[test]
fn a_retention_archive_keeps_the_cold_segments() {
    let (home, sessions, store) = chat(1500);
    move_all(&store);
    let session = sessions.join(ID);
    let cold: Vec<u32> = names(&session.join(COLD_DIR))
        .iter()
        .filter_map(|n| n.strip_suffix(".zst")?.parse().ok())
        .collect();
    assert!(!cold.is_empty());
    let root = home.path().join("kept");
    let staged = store
        .stage_compaction(ID, CompactMode::Write { archive: Some(&root) })
        .unwrap()
        .expect("a log");
    assert!(store.commit_compaction(ID, staged).unwrap());
    let pass = std::fs::read_dir(root.join(ID)).unwrap().next().unwrap().unwrap().path();
    for index in cold {
        for from in [zst_path(&session, index), idx_path(&session, index)] {
            let kept = pass.join("events").join(from.file_name().unwrap());
            assert_eq!(
                std::fs::read(&kept).unwrap(),
                std::fs::read(&from).unwrap(),
                "{}",
                kept.display()
            );
        }
    }
    assert_eq!(all(&store), expected(1500));
}

/// An index whose chunks leave a gap is damage read as an error, never history that ends early
/// (#43562 review F4).
#[test]
fn an_index_with_a_gap_is_a_clear_error() {
    let (_home, sessions, store) = chat(1200);
    move_all(&store);
    let idx = idx_path(&sessions.join(ID), 2);
    let saved = std::fs::read(&idx).unwrap();
    let mut doc: serde_json::Value = serde_json::from_slice(&saved).unwrap();
    // Its one chunk now ends 4 KiB short of the segment: the rest is a gap.
    let raw_len = doc["rawLen"].as_u64().unwrap();
    doc["rawLen"] = serde_json::json!(raw_len + 4096);
    std::fs::write(&idx, serde_json::to_vec(&doc).unwrap()).unwrap();
    let error = store.scan(ID, 0, &mut |_| true).expect_err("a gapped index fails the read");
    assert!(format!("{error:#}").contains("cover"), "{error:#}");
    std::fs::write(&idx, &saved).unwrap();
    assert_eq!(all(&store), expected(1200));
}

#[test]
fn retention_leaves_cold_segments_and_a_cut_into_one_is_refused() {
    let (_home, sessions, store) = chat(1500);
    move_all(&store);
    let session = sessions.join(ID);
    let zst = zst_path(&session, 1);
    let archive = std::fs::read(&zst).unwrap();
    let staged =
        store.stage_compaction(ID, CompactMode::Write { archive: None }).unwrap().expect("a log");
    assert!(store.commit_compaction(ID, staged).unwrap());
    assert_eq!(std::fs::read(&zst).unwrap(), archive);
    assert!(names(&session.join(COLD_DIR)).iter().all(|n| n.ends_with(".zst")));
    assert_eq!(all(&store), expected(1500));

    let refused = store.truncate_after(ID, 5);
    assert!(refused.is_err(), "a cut into a cold segment: {refused:?}");
    assert_eq!(std::fs::read(&zst).unwrap(), archive);
    assert_eq!(all(&store), expected(1500));
}

/// The whole-chat archive (`store/cold.rs`) takes a chat with cold segments, every byte of them,
/// and brings it back as plain segments.
#[test]
fn a_whole_chat_archive_takes_its_cold_segments_and_brings_them_back() {
    let (_home, sessions, store) = chat(1500);
    move_all(&store);
    let staged = store.stage_cold(ID).unwrap().expect("a log to archive");
    assert!(store.commit_cold(ID, staged).unwrap());
    let session = sessions.join(ID);
    assert!(store.is_cold(ID));
    assert!(!session.join(COLD_DIR).exists(), "its archives went into the chat's");
    assert_eq!(all(&store), expected(1500), "rehydrated byte for byte");
    assert!(names(&session.join("events")).iter().all(|n| n.ends_with(".ndjson")));
    store.settle_cold_segments(ID).unwrap();
    assert!(move_all(&store) > 0, "its sealed segments go cold again");
    assert_eq!(all(&store), expected(1500));
}

/// The whole-chat archive takes a cold segment only as its archive decodes whole to what its index
/// records. An index damaged to a shorter `rawLen`, still valid JSON, would otherwise stage only
/// that prefix, hash the prefix as the file, and let the commit drop the intact segment archive
/// (#43562 review F1 at 8dd36113).
#[test]
fn a_whole_chat_archive_refuses_a_cold_segment_whose_index_is_short() {
    let (_home, sessions, store) = chat(1500);
    assert!(move_all(&store) > 0);
    let session = sessions.join(ID);
    let idx = names(&session.join("events"))
        .into_iter()
        .find(|n| n.ends_with(".cold.idx"))
        .expect("a cold segment's index");
    let idx = session.join("events").join(idx);
    let mut doc: serde_json::Value = serde_json::from_slice(&std::fs::read(&idx).unwrap()).unwrap();
    let raw = doc["rawLen"].as_u64().unwrap();
    doc["rawLen"] = (raw / 2).into();
    std::fs::write(&idx, serde_json::to_vec(&doc).unwrap()).unwrap();
    let archives = names(&session.join(COLD_DIR));
    assert!(store.stage_cold(ID).is_err(), "a short index is refused, not archived as the segment");
    assert!(!store.is_cold(ID));
    assert_eq!(names(&session.join(COLD_DIR)), archives, "every segment archive is still there");
    doc["rawLen"] = raw.into();
    std::fs::write(&idx, serde_json::to_vec(&doc).unwrap()).unwrap();
    assert_eq!(all(&store), expected(1500), "the history is whole once the index is");
}

fn journal_store(home: &Path, journal: &cmux_journal::SimStorage) -> Box<dyn Store> {
    let config = crate::config::StoreConfig { segment_bytes: SEGMENT, ..Default::default() };
    let journal_config = cmux_journal::Config {
        retry_min: std::time::Duration::from_millis(1),
        retry_max: std::time::Duration::from_millis(5),
        ..cmux_journal::Config::default()
    };
    crate::store::open_with_journal(
        &config,
        home,
        std::sync::Arc::new(journal.clone()),
        journal_config,
    )
    .unwrap()
}

fn checkpointed(home: &Path) -> u64 {
    std::fs::read(home.join("journal-projected.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
        .and_then(|v| v["lsn"].as_u64())
        .unwrap_or(0)
}

/// Through the journal (the daemon's store): a segment goes cold only once the checkpoint covers
/// its last line, and a kill after it replays each record once, none into an archive.
#[test]
fn a_segment_goes_cold_only_once_the_checkpoint_covers_it_and_a_kill_replays_each_record_once() {
    use cmux_journal::{Crash, SimStorage};
    let home = tempfile::tempdir().unwrap();
    let journal = SimStorage::new(7);
    let store = journal_store(home.path(), &journal);
    for seq in 1..=1500 {
        store.append(ID, &record(seq)).unwrap();
    }
    assert!(store.wait_durable(std::time::Duration::from_secs(10)).unwrap());
    let staged = store.stage_cold_segments(ID, usize::MAX, DEFAULT_LEVEL).unwrap().unwrap();
    let lsn = staged.lsn.expect("the chat's newest record");
    assert!(checkpointed(home.path()) < lsn, "no checkpoint covers the pass yet");
    let moved = store.commit_cold_segments(ID, staged).unwrap();
    assert!(moved.segments > 2, "{moved:?}");
    assert!(checkpointed(home.path()) >= lsn, "the checkpoint covers every line moved");
    let archives: Vec<(String, Vec<u8>)> =
        names(&home.path().join("sessions").join(ID).join(COLD_DIR))
            .into_iter()
            .map(|n| {
                let bytes =
                    std::fs::read(home.path().join("sessions").join(ID).join(COLD_DIR).join(&n));
                (n, bytes.unwrap())
            })
            .collect();
    for seq in 1501..=1700 {
        store.append(ID, &record(seq)).unwrap();
    }
    assert!(store.wait_durable(std::time::Duration::from_secs(10)).unwrap());
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = journal_store(home.path(), &killed);
    assert_eq!(all(store.as_ref()), expected(1700), "each record once");
    for (name, bytes) in archives {
        let now = std::fs::read(home.path().join("sessions").join(ID).join(COLD_DIR).join(&name));
        assert_eq!(now.unwrap(), bytes, "{name} is as it went cold");
    }
}

/// Every record of the chat's plain segments, read as files are (no store): what a reader
/// returned before cold segments existed.
fn plain_records(sessions: &Path) -> Vec<EventRecord> {
    let events = sessions.join(ID).join("events");
    let mut out = Vec::new();
    for name in names(&events) {
        assert!(!name.contains(IDX_SUFFIX), "{name}: no cold segment with the setting off");
        if !name.ends_with(".ndjson") {
            continue;
        }
        let bytes = std::fs::read(events.join(&name)).unwrap();
        for line in bytes.split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
            out.push(serde_json::from_slice(line).unwrap());
        }
    }
    out
}

/// The chat folder, every file's name and bytes.
fn chat_files(sessions: &Path) -> std::collections::BTreeMap<String, Vec<u8>> {
    let session = sessions.join(ID);
    let mut out = std::collections::BTreeMap::new();
    for dir in ["events", COLD_DIR] {
        for name in names(&session.join(dir)) {
            out.insert(
                format!("{dir}/{name}"),
                std::fs::read(session.join(dir).join(&name)).unwrap(),
            );
        }
    }
    out
}

/// Pages of 400 back from the end of `records`, as `pages` reads them.
fn pages_of(records: &[EventRecord]) -> Vec<Vec<EventRecord>> {
    records.rchunks(400).map(|page| page.iter().rev().cloned().collect()).collect()
}

/// With the setting off a chat has no cold file, and every reader that now goes through the
/// cold-segment code (`open_segment`, the listing that parses index names, the seal hook, the
/// writer's open) reads and writes exactly what plain files hold: forward scans, pages back,
/// `tail_after`, a fork view, a settle, retention and a cut, and a reopened writer that goes on
/// in the same segment.
#[test]
fn with_the_setting_off_every_reader_reads_the_plain_files_as_before() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    // The hook goes in before the first record: the chat's every roll-over calls it.
    let sealed = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
    let seen = sealed.clone();
    Store::on_segment_sealed(
        &store,
        std::sync::Arc::new(move |_: &str| {
            seen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }),
    );
    for seq in 1..=1600 {
        store.append(ID, &record(seq)).unwrap();
    }
    store.close_log(ID);
    assert!(sealed.load(std::sync::atomic::Ordering::Relaxed) > 0, "the hook ran on seals");
    let plain = plain_records(&sessions);
    assert_eq!(plain, expected(1600));
    let files = chat_files(&sessions);
    assert!(files.keys().all(|k| k.starts_with("events/") && k.ends_with(".ndjson")), "{files:?}");

    assert_eq!(all(&store), plain, "a forward scan");
    assert_eq!(pages(&store), pages_of(&plain), "pages back");
    for after in [0, 1, 399, 1234, 1599, 1600] {
        let tail: Vec<_> = plain.iter().filter(|r| r.seq > after).collect();
        let last = tail.last().map_or(after, |r| r.seq);
        assert_eq!(
            store.tail_after(ID, after).unwrap(),
            (tail.len() as u64, last),
            "after {after}"
        );
    }
    let fork = ForkView::new(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    assert_eq!(all(&fork), plain, "through a fork view");
    store.settle_cold_segments(ID).unwrap();
    assert_eq!(chat_files(&sessions), files, "a settle changes nothing");

    // A reopened writer goes on in the segment it left, as it always did.
    drop(fork);
    drop(store);
    let store = LocalStore::new(sessions.clone(), SEGMENT).unwrap();
    store.append(ID, &record(1601)).unwrap();
    store.close_log(ID);
    let after = chat_files(&sessions);
    assert_eq!(
        after.keys().collect::<Vec<_>>(),
        files.keys().collect::<Vec<_>>(),
        "no new segment for one more record"
    );
    let last = files.keys().last().unwrap();
    let mut grown = files[last].clone();
    grown.extend_from_slice(&serde_json::to_vec(&record(1601)).unwrap());
    grown.push(b'\n');
    assert_eq!(after[last], grown, "the record went at the end of the last segment");

    // Retention and a cut, on plain files.
    let staged =
        store.stage_compaction(ID, CompactMode::Write { archive: None }).unwrap().expect("a log");
    assert!(store.commit_compaction(ID, staged).unwrap());
    assert_eq!(all(&store), plain_records(&sessions));
    assert_eq!(all(&store), expected(1601));
    assert!(store.truncate_after(ID, 700).unwrap());
    assert_eq!(all(&store), expected(700));
    assert_eq!(plain_records(&sessions), expected(700));
}

/// Through the journal with the setting off: a kill replays each record once into plain
/// segments, and the repair reads them as files.
#[test]
fn with_the_setting_off_the_journal_repair_writes_plain_segments_as_before() {
    use cmux_journal::{Crash, SimStorage};
    let home = tempfile::tempdir().unwrap();
    let journal = SimStorage::new(11);
    let store = journal_store(home.path(), &journal);
    for seq in 1..=1500 {
        store.append(ID, &record(seq)).unwrap();
    }
    assert!(store.wait_durable(std::time::Duration::from_secs(10)).unwrap());
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = journal_store(home.path(), &killed);
    let sessions = home.path().join("sessions");
    assert_eq!(all(store.as_ref()), expected(1500), "each record once");
    assert_eq!(plain_records(&sessions), expected(1500), "in plain segments");
    assert!(!sessions.join(ID).join(COLD_DIR).exists());
}

fn segment_bytes(sessions: &Path) -> std::collections::BTreeMap<String, Vec<u8>> {
    chat_files(sessions)
        .into_iter()
        .filter(|(k, _)| k.starts_with("events/") && k.ends_with(".ndjson"))
        .collect()
}

/// `cmux chats warm`: every cold segment comes back as the plain file it was, byte for byte, and
/// nothing of the cold layout is left.
#[test]
fn warm_brings_every_cold_segment_back_byte_for_byte() {
    let (_home, sessions, store) = chat(1500);
    let before = segment_bytes(&sessions);
    let moved = move_all(&store);
    assert!(moved > 2);
    let warmed = store.warm_cold_segments(ID).unwrap();
    assert_eq!(warmed.segments, moved);
    assert!(warmed.left.is_empty(), "{warmed:?}");
    assert_eq!(chat_files(&sessions), before, "the same files, the same bytes");
    assert!(!sessions.join(ID).join(COLD_DIR).exists());
    assert_eq!(all(&store), expected(1500));
    assert_eq!(store.warm_cold_segments(ID).unwrap(), ColdWarmed::default(), "nothing left to do");
    assert_eq!(move_all(&store), moved, "they can go cold again");
}

/// A crash after each step of a warm: the chat reads every record at once, a settle leaves a
/// whole log, and a second warm brings every segment back.
#[test]
fn a_crash_at_every_step_of_a_warm_loses_nothing() {
    for step in [Step::WarmWritten, Step::WarmPlaced, Step::WarmCommitted] {
        let (_home, sessions, store) = chat(1500);
        let before = segment_bytes(&sessions);
        move_all(&store);
        CRASH_AFTER.with(|c| c.set(Some(step)));
        let crashed = store.warm_cold_segments(ID);
        CRASH_AFTER.with(|c| c.set(None));
        assert!(crashed.is_err(), "{step:?}");
        // The crash ends the store: the next one settles what it left, its temporary file too.
        drop(store);
        let store = self::store(&sessions);
        assert_eq!(all(&store), expected(1500), "{step:?}: read after the crash");
        store.settle_cold_segments(ID).unwrap();
        assert_eq!(all(&store), expected(1500), "{step:?}: read after the settle");
        let warmed = store.warm_cold_segments(ID).unwrap();
        assert!(warmed.left.is_empty(), "{step:?}: {warmed:?}");
        assert_eq!(chat_files(&sessions), before, "{step:?}: every segment plain again");
        assert_eq!(all(&store), expected(1500), "{step:?}");
    }
}

/// A full disk while a warm writes: each segment stays cold, intact and readable, no temporary
/// file is left, and a later warm brings them back.
#[test]
fn a_full_disk_while_warming_keeps_every_segment_cold_and_a_later_warm_brings_them_back() {
    let (_home, sessions, store) = chat(1500);
    let before = segment_bytes(&sessions);
    let moved = move_all(&store);
    let cold = chat_files(&sessions);
    DISK_FULL_AFTER.with(|c| c.set(Some(16)));
    let full = store.warm_cold_segments(ID);
    DISK_FULL_AFTER.with(|c| c.set(None));
    let full = full.unwrap();
    assert_eq!(full.segments, 0);
    assert_eq!(full.left.len() as u64, moved, "{full:?}");
    assert!(full.left.iter().all(|(_, e)| e.contains("no space left")), "{full:?}");
    assert_eq!(chat_files(&sessions), cold, "every file as it was, no temporary file");
    assert_eq!(all(&store), expected(1500));
    let warmed = store.warm_cold_segments(ID).unwrap();
    assert_eq!(warmed.segments, moved);
    assert_eq!(chat_files(&sessions), before);
}

/// A damaged archive with no segment left to rebuild it from: a warm leaves it cold as it is,
/// names it with a clear error, and brings the others back; nothing is removed.
#[test]
fn a_damaged_archive_stays_cold_with_a_clear_error_and_the_others_come_back() {
    let (_home, sessions, store) = chat(1500);
    let before = segment_bytes(&sessions);
    let moved = move_all(&store);
    let session = sessions.join(ID);
    let zst = zst_path(&session, 2);
    let saved = std::fs::read(&zst).unwrap();
    flip_byte(&zst, saved.len() / 2);
    let damaged = std::fs::read(&zst).unwrap();
    let warmed = store.warm_cold_segments(ID).unwrap();
    assert_eq!(warmed.segments, moved - 1);
    assert_eq!(warmed.left.len(), 1, "{warmed:?}");
    assert_eq!(warmed.left[0].0, 2);
    assert!(warmed.left[0].1.contains("damaged"), "{warmed:?}");
    assert_eq!(std::fs::read(&zst).unwrap(), damaged, "the archive is as it was");
    assert!(idx_path(&session, 2).exists(), "its index too");
    assert!(!session.join("events").join("000002.ndjson").exists(), "no segment made from it");
    assert!(
        names(&session.join("events")).iter().all(|n| !n.contains(".tmp-")),
        "no temporary file"
    );
    std::fs::write(&zst, &saved).unwrap();
    assert_eq!(store.warm_cold_segments(ID).unwrap().segments, 1);
    assert_eq!(chat_files(&sessions), before);
}

/// A page-back read that listed the segments while they were cold reads each one whole as a warm
/// brings them back under it.
#[test]
fn a_page_back_while_segments_warm_reads_every_record() {
    let (_home, _sessions, store) = chat(1500);
    move_all(&store);
    let mut warmed = false;
    let mut seen = Vec::new();
    store
        .scan_back(ID, 0, u64::MAX, &|_, _| false, &mut |rec| {
            if !warmed {
                warmed = true;
                assert!(store.warm_cold_segments(ID).unwrap().segments > 0);
            }
            seen.push(rec);
            true
        })
        .unwrap();
    seen.reverse();
    assert_eq!(seen, expected(1500), "one read across the warm");
}

/// A segment whose archive fails on its own (here one no longer owner-only, which every state
/// file open refuses) is left hot and as it was, and the pass moves the newer ones past it; it is
/// not tried again on each pass. A full disk still stops the pass
/// (`a_full_disk_while_archiving_keeps_the_segment_and_the_next_pass_moves_it`).
#[cfg(unix)]
#[test]
fn a_segment_that_fails_is_skipped_and_the_newer_ones_still_move() {
    use std::os::unix::fs::PermissionsExt;
    let (_home, sessions, store) = chat(1200);
    let session = sessions.join(ID);
    let bad = session.join("events").join("000002.ndjson");
    let bytes = std::fs::read(&bad).unwrap();
    std::fs::set_permissions(&bad, std::fs::Permissions::from_mode(0o666)).unwrap();
    let moved = move_all(&store);
    assert!(moved >= 2, "{moved}");
    assert_eq!(std::fs::read(&bad).unwrap(), bytes, "the segment is as it was");
    assert!(!zst_path(&session, 2).exists());
    assert!(zst_path(&session, 1).exists() && zst_path(&session, 3).exists());
    assert!(store.stage_cold_segments(ID, 2, DEFAULT_LEVEL).unwrap().is_none());
    std::fs::set_permissions(&bad, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(all(&store), expected(1200));
}

/// Each `claude.system.init` of `records` with the sections its `_acpmux.sameAsLastInit` names
/// taken from the nearest earlier init that has them, as a reader resolves it, by seq.
fn resolved_inits(records: &[EventRecord]) -> Vec<(u64, serde_json::Value)> {
    let mut seen: Vec<serde_json::Map<String, serde_json::Value>> = Vec::new();
    let mut out = Vec::new();
    for r in records.iter().filter(|r| r.kind == "claude.system.init") {
        let Some(fields) = r.msg.as_object() else { continue };
        let mut whole = fields.clone();
        let named: Vec<String> = r
            .msg
            .pointer("/_acpmux/sameAsLastInit")
            .and_then(serde_json::Value::as_array)
            .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
            .unwrap_or_default();
        for key in &named {
            if let Some(v) = seen.iter().rev().find_map(|m| m.get(key)) {
                whole.insert(key.clone(), v.clone());
            }
        }
        if let Some(note) = whole.get_mut("_acpmux").and_then(serde_json::Value::as_object_mut) {
            note.remove("sameAsLastInit");
            if note.is_empty() {
                whole.remove("_acpmux");
            }
        }
        seen.push(fields.clone());
        out.push((r.seq, serde_json::Value::Object(whole)));
    }
    out
}

/// An unread-only pass over hot segments with a cold one between them (a segment whose archive
/// failed stays hot while newer ones go cold) keeps the first init after the gap whole: a reader
/// finds each left-out section in the nearest earlier init, the cold segment's, which may differ
/// from the last one the pass read.
#[cfg(unix)]
#[test]
fn an_unread_pass_keeps_the_first_init_after_a_cold_gap_whole() {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    let commands: Vec<String> = (0..9000).map(|i| format!("/command-{i}")).collect();
    let init = |seq: u64, tools: &[&str]| {
        let mut init = record(seq);
        init.kind = "claude.system.init".into();
        init.msg = serde_json::json!({"type": "system", "subtype": "init", "session_id": "s",
            "uuid": format!("u{seq}"), "model": "m", "tools": tools, "slash_commands": commands});
        init
    };
    let meta = serde_json::json!({
        "schema": META_SCHEMA, "id": ID, "name": "old chat", "harness": "claude",
        "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let records =
        [init(1, &["Read"]), init(2, &["Edit"]), init(3, &["Read"]), init(4, &["Read"]), record(5)];
    for r in &records {
        store.append(ID, r).unwrap();
    }
    store.close_log(ID);
    let session = sessions.join(ID);
    let segment = |i: u32| session.join("events").join(format!("{i:06}.ndjson"));
    assert!(segment(5).exists(), "one init a segment, from 000001");
    // Segment 1 (init 1, tools Read) fails its archive and stays hot; segment 2 (init 2, tools
    // Edit) goes cold; 3 and 4 (tools Read) stay hot. Compared across the gap, init 3's tools
    // would go as the same as init 1's, and a reader would take init 2's Edit for them.
    std::fs::set_permissions(segment(1), std::fs::Permissions::from_mode(0o666)).unwrap();
    let staged = store.stage_cold_segments(ID, 1, DEFAULT_LEVEL).unwrap().expect("one moves");
    store.commit_cold_segments(ID, staged).unwrap();
    std::fs::set_permissions(segment(1), std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(zst_path(&session, 2).exists() && !zst_path(&session, 1).exists());
    assert!(!zst_path(&session, 3).exists());
    let before = resolved_inits(&all(&store));
    let staged =
        store.stage_compaction(ID, CompactMode::Unread { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction(ID, staged).unwrap(), "{stats:?}");
    let after = all(&store);
    assert_eq!(resolved_inits(&after), before, "every init reads back whole");
    assert_eq!(stats.trimmed, 1, "only the repeat after the first init past the gap: {stats:?}");
    assert!(after[2].msg.get("tools").is_some(), "the first init past the gap stays whole");
    assert!(
        after[3].msg.pointer("/_acpmux/sameAsLastInit").is_some(),
        "a repeat after it still goes"
    );
}

/// A real chat's log, copied (C78622_CHAT names the copy's folder): an unread-only pass loses
/// no init section, no record, and reads back the same otherwise. Run by hand on a copy.
#[test]
#[ignore]
fn a_real_chat_copy_reads_back_after_an_unread_pass() {
    let Ok(dir) = std::env::var("C78622_CHAT") else { return };
    let dir = PathBuf::from(dir);
    let id = dir.file_name().unwrap().to_string_lossy().into_owned();
    let store = LocalStore::new(dir.parent().unwrap().to_path_buf(), SEGMENT).unwrap();
    let read = |store: &LocalStore| {
        let mut out = Vec::new();
        store
            .scan(&id, 0, &mut |rec| {
                out.push(rec);
                true
            })
            .unwrap();
        out
    };
    let size = |d: &Path| -> u64 {
        std::fs::read_dir(d.join("events"))
            .unwrap()
            .flatten()
            .map(|e| e.metadata().unwrap().len())
            .sum()
    };
    let records = read(&store);
    let bytes = size(&dir);
    let inits = resolved_inits(&records);
    let staged =
        store.stage_compaction(&id, CompactMode::Unread { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction(&id, staged).unwrap());
    let after = read(&store);
    assert_eq!(resolved_inits(&after), inits, "every init reads back whole");
    let kept: std::collections::HashMap<u64, &EventRecord> =
        after.iter().map(|r| (r.seq, r)).collect();
    let mut changed: std::collections::BTreeMap<String, (u64, u64)> = Default::default();
    for r in &records {
        let e = changed.entry(r.kind.clone()).or_default();
        match kept.get(&r.seq) {
            None => e.0 += 1,
            Some(k) if *k != r => e.1 += 1,
            _ => {}
        }
    }
    let collapsed =
        after.iter().filter(|r| r.msg.pointer("/_acpmux/sameAsLastInit").is_some()).count();
    eprintln!(
        "C78622 {id}: records {} -> {}, inits {} ({} noted), events bytes {} -> {}, stats {:?}",
        records.len(),
        after.len(),
        inits.len(),
        collapsed,
        bytes,
        size(&dir),
        stats
    );
    for (kind, (dropped, rewritten)) in changed.iter().filter(|(_, c)| c.0 + c.1 > 0) {
        eprintln!("C78622   {kind}: dropped {dropped}, rewritten {rewritten}");
    }
}

/// A chat whose every other record is a prompt (an indexed kind, `store/kind_index.rs`), long
/// enough that its copies hold most of its bytes.
fn chat_of_prompts(total: u64) -> (tempfile::TempDir, PathBuf, LocalStore) {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for seq in 1..=total {
        store.append(ID, &prompt_record(seq)).unwrap();
    }
    store.close_log(ID);
    (home, sessions, store)
}

fn prompt_record(seq: u64) -> EventRecord {
    if seq.is_multiple_of(2) {
        let ask =
            format!("{seq} review the store change and report the bytes it keeps; ").repeat(8);
        EventRecord {
            seq,
            at: seq,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: serde_json::json!({"text": ask}),
            host_seq: None,
        }
    } else {
        record(seq)
    }
}

/// Every copy in the chat's `events-index`: its index, its bytes on disk, and its lines as a
/// read gives them back for the segment the store lists now.
fn copies(store: &LocalStore, sessions: &Path) -> Vec<(u32, u64, Vec<u8>)> {
    let dir = sessions.join(ID).join(super::kind_index::DIR);
    store
        .segment_files(ID)
        .unwrap()
        .into_iter()
        .filter_map(|(index, path)| {
            let file = open_segment(&path).unwrap();
            let stamp = super::kind_index::Stamp::of_segment(&file).unwrap();
            let on_disk = std::fs::metadata(dir.join(format!("{index:06}.ndjson"))).ok()?.len();
            let copy = store.read_kind_index(ID, index, &stamp)?;
            Some((index, on_disk, copy.lines))
        })
        .collect()
}

fn prompts_forward(store: &LocalStore) -> Vec<EventRecord> {
    let mut out = Vec::new();
    store
        .scan_kinds(ID, &["user_message"], &mut |rec| {
            out.push(rec);
            true
        })
        .unwrap();
    out
}

fn prompts_back(store: &LocalStore) -> (Vec<u64>, u64) {
    DECODED.with(|n| n.set(0));
    let mut seqs = Vec::new();
    store
        .scan_back_indexed(ID, 0, u64::MAX, &|_, kind| kind != b"user_message", &mut |rec| {
            seqs.push(rec.seq);
            true
        })
        .unwrap();
    (seqs, DECODED.with(std::cell::Cell::get))
}

/// A cold segment's kind copy is kept compressed, and a read gives back the very lines its
/// plain copy held: byte for byte, by a whole read, by a forward kinds scan, by an indexed read
/// back from the end (no chunk of the cold segment decoded), and in a store opened again.
#[test]
fn a_cold_segments_kind_copy_is_compressed_and_reads_back_the_same_bytes() {
    let (_home, sessions, store) = chat_of_prompts(1600);
    let want: Vec<EventRecord> =
        (1..=1600).map(prompt_record).filter(|r| r.kind == "user_message").collect();
    let want_back: Vec<u64> = want.iter().rev().map(|r| r.seq).collect();
    assert_eq!(prompts_forward(&store), want);
    let plain = copies(&store, &sessions);
    let moved = move_all(&store);
    assert!(moved > 4, "{moved} segments went cold");
    let packed = copies(&store, &sessions);
    let (mut before, mut after) = (0u64, 0u64);
    for (index, on_disk, lines) in &packed[..packed.len() - 1] {
        let (_, plain_len, plain_lines) = plain.iter().find(|(i, _, _)| i == index).unwrap();
        assert_eq!(lines, plain_lines, "segment {index}: the same lines, byte for byte");
        assert!(on_disk < plain_len, "segment {index}: {on_disk} bytes, plain {plain_len}");
        before += plain_len;
        after += on_disk;
    }
    eprintln!("cold kind copies: {before} bytes plain, {after} compressed");
    assert!(after * 3 < before, "{after} of {before}");
    assert_eq!(prompts_forward(&store), want);
    assert_eq!(prompts_back(&store), (want_back.clone(), 0), "a read back decoded cold chunks");
    // Twice: the second reads placed lines through a window on the compressed copy.
    assert_eq!(prompts_forward(&store), want);
    assert_eq!(prompts_back(&store), (want_back.clone(), 0));
    let reopened = self::store(&sessions);
    assert_eq!(prompts_forward(&reopened), want);
    assert_eq!(prompts_forward(&reopened), want);
    assert_eq!(prompts_back(&reopened), (want_back, 0));
    assert_eq!(all(&reopened).len(), 1600);
}

/// Plain copies an older store left for its cold segments are compressed by the next settles,
/// a bounded number each, and read back the same lines; a settle of a folder with nothing left
/// to compress changes nothing.
#[test]
fn a_settle_compresses_the_plain_copies_an_older_store_left_for_cold_segments() {
    let (_home, sessions, store) = chat_of_prompts(1600);
    let want: Vec<EventRecord> =
        (1..=1600).map(prompt_record).filter(|r| r.kind == "user_message").collect();
    super::kind_index::COLD_COPIES_PLAIN.with(|p| p.set(true));
    let moved = move_all(&store);
    super::kind_index::COLD_COPIES_PLAIN.with(|p| p.set(false));
    assert!(moved > 4, "{moved} segments went cold");
    assert_eq!(prompts_forward(&store), want);
    let plain = copies(&store, &sessions);
    let plain_bytes: u64 = plain.iter().map(|(_, n, _)| n).sum();
    let mut saved = 0;
    loop {
        let more = store.seal_cold_copies(ID, 2).unwrap();
        if more == 0 {
            break;
        }
        saved += more;
    }
    store.settle_cold_segments(ID).unwrap();
    let sealed = copies(&store, &sessions);
    let sealed_bytes: u64 = sealed.iter().map(|(_, n, _)| n).sum();
    eprintln!(
        "settle: kind copies {plain_bytes} bytes before, {sealed_bytes} after, {saved} saved"
    );
    assert_eq!(sealed.len(), plain.len());
    for ((index, _, lines), (_, _, plain_lines)) in sealed.iter().zip(&plain) {
        assert_eq!(lines, plain_lines, "segment {index}");
    }
    assert!(sealed_bytes * 2 < plain_bytes, "{sealed_bytes} of {plain_bytes}");
    assert_eq!(plain_bytes - sealed_bytes, saved);
    assert_eq!(store.seal_cold_copies(ID, 64).unwrap(), 0, "nothing left to compress");
    assert_eq!(prompts_forward(&store), want);
    assert_eq!(prompts_forward(&self::store(&sessions)), want);
}

#[test]
fn reused_zstd_context_is_wire_compatible_with_streaming_frames() {
    let dir = tempfile::tempdir().unwrap();
    let legacy_path = dir.path().join("legacy.zst");
    let raw_payload: Vec<u8> = (0..256)
        .flat_map(|i| {
            format!(r#"{{"seq":{i},"kind":"agent_message_chunk","msg":{{"text":"hello {i}"}}}}"#)
                .into_bytes()
                .into_iter()
                .chain(std::iter::once(b'\n'))
        })
        .collect();
    // Write a frame with legacy zstd::stream::write::Encoder (no pledged content size).
    let mut enc = zstd::stream::write::Encoder::new(Vec::new(), DEFAULT_LEVEL).unwrap();
    enc.include_checksum(true).unwrap();
    enc.write_all(&raw_payload).unwrap();
    let legacy_frame = enc.finish().unwrap();
    std::fs::write(&legacy_path, &legacy_frame).unwrap();

    let mut f = File::open(&legacy_path).unwrap();
    let mut decoder = segment_file::ChunkDecoder::new(&f).unwrap();
    let mut decoded = Vec::new();
    let chunk = [0, raw_payload.len() as u64, 0, legacy_frame.len() as u64, 1];
    decoder.decode_into(&mut f, &chunk, &mut decoded).unwrap();
    assert_eq!(decoded, raw_payload);

    // And a frame written by write_archive decodes cleanly with legacy zstd::stream::Decoder.
    let src = dir.path().join("000000.ndjson");
    let dst = dir.path().join("000000.zst");
    std::fs::write(&src, &raw_payload).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&src, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let (tmp, doc, _, _) = write_archive(&src, &dst, DEFAULT_LEVEL, "compat").unwrap();
    let archive_bytes = std::fs::read(&tmp).unwrap();
    let mut legacy_out = Vec::new();
    for c in &doc.chunks {
        let slice = &archive_bytes[c[2] as usize..(c[2] + c[3]) as usize];
        zstd::stream::Decoder::new(slice).unwrap().read_to_end(&mut legacy_out).unwrap();
    }
    assert_eq!(legacy_out, raw_payload);
}

#[test]
#[ignore = "micro-benchmark: 8.4 MiB segment compress+verify before (fresh Encoder/Decoder per chunk) vs after (reused Compressor/ChunkDecoder)"]
fn bench_cold_segment_8mb_context_reuse() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("000000.ndjson");
    let mut raw = Vec::with_capacity(8_500_000);
    let mut seq = 1u64;
    while raw.len() < 8_388_770 {
        let line = format!(
            r#"{{"seq":{seq},"at":1797200000000,"dir":"in","kind":"agent_message_chunk","msg":{{"type":"text","text":"segment payload {seq} {}"}}}}"#,
            "abcdefghij0123456789".repeat((seq as usize % 20) + 5)
        );
        raw.extend_from_slice(line.as_bytes());
        raw.push(b'\n');
        seq += 1;
    }
    std::fs::write(&src, &raw).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&src, std::fs::Permissions::from_mode(0o600)).unwrap();
    }

    // Baseline: per-chunk Encoder::new + per-chunk Decoder::new (exact prior implementation).
    let rounds = 5;
    let t_old = std::time::Instant::now();
    let mut old_comp_len = 0usize;
    for _ in 0..rounds {
        let mut out = Vec::new();
        let mut ranges = Vec::new();
        for slice in raw.chunks(CHUNK_RAW) {
            let mut enc = zstd::stream::write::Encoder::new(Vec::new(), DEFAULT_LEVEL).unwrap();
            enc.include_checksum(true).unwrap();
            enc.write_all(slice).unwrap();
            let c = enc.finish().unwrap();
            let off = out.len();
            out.extend_from_slice(&c);
            ranges.push((off, c.len(), slice.len()));
        }
        old_comp_len = out.len();
        let mut hash = Sha256::new();
        for (off, clen, rlen) in ranges {
            let mut buf = Vec::with_capacity(rlen);
            zstd::stream::Decoder::new(&out[off..off + clen])
                .unwrap()
                .take(rlen as u64 + 1)
                .read_to_end(&mut buf)
                .unwrap();
            assert_eq!(buf.len(), rlen);
            hash.update(&buf);
        }
        std::hint::black_box(hash.finalize());
    }
    let old_ms = t_old.elapsed().as_secs_f64() * 1000.0 / rounds as f64;

    // New: reused bulk Compressor + reused bulk Decompressor & scratch buffers.
    let t_new = std::time::Instant::now();
    let mut new_comp_len = 0usize;
    for _ in 0..rounds {
        let mut compressor = zstd::bulk::Compressor::new(DEFAULT_LEVEL).unwrap();
        compressor.include_checksum(true).unwrap();
        let mut comp = Vec::with_capacity(zstd::zstd_safe::compress_bound(CHUNK_RAW));
        let mut out = Vec::new();
        let mut ranges = Vec::new();
        for slice in raw.chunks(CHUNK_RAW) {
            let bound = zstd::zstd_safe::compress_bound(slice.len());
            if comp.len() < bound {
                comp.resize(bound, 0);
            }
            let n = compressor.compress_to_buffer(slice, &mut comp).unwrap();
            let off = out.len();
            out.extend_from_slice(&comp[..n]);
            ranges.push((off, n, slice.len()));
        }
        new_comp_len = out.len();
        let mut decompressor = zstd::bulk::Decompressor::new().unwrap();
        let mut buf = Vec::with_capacity(CHUNK_RAW + 1);
        let mut hash = Sha256::new();
        for (off, clen, rlen) in ranges {
            buf.resize(rlen + 1, 0);
            let n = decompressor.decompress_to_buffer(&out[off..off + clen], &mut buf).unwrap();
            assert_eq!(n, rlen);
            hash.update(&buf[..n]);
        }
        std::hint::black_box(hash.finalize());
    }
    let new_ms = t_new.elapsed().as_secs_f64() * 1000.0 / rounds as f64;

    eprintln!(
        "BENCH cold_segments 8.4MB (level={DEFAULT_LEVEL}, chunks={}): before={old_ms:.2}ms (comp={old_comp_len}B) after={new_ms:.2}ms (comp={new_comp_len}B) speedup={:.2}x",
        raw.len().div_ceil(CHUNK_RAW),
        old_ms / new_ms
    );
}

/// A chat's records with long strings: a screenshot sent again and again (as `session/prompt` and
/// `claude.stdin` each carry the same one), long tool outputs each its own, and short records.
fn with_long_strings(total: u64) -> Vec<EventRecord> {
    // Base64 of an image compresses little: pseudo-random letters of its alphabet.
    const B64: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut state = 0x9E37_79B9_7F4A_7C15u64;
    let shot: String = (0..300_000)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            char::from(B64[(state % 64) as usize])
        })
        .collect();
    (1..=total)
        .map(|seq| {
            let mut rec = record(seq);
            match seq % 10 {
                3 => rec.msg = serde_json::json!({"prompt": [{"type": "image", "data": shot}]}),
                6 => {
                    let out = format!("{seq} \"out\" \\ {}\n", "line of output ".repeat(1500));
                    rec.msg = serde_json::json!({"update": {"content": [{"text": out}]}});
                }
                _ => {}
            }
            rec
        })
        .collect()
}

fn tree_bytes(dir: &Path) -> u64 {
    let mut total = 0;
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let meta = entry.metadata().unwrap();
        total += if meta.is_dir() { tree_bytes(&entry.path()) } else { meta.len() };
    }
    total
}

/// Long strings go cold as content-addressed blobs (`cold_segments/blobs.rs`): every record reads
/// back as it was, by scan and by page, a repeated screenshot is one blob, the archives name their
/// blobs (schema v2), and the chat's store is far smaller than with lines archived whole.
#[test]
fn long_strings_go_cold_as_blobs_once_and_read_back_byte_for_byte() {
    let want = with_long_strings(400);
    let run = |blobs_on: bool| {
        blobs::OFF.with(|off| off.set(!blobs_on));
        let home = tempfile::tempdir().unwrap();
        let sessions = home.path().join("sessions");
        let store = store(&sessions);
        for rec in &want {
            store.append(ID, rec).unwrap();
        }
        store.close_log(ID);
        let local = pages(&store);
        let segs = store.segment_files(ID).unwrap().len() as u64;
        assert_eq!(move_all(&store), segs - 1);
        assert_eq!(all(&store), want);
        assert_eq!(pages(&store), local);
        blobs::OFF.with(|off| off.set(false));
        let session = sessions.join(ID);
        (home, session, store)
    };
    let (_whole_home, whole, _) = run(false);
    let (_home, session, store) = run(true);
    let shards = tree_bytes(&session.join(blobs::BLOBS_DIR));
    let files: usize = std::fs::read_dir(session.join(blobs::BLOBS_DIR))
        .unwrap()
        .flatten()
        .map(|d| std::fs::read_dir(d.path()).unwrap().count())
        .sum();
    // One screenshot, and each of the 40 tool outputs its own.
    assert_eq!(files, 41, "one blob per distinct long string");
    let named: BTreeSet<String> = names(&session.join("events"))
        .iter()
        .filter_map(|n| idx_index(n))
        .flat_map(|i| read_index(&session, i).unwrap().blobs)
        .collect();
    assert_eq!(named.len(), 41, "the indexes name every blob");
    let with = tree_bytes(&session.join(COLD_DIR)) + shards;
    let without = tree_bytes(&whole.join(COLD_DIR));
    eprintln!("cold with blobs {with} bytes, lines whole {without} bytes");
    assert!(with * 3 < without, "{with} with blobs vs {without} whole");
    // A store opened again reads the same.
    assert_eq!(all(&self::store(&session.parent().unwrap().to_path_buf())), want);
    drop(store);
}

/// A warm brings blob segments back plain, byte for byte; their blobs go once past their grace.
/// A whole-chat archive takes their bytes expanded and drops the blobs with the archives.
#[test]
fn blob_segments_warm_and_archive_whole_and_their_blobs_go() {
    let want = with_long_strings(300);
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for rec in &want {
        store.append(ID, rec).unwrap();
    }
    store.close_log(ID);
    move_all(&store);
    let session = sessions.join(ID);
    let blob_dir = session.join(blobs::BLOBS_DIR);
    assert!(blob_dir.exists());
    let warmed = store.warm_cold_segments(ID).unwrap();
    assert!(warmed.left.is_empty(), "{:?}", warmed.left);
    assert_eq!(all(&store), want);
    // Too young to sweep, then past the grace: nothing names them, so they go.
    assert!(blob_dir.exists(), "kept within the grace");
    let old = std::time::SystemTime::now() - std::time::Duration::from_secs(7200);
    for shard in std::fs::read_dir(&blob_dir).unwrap().flatten() {
        for blob in std::fs::read_dir(shard.path()).unwrap().flatten() {
            std::fs::File::options()
                .write(true)
                .open(blob.path())
                .unwrap()
                .set_modified(old)
                .unwrap();
        }
    }
    assert!(blobs::sweep(&session).unwrap() > 0);
    assert!(!blob_dir.exists(), "every unnamed blob and the folder went");
    // Cold again, then archived whole: rehydrated byte for byte, the blobs gone with the archives.
    move_all(&store);
    assert!(blob_dir.exists());
    let staged = store.stage_cold(ID).unwrap().expect("a log to archive");
    assert!(store.commit_cold(ID, staged).unwrap());
    assert!(!blob_dir.exists(), "its blobs went with the cold segments");
    assert_eq!(all(&store), want);
}

/// A damaged blob is a clear error on read, never other text; the archive's own check refuses
/// an archive whose blob reads wrong.
#[test]
fn a_damaged_blob_is_a_clear_error() {
    let want = with_long_strings(200);
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for rec in &want {
        store.append(ID, rec).unwrap();
    }
    store.close_log(ID);
    move_all(&store);
    let blob_dir = sessions.join(ID).join(blobs::BLOBS_DIR);
    let shard = std::fs::read_dir(&blob_dir).unwrap().flatten().next().unwrap().path();
    let blob = std::fs::read_dir(shard).unwrap().flatten().next().unwrap().path();
    let len = std::fs::metadata(&blob).unwrap().len() as usize;
    flip_byte(&blob, len / 2);
    let mut out = Vec::new();
    let read = store.scan(ID, 0, &mut |rec| {
        out.push(rec);
        true
    });
    assert!(read.is_err() || out != want, "a damaged blob never reads as the record");
    assert!(read.is_err(), "{:?}", read.map(|_| out.len()));
}

/// A retention archive keeps a blob segment as its plain segment, expanded: the archive holds no
/// blob folder.
#[test]
fn a_retention_archive_keeps_blob_segments_plain() {
    let want = with_long_strings(300);
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = store(&sessions);
    for rec in &want {
        store.append(ID, rec).unwrap();
    }
    store.close_log(ID);
    move_all(&store);
    let session = sessions.join(ID);
    let cold: Vec<u32> = names(&session.join(COLD_DIR))
        .iter()
        .filter_map(|n| n.strip_suffix(".zst")?.parse().ok())
        .collect();
    let with_blobs: Vec<u32> = cold
        .iter()
        .copied()
        .filter(|&i| !read_index(&session, i).unwrap().blobs.is_empty())
        .collect();
    assert!(!with_blobs.is_empty());
    let mut expanded = std::collections::HashMap::new();
    for &index in &with_blobs {
        let mut raw = Vec::new();
        open_segment(&zst_path(&session, index)).unwrap().read_to_end(&mut raw).unwrap();
        expanded.insert(index, raw);
    }
    let root = home.path().join("kept");
    let staged = store
        .stage_compaction(ID, CompactMode::Write { archive: Some(&root) })
        .unwrap()
        .expect("a log");
    assert!(store.commit_compaction(ID, staged).unwrap());
    let pass = std::fs::read_dir(root.join(ID)).unwrap().next().unwrap().unwrap().path();
    for index in with_blobs {
        let kept = pass.join("events").join(format!("{index:06}.ndjson"));
        assert_eq!(std::fs::read(&kept).unwrap(), expanded[&index], "{}", kept.display());
        assert!(!pass.join("events").join(format!("{index:06}.zst")).exists());
    }
    assert_eq!(all(&store), want);
}

/// A synthetic long live chat under duress, `hours` of it: each minute 4 background task ends
/// (a notice with its output's last lines, most of them a few repeating ones), 25 tool results
/// (mostly a few KB, one in ten tens of KB, some the same output again, as `git status` is), 60
/// streamed chunks; every 10 minutes a screenshot, sent twice (as `session/prompt` and
/// `claude.stdin` both carry it).
fn duress_records(hours: u64) -> impl Iterator<Item = EventRecord> {
    const B64: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut state = 0x2545_F491_4F6C_DD1Du64;
    let mut next = move || {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        state
    };
    let words = ["build", "test", "ok", "warning", "src/", "error[E0308]", "passed", "lane"];
    let mut seq = 0u64;
    let mut out = Vec::new();
    let mut shot = String::new();
    (0..hours * 60).flat_map(move |minute| {
        out.clear();
        let at = 1_765_000_000_000 + minute * 60_000;
        let mut push = |kind: &str, msg: serde_json::Value, out: &mut Vec<EventRecord>| {
            seq += 1;
            out.push(EventRecord { seq, at, dir: "in".into(), kind: kind.into(), msg, host_seq: None });
        };
        let mut text = |n: usize, next: &mut dyn FnMut() -> u64| -> String {
            (0..n).map(|_| words[(next() % 8) as usize]).collect::<Vec<_>>().join(" ")
        };
        for task in 0..4 {
            let tail = if next() % 3 == 0 { text(300, &mut next) } else { format!("ok {task}\n").repeat(200) };
            push("user_message", serde_json::json!({"text": format!("[notice from acpmux] Background command finished\nTask bg-{minute}-{task}\nLast lines of its output:\n{tail}")}), &mut out);
        }
        for call in 0..25 {
            let size = if next() % 10 == 0 { 20_000 + (next() % 60_000) as usize } else { 2_000 };
            let body = if call % 5 == 0 { "On branch main\nnothing to commit, working tree clean\n".repeat(size / 50) } else { text(size / 6, &mut next) };
            push("tool_call_update", serde_json::json!({"update": {"toolCallId": format!("t{minute}-{call}"), "content": [{"type": "content", "content": {"type": "text", "text": body}}]}}), &mut out);
        }
        for _ in 0..60 {
            push("agent_message_chunk", serde_json::json!({"update": {"content": {"text": text(60, &mut next)}}}), &mut out);
        }
        if minute % 10 == 0 {
            shot = (0..250_000).map(|_| char::from(B64[(next() % 64) as usize])).collect();
            for kind in ["session/prompt", "claude.stdin"] {
                push(kind, serde_json::json!({"prompt": [{"type": "image", "data": shot}]}), &mut out);
            }
        }
        std::mem::take(&mut out)
    })
}

/// Before and after, same harness, under duress (Leo, 2026-12-15, a chat's store at 3.2 GB): a
/// long live chat with many background tasks is appended in its order, its sealed segments go
/// cold every 5 simulated minutes as the store pass moves them, and its store's bytes are read
/// each simulated hour. Three runs of the same records: plain (no move: a chat under its budget
/// today), cold with lines whole (a chat over its budget today), cold with blobs (this change).
/// `ACPMUX_REPLAY=<file of log lines>` replays a real chat's records (a copy, `zstd -dc` of its
/// cold segments); without it, [`duress_records`] for `ACPMUX_REPLAY_HOURS` (24) hours.
/// `cargo test ... replay_store_growth -- --ignored --nocapture`.
#[test]
#[ignore = "a bench: run it with --ignored --nocapture"]
fn replay_store_growth_before_and_after() {
    let replay = std::env::var_os("ACPMUX_REPLAY").map(PathBuf::from);
    let hours: u64 =
        std::env::var("ACPMUX_REPLAY_HOURS").ok().and_then(|h| h.parse().ok()).unwrap_or(24);
    let records = || -> Box<dyn Iterator<Item = EventRecord>> {
        match &replay {
            Some(path) => {
                let file = BufReader::new(File::open(path).unwrap());
                let mut seq = 0u64;
                Box::new(file.split(b'\n').filter_map(move |line| {
                    let mut rec: EventRecord = serde_json::from_slice(&line.ok()?).ok()?;
                    seq += 1;
                    rec.seq = seq;
                    Some(rec)
                }))
            }
            None => Box::new(duress_records(hours)),
        }
    };
    #[derive(Clone, Copy, PartialEq)]
    enum Mode {
        Plain,
        Whole,
        Blobs,
    }
    let run = |mode: Mode| -> (u64, u64, u64, Vec<(u64, u64)>, f64) {
        blobs::OFF.with(|off| off.set(mode != Mode::Blobs));
        let home = tempfile::tempdir().unwrap();
        let sessions = home.path().join("sessions");
        let store = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        let session = sessions.join(ID);
        let started = std::time::Instant::now();
        let (mut raw, mut first_at, mut last_move, mut hour) = (0u64, None, 0u64, 0u64);
        let mut by_hour = Vec::new();
        let mut last_at = 0u64;
        for rec in records() {
            raw += serde_json::to_vec(&rec).unwrap().len() as u64 + 1;
            let start = *first_at.get_or_insert(rec.at);
            last_at = rec.at;
            store.append(ID, &rec).unwrap();
            if mode != Mode::Plain && rec.at.saturating_sub(last_move) >= 300_000 {
                last_move = rec.at;
                while let Some(staged) = store.stage_cold_segments(ID, 2, DEFAULT_LEVEL).unwrap() {
                    store.commit_cold_segments(ID, staged).unwrap();
                }
            }
            let h = rec.at.saturating_sub(start) / 3_600_000;
            if h > hour {
                hour = h;
                by_hour.push((h, tree_bytes(&session)));
            }
        }
        store.close_log(ID);
        if mode != Mode::Plain {
            while let Some(staged) = store.stage_cold_segments(ID, 2, DEFAULT_LEVEL).unwrap() {
                store.commit_cold_segments(ID, staged).unwrap();
            }
        }
        blobs::OFF.with(|off| off.set(false));
        let span = last_at.saturating_sub(first_at.unwrap_or(last_at)).max(1);
        let secs = started.elapsed().as_secs_f64();
        (raw, tree_bytes(&session), span, by_hour, secs)
    };
    let mib = |b: u64| b as f64 / f64::from(1u32 << 20);
    println!(
        "REPLAY {}",
        replay
            .as_ref()
            .map_or_else(|| format!("synthetic duress, {hours} h"), |p| p.display().to_string())
    );
    let mut ends = Vec::new();
    for (name, mode) in [
        ("plain (under budget today)", Mode::Plain),
        ("cold, lines whole (over budget today)", Mode::Whole),
        ("cold + blobs (this change)", Mode::Blobs),
    ] {
        let (raw, end, span, by_hour, secs) = run(mode);
        let hours = span as f64 / 3_600_000.0;
        // Growth per hour over the second half of the run: the steady rate, past any warm-up.
        let half = by_hour.get(by_hour.len() / 2).copied();
        let rate = match (half, by_hour.last()) {
            (Some((h0, b0)), Some(&(h1, b1))) if h1 > h0 => {
                mib(b1.saturating_sub(b0)) / (h1 - h0) as f64
            }
            _ => mib(end) / hours.max(1.0),
        };
        println!(
            "REPLAY {name}: raw {:.0} MiB over {hours:.1} h -> store {:.0} MiB ({:.2}x of raw); growth {rate:.1} MiB/h; {secs:.0} s",
            mib(raw),
            mib(end),
            end as f64 / raw.max(1) as f64
        );
        ends.push((end, rate));
    }
    assert!(ends[2].0 <= ends[1].0, "blobs never grow the store: {ends:?}");
}
