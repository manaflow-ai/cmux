//! A registry that another build left is opened and read by this one
//! (`CMUX_TEST_DOWNGRADE_FIXTURE`, a folder with `expected.json`).
//!
//! The file uses only what each build has, so the same test runs on the
//! build that made the registry, on the build before a storage change, and
//! on the first again: write with the new build, read and append with the
//! old one, read with the new one. It checks each read by subject and each
//! kind-scoped read of the agent records against the sequences
//! `expected.json` lists, appends records of its own, seals them, adds
//! their sequences to the list and checks again. Not run by default.

use super::session_journal::kind_read_tests::TestJournalRecord;
use super::*;
use crate::{JournalProducer, JournalSubject};

fn subject_sequences(registry: &WorkspaceRegistry, kind: &str, id: &str) -> Vec<u64> {
    let path = registry.session_journal_database_path().unwrap();
    let reader = SessionJournalReader::open(&path).unwrap();
    let subject = JournalSubject { kind: kind.into(), id: id.into() };
    let (mut cursor, mut sequences) = (0, Vec::new());
    loop {
        let page = reader.after_subjects(cursor, 500, std::slice::from_ref(&subject)).unwrap();
        sequences.extend(page.records.iter().map(|record| record.sequence));
        if page.scanned_through <= cursor || page.scanned_through >= page.head_sequence {
            break;
        }
        cursor = page.scanned_through;
    }
    sequences
}

fn agent_sequences(registry: &WorkspaceRegistry) -> Vec<u64> {
    let head = registry.session_journal_head().unwrap();
    let (mut cursor, mut sequences) = (0, Vec::new());
    while cursor < head {
        let (page, reached) = registry
            .session_journal_kinds_after(
                cursor,
                head,
                crate::journal_reducers::AgentRoster::folds_kind,
                512,
            )
            .unwrap();
        assert!(reached > cursor, "a kind-scoped page made no progress");
        sequences.extend(page.iter().map(|record| record.sequence));
        cursor = reached;
    }
    sequences
}

fn check(registry: &WorkspaceRegistry, expected: &serde_json::Value, when: &str) {
    for subject in expected.get("subjects").and_then(|s| s.as_array()).into_iter().flatten() {
        let (kind, id) = (subject["kind"].as_str().unwrap(), subject["id"].as_str().unwrap());
        let wanted: Vec<u64> = serde_json::from_value(subject["sequences"].clone()).unwrap();
        assert_eq!(subject_sequences(registry, kind, id), wanted, "{when}: records of {kind} {id}");
    }
    if let Some(wanted) = expected.get("agent_sequences") {
        let wanted: Vec<u64> = serde_json::from_value(wanted.clone()).unwrap();
        assert_eq!(agent_sequences(registry), wanted, "{when}: the agent records");
    }
}

#[test]
#[ignore = "reads a registry another build left; run it by name with CMUX_TEST_DOWNGRADE_FIXTURE"]
fn a_registry_another_build_left_is_read_and_written_by_this_one() {
    let root = PathBuf::from(
        std::env::var("CMUX_TEST_DOWNGRADE_FIXTURE").expect("CMUX_TEST_DOWNGRADE_FIXTURE"),
    );
    let expected_path = root.join("expected.json");
    let mut expected: serde_json::Value =
        serde_json::from_slice(&fs::read(&expected_path).unwrap()).unwrap();
    let session = expected["session"].as_str().unwrap().to_owned();
    let opened = std::time::Instant::now();
    let mut registry = WorkspaceRegistry::open(&root, &session).unwrap();
    let open_time = opened.elapsed();
    let objects: Vec<String> = registry
        .connection
        .get()
        .prepare(
            "SELECT type || ' ' || name FROM sqlite_master
             WHERE name LIKE 'journal_subject_%' OR name LIKE 'journal_segment_reducer_%'
             ORDER BY 1",
        )
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let timed = std::time::Instant::now();
    check(&registry, &expected, "as the other build left it");
    let first_reads = timed.elapsed();

    // This build's own records: some name the first listed subject, some are agent records; sealed.
    let first = expected
        .get("subjects")
        .and_then(|subjects| subjects.as_array())
        .and_then(|subjects| subjects.first())
        .cloned();
    let mut records = Vec::new();
    for n in 0..40 {
        let agent = n % 4 == 0;
        records.push(TestJournalRecord {
            kind: if agent { "agent.turn.started".into() } else { "test.note".into() },
            producer: JournalProducer {
                kind: if agent { "agent_adapter".into() } else { "test".into() },
                id: if agent { crate::AGENT_HOOK_PRODUCER_ID.into() } else { "downgrade".into() },
            },
            subjects: match (&first, n % 2) {
                (Some(subject), 0) => vec![JournalSubject {
                    kind: subject["kind"].as_str().unwrap().into(),
                    id: subject["id"].as_str().unwrap().into(),
                }],
                _ => vec![JournalSubject { kind: "tab".into(), id: format!("tab_other_{n}") }],
            },
            payload: serde_json::json!({ "n": n }),
        });
    }
    let appended = registry.append_journal_records_for_test(&records);
    for (n, sequence) in appended.iter().enumerate() {
        let named = expected
            .get_mut("subjects")
            .and_then(|subjects| subjects.get_mut(0))
            .and_then(|subject| subject.get_mut("sequences"))
            .and_then(serde_json::Value::as_array_mut);
        if let (0, Some(list)) = (n % 2, named) {
            list.push((*sequence).into());
        }
        let agents = expected.get_mut("agent_sequences").and_then(serde_json::Value::as_array_mut);
        if let (0, Some(list)) = (n % 4, agents) {
            list.push((*sequence).into());
        }
    }
    check(&registry, &expected, "with this build's records in the active journal");
    let round = expected.get("rounds").and_then(serde_json::Value::as_u64).unwrap_or(0) + 1;
    registry.seal_journal_for_test(&format!("downgrade_round_{round}"));
    check(&registry, &expected, "with this build's records sealed");
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, &session).unwrap();
    check(&registry, &expected, "after this build's own restart");
    expected["rounds"] = round.into();
    fs::write(&expected_path, serde_json::to_vec_pretty(&expected).unwrap()).unwrap();
    println!(
        "downgrade_read: round {round}: opened in {open_time:?}; first reads of the listed records \
         {first_reads:?}; {} subjects and {} agent records \
         read as listed; appended {} records; storage objects at the open: {objects:?}",
        expected.get("subjects").and_then(|s| s.as_array()).map_or(0, Vec::len),
        expected.get("agent_sequences").and_then(|s| s.as_array()).map_or(0, Vec::len),
        appended.len(),
    );
}
