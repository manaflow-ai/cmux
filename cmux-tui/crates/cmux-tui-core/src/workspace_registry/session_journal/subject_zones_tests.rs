use super::*;
use crate::workspace_registry::session_journal::kind_read_tests::TestJournalRecord;
use crate::{JournalProducer, JournalSubject};

fn root(name: &str) -> PathBuf {
    std::env::temp_dir().join(format!("cmux-subject-zones-{name}-{}", new_uuid_v4()))
}

fn tab(index: usize) -> JournalSubject {
    JournalSubject { kind: "tab".into(), id: format!("tab_{index:032x}") }
}

/// `count` records; record `n` names the tabs `n % 7` and `100 + n % 13`,
/// and each fiftieth record a tab of its own.
fn append(registry: &WorkspaceRegistry, first: usize, count: usize) {
    let records = (first..first + count)
        .map(|n| {
            let mut subjects = vec![tab(n % 7), tab(100 + n % 13)];
            subjects.extend((0..6).map(|extra| tab(1_000 + (n * 6 + extra) % 900)));
            if n % 50 == 0 {
                subjects.push(tab(1_000_000 + n));
            }
            TestJournalRecord {
                kind: "test.note".into(),
                producer: JournalProducer { kind: "test".into(), id: "zones".into() },
                subjects,
                payload: serde_json::json!({ "n": n }),
            }
        })
        .collect::<Vec<_>>();
    for batch in records.chunks(500) {
        registry.append_journal_records_for_test(batch);
    }
}

/// The registry as a build before the zones leaves it: its index and its
/// trigger, no zone row and no mark.
fn as_an_older_build_left_it(registry: &WorkspaceRegistry) {
    registry
        .connection
        .get()
        .execute_batch(
            "DROP TABLE journal_subject_zones;
             DELETE FROM meta WHERE key LIKE 'journal_subject_zones_%';
             CREATE INDEX IF NOT EXISTS journal_subject_index_by_subject_sequence
               ON journal_subject_index(kind, id, sequence);
             CREATE TRIGGER IF NOT EXISTS journal_subject_index_reject_update
               BEFORE UPDATE ON journal_subject_index
             BEGIN
               SELECT RAISE(ABORT, 'journal subject index is append-only');
             END;",
        )
        .unwrap();
}

/// Each read by subject gives what the subject rows say, from several
/// cursors and with a small and a large limit.
fn assert_reads_match_the_rows(registry: &WorkspaceRegistry, what: &str) {
    let db = registry.connection.get();
    let head: i64 = db
        .query_row("SELECT MAX(sequence) FROM journal_subject_index", [], |row| row.get(0))
        .unwrap();
    let subjects = [tab(3), tab(105), tab(1_017), tab(1_000_000), tab(1_000_000 + 2_950), tab(77)];
    for subject in &subjects {
        for after in [0, head / 3, head - 40] {
            for limit in [3_i64, 5_000] {
                let wanted = db
                    .prepare(
                        "SELECT sequence FROM journal_subject_index
                         WHERE kind = ?1 AND id = ?2 AND sequence > ?3 ORDER BY sequence LIMIT ?4",
                    )
                    .unwrap()
                    .query_map(params![subject.kind, subject.id, after, limit], |row| {
                        row.get::<_, i64>(0)
                    })
                    .unwrap()
                    .collect::<Result<Vec<_>, _>>()
                    .unwrap();
                let requested = serde_json::json!([{ "kind": subject.kind, "id": subject.id }]);
                let got =
                    subject_sequences_after(&db, &requested.to_string(), after, limit).unwrap();
                assert_eq!(got, wanted, "{what}: {} after {after} limit {limit}", subject.id);
            }
        }
    }
    // Two subjects in one read: each sequence one time, oldest first.
    let requested = serde_json::json!([
        { "kind": "tab", "id": tab(3).id }, { "kind": "tab", "id": tab(105).id }
    ]);
    let got = subject_sequences_after(&db, &requested.to_string(), 0, 5_000).unwrap();
    let wanted = db
        .prepare(
            "SELECT DISTINCT sequence FROM journal_subject_index
             WHERE kind = 'tab' AND id IN (?1, ?2) ORDER BY sequence",
        )
        .unwrap()
        .query_map([tab(3).id, tab(105).id], |row| row.get::<_, i64>(0))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert_eq!(got, wanted, "{what}: two subjects");
}

fn run_backfill(registry: &WorkspaceRegistry) -> usize {
    let reader =
        open_registry_database_read_only(&registry.session_journal_database_path().unwrap())
            .unwrap();
    let mut steps = 0;
    loop {
        let (after, through) = match registry.plan_subject_zone_backfill().unwrap() {
            SubjectZoneBackfillStep::Done => break,
            SubjectZoneBackfillStep::Range { after, through } => (after, through),
            SubjectZoneBackfillStep::DropIndex => {
                warm_legacy_index(&reader).unwrap();
                registry.drop_legacy_subject_index().unwrap();
                steps += 1;
                continue;
            }
            SubjectZoneBackfillStep::Keys { after } => {
                key_step(registry, &reader, after);
                steps += 1;
                continue;
            }
        };
        let rows = subject_zone_rows(&reader, after, through).unwrap();
        let mut chunks = rows.chunks(BACKFILL_COMMIT_ROWS).peekable();
        assert!(chunks.peek().is_some());
        while let Some(chunk) = chunks.next() {
            let last = chunks.peek().is_none();
            registry.commit_subject_zone_backfill(chunk, last.then_some(through)).unwrap();
        }
        steps += 1;
    }
    steps
}

/// One step of the pass in key order, as the owner's backfill makes it. Returns the zone rows it
/// wrote and the longest one write held the registry's connection.
fn key_step(
    registry: &WorkspaceRegistry,
    reader: &Connection,
    after: Option<SubjectKeyCursor>,
) -> (usize, std::time::Duration) {
    let (rows, read_to) = subject_zone_rows_by_key(reader, after.as_ref()).unwrap();
    // The rows of a step are in the order of the zone table's key.
    assert!(
        rows.windows(2).all(|pair| pair[0] < pair[1]),
        "a step's zone rows are not in key order"
    );
    let mut longest = std::time::Duration::ZERO;
    let mut chunks = rows.chunks(BACKFILL_COMMIT_ROWS).peekable();
    if chunks.peek().is_none() {
        registry.commit_subject_zone_key_step(&[], read_to.as_ref(), read_to.is_none()).unwrap();
    }
    while let Some(chunk) = chunks.next() {
        let last = chunks.peek().is_none();
        let hold = std::time::Instant::now();
        registry
            .commit_subject_zone_key_step(chunk, if last { read_to.as_ref() } else { None }, false)
            .unwrap();
        longest = longest.max(hold.elapsed());
    }
    (rows.len(), longest)
}

fn has_legacy_index(registry: &WorkspaceRegistry) -> bool {
    legacy_index_exists(&registry.connection.get()).unwrap()
}

#[test]
fn a_new_registry_has_no_index_by_subject_and_reads_by_its_zones() {
    let root = root("new");
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 3_000);
    assert!(!has_legacy_index(&registry));
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "new registry");
    // A subject that 3,000 records name has one zone row for each zone, not one for each record.
    let (rows, zones): (i64, i64) = registry
        .connection
        .get()
        .query_row(
            "SELECT (SELECT COUNT(*) FROM journal_subject_index WHERE kind = 'tab' AND id = ?1),
                    (SELECT COUNT(*) FROM journal_subject_zones WHERE kind = 'tab' AND id = ?1)",
            [tab(3).id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert!(rows > 400 && zones <= 2, "{rows} records name the tab, in {zones} zone rows");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn a_small_registry_of_an_older_build_is_settled_at_its_open() {
    let root = root("small");
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 600);
    as_an_older_build_left_it(&registry);
    assert_reads_match_the_rows(&registry, "with the older build's index");
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(!has_legacy_index(&registry), "the open kept the index of a small table");
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after the open");
    append(&registry, 600, 100);
    assert_reads_match_the_rows(&registry, "after later appends");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn a_large_registry_of_an_older_build_keeps_its_index_until_the_zones_are_backfilled() {
    let root = root("large");
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 3_000);
    as_an_older_build_left_it(&registry);
    drop(registry);
    // More rows than an open settles: the index stays and serves the reads.
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(has_legacy_index(&registry), "the open dropped the index before the zones were whole");
    assert!(!registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "before the backfill");
    // Records appended beside the backfill get their zone rows at the append.
    append(&registry, 3_000, 200);
    // A stop in the middle of the backfill, after one step of the pass in key order: the next start
    // changes nothing, the reads stay right, and the backfill goes on from its cursor.
    let reader =
        open_registry_database_read_only(&registry.session_journal_database_path().unwrap())
            .unwrap();
    let SubjectZoneBackfillStep::Keys { after } = registry.plan_subject_zone_backfill().unwrap()
    else {
        panic!("a registry with the older build's index is not read in key order");
    };
    let (zone_rows, _) = key_step(&registry, &reader, after);
    assert!(zone_rows > 0);
    drop(reader);
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(has_legacy_index(&registry), "a start dropped the index of a large table");
    assert!(!registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after a stop in the middle of the backfill");
    // The pass ends, the rows appended beside it are read, and the last step drops the index.
    assert!(run_backfill(&registry) >= 2);
    assert!(!has_legacy_index(&registry), "the backfill left the index");
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after the backfill");
    append(&registry, 3_200, 200);
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(!has_legacy_index(&registry));
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after the index is gone");
    assert_eq!(run_backfill(&registry), 0);
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn rows_an_older_build_appended_later_are_found_again() {
    let root = root("older-again");
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 600);
    assert!(registry.subject_zones_complete_for_test());
    // An older build opens (its index and its trigger come back) and appends: rows with no zone row.
    append(&registry, 2_950, 1);
    registry
        .connection
        .get()
        .execute_batch(&format!(
            "DELETE FROM journal_subject_zones WHERE id = '{}';
             CREATE INDEX journal_subject_index_by_subject_sequence
               ON journal_subject_index(kind, id, sequence);
             CREATE TRIGGER journal_subject_index_reject_update
               BEFORE UPDATE ON journal_subject_index
             BEGIN
               SELECT RAISE(ABORT, 'journal subject index is append-only');
             END;",
            tab(1_000_000 + 2_950).id
        ))
        .unwrap();
    // This build, still running on such a registry, reads through the index.
    assert!(!registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "beside the older build's index");
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(!has_legacy_index(&registry));
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after the older build's rows were settled");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn a_registry_with_neither_index_nor_whole_zones_reads_the_rows_and_is_backfilled() {
    let root = root("scan");
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 3_000);
    registry
        .connection
        .get()
        .execute_batch(
            "DELETE FROM journal_subject_zones;
             DELETE FROM meta WHERE key LIKE 'journal_subject_zones_%';",
        )
        .unwrap();
    assert!(!registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "by a scan of the rows");
    assert!(run_backfill(&registry) >= 1);
    assert!(registry.subject_zones_complete_for_test());
    assert_reads_match_the_rows(&registry, "after the backfill");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

/// The move of a large registry of an older build (`CMUX_TEST_SUBJECT_ROWS`,
/// default 4,000,000 subject rows; the measured Mac held about 17,000,000 in
/// 670 MB with an index of 639 MB). Not run by default: it writes gigabytes.
/// It prints what the backfill and the open that drops the index cost.
///
/// `cargo test --release -p cmux-tui-core --lib -- --ignored --nocapture a_large_index_of_an_older_build`
#[test]
#[ignore = "writes gigabytes; run it by name"]
fn a_large_index_of_an_older_build_is_backfilled_in_short_steps_and_dropped_at_the_next_open() {
    use std::time::{Duration, Instant};
    let rows: i64 = std::env::var("CMUX_TEST_SUBJECT_ROWS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(4_000_000);
    // With `CMUX_TEST_DOWNGRADE_FIXTURE` the moved registry is kept there for another build to open
    // (`downgrade_read_tests.rs`): what a start of an older build costs after this move.
    let keep = std::env::var("CMUX_TEST_DOWNGRADE_FIXTURE").ok().map(PathBuf::from);
    let root = keep.clone().unwrap_or_else(|| root("large-index"));
    let _ = fs::remove_dir_all(&root);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    let path = registry.session_journal_database_path().unwrap();
    let number = |registry: &WorkspaceRegistry, sql: &str| -> i64 {
        registry.connection.get().query_row(sql, [], |row| row.get(0)).unwrap()
    };
    // Eight subjects a record, of 60,000 that the records name again and again, with IDs that sort
    // nowhere near each other.
    registry
        .connection
        .get()
        .execute(
            "WITH RECURSIVE record(sequence) AS (
               SELECT 1000 UNION ALL SELECT sequence + 1 FROM record WHERE sequence < 1000 + ?1
             ), subject(n) AS (VALUES(0),(1),(2),(3),(4),(5),(6),(7))
             INSERT OR IGNORE INTO journal_subject_index(sequence, kind, id)
             SELECT sequence, 'tab',
                    printf('tab_%016x%016x',
                      (((sequence * 8 + n) * 2654435761) % 60000) * 0x9E3779B97F4,
                      ((sequence * 8 + n) * 2654435761) % 60000)
             FROM record, subject",
            [rows / 8],
        )
        .unwrap();
    as_an_older_build_left_it(&registry);
    registry.connection.get().execute_batch("PRAGMA wal_checkpoint(TRUNCATE);").unwrap();
    let subject_rows = number(&registry, "SELECT COUNT(*) FROM journal_subject_index");
    let file_before = fs::metadata(&path).unwrap().len();
    drop(registry);

    let opened = Instant::now();
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    let first_open = opened.elapsed();
    assert!(has_legacy_index(&registry));
    // A stop in the middle of the backfill, and a start: the index stays, the reads are right, and the
    // backfill goes on from its cursor.
    {
        let reader = open_registry_database_read_only(&path).unwrap();
        for _ in 0..5 {
            let SubjectZoneBackfillStep::Keys { after } =
                registry.plan_subject_zone_backfill().unwrap()
            else {
                break;
            };
            key_step(&registry, &reader, after);
            registry.connection.request_flush();
        }
    }
    let cursor_at_stop: String = registry
        .connection
        .get()
        .query_row(
            "SELECT value FROM meta WHERE key = 'journal_subject_zones_key_cursor'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    drop(registry);
    let opened = Instant::now();
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    let open_mid_backfill = opened.elapsed();
    assert!(has_legacy_index(&registry) && !registry.subject_zones_complete_for_test());
    let read = Instant::now();
    assert_reads_match_the_rows(&registry, "after a stop in the middle of the backfill");
    println!(
        "subject_zones_large: stop in the middle: cursor={cursor_at_stop} open={open_mid_backfill:?} \
         reads by the index={:?}",
        read.elapsed()
    );
    let wal_before = registry.connection.wal_frame_bytes();
    let reader = open_registry_database_read_only(&path).unwrap();
    let started = Instant::now();
    let (mut steps, mut commits, mut longest) = (0, 0, Duration::ZERO);
    loop {
        match registry.plan_subject_zone_backfill().unwrap() {
            SubjectZoneBackfillStep::Keys { after } => {
                let (rows, hold) = key_step(&registry, &reader, after);
                longest = longest.max(hold);
                commits += rows.div_ceil(BACKFILL_COMMIT_ROWS);
            }
            SubjectZoneBackfillStep::Range { after, through } => {
                let zone_rows = subject_zone_rows(&reader, after, through).unwrap();
                let mut chunks = zone_rows.chunks(BACKFILL_COMMIT_ROWS).peekable();
                if chunks.peek().is_none() {
                    registry.commit_subject_zone_backfill(&[], Some(through)).unwrap();
                }
                while let Some(chunk) = chunks.next() {
                    let last = chunks.peek().is_none();
                    let hold = Instant::now();
                    registry.commit_subject_zone_backfill(chunk, last.then_some(through)).unwrap();
                    longest = longest.max(hold.elapsed());
                    commits += 1;
                }
            }
            SubjectZoneBackfillStep::DropIndex | SubjectZoneBackfillStep::Done => break,
        }
        steps += 1;
        // As the owner's backfill does after a slice: the syncer checkpoints what is due.
        registry.connection.request_flush();
    }
    let backfill = started.elapsed();
    let backfill_wal = registry.connection.wal_frame_bytes() - wal_before;
    let zone_rows = number(&registry, "SELECT COUNT(*) FROM journal_subject_zones");
    assert!(matches!(
        registry.plan_subject_zone_backfill().unwrap(),
        SubjectZoneBackfillStep::DropIndex
    ));
    let warm = Instant::now();
    warm_legacy_index(&reader).unwrap();
    let warm = warm.elapsed();
    let hold = Instant::now();
    registry.drop_legacy_subject_index().unwrap();
    let drop_hold = hold.elapsed();
    let drop_wal = registry.connection.wal_frame_bytes() - wal_before - backfill_wal;
    drop(reader);
    drop(registry);

    let opened = Instant::now();
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    let dropping_open = opened.elapsed();
    assert!(!has_legacy_index(&registry) && registry.subject_zones_complete_for_test());
    let free_pages = number(&registry, "PRAGMA freelist_count");
    let page_bytes = number(&registry, "PRAGMA page_size");
    let read = Instant::now();
    assert_reads_match_the_rows(&registry, "after the move");
    println!(
        "subject_zones_large: subject_rows={subject_rows} registry_file_bytes={file_before} \
         open_before_the_backfill={first_open:?} backfill: {steps} steps, {commits} commits in \
         {backfill:?} (longest hold of the registry connection {longest:?}), \
         wal_frame_bytes={backfill_wal} zone_rows={zone_rows}; the last step: the index read with \
         no lock in {warm:?}, dropped in one hold of {drop_hold:?}, wal_frame_bytes={drop_wal}; \
         the open after: {dropping_open:?}, free_pages_after={free_pages} ({} bytes); reads after: {:?}",
        free_pages * page_bytes,
        read.elapsed(),
    );
    println!(
        "subject_zones_large: wal_file_high_water_bytes={}",
        registry.connection.wal_file_bytes().1
    );
    if keep.is_some() {
        let subjects = [1_000_i64, 1_000 + rows / 16, 1_000 + rows / 9]
            .into_iter()
            .map(|sequence| {
                let db = registry.connection.get();
                let id: String = db
                    .query_row(
                        "SELECT id FROM journal_subject_index WHERE sequence = ?1 LIMIT 1",
                        [sequence],
                        |row| row.get(0),
                    )
                    .unwrap();
                let sequences: Vec<i64> = db
                    .prepare(
                        "SELECT sequence FROM journal_subject_index
                         WHERE kind = 'tab' AND id = ?1 ORDER BY sequence",
                    )
                    .unwrap()
                    .query_map([&id], |row| row.get(0))
                    .unwrap()
                    .collect::<Result<_, _>>()
                    .unwrap();
                serde_json::json!({ "kind": "tab", "id": id, "sequences": sequences })
            })
            .collect::<Vec<_>>();
        registry.connection.get().execute_batch("PRAGMA wal_checkpoint(TRUNCATE);").ok();
        drop(registry);
        let expected = serde_json::json!({ "session": "zones", "subjects": subjects, "rounds": 0 });
        fs::write(root.join("expected.json"), serde_json::to_vec_pretty(&expected).unwrap())
            .unwrap();
        return;
    }
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

/// Writes a registry whose subject rows went through the whole move (an
/// older build's index, the backfill, the index dropped, records after) into
/// `CMUX_TEST_DOWNGRADE_FIXTURE`, with the sequences each of four subjects
/// is named by, for `downgrade_read_tests.rs` to read with another build.
#[test]
#[ignore = "writes a registry for another build to read; run it by name"]
fn write_a_moved_registry_for_another_build_to_read() {
    let root = PathBuf::from(
        std::env::var("CMUX_TEST_DOWNGRADE_FIXTURE").expect("CMUX_TEST_DOWNGRADE_FIXTURE"),
    );
    let _ = fs::remove_dir_all(&root);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    append(&registry, 0, 3_000);
    as_an_older_build_left_it(&registry);
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(has_legacy_index(&registry));
    assert!(run_backfill(&registry) >= 2);
    assert!(!has_legacy_index(&registry) && registry.subject_zones_complete_for_test());
    append(&registry, 3_000, 300);
    let subjects = [tab(3), tab(105), tab(1_017), tab(1_000_000)]
        .into_iter()
        .map(|subject| {
            let sequences: Vec<i64> = registry
                .connection
                .get()
                .prepare(
                    "SELECT sequence FROM journal_subject_index
                     WHERE kind = ?1 AND id = ?2 ORDER BY sequence",
                )
                .unwrap()
                .query_map([&subject.kind, &subject.id], |row| row.get(0))
                .unwrap()
                .collect::<Result<_, _>>()
                .unwrap();
            assert!(!sequences.is_empty());
            serde_json::json!({ "kind": subject.kind, "id": subject.id, "sequences": sequences })
        })
        .collect::<Vec<_>>();
    assert_reads_match_the_rows(&registry, "the registry as written");
    drop(registry);
    let expected = serde_json::json!({ "session": "zones", "subjects": subjects, "rounds": 0 });
    fs::write(root.join("expected.json"), serde_json::to_vec_pretty(&expected).unwrap()).unwrap();
}
