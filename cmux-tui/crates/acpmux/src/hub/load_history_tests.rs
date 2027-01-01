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
    let hub = Hub::new(cfg, store);
    let mut homes = crate::adopt::HarnessHomes::from_env();
    homes.antigravity = std::path::PathBuf::from("/nonexistent/antigravity-test-store");
    hub.set_harness_homes(homes);
    hub
}

/// One load of `session` that replayed `records`: held as the tap holds them while the load
/// runs, and shown as the load answers.
async fn load(
    hub: &Hub,
    session: &Arc<Session>,
    records: impl IntoIterator<Item = (String, Value)>,
) {
    super::collect(session);
    for (kind, msg) in records {
        super::keep(session, &kind, &msg);
    }
    hub.show_loaded(session).await;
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
    load(&hub, &session, replay()).await;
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
    load(&hub, &session, replay()).await;
    assert_eq!(shown(&hub), turn);
}

#[tokio::test]
async fn a_load_that_replayed_nothing_leaves_the_chat_as_it_is() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    load(&hub, &session, []).await;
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
    )
    .await;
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
    load(&hub, &session, [person("first"), agent("one"), person("in the terminal"), agent("two")])
        .await;
    assert_eq!(prompts(&hub), ["first", "in the terminal"]);
    assert!(!hub.events("chat", 0, 10_000).unwrap().iter().any(|e| e.kind == "history_unplaced"));
}

#[tokio::test]
async fn a_replay_the_chat_cannot_be_placed_in_adds_nothing_and_says_so() {
    let hub = hub();
    let session = hub.resolve("chat").unwrap();
    hub.append(&session, "mux", "user_message", json!({"text": "first", "promptId": "p1"}));
    load(&hub, &session, [person("a summary of the conversation"), agent("ok")]).await;
    assert_eq!(prompts(&hub), ["first"]);
    let events = hub.events("chat", 0, 10_000).unwrap();
    let unplaced = events.iter().find(|e| e.kind == "history_unplaced").unwrap();
    assert_eq!(unplaced.msg, json!({"turns": 1}));
}

#[test]
fn unsettled_indexed_matches_reference_across_edge_cases() {
    fn reference_unsettled(turn: &LoadedTurn) -> Vec<String> {
        let mut open: Vec<String> = Vec::new();
        for (_, msg) in &turn.updates {
            let Some(update) = msg.pointer("/params/update") else { continue };
            let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { continue };
            let status = update.get("status").and_then(Value::as_str);
            let starts = update.get("sessionUpdate").and_then(Value::as_str) == Some("tool_call");
            match status {
                Some("completed" | "failed") => open.retain(|o| o != id),
                None if !starts => {}
                _ if open.iter().any(|o| o == id) => {}
                _ => open.push(id.to_owned()),
            }
        }
        open
    }

    let make = |kind: &'static str, id: &str, status: Option<&str>| -> (&'static str, Value) {
        let mut u = json!({"sessionUpdate": kind, "toolCallId": id});
        if let Some(s) = status {
            u["status"] = json!(s);
        }
        (kind, json!({"jsonrpc": "2.0", "method": "session/update", "params": {"update": u}}))
    };

    // Empty, single, duplicate, missing status, completion + restart order, non-tool updates.
    let cases: Vec<Vec<(&'static str, Value)>> = vec![
        vec![],
        vec![make("tool_call", "t1", None)],
        vec![make("tool_call_update", "t1", None)],
        vec![make("tool_call_update", "t1", Some("in_progress"))],
        vec![
            make("tool_call", "t1", None),
            make("tool_call", "t2", Some("pending")),
            make("tool_call_update", "t1", Some("in_progress")),
            make("tool_call_update", "t1", Some("completed")),
            make("tool_call", "t3", Some("in_progress")),
            // Restarting a completed id places it after t3, matching Vec::retain + Vec::push.
            make("tool_call", "t1", None),
            make("tool_call_update", "t2", Some("failed")),
            make("tool_call_update", "never_started", Some("completed")),
            (
                "agent_message_chunk",
                json!({"params": {"update": {"sessionUpdate": "agent_message_chunk"}}}),
            ),
        ],
    ];
    for updates in cases {
        let turn = LoadedTurn { prompt: String::new(), updates };
        assert_eq!(super::load_history::unsettled(&turn), reference_unsettled(&turn));
    }

    // Randomized deterministic stress across overlapping starts, updates, completions, and restarts.
    let mut state: u64 = 0x5eed_cafe_1234_5678;
    let mut next_rand = || -> u64 {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        state >> 33
    };
    let mut updates = Vec::with_capacity(2_000);
    for _ in 0..2_000 {
        let id = format!("call-{}", next_rand() % 64);
        let (kind, status) = match next_rand() % 6 {
            0 => ("tool_call", None),
            1 => ("tool_call", Some("in_progress")),
            2 => ("tool_call_update", Some("in_progress")),
            3 => ("tool_call_update", None),
            4 => ("tool_call_update", Some("completed")),
            _ => ("tool_call_update", Some("failed")),
        };
        updates.push(make(kind, &id, status));
    }
    let turn = LoadedTurn { prompt: String::new(), updates };
    assert_eq!(super::load_history::unsettled(&turn), reference_unsettled(&turn));

    // Sequential start -> complete pairs (K_max = 1, K_final = 0): exercises zero-tombstone empty fast path.
    let mut sequential = Vec::with_capacity(400);
    for i in 0..200 {
        let id = format!("seq-{i}");
        sequential.push(make("tool_call", &id, None));
        sequential.push(make("tool_call_update", &id, Some("completed")));
    }
    let seq_turn = LoadedTurn { prompt: String::new(), updates: sequential };
    assert!(super::load_history::unsettled(&seq_turn).is_empty());
}

// ── Antigravity SQLite DB turn-timing recovery & untimed fallback tests ──

fn encode_varint(mut val: u64, out: &mut Vec<u8>) {
    loop {
        let mut byte = (val & 0x7f) as u8;
        val >>= 7;
        if val != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if val == 0 {
            break;
        }
    }
}

fn encode_bytes_field(field_num: u32, bytes: &[u8], out: &mut Vec<u8>) {
    encode_varint(((field_num as u64) << 3) | 2, out);
    encode_varint(bytes.len() as u64, out);
    out.extend_from_slice(bytes);
}

fn encode_timestamp(ms: u64) -> Vec<u8> {
    let secs = ms / 1_000;
    let nanos = (ms % 1_000).saturating_mul(1_000_000);
    let mut out = Vec::new();
    encode_varint(1 << 3, &mut out);
    encode_varint(secs, &mut out);
    if nanos > 0 {
        encode_varint(2 << 3, &mut out);
        encode_varint(nanos, &mut out);
    }
    out
}

fn encode_step_metadata(created_ms: Option<u64>, completed_ms: Option<u64>) -> Vec<u8> {
    let mut out = Vec::new();
    if let Some(c) = created_ms {
        encode_bytes_field(1, &encode_timestamp(c), &mut out);
    }
    if let Some(d) = completed_ms {
        encode_bytes_field(8, &encode_timestamp(d), &mut out);
    }
    out
}

fn encode_user_payload(prompt: &str) -> Vec<u8> {
    let mut item = Vec::new();
    encode_bytes_field(1, prompt.as_bytes(), &mut item);
    let mut user_input = Vec::new();
    encode_bytes_field(2, prompt.as_bytes(), &mut user_input);
    encode_bytes_field(3, &item, &mut user_input);
    let mut payload = Vec::new();
    encode_bytes_field(19, &user_input, &mut payload);
    payload
}

fn encode_tool_payload(call_id: &str) -> Vec<u8> {
    let mut call = Vec::new();
    encode_bytes_field(1, call_id.as_bytes(), &mut call);
    let mut step_data = Vec::new();
    encode_bytes_field(4, &call, &mut step_data);
    let mut payload = Vec::new();
    encode_bytes_field(5, &step_data, &mut payload);
    payload
}

fn write_antigravity_db(
    store_root: &std::path::Path,
    conv_id: &str,
    steps: &[(i64, i64, Option<Vec<u8>>, Option<Vec<u8>>)],
) -> std::path::PathBuf {
    let dir = store_root.join("conversations");
    std::fs::create_dir_all(&dir).unwrap();
    let db_path = dir.join(format!("{conv_id}.db"));
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch(
        "CREATE TABLE steps (
            idx INTEGER PRIMARY KEY,
            step_type INTEGER NOT NULL DEFAULT 0,
            status INTEGER NOT NULL DEFAULT 3,
            metadata BLOB,
            step_payload BLOB
        );",
    )
    .unwrap();
    for (idx, step_type, meta, payload) in steps {
        conn.execute(
            "INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (?1, ?2, ?3, ?4)",
            rusqlite::params![idx, step_type, meta.as_deref(), payload.as_deref()],
        )
        .unwrap();
    }
    db_path
}

fn tool_update(id: &str, status: &str) -> (String, Value) {
    replayed(json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": status}))
}

#[tokio::test]
async fn adopted_antigravity_recovers_exact_turn_and_tool_durations_from_sqlite_db() {
    let tmp = tempfile::tempdir().unwrap();
    let base = 1_797_560_000_000u64;
    // Turn 0: 37,000 ms total, with tool call `call_1` taking 4,200 ms.
    // Turn 1: 12,500 ms total, 0 tool calls.
    write_antigravity_db(
        tmp.path(),
        SID,
        &[
            (
                0,
                14,
                Some(encode_step_metadata(Some(base), None)),
                Some(encode_user_payload("diagnose the bug")),
            ),
            (1, 15, Some(encode_step_metadata(Some(base + 1_000), Some(base + 10_000))), None),
            (
                2,
                132,
                Some(encode_step_metadata(Some(base + 10_100), Some(base + 14_300))),
                Some(encode_tool_payload("call_1")),
            ),
            (3, 15, Some(encode_step_metadata(Some(base + 14_400), Some(base + 37_000))), None),
            (
                4,
                14,
                Some(encode_step_metadata(Some(base + 50_000), None)),
                Some(encode_user_payload("now summarize")),
            ),
            (5, 15, Some(encode_step_metadata(Some(base + 50_500), Some(base + 62_500))), None),
        ],
    );

    let hub = hub();
    let mut homes = hub.harness_homes();
    homes.antigravity = tmp.path().to_path_buf();
    hub.set_harness_homes(homes);
    let session = hub.resolve("chat").unwrap();

    load(
        &hub,
        &session,
        [
            person("diagnose the bug"),
            tool("call_1", "in_progress"),
            tool_update("call_1", "completed"),
            agent("found it"),
            person("now summarize"),
            agent("done"),
        ],
    )
    .await;

    let events = hub.events("chat", 0, 10_000).unwrap();
    let starts: Vec<_> = events.iter().filter(|e| e.kind == "turn_started").collect();
    let ends: Vec<_> = events.iter().filter(|e| e.kind == "turn_end").collect();
    let results: Vec<_> = events.iter().filter(|e| e.kind == "turn_result").collect();
    assert_eq!(starts.len(), 2);
    assert_eq!(ends.len(), 2);
    assert_eq!(results.len(), 2);

    // Turn 0: exact 37,000 ms duration, not untimed.
    assert_eq!(starts[0].at, base);
    assert_eq!(ends[0].at, base + 37_000);
    assert_eq!(results[0].at, base + 37_000);
    assert_eq!(results[0].at - starts[0].at, 37_000);
    assert!(ends[0].msg.get("untimed").is_none());
    assert!(results[0].msg.get("untimed").is_none());

    // Tool call timestamps recovered from step_type=132 metadata.
    let tc_start = events.iter().find(|e| e.kind == "tool_call").unwrap();
    let tc_done = events.iter().find(|e| e.kind == "tool_call_update").unwrap();
    assert_eq!(tc_start.at, base + 10_100);
    assert_eq!(tc_done.at, base + 14_300);

    // Turn 1: exact 12,500 ms duration.
    assert_eq!(starts[1].at, base + 50_000);
    assert_eq!(results[1].at, base + 62_500);
    assert_eq!(results[1].at - starts[1].at, 12_500);
    assert!(results[1].msg.get("untimed").is_none());
}

#[tokio::test]
async fn antigravity_db_matching_handles_coalesced_prompts_repeated_prompts_and_promptless_open() {
    let tmp = tempfile::tempdir().unwrap();
    let base = 1_797_570_000_000u64;
    write_antigravity_db(
        tmp.path(),
        SID,
        &[
            // Prompt-less opening turn (e.g. system step_type=101 + planner step_type=15): 5s.
            (0, 101, Some(encode_step_metadata(Some(base), Some(base + 1))), None),
            (1, 15, Some(encode_step_metadata(Some(base + 100), Some(base + 5_000))), None),
            // Anchor turn 1 with unique tool call: 20s.
            (
                2,
                14,
                Some(encode_step_metadata(Some(base + 10_000), None)),
                Some(encode_user_payload("step one")),
            ),
            (
                3,
                132,
                Some(encode_step_metadata(Some(base + 11_000), Some(base + 15_000))),
                Some(encode_tool_payload("call_a")),
            ),
            (4, 15, Some(encode_step_metadata(Some(base + 15_100), Some(base + 30_000))), None),
            // Back-to-back USER_INPUT steps coalesced into one turn (like consecutive user_message_chunk): 8s.
            (
                5,
                14,
                Some(encode_step_metadata(Some(base + 40_000), None)),
                Some(encode_user_payload("part a")),
            ),
            (
                6,
                14,
                Some(encode_step_metadata(Some(base + 40_500), None)),
                Some(encode_user_payload("part b")),
            ),
            (7, 15, Some(encode_step_metadata(Some(base + 41_000), Some(base + 48_000))), None),
            // Repeated 0-tool prompt "continue" #1: 9s.
            (
                8,
                14,
                Some(encode_step_metadata(Some(base + 60_000), None)),
                Some(encode_user_payload("continue")),
            ),
            (9, 15, Some(encode_step_metadata(Some(base + 61_000), Some(base + 69_000))), None),
            // Anchor turn with unique tool call: 15s.
            (
                10,
                14,
                Some(encode_step_metadata(Some(base + 80_000), None)),
                Some(encode_user_payload("check")),
            ),
            (
                11,
                132,
                Some(encode_step_metadata(Some(base + 82_000), Some(base + 88_000))),
                Some(encode_tool_payload("call_b")),
            ),
            (12, 15, Some(encode_step_metadata(Some(base + 88_500), Some(base + 95_000))), None),
            // Repeated 0-tool prompt "continue" #2 (tail): 11s.
            (
                13,
                14,
                Some(encode_step_metadata(Some(base + 100_000), None)),
                Some(encode_user_payload("continue")),
            ),
            (14, 15, Some(encode_step_metadata(Some(base + 101_000), Some(base + 111_000))), None),
        ],
    );

    let hub = hub();
    let mut homes = hub.harness_homes();
    homes.antigravity = tmp.path().to_path_buf();
    hub.set_harness_homes(homes);
    let session = hub.resolve("chat").unwrap();

    load(
        &hub,
        &session,
        [
            agent("initial summary"),
            person("step one"),
            tool("call_a", "completed"),
            agent("ok1"),
            person("part a "),
            person("part b"),
            agent("ok2"),
            person("continue"),
            agent("ok3"),
            person("check"),
            tool("call_b", "completed"),
            agent("ok4"),
            person("continue"),
            agent("ok5"),
        ],
    )
    .await;

    let events = hub.events("chat", 0, 10_000).unwrap();
    let durations: Vec<u64> = events
        .iter()
        .filter(|e| e.kind == "turn_started")
        .zip(events.iter().filter(|e| e.kind == "turn_result"))
        .map(|(s, e)| e.at - s.at)
        .collect();
    assert_eq!(durations, [5_000, 20_000, 8_000, 9_000, 15_000, 11_000]);
}

#[tokio::test]
async fn missing_corrupt_or_wal_without_shm_db_falls_back_gracefully_as_untimed() {
    // 1. Missing DB (hub() points at /nonexistent).
    let hub1 = hub();
    let s1 = hub1.resolve("chat").unwrap();
    load(&hub1, &s1, [person("hi"), agent("hello")]).await;
    let ev1 = hub1.events("chat", 0, 10_000).unwrap();
    let end1 = ev1.iter().find(|e| e.kind == "turn_end").unwrap();
    let res1 = ev1.iter().find(|e| e.kind == "turn_result").unwrap();
    assert_eq!(end1.msg["untimed"], json!(true));
    assert_eq!(res1.msg["untimed"], json!(true));

    // 2. Corrupt non-SQLite file.
    let tmp = tempfile::tempdir().unwrap();
    let conv_dir = tmp.path().join("conversations");
    std::fs::create_dir_all(&conv_dir).unwrap();
    std::fs::write(conv_dir.join(format!("{SID}.db")), b"not a sqlite database").unwrap();
    let hub2 = hub();
    let mut homes = hub2.harness_homes();
    homes.antigravity = tmp.path().to_path_buf();
    hub2.set_harness_homes(homes);
    let s2 = hub2.resolve("chat").unwrap();
    load(&hub2, &s2, [person("hi"), agent("hello")]).await;
    let ev2 = hub2.events("chat", 0, 10_000).unwrap();
    assert_eq!(ev2.iter().find(|e| e.kind == "turn_result").unwrap().msg["untimed"], json!(true));

    // 3. Valid SQLite DB with malformed protobuf metadata -> untimed, no panic.
    let tmp3 = tempfile::tempdir().unwrap();
    write_antigravity_db(
        tmp3.path(),
        SID,
        &[(0, 14, Some(vec![0xff, 0xff, 0xff, 0xff, 0xff, 0xff]), Some(encode_user_payload("hi")))],
    );
    let hub3 = hub();
    let mut homes = hub3.harness_homes();
    homes.antigravity = tmp3.path().to_path_buf();
    hub3.set_harness_homes(homes);
    let s3 = hub3.resolve("chat").unwrap();
    load(&hub3, &s3, [person("hi"), agent("hello")]).await;
    let ev3 = hub3.events("chat", 0, 10_000).unwrap();
    assert_eq!(ev3.iter().find(|e| e.kind == "turn_result").unwrap().msg["untimed"], json!(true));

    // 4. WAL without -shm: refused without creating -shm, falls back cleanly as untimed.
    let tmp4 = tempfile::tempdir().unwrap();
    let db4 = write_antigravity_db(
        tmp4.path(),
        SID,
        &[(
            0,
            14,
            Some(encode_step_metadata(Some(1_797_560_000_000), None)),
            Some(encode_user_payload("hi")),
        )],
    );
    std::fs::write(format!("{}-wal", db4.display()), b"").unwrap();
    let hub4 = hub();
    let mut homes = hub4.harness_homes();
    homes.antigravity = tmp4.path().to_path_buf();
    hub4.set_harness_homes(homes);
    let s4 = hub4.resolve("chat").unwrap();
    load(&hub4, &s4, [person("hi"), agent("hello")]).await;
    assert!(!std::path::PathBuf::from(format!("{}-shm", db4.display())).exists());
    let ev4 = hub4.events("chat", 0, 10_000).unwrap();
    assert_eq!(ev4.iter().find(|e| e.kind == "turn_result").unwrap().msg["untimed"], json!(true));
}

/// Everything in a store: each file's name, bytes and time of its last change.
fn store_files(db: &std::path::Path) -> Vec<(String, Vec<u8>, std::time::SystemTime)> {
    let mut files: Vec<_> = std::fs::read_dir(db.parent().unwrap())
        .unwrap()
        .map(|entry| {
            let entry = entry.unwrap();
            let path = entry.path();
            let changed = entry.metadata().unwrap().modified().unwrap();
            (entry.file_name().into_string().unwrap(), std::fs::read(path).unwrap(), changed)
        })
        .collect();
    files.sort();
    files
}

fn read_turns(db: &std::path::Path) -> Option<Vec<crate::hub::antigravity_history::DbTurn>> {
    crate::hub::antigravity_history::read_db_turns(db, std::time::Instant::now())
}

/// One prompt and its answer, `took` ms long.
fn one_turn(
    prompt: &str,
    base: u64,
    took: u64,
) -> Vec<(i64, i64, Option<Vec<u8>>, Option<Vec<u8>>)> {
    vec![
        (0, 14, Some(encode_step_metadata(Some(base), None)), Some(encode_user_payload(prompt))),
        (1, 15, Some(encode_step_metadata(Some(base + 1), Some(base + took))), None),
    ]
}

#[test]
fn reading_a_store_changes_and_makes_no_file() {
    let tmp = tempfile::tempdir().unwrap();
    let base = 1_797_580_000_000u64;
    let db = write_antigravity_db(tmp.path(), SID, &one_turn("hi", base, 400));
    // Nobody has it open.
    let before = store_files(&db);
    assert_eq!(read_turns(&db).unwrap()[0].ended_at, Some(base + 400));
    assert_eq!(store_files(&db), before);

    // The agent has it open, with an answer that is only in its write-ahead log.
    let agent = rusqlite::Connection::open(&db).unwrap();
    agent.pragma_update(None, "journal_mode", "wal").unwrap();
    agent
        .execute(
            "INSERT INTO steps (idx, step_type, metadata) VALUES (2, 15, ?1)",
            [encode_step_metadata(Some(base + 500), Some(base + 9_000))],
        )
        .unwrap();
    let names = |files: Vec<(String, Vec<u8>, std::time::SystemTime)>| {
        files.into_iter().map(|(name, ..)| name).collect::<Vec<_>>()
    };
    let before = store_files(&db);
    assert_eq!(names(before.clone()).len(), 3);
    assert_eq!(read_turns(&db).unwrap()[0].ended_at, Some(base + 9_000));
    let after = store_files(&db);
    assert_eq!(names(after.clone()), names(before.clone()));
    // `-shm` is the readers' and writers' shared memory; the database and its log stay as they were.
    for (was, is) in before.iter().zip(&after).filter(|(was, _)| !was.0.ends_with("-shm")) {
        assert_eq!(was, is);
    }
    drop(agent);
}

#[test]
fn a_store_that_takes_too_long_is_given_up() {
    let tmp = tempfile::tempdir().unwrap();
    let db = write_antigravity_db(tmp.path(), SID, &one_turn("hi", 1_797_580_000_000, 400));
    let read = crate::hub::antigravity_history::read_db_turns;
    let began = std::time::Instant::now();
    assert!(read(&db, began).is_some());
    let spent = began.checked_sub(std::time::Duration::from_secs(2)).unwrap();
    assert!(read(&db, spent).is_none());
}

#[tokio::test]
async fn a_short_answer_keeps_its_time_and_a_prompt_without_one_has_none() {
    let tmp = tempfile::tempdir().unwrap();
    let base = 1_797_580_000_000u64;
    let mut steps = one_turn("quick", base, 400);
    // An answer whose step has no time: how long it took is not known.
    steps.push((
        2,
        14,
        Some(encode_step_metadata(Some(base + 5_000), Some(base + 5_000))),
        Some(encode_user_payload("no time")),
    ));
    steps.push((3, 15, None, None));
    write_antigravity_db(tmp.path(), SID, &steps);
    let hub = hub();
    let mut homes = hub.harness_homes();
    homes.antigravity = tmp.path().to_path_buf();
    hub.set_harness_homes(homes);
    let session = hub.resolve("chat").unwrap();
    load(&hub, &session, [person("quick"), agent("yes"), person("no time"), agent("ok")]).await;
    let events = hub.events("chat", 0, 10_000).unwrap();
    let results: Vec<_> = events.iter().filter(|e| e.kind == "turn_result").collect();
    assert_eq!(results[0].at, base + 400);
    assert!(results[0].msg.get("untimed").is_none());
    assert_eq!(results[1].msg["untimed"], json!(true));
}
