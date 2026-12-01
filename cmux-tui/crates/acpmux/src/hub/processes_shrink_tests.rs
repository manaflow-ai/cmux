//! A shrunk table (`ProcessTable::shrink`) answers what it says it answers as the whole history
//! does, and says no to the rest. Leo, 2026-11-19: "we need to be able to have infinite chats,
//! infinitely long chats" (cmux#51494: the table held every process ever run, 32 MB of a 4 GB
//! chat's 36 MB checkpoint).
use super::*;

fn row(index: usize, end: Option<u64>) -> Process {
    let mut process: Process = serde_json::from_value(json!({
        "id": format!("session/task-{index}"),
        "sessionId": "session",
        "toolCallId": format!("call-{index}"),
        "taskId": format!("task-{index}"),
        "harness": "claude",
        "command": format!("step {index}"),
        "cwd": "/tmp",
        "startedAt": index,
        "state": "exited",
        "origin": "background"
    }))
    .unwrap();
    match end {
        // Ends out of start order, with ties, as shells end.
        Some(end) => process.ended_at = Some(end),
        None => process.state = ProcessState::Running,
    }
    process
}

fn table(rows: usize) -> ProcessTable {
    let mut table = ProcessTable { loaded: true, ..ProcessTable::default() };
    for index in 0..rows {
        let end = (index % 997 != 3).then_some(10_000 + ((index * 7919) % 20_000) as u64 / 2);
        table.upsert(row(index, end));
    }
    table
}

fn recent(table: &ProcessTable, n: usize, since: Option<u64>) -> Value {
    let (rows, older, cutoff) = table.recent_snapshot(n, since);
    recent_values(rows, older, cutoff, n, PROCESS_PAGE_BUDGET, |_| 0).unwrap()
}

#[test]
fn a_shrunk_table_holds_its_running_rows_and_the_last_to_end() {
    let mut partial = table(10_000);
    partial.shrink(true);
    let running = partial.processes.iter().filter(|p| p.state == ProcessState::Running).count();
    assert_eq!(running, 11);
    assert!(partial.processes.len() - running >= HELD_ENDED);
    assert!(partial.processes.len() - running < HELD_ENDED + 8, "ties only");
    assert_eq!(partial.dropped.count + partial.processes.len(), 10_000);
    // Shrinks again only past the bound, not at every end.
    let held = partial.processes.len();
    partial.upsert(row(10_000, Some(99_999)));
    partial.shrink(false);
    assert_eq!(partial.processes.len(), held + 1);
}

#[test]
fn a_shrunk_table_answers_recent_as_the_whole_one_or_says_it_cannot() {
    let whole = table(10_000);
    let mut partial = table(10_000);
    partial.shrink(true);
    let mut answered = 0;
    for n in [0, 1, 10, 100, 500, HELD_ENDED, HELD_ENDED + 1, 5_000, 100_000] {
        for since in [None, Some(0), Some(14_000), Some(19_990), Some(u64::MAX)] {
            if partial.answers_recent(n, since) {
                answered += 1;
                assert_eq!(recent(&partial, n, since), recent(&whole, n, since), "{n} {since:?}");
            }
        }
    }
    assert!(answered >= 12, "the page's own reads are answered: {answered}");
    assert!(!partial.answers_recent(5_000, None));
}

#[test]
fn a_shrunk_table_answers_calls_it_holds_and_names_the_dropped_ones() {
    let whole = table(10_000);
    let mut partial = table(10_000);
    partial.shrink(true);
    let held: Vec<String> =
        partial.processes.iter().take(50).map(|p| p.tool_call_id.clone()).collect();
    assert!(partial.answers_calls(&held));
    let calls = |t: &ProcessTable, c: &[String]| {
        call_values(t.call_snapshot(c), PROCESS_PAGE_BUDGET, |_| 0)
    };
    assert_eq!(calls(&partial, &held), calls(&whole, &held));
    let gone =
        whole.processes.iter().find(|p| partial.find_tool(&p.tool_call_id).is_none()).unwrap();
    assert!(!partial.answers_calls(std::slice::from_ref(&gone.tool_call_id)));
    assert!(partial.id_needs_history(&gone.id));
    assert!(!partial.id_needs_history(&held_id(&partial)));
    assert!(partial.upsert_needs_history(gone));
    assert!(!partial.upsert_needs_history(&row(20_000, None)));
}

fn held_id(table: &ProcessTable) -> String {
    table.processes[0].id.clone()
}

#[test]
fn a_shrunk_table_saved_and_restored_keeps_what_it_dropped() {
    let mut partial = table(10_000);
    partial.shrink(true);
    let (count, before) = (partial.dropped.count, partial.dropped.before);
    let rows = partial.processes.len();
    let restored = ProcessTable::restored(partial.into_saved());
    assert_eq!((restored.dropped.count, restored.dropped.before), (count, before));
    assert_eq!(restored.processes.len(), rows);
    assert!(
        !restored.answers_calls(&["call-0".to_owned()]) || restored.find_tool("call-0").is_some()
    );
    // An older checkpoint, with no `dropped`, reads as a whole table.
    let old: SavedProcesses = serde_json::from_value(json!({"through": 3, "rows": []})).unwrap();
    assert!(ProcessTable::restored(old).dropped.is_empty());
}

#[test]
fn a_table_held_whole_is_not_shrunk_again() {
    let mut whole = table(10_000);
    whole.held_whole = true;
    whole.shrink(true);
    assert_eq!(whole.processes.len(), 10_000);
}

#[test]
fn a_shrunk_table_keeps_no_room_for_the_rows_it_dropped() {
    let mut partial = table(100_000);
    let grown = partial.by_id.capacity();
    partial.shrink(true);
    let held = partial.processes.len();
    assert!(held < 2 * HELD_ENDED, "{held}");
    // A cleared map keeps its room: every row the history ever held (4 MB at 1 GB).
    assert!(partial.by_id.capacity() < 4 * held, "{} of {grown}", partial.by_id.capacity());
    assert!(partial.by_tool.capacity() < 4 * held);
}

/// A chat whose log holds `shells` background shells, each started then ended, with a harness
/// exit between some: the records `fold_processes` folds.
async fn logged_chat(shells: usize) -> (Arc<Hub>, Arc<Session>) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    let update = |id: usize, state: &str| {
        json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {
            "sessionUpdate": "background_task_update", "toolCallId": format!("call-{id}"),
            "taskId": format!("task-{id}"), "state": state, "command": format!("step {id}")}}})
    };
    for id in 0..shells {
        hub.append(&session, "in", "background_task_update", update(id, "running"));
        if id % 7 != 3 {
            hub.append(&session, "in", "background_task_update", update(id, "completed"));
        }
        if id % 50 == 49 {
            hub.append(&session, "mux", "exited", json!({"code": 0}));
        }
        hub.append(&session, "in", "agent_message_chunk", json!({"text": "between"}));
    }
    (hub, session)
}

#[tokio::test]
async fn a_fold_read_a_window_at_a_time_is_the_fold_read_whole() {
    let (hub, session) = logged_chat(300).await;
    let fold = |after: u64, before: u64, window: u64| {
        let mut table = ProcessTable { loaded: true, ..ProcessTable::default() };
        assert!(hub.fold_processes_by(&session, &mut table, after, before, window, As::Whole));
        table.into_saved()
    };
    let whole = fold(0, u64::MAX, u64::MAX);
    assert!(whole.rows.len() >= 300, "{}", whole.rows.len());
    for window in [1, 2, 3, 17, 64, 1000] {
        assert_eq!(fold(0, u64::MAX, window), whole, "window {window}");
    }
    // A bounded read, from part way, as a checkpoint's catch-up reads.
    for (after, before) in [(0, 40), (11, 400), (200, 201), (350, u64::MAX)] {
        assert_eq!(fold(after, before, 5), fold(after, before, u64::MAX), "{after} {before}");
    }
    hub.shutdown_all().await;
}

/// A fold read more than one window at a time gives the pages it freed back once, after the
/// last window; one read in a single window frees too little to walk the free lists for.
#[tokio::test(flavor = "current_thread")]
async fn a_fold_of_many_windows_returns_its_freed_pages_once() {
    let (hub, session) = logged_chat(300).await;
    let fold = |window: u64| {
        let mut table = ProcessTable { loaded: true, ..ProcessTable::default() };
        let before = crate::heap_return::returns_on_this_thread();
        assert!(hub.fold_processes_by(&session, &mut table, 0, u64::MAX, window, As::Whole));
        crate::heap_return::returns_on_this_thread() - before
    };
    assert_eq!(fold(u64::MAX), 0, "one window");
    assert_eq!(fold(17), 1, "many windows");
    hub.shutdown_all().await;
}

/// A fold of the log shrunk as it reads ([`As::Shrunk`]) holds no more ended rows than the live
/// table does, and once shrunk is the whole fold shrunk: the same rows, the same dropped ones.
/// Leo, 2026-11-19: "we need to be able to have infinite chats, infinitely long chats, that sort
/// of thing on, you know, current day hardware" (a 1 GB chat's two folds at once held every
/// process it ran: its daemon's peak).
#[tokio::test]
async fn a_fold_shrunk_as_it_reads_is_the_whole_fold_shrunk() {
    let (hub, session) = logged_chat(3 * SHRINK_AT).await;
    let fold = |held: As| {
        let mut table = ProcessTable { loaded: true, ..ProcessTable::default() };
        assert!(hub.fold_processes_by(&session, &mut table, 0, u64::MAX, 97, held));
        table
    };
    let whole = fold(As::Whole);
    assert!(whole.processes.len() >= 3 * SHRINK_AT, "{}", whole.processes.len());
    let mut shrunk = fold(As::Shrunk);
    let live = shrunk.running.len() + shrunk.daemon_running.len();
    assert!(shrunk.processes.len() - live <= SHRINK_AT, "{}", shrunk.processes.len());
    let mut whole = whole;
    whole.shrink(true);
    shrunk.shrink(true);
    let (whole, shrunk) = (whole.into_saved(), shrunk.into_saved());
    assert_eq!(shrunk.rows, whole.rows);
    assert_eq!(shrunk.dropped.count, whole.dropped.count);
    hub.shutdown_all().await;
}

/// A table shrunk after each row, as the live one is, never grows its rows' Vec past
/// `SHRINK_AT` slots plus its running rows: one push past it doubled the Vec to `2 * SHRINK_AT`
/// just before the shrink cut it back, the 1 GB chat's 1.87 MB peak.
#[test]
fn shrinking_after_each_row_never_doubles_past_shrink_at() {
    let mut table = ProcessTable { loaded: true, ..ProcessTable::default() };
    let mut most = 0;
    for index in 0..(5 * SHRINK_AT) {
        table.upsert(row(index, Some(index as u64)));
        table.shrink(false);
        most = most.max(table.processes.capacity());
    }
    assert!(!table.dropped.is_empty(), "it shrank");
    assert!(most <= SHRINK_AT, "{most} slots");
}
