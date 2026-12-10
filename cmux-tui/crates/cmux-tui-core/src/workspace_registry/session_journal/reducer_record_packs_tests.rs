use std::time::{Duration, Instant};

use super::kind_read_tests::{TestJournalRecord, read_agent_records, sealed_history};
use super::*;
use crate::{JournalProducer, JournalSubject};

fn number(registry: &WorkspaceRegistry, sql: &str) -> i64 {
    registry.connection.get().query_row(sql, [], |row| row.get(0)).unwrap()
}

const LEGACY_ROWS: &str = "SELECT COUNT(*) FROM journal_segment_reducer_records";
const PACKS: &str = "SELECT COUNT(*) FROM journal_segment_reducer_packs";
const PACKED_RECORDS: &str =
    "SELECT COALESCE(SUM(record_count), 0) FROM journal_segment_reducer_packs";

/// Turn each pack back into the rows a build before the packs wrote: one
/// row of JSON for each kept record, and no pack.
fn as_an_older_build_left_it(registry: &WorkspaceRegistry) {
    let db = registry.connection.get();
    let packs = db
        .prepare("SELECT segment_id, uncompressed_bytes, codec, content FROM journal_segment_reducer_packs")
        .unwrap()
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Vec<u8>>(3)?,
            ))
        })
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    for (index, (segment_id, bytes, codec, content)) in packs.into_iter().enumerate() {
        // A transaction for each segment, and the syncer's checkpoint now and then: one transaction of
        // gigabytes would be gigabytes of write-ahead log.
        let tx = db.unchecked_transaction().unwrap();
        let json =
            segment_codec::decode(&codec, &content, usize::try_from(bytes).unwrap()).unwrap();
        let records =
            serde_json::from_slice::<Vec<Box<serde_json::value::RawValue>>>(&json).unwrap();
        for raw in records {
            let record = serde_json::from_str::<SessionJournalRecord>(raw.get()).unwrap();
            tx.execute(
                "INSERT INTO journal_segment_reducer_records(sequence, segment_id, kind, record_json)
                 VALUES(?1, ?2, ?3, ?4)",
                params![i64::try_from(record.sequence).unwrap(), segment_id, record.kind, raw.get()],
            )
            .unwrap();
        }
        tx.execute(
            "DELETE FROM journal_segment_reducer_packs WHERE segment_id = ?1",
            [&segment_id],
        )
        .unwrap();
        tx.commit().unwrap();
        if index % 16 == 0 {
            registry.connection.request_flush();
        }
    }
}

/// What the move did.
#[derive(Default, Debug)]
struct Moved {
    packs: usize,
    deletes: usize,
    most_rows_a_delete: usize,
    /// The longest one call held the registry's connection.
    longest_hold: Duration,
    holds: Duration,
}

/// Run the move as the owner's backfill does, at most `steps` steps.
fn move_into_packs(registry: &WorkspaceRegistry, steps: usize) -> Moved {
    let reader =
        open_registry_database_read_only(&registry.session_journal_database_path().unwrap())
            .unwrap();
    let mut moved = Moved::default();
    for _ in 0..steps {
        let held;
        match registry.plan_reducer_record_pack().unwrap() {
            ReducerRecordPackStep::Done => break,
            ReducerRecordPackStep::Pack { segment_id, first } => {
                let prepared =
                    prepare_reducer_record_pack(&reader, segment_id, first).unwrap().unwrap();
                let started = Instant::now();
                assert!(registry.commit_reducer_record_pack(prepared).unwrap());
                held = started.elapsed();
                moved.packs += 1;
            }
            ReducerRecordPackStep::Delete { segment_id, first } => {
                let started = Instant::now();
                let rows = registry.delete_packed_reducer_rows(&segment_id, first).unwrap();
                held = started.elapsed();
                assert!(rows > 0, "a delete step deleted nothing");
                moved.deletes += 1;
                moved.most_rows_a_delete = moved.most_rows_a_delete.max(rows);
            }
        }
        moved.longest_hold = moved.longest_hold.max(held);
        moved.holds += held;
        // As the owner's backfill does after a slice: the syncer checkpoints what is due.
        if (moved.packs + moved.deletes) % 32 == 0 {
            registry.connection.request_flush();
        }
    }
    moved
}

fn sealed_registry(root: &Path) -> WorkspaceRegistry {
    let mut registry = WorkspaceRegistry::open(root, "reducer-packs").unwrap();
    registry.append_journal_records_for_test(&sealed_history(6_000));
    registry.seal_journal_for_test("packs");
    registry
}

#[test]
fn a_seal_keeps_a_segments_reducer_records_as_one_pack() {
    let root = std::env::temp_dir().join(format!("cmux-reducer-packs-seal-{}", new_uuid_v4()));
    let registry = sealed_registry(&root);
    let agents = read_agent_records(&registry);
    assert_eq!(agents.len(), kind_read_tests::SEALED_AGENT_RECORDS);
    assert_eq!(number(&registry, LEGACY_ROWS), 0, "a seal wrote a row for each kept record");
    assert_eq!(number(&registry, PACKED_RECORDS), agents.len() as i64);
    assert!(number(&registry, PACKS) >= 2, "the agent records are in several segments");
    // The reads take the packs: with the segments destroyed they still give each record.
    kind_read_tests::destroy_sealed_segments(&registry);
    assert_eq!(read_agent_records(&registry), agents);
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn rows_of_an_older_build_move_into_packs_and_the_reads_stay_the_same() {
    let root = std::env::temp_dir().join(format!("cmux-reducer-packs-move-{}", new_uuid_v4()));
    let registry = sealed_registry(&root);
    let agents = read_agent_records(&registry);
    let packs = number(&registry, PACKS);
    as_an_older_build_left_it(&registry);
    // A row of a segment that is gone (an output cleanup replaced it).
    registry
        .connection
        .get()
        .execute(
            "INSERT INTO journal_segment_reducer_records(sequence, segment_id, kind, record_json)
             VALUES(1000000000, 'segment_gone', 'agent.turn.started', '{}')",
            [],
        )
        .unwrap();
    assert_eq!(number(&registry, PACKS), 0);
    assert_eq!(read_agent_records(&registry), agents, "the rows of an older build are read");

    // One segment moved, and a stop: the reads are whole at each point.
    let first = move_into_packs(&registry, 1);
    assert_eq!((first.packs, first.deletes), (1, 0));
    assert_eq!(read_agent_records(&registry), agents, "with one pack beside its rows");
    drop(registry);
    let registry = WorkspaceRegistry::open(&root, "reducer-packs").unwrap();
    assert_eq!(read_agent_records(&registry), agents, "after a restart in the middle");
    let rest = move_into_packs(&registry, usize::MAX);
    assert_eq!(first.packs + rest.packs, packs as usize, "each segment's rows became one pack");
    assert_eq!(number(&registry, LEGACY_ROWS), 0, "rows of an older build are left");
    assert_eq!(number(&registry, PACKED_RECORDS), agents.len() as i64);
    assert_eq!(read_agent_records(&registry), agents, "after the move");
    assert!(matches!(registry.plan_reducer_record_pack().unwrap(), ReducerRecordPackStep::Done));
    kind_read_tests::destroy_sealed_segments(&registry);
    assert_eq!(read_agent_records(&registry), agents, "the reads take the packs");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

/// Free space the large test leaves on its disk: it stops before it takes more.
const LARGE_TEST_FREE_GIB: u64 = 40;

/// Whole GiB free on the disk of `path`.
#[cfg(unix)]
fn free_gib(path: &Path) -> u64 {
    use std::os::unix::ffi::OsStrExt;
    let path = std::ffi::CString::new(path.as_os_str().as_bytes()).unwrap();
    // SAFETY: statvfs fills the zeroed struct it is given for a NUL-terminated path.
    let stat = unsafe {
        let mut stat: libc::statvfs = std::mem::zeroed();
        assert_eq!(libc::statvfs(path.as_ptr(), &mut stat), 0, "statvfs failed");
        stat
    };
    (stat.f_bavail as u64).saturating_mul(stat.f_frsize as u64) >> 30
}

#[cfg(not(unix))]
fn free_gib(_path: &Path) -> u64 {
    u64::MAX
}

/// Stop the large test while the disk still has [`LARGE_TEST_FREE_GIB`].
fn keep_the_disk(root: &Path, at: &str) {
    let free = free_gib(root);
    if free < LARGE_TEST_FREE_GIB {
        let _ = fs::remove_dir_all(root);
        panic!(
            "{at}: {free} GiB free, under {LARGE_TEST_FREE_GIB}: the test stops and removes its data"
        );
    }
}

/// Copy the whole write-ahead log into the registry file, so the file's size is the registry's.
fn checkpoint_all(registry: &WorkspaceRegistry) {
    let copied =
        registry.connection.get().query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
        });
    println!("reducer_record_packs_large: checkpoint (busy, log, copied) = {copied:?}");
}

/// Words of a text that compresses as prose does, not as a repeated line.
fn prose(seed: u64, bytes: usize) -> String {
    let mut state = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    let mut text = String::with_capacity(bytes + 16);
    while text.len() < bytes {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        // About 4,000 different words of 3 to 10 letters.
        let word = state % 4_000;
        let letters = 3 + (word % 8) as usize;
        let mut value = word.wrapping_mul(0x2545_F491_4F6C_DD1D);
        for _ in 0..letters {
            text.push(char::from(b'a' + (value % 26) as u8));
            value /= 26;
        }
        text.push(' ');
    }
    text
}

fn agent_record(index: usize, text_bytes: usize) -> TestJournalRecord {
    TestJournalRecord {
        kind: "agent.message.completed".into(),
        producer: JournalProducer {
            kind: "agent_adapter".into(),
            id: crate::AGENT_HOOK_PRODUCER_ID.into(),
        },
        subjects: vec![JournalSubject {
            kind: "terminal".into(),
            id: format!("term_{:032x}", index % 200),
        }],
        payload: serde_json::json!({
            "session_id": format!("agent_{:032x}", index % 200),
            "turn": index,
            "role": "assistant",
            "message": { "text": prose(index as u64, text_bytes), "tool_calls": [] },
        }),
    }
}

/// The move on a registry whose rows of an older build are gigabytes
/// (`CMUX_TEST_REDUCER_ROWS_MIB`, default 2,048 MiB of record JSON; the
/// measured Mac held 2,077 MiB in 3.09 GB of pages). Not run by default:
/// it writes several gigabytes. It prints what the move cost: the longest
/// hold of the registry's connection, the bytes of write-ahead log, and the
/// file before and after.
///
/// `cargo test --release -p cmux-tui-core --lib -- --ignored --nocapture a_multi_gigabyte_table`
#[test]
#[ignore = "writes several gigabytes; run it by name"]
fn a_multi_gigabyte_table_of_legacy_rows_moves_into_packs_in_short_steps() {
    const RECORD_TEXT_BYTES: usize = 6_000;
    const RECORDS_A_SEAL: usize = 4_096;
    let mib: usize = std::env::var("CMUX_TEST_REDUCER_ROWS_MIB")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(2_048);
    let records = mib * 1024 * 1024 / (RECORD_TEXT_BYTES + 400);
    let root = std::env::temp_dir().join(format!("cmux-reducer-packs-large-{}", new_uuid_v4()));
    fs::create_dir_all(&root).unwrap();
    keep_the_disk(&root, "before the start");
    let mut registry = WorkspaceRegistry::open(&root, "reducer-packs").unwrap();
    let path = registry.session_journal_database_path().unwrap();
    let file_bytes = || fs::metadata(&path).unwrap().len();
    let built = Instant::now();
    let mut appended = 0;
    while appended < records {
        let batch: Vec<_> = (appended..appended + RECORDS_A_SEAL)
            .map(|n| agent_record(n, RECORD_TEXT_BYTES))
            .collect();
        for chunk in batch.chunks(512) {
            registry.append_journal_records_for_test(chunk);
        }
        appended += RECORDS_A_SEAL;
        registry.seal_journal_for_test(&format!("large_{appended}"));
        // What the owner's maintenance does after a seal: give the freed pages back, and let the
        // syncer checkpoint (no answered request does it in this test).
        while registry.incremental_journal_vacuum(16_384).unwrap() {}
        registry.connection.request_flush();
        keep_the_disk(&root, "while building");
    }
    let packed_file = file_bytes();
    let packed_bytes =
        number(&registry, "SELECT SUM(length(content)) FROM journal_segment_reducer_packs");
    as_an_older_build_left_it(&registry);
    checkpoint_all(&registry);
    let legacy_rows = number(&registry, LEGACY_ROWS);
    let legacy_json =
        number(&registry, "SELECT SUM(length(record_json)) FROM journal_segment_reducer_records");
    let legacy_file = file_bytes();
    let segments = number(&registry, "SELECT COUNT(*) FROM journal_segments");
    println!(
        "reducer_record_packs_large: built in {:?}: segments={segments} legacy_rows={legacy_rows} \
         legacy_json_bytes={legacy_json} registry_file_bytes={legacy_file} \
         (the same registry with packs: {packed_file})",
        built.elapsed()
    );

    keep_the_disk(&root, "before the move");
    let wal_before = registry.connection.wal_frame_bytes();
    let started = Instant::now();
    // A stop in the middle: the move goes on from the oldest row left.
    let mut moved = move_into_packs(&registry, 500);
    drop(registry);
    keep_the_disk(&root, "in the middle of the move");
    let registry = WorkspaceRegistry::open(&root, "reducer-packs").unwrap();
    let wal_before_reopen = registry.connection.wal_frame_bytes();
    let rest = move_into_packs(&registry, usize::MAX);
    let move_time = started.elapsed();
    moved.packs += rest.packs;
    moved.deletes += rest.deletes;
    moved.most_rows_a_delete = moved.most_rows_a_delete.max(rest.most_rows_a_delete);
    moved.longest_hold = moved.longest_hold.max(rest.longest_hold);
    moved.holds += rest.holds;
    let wal_bytes = registry.connection.wal_frame_bytes() - wal_before_reopen;
    let free_pages = number(&registry, "PRAGMA freelist_count");
    let page_bytes = number(&registry, "PRAGMA page_size");
    let moved_file = file_bytes();
    let vacuum_started = Instant::now();
    let (mut vacuum_steps, mut longest_vacuum) = (0, Duration::ZERO);
    loop {
        let step = Instant::now();
        let more = registry.incremental_journal_vacuum(16_384).unwrap();
        longest_vacuum = longest_vacuum.max(step.elapsed());
        vacuum_steps += 1;
        if !more {
            break;
        }
    }
    checkpoint_all(&registry);
    println!(
        "reducer_record_packs_large: moved in {move_time:?} (registry connection held {:?} in all, \
         longest hold {:?}): packs={} delete_steps={} most_rows_a_delete={} \
         wal_frame_bytes_after_the_restart={wal_bytes} (before it: {wal_before} at its start) \
         pack_bytes={} free_pages_after={free_pages} ({} bytes) registry_file_bytes={moved_file}; \
         vacuum: {vacuum_steps} steps in {:?}, longest {longest_vacuum:?}, \
         registry_file_bytes={} wal_file_high_water_bytes={}",
        moved.holds,
        moved.longest_hold,
        moved.packs,
        moved.deletes,
        moved.most_rows_a_delete,
        number(&registry, "SELECT SUM(length(content)) FROM journal_segment_reducer_packs"),
        free_pages * page_bytes,
        vacuum_started.elapsed(),
        file_bytes(),
        registry.connection.wal_file_bytes().1,
    );
    assert_eq!(number(&registry, LEGACY_ROWS), 0);
    assert_eq!(number(&registry, PACKED_RECORDS), legacy_rows);
    assert_eq!(moved.packs as i64, number(&registry, PACKS));
    assert!(moved.most_rows_a_delete <= 64, "a delete step took {} rows", moved.most_rows_a_delete);
    assert!(
        number(&registry, "SELECT SUM(length(content)) FROM journal_segment_reducer_packs")
            <= packed_bytes + packed_bytes / 10,
        "the moved packs are larger than a seal's"
    );
    let read = read_agent_records(&registry).len();
    assert_eq!(read as i64, legacy_rows, "the moved records are not all read back");
    drop(registry);
    let _ = fs::remove_dir_all(&root);
}

/// Writes a registry whose kept reducer records went through the whole move
/// (rows of an older build, packed, the rows deleted, the freed pages given
/// back) into `CMUX_TEST_DOWNGRADE_FIXTURE`, with the sequences of its agent
/// records, for `downgrade_read_tests.rs` to read with another build.
#[test]
#[ignore = "writes a registry for another build to read; run it by name"]
fn write_a_moved_registry_for_another_build_to_read() {
    let root = PathBuf::from(
        std::env::var("CMUX_TEST_DOWNGRADE_FIXTURE").expect("CMUX_TEST_DOWNGRADE_FIXTURE"),
    );
    let _ = fs::remove_dir_all(&root);
    // `CMUX_TEST_PACK_PUTS`: session puts between the agent records (6 KB each), so a segment is as
    // most of a real one is: records no reducer folds.
    let puts: usize = std::env::var("CMUX_TEST_PACK_PUTS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(6_000);
    let mut registry = WorkspaceRegistry::open(&root, "reducer-packs").unwrap();
    for batch in sealed_history(puts).chunks(512) {
        registry.append_journal_records_for_test(batch);
        registry.connection.request_flush();
    }
    registry.seal_journal_for_test("packs");
    as_an_older_build_left_it(&registry);
    let moved = move_into_packs(&registry, usize::MAX);
    assert!(moved.packs >= 2 && number(&registry, LEGACY_ROWS) == 0);
    while registry.incremental_journal_vacuum(0).unwrap() {}
    let agents: Vec<u64> =
        read_agent_records(&registry).iter().map(|record| record.sequence).collect();
    assert_eq!(agents.len(), kind_read_tests::SEALED_AGENT_RECORDS);
    drop(registry);
    let expected =
        serde_json::json!({ "session": "reducer-packs", "agent_sequences": agents, "rounds": 0 });
    fs::write(root.join("expected.json"), serde_json::to_vec_pretty(&expected).unwrap()).unwrap();
}
