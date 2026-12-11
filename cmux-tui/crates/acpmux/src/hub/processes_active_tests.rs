//! The active-process set tracks logged replay and live transitions without scanning
//! historical finished work. It preserves the event order when a host ends.
use super::*;

fn process(index: usize, state: ProcessState) -> Process {
    serde_json::from_value(json!({
        "id": format!("session/task-{index}"),
        "sessionId": "session",
        "toolCallId": format!("tool-{index}"),
        "taskId": format!("task-{index}"),
        "harness": "claude",
        "command": "true",
        "cwd": "/tmp",
        "startedAt": 100,
        "state": state,
        "origin": "background",
    }))
    .unwrap()
}

#[test]
fn the_live_set_follows_replay_updates_and_preserves_lost_notification_order() {
    let mut table = ProcessTable::default();
    for index in 0..3_000 {
        table.upsert(process(index, ProcessState::Exited));
    }
    assert_eq!(table.processes.len(), 3_000);
    assert!(table.running.is_empty());

    // Late replay of an existing process turns it on, then off, without an extra row.
    for index in [2_999, 17, 1_500] {
        table.upsert(process(index, ProcessState::Running));
    }
    assert_eq!(table.running.len(), 3);
    table.upsert(process(17, ProcessState::Exited));
    assert_eq!(table.running.len(), 2);
    table.upsert(process(17, ProcessState::Running));
    assert_eq!(table.running.len(), 3);

    // A host exit logs active tasks in their original append order, even when
    // status updates arrived in a different order.
    let lost = table.lose_running(200, HARNESS_EXIT, true);
    let ids: Vec<_> = lost.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, ["session/task-17", "session/task-1500", "session/task-2999"]);
    assert!(lost.iter().all(|p| {
        p.state == ProcessState::Lost
            && p.ended_at == Some(200)
            && p.reason.as_deref() == Some(HARNESS_EXIT)
            && p.logged
    }));
    assert_eq!(table.processes.len(), 3_000);
    assert!(table.running.is_empty());
    assert!(table.lose_running(201, HARNESS_EXIT, true).is_empty());
}

#[test]
fn a_restored_running_task_is_removed_from_the_live_set_when_completed() {
    let mut table = ProcessTable::default();
    table.upsert(process(0, ProcessState::Running));
    assert_eq!(table.running.len(), 1);
    table.upsert(process(0, ProcessState::Failed));
    assert!(table.running.is_empty());
    table.upsert(process(1, ProcessState::Running));
    assert_eq!(table.running.len(), 1);
    table.upsert(process(1, ProcessState::Killed));
    assert!(table.running.is_empty());
    assert_eq!(table.processes.len(), 2);
}

/// Leo, 2026-11-30: "timings all got messed up": the tray showed shells running 86h and 114h. A
/// new host for the chat means its old harness and the shells it ran are gone: the live table ends
/// them as a read of the log does (`Folded::Harness`), rather than counting them up until the
/// daemon next reads the log.
#[tokio::test]
async fn a_new_host_ends_the_old_hosts_running_shells_live_as_the_log_reads_it() {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    let shell = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg", "taskId": "bg", "state": "running", "command": "until grep -q done log; do sleep 5; done"}}});
    let rec = hub.append(&session, "in", "background_task_update", shell);
    hub.note_process(&session, &rec, None);
    assert_eq!(hub.running_processes(&session), 1);

    hub.append_host_started(&session, json!({"incarnation": "next"}));
    assert_eq!(hub.running_processes(&session), 0, "the old host's shell ended with it");
    {
        let table = hub.process_table(&session);
        let shell = table.processes.iter().find(|p| p.tool_call_id == "bg").unwrap();
        assert_eq!(shell.state, ProcessState::Lost);
        assert_eq!(shell.reason.as_deref(), Some(HARNESS_EXIT));
        assert!(shell.ended_at.is_some(), "its time stops at the host's start");
    }
    hub.shutdown_all().await;
}
