//! A load's replay becomes the adopted chat's turns (`load_history.rs`).

use super::super::{Hub, Session};
use super::{LoadedTurn, first_unshown, records, turns};
use serde_json::{Value, json};
use std::sync::Arc;

const SID: &str = "conv-1";

/// One replayed `session/update` of session `sid`, as the tap logs it.
fn replayed_of(sid: &str, update: Value) -> (String, Value) {
    let kind = format!("{}.replay", update["sessionUpdate"].as_str().unwrap());
    let msg = json!({"jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": sid, "update": update}});
    (kind, msg)
}

fn replayed(update: Value) -> (String, Value) {
    replayed_of(SID, update)
}

fn person(text: &str) -> (String, Value) {
    replayed(
        json!({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": text}}),
    )
}

fn agent(text: &str) -> (String, Value) {
    replayed(
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}),
    )
}

fn tool(id: &str, status: &str) -> (String, Value) {
    replayed(
        json!({"sessionUpdate": "tool_call", "toolCallId": id, "title": "Run", "kind": "execute", "status": status}),
    )
}

/// The kinds of a turn's updates, in order.
fn kinds(turn: &LoadedTurn) -> Vec<&'static str> {
    turn.updates.iter().map(|(kind, _)| *kind).collect()
}

#[test]
fn a_persons_message_opens_a_turn_and_the_agents_updates_fill_it() {
    let thought = replayed(
        json!({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "hm"}}),
    );
    let got = turns(
        vec![
            person("first"),
            thought,
            tool("t1", "completed"),
            agent("done"),
            person("second"),
            agent("again"),
        ],
        SID,
        200,
    );
    assert_eq!(got.len(), 2);
    assert_eq!(got[0].prompt, "first");
    assert_eq!(kinds(&got[0]), ["agent_thought_chunk", "tool_call", "agent_message_chunk"]);
    assert_eq!(got[1].prompt, "second");
    assert_eq!(kinds(&got[1]), ["agent_message_chunk"]);
    // The update is logged as the agent sent it.
    assert_eq!(got[0].updates[1].1["params"]["update"]["toolCallId"], "t1");
}

#[test]
fn a_message_sent_in_chunks_is_one_prompt_and_an_image_adds_no_text() {
    let image = replayed(
        json!({"sessionUpdate": "user_message_chunk", "content": {"type": "image", "data": "AAAA", "mimeType": "image/png"}}),
    );
    let got = turns(vec![person("look at "), person("this"), image, agent("ok")], SID, 200);
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].prompt, "look at this");
}

#[test]
fn the_context_cmux_sent_with_a_prompt_is_not_the_persons_text() {
    let got = turns(
        vec![
            person("fix it"),
            person("<cmux-default-context>Before each tool step...</cmux-default-context>"),
            person("<cmux-guidance-context>cmux chat guidance</cmux-guidance-context>"),
            agent("ok"),
        ],
        SID,
        200,
    );
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].prompt, "fix it");
}

#[test]
fn the_agents_state_and_another_sessions_updates_are_not_history() {
    let commands =
        replayed(json!({"sessionUpdate": "available_commands_update", "availableCommands": []}));
    let mode = replayed(json!({"sessionUpdate": "current_mode_update", "currentModeId": "auto"}));
    let subagent = replayed_of(
        "sub-9",
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "sub"}}),
    );
    let got = turns(vec![commands, person("q"), mode, subagent, agent("a")], SID, 200);
    assert_eq!(got.len(), 1);
    assert_eq!(kinds(&got[0]), ["agent_message_chunk"]);
    assert_eq!(got[0].updates[0].1["params"]["update"]["content"]["text"], "a");
}

#[test]
fn work_before_any_prompt_is_a_turn_with_no_prompt() {
    let got = turns(vec![agent("summary of what came before"), person("next")], SID, 200);
    assert_eq!(got.len(), 2);
    assert_eq!(got[0].prompt, "");
    let first = records(&got[0], SID, "adopted-0", "adopted-prompt-0");
    assert!(!first.iter().any(|r| r.kind == "user_message"));
    assert_eq!(first[0].kind, "turn_started");
}

#[test]
fn only_the_newest_turns_are_kept() {
    let replay = (0..5).flat_map(|n| [person(&format!("p{n}")), agent("a")]);
    let got = turns(replay, SID, 2);
    assert_eq!(got.iter().map(|t| t.prompt.as_str()).collect::<Vec<_>>(), ["p3", "p4"]);
}

#[test]
fn a_turn_reads_as_a_live_one_and_a_tool_call_left_running_is_settled_as_failed() {
    let update = replayed(
        json!({"sessionUpdate": "tool_call_update", "toolCallId": "ok", "status": "completed"}),
    );
    let got = turns(
        vec![person("build it"), tool("ok", "in_progress"), update, tool("cut", "in_progress")],
        SID,
        200,
    );
    let out = records(&got[0], SID, "turn-0", "prompt-0");
    let shape: Vec<_> = out.iter().map(|r| (r.dir, r.kind)).collect();
    assert_eq!(
        shape,
        [
            ("mux", "turn_started"),
            ("mux", "user_message"),
            ("in", "tool_call"),
            ("in", "tool_call_update"),
            ("in", "tool_call"),
            ("in", "tool_call_update"),
            ("mux", "turn_end"),
            ("mux", "turn_result"),
        ]
    );
    assert_eq!(out[1].msg["text"], "build it");
    assert_eq!(out[1].msg["turnId"], "turn-0");
    // Only the call the replay left running is settled, and as failed.
    let settled = &out[5].msg["params"];
    assert_eq!(settled["sessionId"], SID);
    assert_eq!(
        settled["update"],
        json!({"sessionUpdate": "tool_call_update", "toolCallId": "cut", "status": "failed"})
    );
    assert!(out[6].names_turn && out[7].names_turn);
    assert_eq!(out[7].msg["status"], "completed");
    assert_eq!(out[7].msg["untimed"], json!(true));
    assert!(out[7].msg.get("durationMs").is_none());
}

#[test]
fn timed_loaded_turn_emits_real_timestamps_and_duration_without_untimed() {
    let mut got = turns(vec![person("check status"), agent("all good")], SID, 200);
    got[0].started_at = Some(1_796_548_240_000);
    got[0].ended_at = Some(1_796_548_434_000);
    got[0].update_times = vec![Some(1_796_548_434_000)];
    let out = records(&got[0], SID, "turn-0", "prompt-0");
    assert_eq!(out[0].at, Some(1_796_548_240_000));
    assert_eq!(out[1].at, Some(1_796_548_240_000));
    let result = out.iter().find(|r| r.kind == "turn_result").unwrap();
    assert_eq!(result.at, Some(1_796_548_434_000));
    assert_eq!(result.msg["durationMs"], json!(194_000));
    assert!(result.msg.get("untimed").is_none());
}

fn hub() -> Arc<Hub> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"argv": ["agy", "acp"]}},
        "defaultHarness": "antigravity", "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat",
        "harness": "antigravity", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1, "agentSessionId": SID
    }))
    .unwrap();
    store.save(&meta).unwrap();
    Hub::new(cfg, store)
}

/// One load of `session` that replayed `records`: held as the tap holds them while the load
/// runs, and shown as the load answers.
fn load(hub: &Hub, session: &Arc<Session>, records: impl IntoIterator<Item = (String, Value)>) {
    super::collect(session);
    for (kind, msg) in records {
        super::keep(session, &kind, &msg);
    }
    hub.show_loaded(session);
}

/// The chat's log as `(dir, kind)`.
fn shown(hub: &Hub) -> Vec<(String, String)> {
    hub.events("chat", 0, 10_000).unwrap().into_iter().map(|e| (e.dir, e.kind)).collect()
}

/// The log keeps no replay, so the tap holds one only while a load collects it, only the records
/// that are a conversation's past, and what one load held is gone for the next.
#[tokio::test]
async fn a_replay_is_held_only_while_a_load_collects_and_only_its_past() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    let (kind, msg) = person("not collected");
    super::keep(&session, &kind, &msg);
    assert!(super::take(&session).is_empty());

    super::collect(&session);
    let mode = replayed(json!({"sessionUpdate": "current_mode_update", "currentModeId": "plan"}));
    for (kind, msg) in [person("fix the build"), mode, agent("fixed")] {
        super::keep(&session, &kind, &msg);
    }
    let held: Vec<String> = super::take(&session).into_iter().map(|(kind, _)| kind).collect();
    assert_eq!(held, ["user_message_chunk.replay", "agent_message_chunk.replay"]);
    assert!(super::take(&session).is_empty());
    // A load that begins holds nothing of the one before it.
    super::collect(&session);
    super::keep(&session, &kind, &msg);
    super::collect(&session);
    assert!(super::take(&session).is_empty());
    assert!(shown(&hub).is_empty(), "nothing of a replay is logged by holding it");
}

#[tokio::test]
async fn an_adopted_chat_shows_what_its_agent_replayed_once() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    let replay = || [person("fix the build"), tool("t1", "completed"), agent("fixed")];
    load(&hub, &session, replay());
    let pair = |dir: &str, kind: &str| (dir.to_owned(), kind.to_owned());
    let turn = [
        pair("mux", "turn_started"),
        pair("mux", "user_message"),
        pair("in", "tool_call"),
        pair("in", "agent_message_chunk"),
        pair("mux", "turn_end"),
        pair("mux", "turn_result"),
    ];
    assert_eq!(shown(&hub), turn);
    let events = hub.events("chat", 0, 10_000).unwrap();
    let started = events.iter().find(|e| e.kind == "turn_started").unwrap();
    let ended = events.iter().find(|e| e.kind == "turn_end").unwrap();
    assert_eq!(ended.msg["turnSeq"], json!(started.seq));
    let meta = session.meta();
    assert_eq!(meta.title.as_deref(), Some("fix the build"));
    assert_eq!(meta.turn_count, 1);
    // The chat's next load replays the same past: it shows it already, and adds nothing.
    load(&hub, &session, replay());
    assert_eq!(shown(&hub), turn);
}

#[tokio::test]
async fn a_load_that_replayed_nothing_leaves_the_chat_as_it_is() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    load(&hub, &session, []);
    assert!(shown(&hub).is_empty());
    assert_eq!(session.meta().turn_count, 0);
}

fn strings(prompts: &[&str]) -> Vec<String> {
    prompts.iter().map(|p| (*p).to_owned()).collect()
}

#[test]
fn the_turns_after_the_chats_newest_prompt_are_the_ones_it_does_not_show() {
    // The chat shows a and b; the terminal ran c and d.
    assert_eq!(first_unshown(&["a", "b", "c", "d"], &strings(&["a", "b"])), Some(2));
    // Nothing new: every start of an idle chat.
    assert_eq!(first_unshown(&["a", "b"], &strings(&["a", "b"])), Some(2));
    // The chat shows only its newest turns of a long conversation.
    assert_eq!(first_unshown(&["x", "y", "a", "b", "c"], &strings(&["a", "b"])), Some(4));
    // White space differs between the person's words and the text the agent was sent.
    assert_eq!(first_unshown(&["fix  the\nbuild", "c"], &strings(&["fix the build"])), Some(1));
    // A chat that shows nothing takes the whole replay.
    assert_eq!(first_unshown(&["a"], &[]), Some(0));
}

#[test]
fn the_same_words_sent_twice_are_placed_by_the_prompts_before_them() {
    // The terminal repeated the chat's newest prompt: the copy the chat's "a" comes before is
    // the chat's own, so the terminal's two turns are the new ones.
    let replay = ["a", "continue", "x", "continue"];
    assert_eq!(first_unshown(&replay, &strings(&["a", "continue"])), Some(2));
    // Equal copies: the oldest, so a turn the terminal ran is never left out.
    let replay = ["continue", "continue", "continue"];
    assert_eq!(first_unshown(&replay, &strings(&["continue"])), Some(1));
}

#[test]
fn a_replay_without_the_chats_newest_prompt_places_nothing() {
    // The agent compacted the conversation, or the prompt is still on its way to it.
    assert_eq!(first_unshown(&["summary", "z"], &strings(&["a", "b"])), None);
    assert_eq!(first_unshown(&[], &strings(&["a"])), None);
    // A turn with no prompt never stands for the chat's prompt.
    assert_eq!(first_unshown(&["", "z"], &strings(&[""])), None);
}

/// The chat's prompts as its log shows them, oldest first.
fn prompts(hub: &Hub) -> Vec<String> {
    hub.events("chat", 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "user_message")
        .map(|e| e.msg["text"].as_str().unwrap_or_default().to_owned())
        .collect()
}

#[tokio::test]
async fn a_chat_back_from_a_terminal_shows_the_turns_the_terminal_ran_once() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    // The chat ran one turn itself.
    hub.append(&session, "mux", "user_message", json!({"text": "first", "promptId": "p1"}));
    hub.append(&session, "in", "agent_message_chunk", agent("one").1);
    // Then a terminal had the conversation; the load on the way back replays all of it.
    load(
        &hub,
        &session,
        [
            person("first"),
            agent("one"),
            person("in the terminal"),
            tool("t9", "completed"),
            agent("two"),
        ],
    );
    assert_eq!(prompts(&hub), ["first", "in the terminal"]);
    let events = hub.events("chat", 0, 10_000).unwrap();
    let tail: Vec<&str> =
        events.iter().skip_while(|e| e.kind != "turn_started").map(|e| e.kind.as_str()).collect();
    assert_eq!(
        tail,
        [
            "turn_started",
            "user_message",
            "tool_call",
            "agent_message_chunk",
            "turn_end",
            "turn_result"
        ]
    );
    assert_eq!(session.meta().turn_count, 1);

    // The next start of the chat, idle: its load replays the same turns, and adds none.
    load(&hub, &session, [person("first"), agent("one"), person("in the terminal"), agent("two")]);
    assert_eq!(prompts(&hub), ["first", "in the terminal"]);
    assert!(!hub.events("chat", 0, 10_000).unwrap().iter().any(|e| e.kind == "history_unplaced"));
}

#[tokio::test]
async fn a_replay_the_chat_cannot_be_placed_in_adds_nothing_and_says_so() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    hub.append(&session, "mux", "user_message", json!({"text": "first", "promptId": "p1"}));
    load(&hub, &session, [person("a summary of the conversation"), agent("ok")]);
    assert_eq!(prompts(&hub), ["first"]);
    let events = hub.events("chat", 0, 10_000).unwrap();
    let unplaced = events.iter().find(|e| e.kind == "history_unplaced").unwrap();
    assert_eq!(unplaced.msg, json!({"turns": 1}));
}
