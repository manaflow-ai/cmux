//! The daemon's own checkpoints are boundary rows: they store no session state, have no
//! terminal limit and cost the same in a session of any size
//! (`journal_checkpoint/boundary.rs`).
//!
//! A session of 15,000 workspaces with 9,000 parked terminals (2026-12-07): every maintenance
//! tick logged `journal maintenance deferred: checkpoint contains more than 4096 terminals`.
//! No checkpoint was ever written, sealing needs one, so the journal of that session was never
//! sealed or trimmed. Under the limit each checkpoint built and stored the snapshot of the
//! whole session, about 1.5 MB a row in a session of 826 workspaces.
//!
//! COUNT forms (no clock):
//! - what one boundary checkpoint costs: no snapshot of the session, 17 bytes of state, the
//!   same rows written and the same SELECT statements, in a small session and in a large one;
//! - journal maintenance in a session over the terminal limit writes its checkpoint, seals
//!   through it and leaves no live journal row at or before it;
//! - the build from before boundary rows on a registry that holds them: its list, seal, prune
//!   and start run, its restore preview is refused, and its own next checkpoint brings the
//!   preview back;
//! - this build on a registry with rows of both versions previews both.
//!
//! The pairs that run by default are 60 and 826 workspaces, and a limit of 3 terminals. The
//! real sizes (1,500 and 15,000 workspaces; 9,000 terminals with the real limit of 4,096) run
//! by name:
//!
//! cargo test -p cmux-tui-core --lib -- checkpoint_boundary_rows --ignored --nocapture

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde_json::Value;

use super::checkpoint_count_first::snapshot_built;
use super::workspace_close_cost::{Sql, counted, session, session_in};
use super::*;
use crate::journal_checkpoint::{
    JOURNAL_BOUNDARY_VERSION, JOURNAL_REDUCER_VERSION, RestorePreviewRefused, RestoreReducer,
    set_max_checkpoint_terminals_for_test,
};
use crate::mux::resource_content::without_crosscheck;
use crate::{
    JournalClass, JournalEventSchema, JournalProducerManifest, JournalReplayPolicy,
    JournalSensitivity,
};

/// The bytes of a boundary row's state, `{"boundary":true}`.
const BOUNDARY_STATE_BYTES: u64 = 17;
/// SELECT statements one request may compile more in one session than in another for a reason
/// that is not the session's size (`workspace_close_cost.rs`, `BACKGROUND_SELECTS`). A statement
/// for each terminal would add 766 between 60 and 826.
const BACKGROUND_SELECTS: u64 = 16;
/// Records since the last checkpoint at which journal maintenance takes the next one
/// (`journal_maintenance.rs`, `JOURNAL_MAINTENANCE_CHECKPOINT_RECORDS`).
const CHECKPOINT_RECORDS: u64 = 4_096;

fn temp_root(label: &str) -> PathBuf {
    std::env::temp_dir().join(format!(
        "cmux-checkpoint-boundary-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ))
}

/// The version and the state bytes of the stored row `checkpoint_id`.
fn stored_row(mux: &Mux, checkpoint_id: &str) -> (u32, u64) {
    mux.registry_connection
        .get()
        .query_row(
            "SELECT reducer_version, LENGTH(CAST(state_json AS BLOB))
             FROM journal_checkpoints WHERE checkpoint_id = ?1",
            [checkpoint_id],
            |row| Ok((row.get::<_, u32>(0)?, row.get::<_, i64>(1)?)),
        )
        .map(|(version, bytes)| (version, u64::try_from(bytes).unwrap()))
        .unwrap()
}

fn count(mux: &Mux, sql: &str, sequence: u64) -> u64 {
    let rows: i64 = mux
        .registry_connection
        .get()
        .query_row(sql, [i64::try_from(sequence).unwrap()], |row| row.get(0))
        .unwrap();
    u64::try_from(rows).unwrap()
}

/// What one checkpoint of the session cost.
struct Cost {
    workspaces: usize,
    /// The capture built the snapshot of the whole session.
    snapshot: bool,
    sql: Sql,
    state_bytes: u64,
    /// The bytes a checkpoint with a stored state holds in the same session, or why it was
    /// refused.
    stored_state: Result<u64, String>,
}

fn boundary_cost(workspaces: usize) -> Cost {
    let mux = without_crosscheck(|| session(workspaces));
    mux.stop_journal_maintenance();
    let key = format!("boundary_cost_{workspaces}");
    let (snapshot, (sql, commit)) = snapshot_built(|| {
        let mut commit = None;
        let sql = counted(&mux, || {
            commit = Some(mux.create_journal_boundary("journal-maintenance", &key));
        });
        (sql, commit.expect("the request ran"))
    });
    let checkpoint = commit.unwrap_or_else(|error| panic!("at {workspaces}: {error:#}")).checkpoint;
    let (version, state_bytes) = stored_row(&mux, &checkpoint.checkpoint_id);
    assert_eq!(version, JOURNAL_BOUNDARY_VERSION);
    assert_eq!(checkpoint.reducer_version, JOURNAL_BOUNDARY_VERSION);

    // The control: the checkpoint this origin wrote before, with the session's state.
    let stored_state = mux
        .create_journal_checkpoint("client_test", &format!("stored_state_{workspaces}"))
        .map(|commit| {
            assert_eq!(commit.checkpoint.reducer_version, JOURNAL_REDUCER_VERSION);
            stored_row(&mux, &commit.checkpoint.checkpoint_id).1
        })
        .map_err(|error| format!("{error:#}"));
    eprintln!(
        "CHECKPOINT-BOUNDARY-COST {workspaces} terminals: snapshot built {snapshot}, state \
         {state_bytes} bytes, {} SELECT statements compiled, rows written {:?}; a checkpoint \
         with a stored state: {stored_state:?}",
        sql.selects, sql.rows
    );
    Cost { workspaces, snapshot, sql, state_bytes, stored_state }
}

fn a_boundary_checkpoint_costs_the_same(small: &Cost, large: &Cost) {
    for cost in [small, large] {
        let at = cost.workspaces;
        assert!(!cost.snapshot, "at {at} terminals the boundary built the session's snapshot");
        assert_eq!(cost.state_bytes, BOUNDARY_STATE_BYTES, "at {at} terminals");
    }
    assert_eq!(
        small.sql.rows, large.sql.rows,
        "rows written at {} and at {} terminals",
        small.workspaces, large.workspaces
    );
    assert_eq!(small.sql.rows_written(), large.sql.rows_written());
    assert!(
        large.sql.selects <= small.sql.selects + BACKGROUND_SELECTS
            && small.sql.selects <= large.sql.selects + BACKGROUND_SELECTS,
        "SELECT statements: {} at {} terminals, {} at {}",
        small.sql.selects,
        small.workspaces,
        large.sql.selects,
        large.workspaces
    );
}

#[test]
fn a_boundary_checkpoint_costs_the_same_at_60_and_826_terminals() {
    let (small, large) = (boundary_cost(60), boundary_cost(826));
    a_boundary_checkpoint_costs_the_same(&small, &large);
    // The control sees the growth this count is for: a stored state grows with the session.
    let (small_stored, large_stored) = (small.stored_state.unwrap(), large.stored_state.unwrap());
    assert!(
        large_stored > small_stored * 5,
        "a stored state: {small_stored} bytes at 60 terminals, {large_stored} at 826"
    );
}

#[test]
#[ignore = "slow: builds sessions of 1,500 and 15,000 workspaces; run by name with --ignored"]
fn a_boundary_checkpoint_costs_the_same_at_1500_and_15000_terminals() {
    let (small, large) = (boundary_cost(1_500), boundary_cost(15_000));
    a_boundary_checkpoint_costs_the_same(&small, &large);
    assert!(small.stored_state.is_ok(), "1,500 terminals are under the limit");
    let refused = large.stored_state.expect_err("15,000 terminals are over the limit");
    assert!(refused.contains("checkpoint contains more than 4096 terminals"), "{refused}");
}

/// Appends advisory records until the journal's head is `through`: the records a busy session
/// writes between two checkpoints.
fn fill_journal(mux: &Mux, through: u64) {
    mux.put_journal_producer(
        &JournalProducerManifest {
            producer_id: "boundary_test".into(),
            namespace: "plugin.boundary_test".into(),
            manifest_version: 1,
            max_sensitivity: JournalSensitivity::Metadata,
            permissions: vec!["journal.append.plugin.boundary_test".into()],
            events: vec![JournalEventSchema {
                kind: "plugin.boundary_test.event".into(),
                schema_version: 1,
                class: JournalClass::Observation,
                replay: JournalReplayPolicy::Advisory,
                sensitivity: JournalSensitivity::Metadata,
                payload_schema: serde_json::json!({"type":"object"}),
            }],
        },
        "client_test",
        "boundary_producer",
    )
    .unwrap();
    let mut index = 0_u64;
    while mux.session_journal_head().unwrap() < through {
        mux.append_journal_ingress(
            &crate::JournalIngress {
                producer_id: "boundary_test".into(),
                manifest_version: 1,
                kind: "plugin.boundary_test.event".into(),
                schema_version: 1,
                occurred_at_ms: None,
                subjects: vec![],
                sensitivity: None,
                payload: serde_json::json!({"index": index}),
                causation_id: None,
                correlation_id: None,
            },
            "client_test",
            &format!("boundary_event_{index}"),
        )
        .unwrap();
        index += 1;
    }
}

/// Journal maintenance in a session with more terminals than a stored state may list:
/// `limit` is the limit of this thread's captures (`None`: the real one).
fn maintenance_seals_past_the_terminal_limit(workspaces: usize, limit: Option<usize>, said: &str) {
    let root = temp_root(&format!("seal-{workspaces}"));
    let mux = open_persistent_test_mux("checkpoint-boundary-seal", &root);
    mux.stop_journal_maintenance();
    let mux = without_crosscheck(|| session_in(mux, workspaces));
    fill_journal(&mux, CHECKPOINT_RECORDS + 64);
    let deadline = Instant::now() + Duration::from_secs(30);
    while mux.output_cleanup_pending() {
        assert!(Instant::now() < deadline, "the registry's output cleanup did not end");
        std::thread::yield_now();
    }

    set_max_checkpoint_terminals_for_test(limit);
    // What each tick asked for before, and was refused: a checkpoint with the session's state.
    let refused = mux
        .create_journal_checkpoint("client_test", "stored_state_over_the_limit")
        .err()
        .map(|error| format!("{error:#}"))
        .unwrap_or_default();
    assert!(refused.contains(said), "a stored state over the limit said: {refused:?}");
    assert!(mux.journal_checkpoints().unwrap().is_empty(), "setup: no checkpoint yet");
    let head = mux.session_journal_head().unwrap();
    let live_before = count(&mux, "SELECT COUNT(*) FROM session_journal WHERE sequence > ?1", 0);
    assert!(live_before >= CHECKPOINT_RECORDS, "setup: {live_before} live journal rows");

    // Ticks until the journal is sealed through the checkpoint maintenance wrote. One tick
    // seals up to 8 batches of 1,024 records, so a tick for each 1,024 live rows is eight
    // times what it needs: the bound is the same count in a session of any size.
    let most_ticks = live_before / 1_024 + 8;
    let mut ticks = 0_u64;
    let boundary = loop {
        mux.run_journal_maintenance_tick_for_test();
        ticks += 1;
        let sealed = mux.workspace_registry.lock().unwrap().journal_segments_end().unwrap();
        let written = mux.journal_checkpoints().unwrap().into_iter().next();
        if let Some(boundary) = written.filter(|row| sealed >= row.source_sequence) {
            break boundary;
        }
        assert!(
            ticks < most_ticks,
            "journal maintenance did not seal through its checkpoint in {ticks} ticks \
             ({live_before} live journal rows)"
        );
    };
    set_max_checkpoint_terminals_for_test(None);

    assert_eq!(boundary.reducer_version, JOURNAL_BOUNDARY_VERSION);
    assert!(boundary.source_sequence >= head, "the boundary is the head the tick found");
    let (_, state_bytes) = stored_row(&mux, &boundary.checkpoint_id);
    assert_eq!(state_bytes, BOUNDARY_STATE_BYTES);
    let sealed = mux.workspace_registry.lock().unwrap().journal_segments_end().unwrap();
    assert_eq!(sealed, boundary.source_sequence, "sealed through the boundary");
    let live_sealed =
        count(&mux, "SELECT COUNT(*) FROM session_journal WHERE sequence <= ?1", sealed);
    let live_after = count(&mux, "SELECT COUNT(*) FROM session_journal WHERE sequence > ?1", 0);
    eprintln!(
        "CHECKPOINT-BOUNDARY-SEAL {workspaces} terminals (limit {limit:?}): boundary at {}, \
         sealed through {sealed} in {ticks} ticks, live journal rows {live_before} -> \
         {live_after}, state {state_bytes} bytes",
        boundary.source_sequence
    );
    assert_eq!(live_sealed, 0, "live journal rows at or before the sealed boundary");
    // What stays live is what was written after the boundary: its own record and one for each
    // seal.
    let head_after = mux.session_journal_head().unwrap();
    assert_eq!(live_after, head_after - sealed, "live journal rows after the boundary");
    assert!(live_after * 8 < live_before, "{live_after} live journal rows stayed of {live_before}");
    // The sealed records still read in order from the start.
    let first = mux.session_journal_after(0, 4).unwrap().records;
    assert_eq!(first.first().map(|record| record.sequence), Some(1));

    stop_test_daemon(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn journal_maintenance_seals_and_trims_a_session_over_the_terminal_limit() {
    maintenance_seals_past_the_terminal_limit(
        60,
        Some(3),
        "checkpoint contains more than 3 terminals",
    );
}

#[test]
#[ignore = "slow: builds a session of 9,000 workspaces; run by name with --ignored"]
fn journal_maintenance_seals_and_trims_a_session_of_9000_terminals() {
    maintenance_seals_past_the_terminal_limit(
        9_000,
        None,
        "checkpoint contains more than 4096 terminals",
    );
}

/// The one place the build from before boundary rows reads a checkpoint's version: its
/// reducer's check, word for word (`journal_checkpoint.rs`, `RestoreReducer::new`, before this
/// change). Its list, seal, prune and start read no version and no state: they are the
/// statements this build runs.
fn the_previous_build_opens(checkpoint: &crate::JournalCheckpoint) -> anyhow::Result<()> {
    anyhow::ensure!(
        checkpoint.reducer_version == 1,
        "unsupported checkpoint reducer version {}",
        checkpoint.reducer_version
    );
    RestoreReducer::new(checkpoint).map(|_| ())
}

fn latest_row(mux: &Mux) -> crate::JournalCheckpoint {
    mux.workspace_registry.lock().unwrap().journal_checkpoint("latest").unwrap().unwrap()
}

/// Mixed pair, the older build on this build's registry.
#[test]
fn the_previous_build_lists_seals_prunes_and_starts_on_boundary_rows() {
    let root = temp_root("previous-build");
    let session_name = "checkpoint-boundary-previous";
    let mux = open_persistent_test_mux(session_name, &root);
    mux.stop_journal_maintenance();
    // This build: more boundary rows than a registry keeps.
    let rows = crate::workspace_registry::JOURNAL_CHECKPOINTS_KEPT + 4;
    let mut newest = 0;
    for round in 0..rows {
        mux.create_empty_workspace(Some(format!("round-{round}")), None, None).unwrap();
        let commit =
            mux.create_journal_boundary("journal-maintenance", &format!("auto_{round}")).unwrap();
        assert_eq!(commit.checkpoint.reducer_version, JOURNAL_BOUNDARY_VERSION);
        newest = commit.checkpoint.source_sequence;
    }

    // The older build. List: every row, with its version as a number.
    let listed = mux.journal_checkpoints().unwrap();
    assert_eq!(listed.first().map(|row| row.source_sequence), Some(newest));
    assert!(listed.iter().all(|row| row.reducer_version == JOURNAL_BOUNDARY_VERSION));
    // Seal through the newest boundary.
    let mut sealed = 0;
    for batch in 0..8 {
        sealed = mux
            .seal_journal_segments(newest, "journal-maintenance", &format!("seal_{batch}"))
            .unwrap()
            .through_sequence;
        if sealed == newest {
            break;
        }
    }
    assert_eq!(sealed, newest, "the seal reaches a boundary row's sequence");
    // Prune: the sealed rows past the newest it keeps go.
    let pruned = mux.workspace_registry.lock().unwrap().prune_journal_checkpoints().unwrap();
    assert_eq!(pruned, 4, "of {rows} sealed boundary rows");
    // Start: the registry opens again with the rows in it.
    stop_test_daemon(mux);
    let mux = open_persistent_test_mux(session_name, &root);
    mux.stop_journal_maintenance();
    let kept = mux.journal_checkpoints().unwrap();
    assert_eq!(kept.len(), crate::workspace_registry::JOURNAL_CHECKPOINTS_KEPT);
    // Its restore preview of the latest row is the one thing refused.
    let refused = the_previous_build_opens(&latest_row(&mux)).unwrap_err().to_string();
    assert_eq!(refused, "unsupported checkpoint reducer version 2");

    // Its own next checkpoint stores a state (the checkpoint a client still gets from this
    // build), and its preview is back.
    mux.create_empty_workspace(Some("after-downgrade".into()), None, None).unwrap();
    let own = mux.create_journal_checkpoint("journal-maintenance", "auto_own").unwrap().checkpoint;
    assert_eq!(own.reducer_version, JOURNAL_REDUCER_VERSION);
    assert_eq!(latest_row(&mux).checkpoint_id, own.checkpoint_id);
    the_previous_build_opens(&latest_row(&mux)).unwrap();
    let preview = mux.journal_restore_preview("latest").unwrap();
    assert_eq!(preview["checkpoint_id"], own.checkpoint_id.as_str());
    assert_eq!(preview["reducer_version"], JOURNAL_REDUCER_VERSION);

    stop_test_daemon(mux);
    std::fs::remove_dir_all(root).unwrap();
}

fn workspace_ids(snapshot: &Value) -> BTreeSet<String> {
    snapshot["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .map(|workspace| workspace["id"].as_str().unwrap().to_string())
        .collect()
}

/// Mixed pair, this build on a registry with a row of each version. A stored state is previewed
/// from its row as before, with no snapshot built. A boundary row's state is built when asked,
/// and its preview ends at the head in the session as it is.
#[test]
fn this_build_previews_a_stored_state_and_a_boundary_row() {
    let mux = without_crosscheck(|| session(4));
    mux.stop_journal_maintenance();
    let stored = mux.create_journal_checkpoint("client_test", "stored_1").unwrap().checkpoint;
    assert_eq!(stored.reducer_version, JOURNAL_REDUCER_VERSION);

    // A version 1 row, right after it was written: read from the row, to the session as it is.
    let before = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let (built, from_stored) =
        snapshot_built(|| mux.journal_restore_preview(&stored.checkpoint_id));
    let from_stored = from_stored.unwrap();
    assert!(!built, "a stored state's preview builds no snapshot");
    assert_eq!(from_stored["reducer_version"], JOURNAL_REDUCER_VERSION);
    assert_eq!(from_stored["checkpoint_source_sequence"], stored.source_sequence.to_string());
    assert_eq!(from_stored["head_sequence"], mux.session_journal_head().unwrap().to_string());
    assert_eq!(
        from_stored["fully_reducible"], true,
        "{}",
        from_stored["unsupported_required_records"]
    );
    assert_eq!(workspace_ids(&from_stored["state"]["session_snapshot"]), workspace_ids(&before));

    // The session goes on: a workspace, a boundary row, another workspace.
    mux.create_empty_workspace(Some("after the stored state".into()), None, None).unwrap();
    let boundary =
        mux.create_journal_boundary("journal-maintenance", "boundary_1").unwrap().checkpoint;
    mux.create_empty_workspace(Some("after the boundary".into()), None, None).unwrap();
    assert!(boundary.source_sequence > stored.source_sequence);
    let live = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let head = mux.session_journal_head().unwrap().to_string();
    assert_eq!(
        workspace_ids(&live).len(),
        workspace_ids(&before).len() + 2,
        "setup: two workspaces more"
    );

    let (built, from_boundary) = snapshot_built(|| mux.journal_restore_preview("latest"));
    let from_boundary = from_boundary.unwrap();
    assert!(built, "a boundary row's preview builds the session's state when asked");
    assert_eq!(from_boundary["checkpoint_id"], boundary.checkpoint_id.as_str());
    assert_eq!(from_boundary["reducer_version"], JOURNAL_BOUNDARY_VERSION);
    assert_eq!(from_boundary["checkpoint_source_sequence"], boundary.source_sequence.to_string());
    assert_eq!(from_boundary["head_sequence"], head.as_str());
    assert_eq!(
        from_boundary["fully_reducible"], true,
        "{}",
        from_boundary["unsupported_required_records"]
    );
    assert_eq!(workspace_ids(&from_boundary["state"]["session_snapshot"]), workspace_ids(&live));

    // The version 1 row is still previewed from its row at the later head. What its reducer
    // makes of the records since is this build's behaviour before boundary rows too; it is
    // printed, not asserted.
    let (built, later) = snapshot_built(|| mux.journal_restore_preview(&stored.checkpoint_id));
    let later = later.unwrap();
    assert!(!built, "a stored state's preview builds no snapshot");
    assert_eq!(later["reducer_version"], JOURNAL_REDUCER_VERSION);
    assert_eq!(later["checkpoint_id"], stored.checkpoint_id.as_str());
    assert_eq!(later["head_sequence"], head.as_str());
    eprintln!(
        "CHECKPOINT-BOUNDARY-PREVIEW two workspaces after the stored state: its preview is \
         fully_reducible {} with {} unsupported records; the boundary row's is fully_reducible \
         {} with {}",
        later["fully_reducible"],
        later["unsupported_required_record_count"],
        from_boundary["fully_reducible"],
        from_boundary["unsupported_required_record_count"]
    );
}

/// A boundary row's preview in a session past the terminal limit is refused with the reason,
/// typed so the client reads it (`server/tests/restore_preview_refusal.rs`).
#[test]
fn a_boundary_rows_preview_past_the_terminal_limit_says_so() {
    let mux = without_crosscheck(|| session(12));
    mux.stop_journal_maintenance();
    set_max_checkpoint_terminals_for_test(Some(3));
    mux.create_journal_boundary("journal-maintenance", "boundary_over").unwrap();
    let (built, refused) = snapshot_built(|| mux.journal_restore_preview("latest"));
    set_max_checkpoint_terminals_for_test(None);
    let refused = refused.expect_err("twelve terminals with a limit of three");
    assert!(refused.downcast_ref::<RestorePreviewRefused>().is_some(), "typed: {refused:#}");
    let text = refused.to_string();
    assert!(
        text.contains("the session's state could not be built for this preview")
            && text.contains("checkpoint contains more than 3 terminals"),
        "{text}"
    );
    assert!(!built, "the refusal built no snapshot");
}
