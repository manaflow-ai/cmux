use super::*;

fn chat_for(family: &str, condition: Option<&str>) -> (Arc<Hub>, Arc<Session>) {
    let cfg = crate::config::Config::default();
    let store = Box::new(crate::store::MemoryStore::default());
    let hub = Hub::new(cfg, store);
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": format!("{family}-subagent-stall"),
        "name": format!("{family}-subagent-stall"),
        "harness": family,
        "cwd": "/tmp",
        "status": "running",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    meta.family = Some(family.to_owned());
    meta.stop_condition = condition.map(str::to_owned);
    meta.goal = condition.and_then(|c| {
        crate::goal::GoalState::from_value(
            &json!({"objective": c, "status": "active"}),
            Some(family),
        )
    });
    let session = hub.make_session(meta);
    session.heard.store(1, Ordering::SeqCst);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    hub.live_session_ids.lock().unwrap().insert(session.id.clone());
    (hub, session)
}

fn spawn_agy_subagent(session: &Session, call_id: &str) {
    let mut params = json!({
        "sessionId": "agy-conv-1",
        "update": {
            "sessionUpdate": "tool_call",
            "toolCallId": call_id,
            "name": "invoke_subagent",
            "status": "in_progress",
            "rawInput": {
                "Role": "Codebase Researcher",
                "TypeName": "research",
                "Prompt": "Inspect acpmux"
            }
        }
    });
    session.subagents.lock().unwrap().annotate_live(&mut params, true);
    // `invoke_subagent` completes ~1s after spawning while the child continues running.
    let mut done = json!({
        "sessionId": "agy-conv-1",
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": "child-conv-1"}
        }
    });
    session.subagents.lock().unwrap().annotate_live(&mut done, true);
}

const HOUR: u64 = 3_600_000_000_000;

/// When Antigravity spawns a subagent via `invoke_subagent`, the tool call completes immediately
/// (leaving `open_tools` empty) while the parent turn waits silently for child completion.
/// Live running subagents must extend `own_period` by `OPEN_TOOL_PERIODS` and hold the turn
/// (`Hold::Watched`), including on chats whose goal is open.
#[test]
fn running_subagents_extend_stalled_period_and_hold_turn_even_with_open_goal() {
    let (hub, agy) = chat_for("antigravity", None);
    assert_eq!(Hub::own_period(&agy, 6 * HOUR), 6 * HOUR);
    assert_eq!(hub.turn_held(&agy), None);

    spawn_agy_subagent(&agy, "call_sub_1");
    assert!(agy.open_tools.lock().unwrap().is_empty());
    assert_eq!(Hub::own_period(&agy, 6 * HOUR), 6 * HOUR * OPEN_TOOL_PERIODS);
    assert_eq!(hub.turn_held(&agy), Some(Hold::Watched));

    // Once the child settles, the hold lifts and the normal period returns.
    let mut ended = json!({
        "sessionId": "agy-conv-1",
        "update": {
            "sessionUpdate": "subagent_state_update",
            "subagentSessionId": "call_sub_1",
            "state": "completed"
        }
    });
    agy.subagents.lock().unwrap().annotate_live(&mut ended, true);
    assert_eq!(Hub::own_period(&agy, 6 * HOUR), 6 * HOUR);
    assert_eq!(hub.turn_held(&agy), None);

    // Also holds even when `goal_open` is active (e.g. Codex open goal with live subagent).
    let (hub, codex) = chat_for("codex", Some("ship all fixes"));
    let goal = GOAL_PERIOD.as_nanos() as u64;
    assert_eq!(Hub::own_period(&codex, 6 * HOUR), goal);
    assert_eq!(hub.turn_held(&codex), None);
    let mut spawned = json!({
        "sessionId": "codex-root",
        "update": {
            "sessionUpdate": "subagent_spawned",
            "subagentSessionId": "codex-child-1",
            "name": "helper"
        }
    });
    codex.subagents.lock().unwrap().annotate_live(&mut spawned, true);
    assert_eq!(Hub::own_period(&codex, 6 * HOUR), goal * OPEN_TOOL_PERIODS);
    assert_eq!(hub.turn_held(&codex), Some(Hold::Watched));
}

/// While a live subagent runs, `settle_stalled_turns` rechecks instead of prematurely cutting
/// the parent turn at a single stalled period.
#[test]
fn settle_stalled_turns_holds_antigravity_turn_while_subagent_is_running() {
    let (hub, session) = chat_for("antigravity", None);
    *session.turn.lock().unwrap() = Some(TurnInfo {
        turn_id: "turn-agy-1".into(),
        prompt_id: "prompt-agy-1".into(),
        started_at: 1,
        persons: true,
        accepted: true,
        ..TurnInfo::default()
    });
    *session.stalled_counted.lock().unwrap() = Some("turn-agy-1".into());
    spawn_agy_subagent(&session, "call_sub_2");

    let period = std::time::Duration::from_secs(60);
    let own = Hub::own_period(&session, period.as_nanos() as u64);
    let now = hub.clock_now();
    // Place `heard_at` just past 1x `own_period` ago, still well within `HELD_PERIODS * own_period`.
    session.heard_at.store((now as i64) - (own as i64) - 1_000_000, Ordering::Relaxed);
    let before_recheck = session.stalled_recheck.load(Ordering::Relaxed);

    hub.settle_stalled_turns(period);

    assert!(
        session.stalled_cut.lock().unwrap().is_none(),
        "live subagent must suppress premature stalled-turn cut"
    );
    assert!(
        session.stalled_recheck.load(Ordering::Relaxed) > before_recheck,
        "held turn should schedule a recheck"
    );
}
