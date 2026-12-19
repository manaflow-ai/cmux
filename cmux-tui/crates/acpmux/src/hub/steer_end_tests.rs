use super::*;

#[test]
fn only_a_steer_the_turn_took_counts_as_in_it() {
    let err = |m: &str| Err(RpcError::internal(m.to_owned()));
    assert!(steer_entered_turn(&Ok(json!({}))));
    assert!(steer_entered_turn(&err("agent process closed")));
    assert!(!steer_entered_turn(&err(crate::claude_stdio::STEER_NO_TURN)));
    assert!(!steer_entered_turn(&err(crate::claude_stdio::STEER_WITHDRAWN)));
}

/// One list says which agents steer without `_meta.steering.supported`: Antigravity and OpenCode
/// do, Gemini CLI (which aborts the running prompt) and an unknown agent do not, and any agent
/// that says so does.
#[test]
fn agents_that_steer_without_saying_so_are_known_by_name() {
    let init = |name: &str| json!({"agentInfo": {"name": name, "version": "1"}});
    assert!(init_supports_steering(&init("Antigravity ACP Server")));
    assert!(init_supports_steering(&init("OpenCode")));
    assert!(!init_supports_steering(&init("gemini-cli")));
    assert!(!init_supports_steering(&init("some-agent")));
    assert!(!init_supports_steering(&json!({})));
    let says =
        json!({"agentInfo": {"name": "codex-acp"}, "_meta": {"steering": {"supported": true}}});
    assert!(init_supports_steering(&says));
    assert!(steers_unadvertised(Some(&json!({"name": "OpenCode"}))));
    assert!(!steers_unadvertised(None));
    // Only agy's early answer is a handoff; OpenCode answers both prompts at the turn's end.
    assert!(answers_earlier_prompt_early(Some(&json!({"name": "Antigravity ACP Server"}))));
    assert!(!answers_earlier_prompt_early(Some(&json!({"name": "OpenCode"}))));
}

#[test]
fn handoff_recovery_keeps_turn_open_while_newer_steer_is_unanswered() {
    let end = json!({"result": {"stopReason": "end_turn"}});
    let end2 = json!({"result": {"stopReason": "end_turn", "usage": {"totalTokens": 42}}});
    let err = json!({"error": {"code": -32603, "message": "boom"}});

    let plan = recovery::plan_handoff_recovery(Some(&end), &[(json!(25), None)]);
    assert!(plan.settled.is_none());
    assert_eq!(plan.own_gen, None);
    assert_eq!(plan.steer_gens, vec![(0, 1)]);
    assert_eq!(plan.fallback, Some(json!({"stopReason": "end_turn"})));

    let plan = recovery::plan_handoff_recovery(
        Some(&end),
        &[(json!(25), Some(end2.clone())), (json!(26), None)],
    );
    assert!(plan.settled.is_none());
    assert_eq!(plan.own_gen, None);
    assert_eq!(plan.steer_gens, vec![(1, 2)]);
    assert_eq!(plan.fallback, Some(end2["result"].clone()));

    let plan = recovery::plan_handoff_recovery(None, &[]);
    assert!(plan.settled.is_none());
    assert_eq!(plan.own_gen, Some(0));
    assert!(plan.steer_gens.is_empty());
    assert!(plan.fallback.is_none());

    let plan = recovery::plan_handoff_recovery(Some(&end), &[(json!(25), Some(end2.clone()))]);
    assert_eq!(plan.settled, Some(end2));

    let plan = recovery::plan_handoff_recovery(Some(&end), &[(json!(25), Some(err))]);
    assert_eq!(plan.settled, Some(end));
}

#[test]
fn handoff_recovery_handles_errors_cancelled_and_non_ending_responses() {
    let end = json!({"result": {"stopReason": "end_turn"}});
    let cancelled = json!({"result": {"stopReason": "cancelled"}});
    let steered = json!({"result": {"stopReason": "steered"}});
    let err = json!({"error": {"code": -32603, "message": "steer: no running turn"}});

    // Newer steer errored while base prompt is still live: turn must NOT fail prematurely.
    let plan = recovery::plan_handoff_recovery(None, &[(json!(25), Some(err.clone()))]);
    assert!(plan.settled.is_none());
    assert_eq!(plan.own_gen, Some(0));
    assert!(plan.steer_gens.is_empty());

    // Newer steer 2 errored while steer 1 is still live after base handoff: keep waiting for steer 1.
    let plan = recovery::plan_handoff_recovery(
        Some(&end),
        &[(json!(25), None), (json!(26), Some(err.clone()))],
    );
    assert!(plan.settled.is_none());
    assert_eq!(plan.own_gen, None);
    assert_eq!(plan.steer_gens, vec![(0, 1)]);
    assert_eq!(plan.fallback, Some(json!({"stopReason": "end_turn"})));

    // Earlier prompt ended with non-`end_turn` terminal reason (`cancelled`): settles immediately
    // rather than letting a newer steer's error overwrite it.
    let plan = recovery::plan_handoff_recovery(Some(&cancelled), &[(json!(25), Some(err.clone()))]);
    assert_eq!(plan.settled, Some(cancelled));

    // Final steer answered non-ending `steered` after earlier handoff `end_turn`: settles with fallback.
    let plan = recovery::plan_handoff_recovery(Some(&end), &[(json!(25), Some(steered))]);
    assert_eq!(plan.settled, Some(end));
}
