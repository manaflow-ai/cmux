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
    while let SubjectZoneBackfillStep::Range { after, through } =
        registry.plan_subject_zone_backfill().unwrap()
    {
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
    assert!(run_backfill(&registry) >= 1);
    assert!(has_legacy_index(&registry), "the backfill dropped the index on a request's lock");
    assert_reads_match_the_rows(&registry, "after the backfill");
    append(&registry, 3_200, 200);
    drop(registry);
    // The next open drops the index; the reads use the zones.
    let registry = WorkspaceRegistry::open(&root, "zones").unwrap();
    assert!(!has_legacy_index(&registry), "the open after the backfill kept the index");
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
