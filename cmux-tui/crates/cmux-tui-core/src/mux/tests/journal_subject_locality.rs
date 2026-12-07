//! A journal record's commit writes the pages its subject rows fill, not a
//! page for each subject it names (REGISTRY WAL, the index by subject).
//!
//! Each subject of each journal record was an entry of the index
//! `(kind, id, sequence)`, whose key leads with a random public ID: an
//! entry on a page of its own. On one Mac (2026-12-06, 1,449 workspaces)
//! that index was 49% of the frames of the registry's write-ahead log, and
//! one commit that named 233 subjects wrote 338 of its pages.
//!
//! The test runs a real `Mux` on an on-disk registry that holds the subject
//! rows of 12,000 records, appends records that name subjects the session's
//! records named before (as the records of a session do: its tabs, panes,
//! workspaces and agents), each in a commit of its own, and counts the pages
//! the commits wrote to the write-ahead log. Counts, not times. It also
//! reads the records back by subject.
//!
//! A subject is noted one time for each zone of 4,096 sequences
//! (`subject_zones.rs`), so the first record of a zone that names a subject
//! still writes a page for it. The test counts that too: it starts its
//! measure at a zone's first records.

use super::*;
use crate::workspace_registry::new_uuid_v4;
use crate::workspace_registry::session_journal::kind_read_tests::TestJournalRecord;
use crate::{JournalProducer, JournalSubject};

/// Records in the registry before the measure, eight subjects each.
const RECORDS_BEFORE: usize = 12_000;
/// Subjects the session's records name.
const LIVE_SUBJECTS: usize = 2_000;
/// Commits of each measured kind.
const COMMITS: usize = 100;
/// Pages a commit may write more for seven more subjects it names: their
/// subject rows and their part of the journal row are well under a page.
const PAGES_FOR_SEVEN_MORE_SUBJECTS: f64 = 2.0;
/// The same for 199 more subjects: about 11 KB of subject rows and as much
/// in the journal row's own list, three pages each, and the pages those
/// split.
const PAGES_FOR_199_MORE_SUBJECTS: f64 = 14.0;

/// A value that looks random and is the same in each run.
fn scattered(seed: usize) -> u64 {
    let mut value = (seed as u64).wrapping_add(0x9E37_79B9_7F4A_7C15);
    value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    value ^ (value >> 31)
}

fn live_subject(index: usize) -> JournalSubject {
    let index = index % LIVE_SUBJECTS;
    JournalSubject {
        kind: "tab".into(),
        id: format!("tab_{:016x}{:016x}", scattered(index), scattered(index + LIVE_SUBJECTS)),
    }
}

fn record(subjects: Vec<JournalSubject>) -> TestJournalRecord {
    TestJournalRecord {
        kind: "test.note".into(),
        producer: JournalProducer { kind: "test".into(), id: "locality".into() },
        subjects,
        payload: serde_json::json!({ "note": "a record of the session" }),
    }
}

fn wal_frame_bytes(mux: &Mux) -> u64 {
    mux.write_path_stats().registry_wal_frame_bytes
}

/// Pages each of [`COMMITS`] commits wrote; commit `n` appends one record
/// that names `subjects` live subjects, a different run of them each time.
fn pages_a_commit(mux: &Mux, frame_bytes: u64, subjects: usize, sequences: &mut Vec<u64>) -> f64 {
    let before = wal_frame_bytes(mux);
    for commit in 0..COMMITS {
        let named = (0..subjects).map(|n| live_subject(commit * 37 + n)).collect();
        let appended = mux
            .workspace_registry
            .lock()
            .unwrap()
            .append_journal_records_for_test(&[record(named)]);
        sequences.extend(appended);
    }
    (wal_frame_bytes(mux) - before) as f64 / frame_bytes as f64 / COMMITS as f64
}

#[cfg(unix)]
#[test]
fn a_commit_writes_no_page_for_each_subject_its_record_names() {
    let root = std::env::temp_dir().join(format!("cmux-subject-locality-{}", new_uuid_v4()));
    let mux = open_persistent_test_mux("subject-locality", &root);
    mux.stop_journal_maintenance();
    let before: Vec<TestJournalRecord> = (0..RECORDS_BEFORE)
        .map(|n| record((0..8).map(|s| live_subject(scattered(n * 8 + s) as usize)).collect()))
        .collect();
    for batch in before.chunks(500) {
        mux.workspace_registry.lock().unwrap().append_journal_records_for_test(batch);
    }
    let page_bytes: i64 =
        mux.registry_connection.get().query_row("PRAGMA page_size", [], |row| row.get(0)).unwrap();
    let frame_bytes = u64::try_from(page_bytes).unwrap() + 24;

    // Fill the zone the records before ended in, so the measure starts with a zone.
    let zone = |sequence: u64| sequence / 4096;
    let head = mux.session_journal_head().unwrap();
    let filler: Vec<TestJournalRecord> = (0..4096 - head % 4096).map(|_| record(vec![])).collect();
    let filled = mux.workspace_registry.lock().unwrap().append_journal_records_for_test(&filler);
    assert_eq!(zone(filled.last().copied().unwrap() + 1), zone(head) + 1, "control: a new zone");
    // The first records of a zone: ten commits name each live subject one time.
    let before_first = wal_frame_bytes(&mux);
    for commit in 0..LIVE_SUBJECTS / 200 {
        let named = (0..200).map(|n| live_subject(commit * 200 + n)).collect();
        mux.workspace_registry.lock().unwrap().append_journal_records_for_test(&[record(named)]);
    }
    let first_in_zone = (wal_frame_bytes(&mux) - before_first) as f64
        / frame_bytes as f64
        / (LIVE_SUBJECTS / 200) as f64;

    let mut sequences = Vec::new();
    let one = pages_a_commit(&mux, frame_bytes, 1, &mut sequences);
    let eight = pages_a_commit(&mux, frame_bytes, 8, &mut sequences);
    let two_hundred = pages_a_commit(&mux, frame_bytes, 200, &mut sequences);
    println!(
        "journal_subject_locality: records_before={RECORDS_BEFORE} live_subjects={LIVE_SUBJECTS} \
         page_bytes={page_bytes} pages_a_commit: 1_subject={one:.2} 8_subjects={eight:.2} \
         200_subjects={two_hundred:.2} 200_subjects_first_in_their_zone={first_in_zone:.2}"
    );

    // Each record is found by each subject it names: the first live subject is named by commit 0 of
    // each kind, and by the records before.
    let path = mux.workspace_registry.lock().unwrap().session_journal_database_path().unwrap();
    let reader = crate::workspace_registry::SessionJournalReader::open(&path).unwrap();
    let first_measured = sequences.first().copied().unwrap();
    let page = reader.after_subjects(first_measured - 1, 1_000, &[live_subject(0)]).unwrap();
    let found: Vec<u64> = page.records.iter().map(|record| record.sequence).collect();
    let wanted: Vec<u64> = (0..3 * COMMITS)
        .filter(|index| {
            let (kind, commit) = (index / COMMITS, index % COMMITS);
            let subjects = [1, 8, 200][kind];
            (0..subjects).any(|n| (commit * 37 + n) % LIVE_SUBJECTS == 0)
        })
        .map(|index| sequences[index])
        .collect();
    drop(reader);
    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);

    assert!(!wanted.is_empty(), "control: no measured record names the subject");
    assert_eq!(
        zone(sequences.last().copied().unwrap()),
        zone(first_measured),
        "control: the measure left its zone"
    );
    assert_eq!(found, wanted, "a read by subject does not give the records that name it");
    assert!(
        eight - one <= PAGES_FOR_SEVEN_MORE_SUBJECTS,
        "a commit of a record with 8 subjects writes {eight:.2} pages, with 1 subject {one:.2}: \
         about a page for each subject"
    );
    assert!(
        two_hundred - one <= PAGES_FOR_199_MORE_SUBJECTS,
        "a commit of a record with 200 subjects writes {two_hundred:.2} pages, with 1 subject \
         {one:.2}: about a page for each subject"
    );
}
