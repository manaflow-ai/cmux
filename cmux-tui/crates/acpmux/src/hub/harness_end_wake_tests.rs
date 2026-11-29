use super::*;

fn end(ok: bool, code: Option<i64>, tail: Option<&str>) -> HarnessEnd {
    HarnessEnd {
        id: "s/1004".into(),
        task: "1004".into(),
        command: "cmux-ci wait job1".into(),
        exit_code: code,
        ok,
        tail: tail.map(str::to_owned),
        subagent: None,
    }
}

/// The notice names the command and its exit, and carries the last lines of its output.
#[test]
fn a_terminals_end_notice_carries_its_outcome_and_last_lines() {
    let many: String = (1..=30).map(|n| format!("line {n}\n")).collect();
    let e = end(false, Some(1), Some(&many));
    let notice = end_notice(&e);
    assert_eq!(notice["severity"], "warn");
    assert_eq!(notice["title"], "Background command finished: cmux-ci wait job1 (exit 1)");
    let body = notice_body(&e);
    assert!(body.contains("Last 20 lines"), "{body}");
    assert!(body.contains("line 30") && body.contains("line 11"), "{body}");
    assert!(!body.contains("line 10\n"), "{body}");
    let ok = end(true, Some(0), None);
    assert_eq!(end_notice(&ok)["severity"], "info");
    assert!(notice_body(&ok).contains("It printed nothing."));
}

/// A wait that went well, in an idle chat, waits only the inbox's burst window (so ends that
/// come together wake it once, as soon as the harness run in a terminal would wake), carrying
/// its output; the same end again adds nothing.
#[tokio::test]
async fn a_terminal_end_that_went_well_waits_briefly_in_an_idle_chats_inbox() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "cx-wait", "name": "cx-wait",
        "harness": "codex", "cwd": "/tmp", "status": "idle", "turnCount": 2,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve("cx-wait").unwrap();
    let ok = end(true, Some(0), Some("job1: passed\n"));
    hub.harness_end_to_chat(&session, ok.clone()).await;
    hub.harness_end_to_chat(&session, ok).await;
    let inbox = session.inbox();
    assert_eq!(inbox.items.len(), 1, "once");
    let item = &inbox.items[0];
    assert_eq!(item.prompt_id, "bg-done-codex-1004");
    assert_eq!(item.within, Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
    assert!(item.text.contains("job1: passed") && item.text.contains("exit 0"), "{}", item.text);
    assert!(inbox.timer.is_some(), "its wake is timed");
}
