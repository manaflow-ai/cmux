#![cfg(acpmux_tests_hub)]
//! A reply's segment (`before_agent_update`, stamped as `_meta.acpmux.segment`) is one per message: a turn
//! that starts under a message still streaming (the person's prompt ending a background turn) keeps it, and
//! only another message or a step the pane cuts a reply at (`cuts_reply`) starts a new one.
//!
//! Leo, 2026-11-22 08:25Z (images/1158.png, one reply drawn as two bubbles cut inside `**`): "ok, well. this
//! happened again. you need to help decide what goes on in this case and perfect it."

use super::*;
use crate::config::{Config, StoreMode};
use serde_json::json;
use std::path::Path;

fn chat() -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({"schema":META_SCHEMA,"id":"segment-chat",
        "name":"segment-chat","harness":"fake","cwd":"/tmp","status":"idle","createdAt":1,"updatedAt":1}))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("segment-chat").unwrap();
    (hub, session)
}

/// The turn acpmux runs now: `Some(id)` a prompt's, `None` none (a background turn).
fn set_turn(session: &Session, turn: Option<&str>) {
    *session.turn.lock().unwrap() = turn.map(|turn_id| TurnInfo {
        trigger: false,
        started_at: 1,
        client: "test".into(),
        prompt_preview: String::new(),
        masked_preview: String::new(),
        turn_id: turn_id.into(),
        prompt_id: format!("prompt-{turn_id}"),
        turn_seq: 1,
        control: Control::Local,
        doing: Default::default(),
        notice: false,
        persons: false,
        accepted: true,
        device: None,
    });
}

fn chunk(hub: &Hub, session: &Arc<Session>, message: Option<&str>, text: &str) -> String {
    let mut update =
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}});
    if let Some(message) = message {
        update["messageId"] = json!(message);
    }
    hub.before_agent_update(session, Some(&json!({ "update": update })))
        .expect("a reply chunk gets a segment")
}

#[test]
fn a_prompt_that_ends_a_background_turn_mid_message_keeps_its_segment() {
    let (hub, session) = chat();
    // The agent writes on its own (no acpmux turn): "**GUI paths:" streams.
    set_turn(&session, None);
    let first = chunk(&hub, &session, Some("msg_bg"), "Two paths matter. **GUI paths:");
    // The person's prompt ends the background turn and starts a turn; the same message goes on.
    set_turn(&session, Some("turn-2"));
    let rest =
        chunk(&hub, &session, Some("msg_bg"), "** includes forking while the daemon restarts.");
    assert_eq!(rest, first, "one message keeps one segment across the turn change");
    // The prompt's own answer is another message: a segment of the new turn.
    let answer = chunk(&hub, &session, Some("msg_answer"), "Checking Codex now.");
    assert_ne!(answer, first);
    assert!(answer.starts_with("turn-2."), "numbered in the turn it starts in: {answer}");
}

#[test]
fn a_step_the_pane_cuts_at_starts_a_new_segment_for_next_message_or_unnamed_reply() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-1"));
    let first = chunk(&hub, &session, Some("msg_1"), "Reading the helper.");
    assert_eq!(chunk(&hub, &session, Some("msg_1"), " Still reading."), first);
    // A parent tool call separates distinct assistant messages (`msg_1` vs `msg_2`).
    hub.before_agent_update(
        &session,
        Some(&json!({"update": {"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "bun test",
            "_meta": {"claude": {"tool": "Bash"}}}})),
    );
    let after = chunk(&hub, &session, Some("msg_2"), "The test passes.");
    assert_ne!(after, first, "a new message after a parent tool call starts a new segment");
    // Chunks with no messageId also start a new segment after a parent tool call.
    let unnamed_first = chunk(&hub, &session, None, "Checking again.");
    hub.before_agent_update(
        &session,
        Some(&json!({"update": {"sessionUpdate": "tool_call", "toolCallId": "c2", "title": "ls",
            "_meta": {"claude": {"tool": "Bash"}}}})),
    );
    assert_ne!(chunk(&hub, &session, None, "All good."), unnamed_first);
}

/// An interleaved tool call / update arriving mid-word while the same assistant `messageId`
/// (`step-7642`) is streaming must reuse the active `_meta.acpmux.segment` instead of bumping it
/// and splitting an open inline code backtick across two Markdown paragraphs.
/// Leo, 2026-12-18: "oh gosh the formatting messed up again!"
#[test]
fn identical_message_id_keeps_same_segment_across_interleaved_tool_call() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-1"));
    let before = chunk(
        &hub,
        &session,
        Some("step-7642"),
        "04) (`fix(acpmux): scope Antigravity subagent tool calls, briefs, and omitted conversation",
    );
    // Interleaved tool_call + tool_call_update mid-word (e.g. background child call before scoping).
    hub.before_agent_update(
        &session,
        Some(&json!({"update": {
            "sessionUpdate": "tool_call",
            "toolCallId": "call_interleaved",
            "title": "run_command",
            "kind": "execute",
            "status": "pending"
        }})),
    );
    hub.before_agent_update(
        &session,
        Some(&json!({"update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_interleaved",
            "status": "completed"
        }})),
    );
    let after = chunk(
        &hub,
        &session,
        Some("step-7642"),
        "Ids`, on `feat-cmux-next`) is **open right now** (non-draft, currently `UNSTABLE` in CI;",
    );
    assert_eq!(
        after, before,
        "identical messageId must keep the exact same segment across interleaved tool calls"
    );

    // A later real reply with a different messageId after a parent tool call still splits normally.
    hub.before_agent_update(
        &session,
        Some(&json!({"update": {
            "sessionUpdate": "tool_call",
            "toolCallId": "call_parent",
            "title": "cargo test",
            "kind": "execute",
            "status": "pending"
        }})),
    );
    let next_msg = chunk(&hub, &session, Some("step-7643"), "Tests pass.");
    assert_ne!(
        next_msg, before,
        "different messageId after a parent tool call must start a new segment"
    );
}

/// Subagent-scoped updates (`_meta.acpmux.subagent`) never cut even unnamed parent replies.
#[test]
fn subagent_meta_tool_call_never_cuts_unnamed_parent_segment() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-1"));
    let before = chunk(&hub, &session, None, "Checking `conversation");
    let sub = hub.before_agent_update(
        &session,
        Some(&json!({
            "_meta": {"acpmux": {"subagent": "child-1"}},
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "sub_call_1",
                "title": "run_command",
                "kind": "execute",
                "status": "pending"
            }
        })),
    );
    assert_eq!(sub, None, "subagent-scoped updates never take a parent reply segment");
    let after = chunk(&hub, &session, None, "Ids` now.");
    assert_eq!(after, before, "subagent-scoped tool call must not cut parent segment");
}

#[test]
fn chunks_with_no_message_id_start_again_at_a_turn_change() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-1"));
    let first = chunk(&hub, &session, None, "Done.");
    set_turn(&session, Some("turn-2"));
    let next = chunk(&hub, &session, None, "Next.");
    assert_ne!(next, first, "with no message id the turn is all that tells two replies apart");
}

/// A subagent's tool call (`<chat>/<child>`, its spawn not seen yet) streams between two chunks of the
/// chat's reply: the reply keeps its segment, as it would beside the subagent's text. Leo's chat,
/// 2026-12-04: "...takes this case" | a background subagent's `repo_diff` call and a hook run |
/// "on directly: ..." drew as two paragraphs with a gap mid-sentence, and `- **` | `The alarm** names`
/// as an empty bullet ("wtf happened to the chat rendering?").
#[test]
fn a_subagents_tool_call_between_chunks_keeps_the_reply_in_one_segment() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-1"));
    for (before, after) in [
        (
            "The gate fix it's opening next takes this case ",
            "on directly: compile the candidate itself.",
        ),
        ("What's changing:\n\n- **", "The alarm** names the reason and has an owner."),
    ] {
        let first = chunk(&hub, &session, None, before);
        let child = hub.before_agent_update(
            &session,
            Some(&json!({"sessionId": "segment-chat/toolu_01B0",
                "update": {"sessionUpdate": "tool_call", "toolCallId": "toolu_c", "title": "repo_diff",
                    "_meta": {"claude": {"tool": "mcp__repo__repo_diff"}}}})),
        );
        assert_eq!(child, None, "a subagent's update takes no segment of the chat's");
        hub.before_agent_update(
            &session,
            Some(&json!({"sessionId": "segment-chat",
                "update": {"sessionUpdate": "hook_run", "event": "PreToolUse", "exitCode": 0}})),
        );
        assert_eq!(
            chunk(&hub, &session, None, after),
            first,
            "{before:?} | {after:?}: one segment"
        );
    }
    // The chat's own call still cuts: a call named like a child of another chat is the chat's.
    let first = chunk(&hub, &session, None, "Reading.");
    hub.before_agent_update(
        &session,
        Some(&json!({"sessionId": "segment-chat-2/toolu_x",
            "update": {"sessionUpdate": "tool_call", "toolCallId": "c9", "title": "ls",
                "_meta": {"claude": {"tool": "Bash"}}}})),
    );
    assert_ne!(chunk(&hub, &session, None, "Done."), first);
}

/// An Antigravity subagent's tool call (`<child_uuid>:call_...` sent under the parent's own
/// `sessionId`) interleaving between two streamed reply chunks must keep the reply in one segment.
/// Leo's Antigravity chat, 2026-12-18: `"That'"` | child `run_command` | `"s the exact other
/// half"` and `"if it"` | child calls | `"'s a distinct..."` split mid-word ("after apostrophe,
/// your thing went on a new line!").
#[test]
fn antigravity_child_tool_call_between_chunks_keeps_the_reply_in_one_segment() {
    let (hub, session) = chat();
    set_turn(&session, Some("turn-agy"));
    let parent_cid = "586e9d91-88f0-4135-ab86-a7feebca23ae";
    let child_cid = "2fe8ba07-3231-4de5-a599-7383fcb5310c";

    for (before, after) in [
        ("That'", "s the exact other half of the same bug."),
        ("...and open a fix PR if it", "'s a distinct block-splitting bug."),
    ] {
        let first = chunk(&hub, &session, Some("step-4560"), before);
        let child_call = hub.before_agent_update(
            &session,
            Some(&json!({
                "sessionId": parent_cid,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": format!("{child_cid}:call_12944315322901813451"),
                    "name": "run_command",
                    "kind": "execute",
                    "status": "pending",
                    "title": "rg -n foo"
                }
            })),
        );
        assert_eq!(child_call, None, "Antigravity child tool call must not cut parent segment");
        let child_done = hub.before_agent_update(
            &session,
            Some(&json!({
                "sessionId": parent_cid,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": format!("{child_cid}:call_12944315322901813451"),
                    "name": "run_command",
                    "kind": "execute",
                    "status": "completed"
                }
            })),
        );
        assert_eq!(child_done, None);
        assert_eq!(
            chunk(&hub, &session, Some("step-4560"), after),
            first,
            "{before:?} | {after:?}: must remain one segment"
        );
    }

    // The parent's own tool call (no child UUID prefix) still cuts the reply segment.
    let first = chunk(&hub, &session, Some("step-4561"), "Checking now.");
    hub.before_agent_update(
        &session,
        Some(&json!({
            "sessionId": parent_cid,
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "call_14947311334051094434",
                "name": "read_file",
                "status": "pending"
            }
        })),
    );
    assert_ne!(chunk(&hub, &session, Some("step-4562"), "Done."), first);
}
