use super::*;

fn chunk(id: &str, text: &str) -> Value {
    json!({"sessionUpdate": "agent_message_chunk", "messageId": id,
           "content": {"type": "text", "text": text}})
}

#[test]
fn quiet_is_one_short_line_with_no_question_or_link() {
    assert!(is_quiet("Nothing new for you yet."));
    assert!(is_quiet("  Still waiting on CI.\n"));
    assert!(is_quiet(""));
    assert!(!is_quiet("Should I merge #12?"));
    assert!(!is_quiet("Merged: https://github.com/o/r/pull/1"));
    assert!(!is_quiet("Line one.\nLine two."));
    assert!(!is_quiet(&"a".repeat(SHORT_LINE + 1)));
}

#[test]
fn a_task_notification_turn_is_bracketed_and_quiet() {
    let mut b = BackgroundTurns::default();
    assert!(b.on_line("claude.system.task_notification", &json!({}), false, 1).is_empty());
    assert!(b.on_line("claude.system.init", &json!({}), false, 2).is_empty());
    let started = b.on_update(&chunk("m1", "Nothing new "), false, 0);
    // A notification of a task this daemon never heard start: a result, acpmux cannot say more.
    assert_eq!(
        started,
        Some(json!({"state": "started", "id": "bg-2", "trigger": "task_notification",
                    "cause": {"kind": "unknown", "status": "completed", "weight": "result"}}))
    );
    assert_eq!(b.on_update(&chunk("m1", "for you yet."), false, 0), None);
    assert!(b.owns_message("m1"));
    let ended = b.on_line("claude.result.success", &json!({}), false, 5);
    assert_eq!(
        ended,
        [json!({"state": "ended", "id": "bg-2", "trigger": "task_notification",
                "quiet": true, "reason": "result", "failed": false})]
    );
    // The next one, with nothing before it, is the system's; a long reply is not quiet.
    b.on_line("claude.system.init", &json!({}), false, 6);
    b.on_update(&chunk("m2", "Merged #1.\nThe nightly is green."), false, 0);
    let ended = b.on_line("claude.result.success", &json!({}), false, 9);
    assert_eq!(ended[0]["trigger"], "system");
    assert_eq!(ended[0]["quiet"], false);
}

/// Codex (codex-acp) runs turns acpmux never prompted too: the next turn toward an active goal
/// (`_session/goal`). It sends no Claude `result`; its thread going idle
/// (`_meta.codex.threadStatus.type: "idle"`) ends the turn, so the bracket closes there
/// (measured on codex-acp 1.10.0: the goal's turn stayed "started" forever).
#[test]
fn a_codex_turn_ends_when_its_thread_goes_idle() {
    let mut b = BackgroundTurns::default();
    let status = |t: &str| {
        json!({"sessionUpdate": "session_info_update",
               "_meta": {"codex": {"threadStatus": {"type": t}}}})
    };
    assert_eq!(b.on_update(&status("active"), false, 3), None);
    let started = b.on_update(&chunk("m1", "REPORTED work-done"), false, 4);
    assert_eq!(started, Some(json!({"state": "started", "id": "bg-4", "trigger": "system"})));
    let ended = b.on_update(&status("idle"), false, 9).unwrap();
    assert_eq!(
        ended,
        json!({"state": "ended", "id": "bg-4", "trigger": "system",
               "quiet": true, "reason": "result"})
    );
    assert!(!recovers(&ended), "idle does not distinguish success from failure or cancellation");
    // Idle with none running, or while acpmux's own turn runs, ends nothing.
    assert_eq!(b.on_update(&status("idle"), false, 10), None);
    b.on_update(&chunk("m2", "more"), false, 11);
    assert_eq!(b.on_update(&status("idle"), true, 12), None);
}

#[test]
fn a_task_notification_turn_names_its_cause() {
    let mut b = BackgroundTurns::default();
    let task = json!({"task_id": "t1", "subagent_type": "general-purpose"});
    // Started during the person's turn: still heard.
    b.on_line("claude.system.task_started", &task, true, 1);
    let note = json!({"task_id": "t1", "tool_use_id": "toolu_1", "status": "completed",
                      "summary": "The agent is waiting on its own background work."});
    b.on_line("claude.system.task_notification", &note, false, 2);
    b.on_line("claude.system.init", &json!({}), false, 3);
    let started = b.on_update(&chunk("m1", "."), false, 0).unwrap();
    assert_eq!(
        started["cause"],
        json!({"kind": "subagent", "status": "interim", "weight": "silent",
               "origin": "toolu_1", "summary": "The agent is waiting on its own background work."})
    );
    b.on_line("claude.result.success", &json!({}), false, 5);
    // A notification the person's turn consumed is no later turn's cause.
    b.on_line("claude.system.task_notification", &note, true, 6);
    b.on_line("claude.system.init", &json!({}), false, 7);
    assert!(b.on_update(&chunk("m2", "Hi"), false, 0).unwrap().get("cause").is_none());
}

#[test]
fn a_scheduled_wakeup_is_named() {
    let mut b = BackgroundTurns::default();
    b.on_line("claude.command_lifecycle", &json!({"state": "started"}), false, 1);
    b.on_line("claude.system.init", &json!({}), false, 2);
    let started = b.on_update(&json!({"sessionUpdate": "tool_call"}), false, 0).unwrap();
    assert_eq!(started["trigger"], "scheduled");
}

#[test]
fn a_turn_acpmux_started_is_never_a_background_one() {
    let mut b = BackgroundTurns::default();
    b.on_line("claude.system.task_notification", &json!({}), true, 1);
    assert!(b.on_line("claude.system.init", &json!({}), true, 2).is_empty());
    assert_eq!(b.on_update(&chunk("m1", "Done."), true, 0), None);
    assert!(!b.owns_message("m1"));
    assert!(b.on_line("claude.result.success", &json!({}), true, 4).is_empty());
}

#[test]
fn an_init_with_no_work_after_it_is_no_turn() {
    // Claude Code's system/init at its start, before any prompt.
    let mut b = BackgroundTurns::default();
    b.on_line("claude.system.init", &json!({}), false, 1);
    assert_eq!(b.end("prompt"), None);
    assert_eq!(b.on_update(&chunk("m1", "Hi"), true, 0), None);
    assert!(b.on_line("claude.result.success", &json!({}), true, 3).is_empty());
}

#[test]
fn work_with_no_turn_after_a_restart_is_a_background_turn() {
    // The daemon restarted mid-turn: no system/init, but the model works with no acpmux turn.
    let mut b = BackgroundTurns::default();
    let started = b.on_update(&chunk("m1", "Still waiting."), false, 7).unwrap();
    assert_eq!(started["trigger"], "system");
    assert_eq!(started["id"], "bg-7");
    assert!(b.owns_message("m1"));
    let ended = b.on_line("claude.result.success", &json!({}), false, 9);
    assert_eq!(ended[0]["quiet"], true);
}

#[test]
fn a_reply_past_the_kept_text_is_never_quiet() {
    let mut b = BackgroundTurns::default();
    b.on_update(&chunk("m1", &"\u{1F600}".repeat(SHORT_LINE)), false, 1).unwrap();
    b.on_update(&chunk("m1", "Done"), false, 0);
    let ended = b.on_line("claude.result.success", &json!({}), false, 3);
    assert_eq!(ended[0]["quiet"], false);
}

#[test]
fn a_turn_that_changed_a_file_is_never_quiet() {
    let call = |kind: &str| json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "kind": kind, "title": "Edit"});
    // A finished review woke the agent: it read, edited and replied in one short line.
    let mut b = BackgroundTurns::default();
    b.on_line("claude.system.task_notification", &json!({}), false, 1);
    b.on_line("claude.system.init", &json!({}), false, 2);
    b.on_update(&call("read"), false, 3).unwrap();
    b.on_update(&call("edit"), false, 0);
    b.on_update(&chunk("m1", "The fix is committed locally."), false, 0);
    let ended = b.on_line("claude.result.success", &json!({}), false, 5);
    assert_eq!(ended[0]["quiet"], false);
    // A turn whose calls only read or ran stays quiet on a short reply.
    b.on_line("claude.system.init", &json!({}), false, 6);
    b.on_update(&call("execute"), false, 7).unwrap();
    b.on_update(&chunk("m2", "Still waiting on CI."), false, 0);
    let ended = b.on_line("claude.result.success", &json!({}), false, 9);
    assert_eq!(ended[0]["quiet"], true);
    // The kind can come on the call's update; a delete or a move changes files too.
    for kind in ["delete", "move"] {
        b.on_line("claude.system.init", &json!({}), false, 10);
        b.on_update(&chunk("m3", "Done."), false, 11).unwrap();
        b.on_update(
            &json!({"sessionUpdate": "tool_call_update", "toolCallId": "t2", "kind": kind}),
            false,
            0,
        );
        let ended = b.on_line("claude.result.success", &json!({}), false, 12);
        assert_eq!(ended[0]["quiet"], false, "{kind}");
    }
}

#[test]
fn a_prompt_ends_the_running_one() {
    let mut b = BackgroundTurns::default();
    b.on_line("claude.system.init", &json!({}), false, 1);
    b.on_update(&chunk("m1", "Looking"), false, 0).unwrap();
    let ended = b.end("prompt").unwrap();
    assert_eq!(ended["reason"], "prompt");
    // Its result, now the prompt's turn's, ends nothing more.
    assert!(b.on_line("claude.result.success", &json!({}), true, 3).is_empty());
}

#[tokio::test]
async fn background_recovery_survives_daemon_handoff() {
    use crate::config::{Config, StoreMode};
    use crate::store::SessionMeta;
    use std::time::Duration;

    let dir = tempfile::tempdir().unwrap();
    let mut config = Config::default();
    config.store.mode = StoreMode::Local;
    let store = crate::store::open(&config.store, dir.path()).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "background-recovery", "name": "recovery",
        "harness": "fake", "family": "fake", "cwd": dir.path(), "status": "idle",
        "createdAt": 1, "updatedAt": 1, "lastSeq": 0,
        "lastTurn": {"turnId": "failed-turn", "status": "failed", "endedAt": 1,
                     "error": {"message": "earlier failure"}}
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(config.clone(), store);
    hub.wait_store().await;
    let session = hub.resolve(&meta.id).unwrap();
    hub.session_log(&session).await;
    hub.save_meta(&session);
    assert_eq!(hub.session_summary(&session)["indicator"], "failed");

    // Drive the same autonomous completion path as the agent tap, with no prompted turn
    // whose finish could incidentally save the recovery marker.
    hub.background_turn_update(&session, &chunk("recovered", "Working again."));
    hub.background_turn_line(&session, "claude.result.success", &json!({"is_error": false}));
    let recovered = session.meta.lock().unwrap().last_turn.clone().unwrap();
    let recovered_val = recovered.to_value();
    assert!(recovered_val["recoveredAt"].is_u64(), "{recovered_val}");
    assert_eq!(recovered_val["status"], "failed");
    assert_eq!(recovered_val["error"]["message"], "earlier failure");
    assert_ne!(hub.session_summary(&session)["indicator"], "failed");
    assert_eq!(
        hub.store.load(&meta.id).unwrap().unwrap().last_turn,
        Some(recovered.clone()),
        "the recovery must request its own save before another change or shutdown can mask it"
    );

    // The normal daemon handoff drains queued metadata writes; unlike Hub::flush it does
    // not save arbitrary in-memory mutations. Reopen its actual durable store afterwards.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    tokio::time::timeout_at(deadline, async {
        hub.shutdown_for_handoff(true).await;
        hub.clone().persist_for_handoff(deadline).await;
    })
    .await
    .unwrap();
    drop(session);
    drop(hub);
    let reopened = crate::store::open(&config.store, dir.path()).unwrap();
    assert_eq!(reopened.load(&meta.id).unwrap().unwrap().last_turn, Some(recovered));
    reopened.seal();
}

/// A background turn that answered after auto mode refused one of its calls answered: Claude
/// Code's result says `is_error`, but the turn stopped at `end_turn` with only that soft error
/// (`claude_stdio/api_error.rs` `soft_errors`). Any other error still marks it failed.
#[test]
fn a_background_turn_with_only_a_soft_error_did_not_fail() {
    let ended = |result: Value| {
        let mut b = BackgroundTurns::default();
        b.on_line("claude.system.task_notification", &json!({}), false, 1);
        b.on_line("claude.system.init", &json!({}), false, 2);
        b.on_update(&chunk("m1", "Built."), false, 0);
        b.on_line("claude.result.success", &result, false, 5)[0]["failed"].clone()
    };
    let soft = json!({"type": "result", "subtype": "success", "is_error": true,
        "stop_reason": "end_turn", "errors": ["Not run: Bash. [auto_mode_unchecked]"]});
    assert_eq!(ended(soft), json!(false));
    let limit = json!({"type": "result", "subtype": "success", "is_error": true,
        "stop_reason": "end_turn", "errors": ["Usage limit reached"]});
    assert_eq!(ended(limit), json!(true));
}
