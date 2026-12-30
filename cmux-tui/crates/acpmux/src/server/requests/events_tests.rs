//! `_acpmux/events` after a hard stop: the log holds records the saved session does not count.

use super::*;
use crate::store::{EventRecord, MemoryStore, SessionMeta, Store};

/// A chat whose `session.json` was last saved at seq 2 while its log went on to seq 5, as a hard
/// stop leaves it, in a daemon that started without reading chat logs yet (`new_deferred`).
fn hard_stopped() -> Arc<Hub> {
    hard_stopped_with_seen(None)
}

fn hard_stopped_with_seen(seen_seq: Option<u64>) -> Arc<Hub> {
    hard_stopped_with_cursors(seen_seq, seen_seq, None)
}

fn hard_stopped_with_cursors(
    seen_seq: Option<u64>,
    owner_read_through: Option<u64>,
    alice_read_through: Option<u64>,
) -> Arc<Hub> {
    let store = MemoryStore::default();
    let mut read_through = serde_json::Map::new();
    if let Some(seq) = owner_read_through {
        read_through.insert("owner".into(), json!(seq));
    }
    if let Some(seq) = alice_read_through {
        read_through.insert("user_alice".into(), json!(seq));
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": 2, "eventCount": 2, "seenSeq": seen_seq, "readThrough": read_through,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    for seq in 1..=5 {
        let record = EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"text": format!("part {seq}")}),
            host_seq: None,
        };
        store.append("c", &record).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    Hub::new_deferred(config, Box::new(store), crate::mailbox::Mailbox::memory())
}

fn seqs(page: &Value) -> Vec<u64> {
    page["events"].as_array().unwrap().iter().map(|e| e["seq"].as_u64().unwrap()).collect()
}

/// Every page says the chat's count of changes to lines already written (`Store::log_stamp`): the
/// phone keeps older pages on its disk and reads them again only when it differs
/// (cmux-next-ios `AgentChatPageCache`). A reply without the field is an older daemon's, and the
/// phone then keeps none.
#[test]
fn a_page_says_the_logs_stamp() {
    let hub = hard_stopped();
    let page = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "beforeSeq": 4, "limit": 2}),
        None,
    )
    .unwrap();
    assert_eq!(page["logStamp"], json!(hub.page_log_stamp("c")));
    assert!(page["logStamp"].is_u64(), "{}", page["logStamp"]);
}

/// A client that saw seq 3 before the stop (a lag's resync, a reconnect reading its own cursor)
/// reads what came after it, not `cursor_future`, before the chat's log is loaded.
#[test]
fn a_read_past_the_saved_last_seq_gets_the_logs_tail_before_the_log_loads() {
    let hub = hard_stopped();
    let page = handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "afterSeq": 3}), None)
        .expect("the log holds seq 4 and 5: the read is not past the last event");
    assert_eq!(seqs(&page), [4, 5]);
    assert_eq!(page["lastSeq"], 5);
    assert_eq!(page["pageThrough"], 5);

    // A read from inside the saved run says the log's end too, so a cursor moves past it.
    let hub = hard_stopped();
    let page =
        handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "afterSeq": 1}), None).unwrap();
    assert_eq!(seqs(&page), [2, 3, 4, 5]);
    assert_eq!(page["lastSeq"], 5);

    // One truly past the log is still refused.
    let hub = hard_stopped();
    let past = handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "afterSeq": 9}), None)
        .unwrap_err();
    assert!(past.message.contains("cursor_future"), "{}", past.message);
}

#[test]
fn since_seen_reads_after_the_saved_cutover_without_moving_it() {
    let hub = hard_stopped_with_seen(Some(2));
    let page =
        handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "sinceSeen": true}), None)
            .expect("the recap starts after the saved seen cursor");
    assert_eq!(seqs(&page), [3, 4, 5]);
    assert_eq!(page["seenSeq"], 2);
    assert_eq!(page["lastSeq"], 5);
    assert_eq!(page["pageThrough"], 5);
    assert_eq!(hub.resolve("c").unwrap().meta().seen_seq, Some(2));

    let never_focused = hard_stopped_with_seen(None);
    let empty = handle(
        &never_focused,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "sinceSeen": true}),
        None,
    )
    .unwrap();
    assert_eq!(seqs(&empty), Vec::<u64>::new());
    assert_eq!(empty["seenSeq"], Value::Null);
    assert_eq!(empty["lastSeq"], 5);

    let invalid = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "sinceSeen": true, "afterSeq": 1}),
        None,
    )
    .unwrap_err();
    assert!(invalid.message.contains("cannot be combined"), "{}", invalid.message);
}

#[test]
fn since_seen_uses_the_request_reader_cursor_over_legacy_seen_seq() {
    let hub = hard_stopped_with_cursors(Some(4), Some(4), Some(3));
    let owner = crate::hub::presence::Who { id: "owner".into(), name: "Owner".into() };
    hub.presence.view_with_cutover("c", "conn-owner", &owner, true, true, Some(2)).unwrap();
    let owner =
        handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "sinceSeen": true}), None)
            .unwrap();
    assert_eq!(seqs(&owner), [3, 4, 5]);
    assert_eq!(owner["seenSeq"], 2);

    let other = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "sinceSeen": true,
            "_meta": {"acpmux": {"author": {"id": "user_alice", "name": "Alice"}}}}),
        None,
    )
    .unwrap();
    assert_eq!(seqs(&other), [4, 5]);
    assert_eq!(other["seenSeq"], 3);
    hub.presence.leave("c", "conn-owner");
    let away =
        handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "sinceSeen": true}), None)
            .unwrap();
    assert_eq!(away["seenSeq"], 4);
    assert_eq!(seqs(&away), [5]);
}

/// A reader that pages forward on its own (a durable watch on a peer chat, `hub/watch_events.rs`)
/// bounds each page, but a page always carries its first record: a 300 KB tool output was the
/// whole page every time it was asked, past the reader's deadline, and its cursor never moved.
/// With `recordMaxBytes` a record past it goes as a stub that keeps its seq, kind and short
/// fields, and every page moves on.
#[test]
fn a_page_bounded_per_record_moves_past_a_record_larger_than_the_page() {
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": 4, "eventCount": 4,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let huge = "o".repeat(300 * 1024);
    let record = |seq: u64, dir: &str, kind: &str, msg: Value| EventRecord {
        seq,
        at: seq,
        dir: dir.into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    };
    let update = |update: Value| {
        json!({"jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": "c", "update": update}})
    };
    let log = [
        record(
            1,
            "in",
            "tool_call",
            update(json!({"sessionUpdate": "tool_call", "toolCallId": "t"})),
        ),
        record(
            2,
            "in",
            "tool_call_update",
            update(json!({"sessionUpdate": "tool_call_update",
            "toolCallId": "t", "content": [{"type": "content", "content": {"type": "text", "text": huge}}]})),
        ),
        record(
            3,
            "mux",
            "permission_request",
            json!({"permissionId": "p1", "turnId": "u1",
            "toolCall": {"content": [{"type": "text", "text": huge}]}}),
        ),
        record(4, "mux", "turn_result", json!({"turnId": "u1", "pendingPermissions": 1})),
    ];
    for rec in &log {
        store.append("c", rec).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(config, Box::new(store));
    // A watch's page of a peer chat (`watch_events::remote_page`).
    let budget = 64 * 1024;
    let ask = |after: u64| {
        json!({"sessionId": "c", "afterSeq": after, "limit": 256,
        "kinds": ["tool_call", "tool_call_update", "permission_request", "turn_result"],
        "maxBytes": budget, "recordMaxBytes": budget})
    };
    let (mut after, mut pages, mut seen) = (0, 0, Vec::new());
    loop {
        let page = handle(&hub, method::MUX_EVENTS, &ask(after), None).unwrap();
        pages += 1;
        let events = page["events"].as_array().unwrap();
        assert!(!events.is_empty() && pages <= 4, "page {pages} after {after} moved nothing");
        for e in events {
            let bytes = e.to_string().len();
            assert!(bytes <= budget, "seq {} came whole: {bytes} bytes", e["seq"]);
            seen.push(e.clone());
        }
        after = page["pageThrough"].as_u64().unwrap();
        if page["hasMore"] != true {
            break;
        }
    }
    assert_eq!(seen.iter().map(|e| e["seq"].as_u64().unwrap()).collect::<Vec<_>>(), [1, 2, 3, 4]);
    // The stubs say what they left out, and keep what names them.
    let msg = |i: usize| seen[i]["msg"].clone();
    assert!(seen[1].to_string().contains("omitted"), "{}", seen[1]);
    assert_eq!(seen[1]["kind"], "tool_call_update");
    assert_eq!(msg(2)["permissionId"], "p1", "{}", seen[2]);
    assert_eq!(msg(2)["turnId"], "u1");
    assert_eq!(msg(3)["pendingPermissions"], 1, "a small record goes whole");
}

/// One page of chat `c`, holding `log`, as a durable watch on a peer asks for it.
fn watch_page(log: &[EventRecord], ask: Value) -> Value {
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": log.len(), "eventCount": log.len(),
    }))
    .unwrap();
    store.save(&meta).unwrap();
    for rec in log {
        store.append("c", rec).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(config, Box::new(store));
    let mut params = json!({"sessionId": "c", "afterSeq": 0, "limit": 256,
        "kinds": ["agent_message_chunk", "permission_request", "turn_result"],
        "maxBytes": 64 * 1024, "recordMaxBytes": 64 * 1024});
    params.as_object_mut().unwrap().extend(ask.as_object().unwrap().clone());
    handle(&hub, method::MUX_EVENTS, &params, None).unwrap()
}

/// A stub is a stub of its own size: a record of 300 short fields made an 81 KB "stub", past
/// the page it was cut for. It keeps its ids first, then fields while they fit, and says it
/// left some out.
#[test]
fn a_stub_stays_under_its_own_budget_and_keeps_its_ids() {
    let mut msg = serde_json::Map::new();
    for n in 0..300 {
        msg.insert(format!("field{n:03}"), json!("f".repeat(256)));
    }
    msg.insert("permissionId".into(), json!("p1"));
    msg.insert("toolCall".into(), json!({"content": "x".repeat(70 * 1024)}));
    let rec = EventRecord {
        seq: 1,
        at: 1,
        dir: "mux".into(),
        kind: "permission_request".into(),
        msg: Value::Object(msg),
        host_seq: None,
    };
    let page = watch_page(&[rec], json!({}));
    let stub = &page["events"][0]["msg"];
    let bytes = stub.to_string().len();
    assert!(bytes <= 8 * 1024, "the stub is {bytes} bytes");
    assert_eq!(stub["permissionId"], "p1");
    assert_eq!(stub.pointer("/_meta/acpmux/omitted/truncated"), Some(&json!(true)));
}

/// A durable watch with `--match` reads a peer's reply chunks for its text: an 80 KiB reply
/// holding "finished" came as a stub with no text, and the watch moved past it and never woke.
/// The serving side checks the whole text, past the stub's kept ends too.
#[test]
fn a_stubbed_reply_chunk_says_whether_its_whole_text_matched() {
    let text = format!("{}finished{}", "a".repeat(40 * 1024), "b".repeat(40 * 1024));
    let chunk = EventRecord {
        seq: 1,
        at: 1,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c",
            "update": {"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text}}}}),
        host_seq: None,
    };
    let done = EventRecord {
        seq: 2,
        at: 2,
        dir: "mux".into(),
        kind: "turn_result".into(),
        msg: json!({"turnId": "u1"}),
        host_seq: None,
    };
    let log = [chunk, done];
    let page = watch_page(&log, json!({"match": "finished"}));
    let omitted = &page["events"][0]["msg"]["_meta"]["acpmux"]["omitted"];
    assert_eq!(omitted["matched"], true, "{omitted}");
    assert!(omitted["textHead"].as_str().unwrap().starts_with("aaa"));
    assert!(omitted["textTail"].as_str().unwrap().ends_with("bbb"));
    assert!(page["events"][0]["msg"].to_string().len() <= 8 * 1024);
    assert_eq!(page["events"][1]["msg"]["turnId"], "u1");
    let page = watch_page(&log, json!({"match": "never said"}));
    assert_eq!(page["events"][0]["msg"]["_meta"]["acpmux"]["omitted"]["matched"], false);
}

/// Codex review of #40885, F1: `_acpmux/events` took a `match` of any length, and every stub keeps
/// that much of its text's ends, so one multi-megabyte pattern defeated the page bounds. A match
/// past `MAX_MATCH_BYTES` is refused, as `watch_add` refuses it.
#[test]
fn a_match_past_the_cap_is_refused() {
    let hub = hard_stopped();
    let pattern = "m".repeat(4 << 20);
    let err = handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "match": pattern}), None)
        .expect_err("a 4 MiB match was taken");
    assert!(err.message.contains("match is at most"), "{}", err.message);
    // The longest one taken still reads.
    let longest = "m".repeat(crate::hub::MAX_MATCH_BYTES);
    handle(&hub, method::MUX_EVENTS, &json!({"sessionId": "c", "match": longest}), None).unwrap();
}

/// The phone's older page of a chat with a 2 MB command log in it (cmux-next-ios
/// `chat_older_page`): a page always carries its first record whole, so the page was the 256 KiB
/// asked plus the whole log, on the wire and in the parse. With `toolOutputMaxBytes` the log goes
/// cut to its head, marked with the record's size and seq, and a read of that one seq (the
/// person opening the output) gets it whole. A reader that does not ask gets it whole as before.
#[test]
fn a_page_cuts_an_oversized_tool_output_and_the_record_reads_whole_on_its_own() {
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": 3, "eventCount": 3,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let log: String = (0..60_000).map(|i| format!("step {i} ok\n")).collect();
    assert!(log.len() > 600 * 1024);
    let update = |update: Value| {
        json!({"jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": "c", "update": update}})
    };
    let records = [
        (1, "mux", "user_message", json!({"turnId": "u1", "text": "build it"})),
        (
            2,
            "in",
            "tool_call",
            update(
                json!({"sessionUpdate": "tool_call", "toolCallId": "t", "title": "swift build"}),
            ),
        ),
        (
            3,
            "in",
            "tool_call_update",
            update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t",
            "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": log}}]})),
        ),
    ];
    for (seq, dir, kind, msg) in records {
        let rec =
            EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, host_seq: None };
        store.append("c", &rec).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(config, Box::new(store));
    let older = |cut: Option<u64>| {
        let mut ask = json!({"sessionId": "c", "beforeSeq": 4, "limit": 400,
            "maxBytes": 256 * 1024, "kinds": ["transcript"]});
        if let Some(cut) = cut {
            ask["toolOutputMaxBytes"] = json!(cut);
        }
        handle(&hub, method::MUX_EVENTS, &ask, None).unwrap()
    };

    let whole = older(None);
    assert!(whole.to_string().len() > log.len(), "a reader that does not ask reads the log whole");

    let page = older(Some(64 * 1024));
    assert_eq!(seqs(&page), [1, 2, 3]);
    let wire = page.to_string().len();
    assert!(wire < 96 * 1024, "the page is {wire} bytes");
    let cut = &page["events"][2]["msg"]["params"]["update"];
    assert_eq!(cut["_meta"]["acpmux"]["cut"]["seq"], 3);
    assert!(cut["_meta"]["acpmux"]["cut"]["bytes"].as_u64().unwrap() > log.len() as u64);
    let head = cut["content"][0]["content"]["text"].as_str().unwrap();
    assert!(log.starts_with(head) && !head.is_empty());

    // The person opens the output: that one record, whole.
    let full = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "afterSeq": 2, "limit": 1}),
        None,
    )
    .unwrap();
    assert_eq!(seqs(&full), [3]);
    let update = &full["events"][0]["msg"]["params"]["update"];
    assert_eq!(update["content"][0]["content"]["text"].as_str(), Some(log.as_str()));
    assert!(update.pointer("/_meta/acpmux/cut").is_none());
}

/// The phone's open of a chat whose newest turn is short and whose turn before it is one long
/// streamed answer (Aziz, 2026-12-06: the chat opened on one turn, a third of the screen empty).
/// As logged, the open's 400 records hold the short turn and the tail of that answer, which a
/// page that starts at its first prompt drops. With `joinChunks` each run of chunks is one
/// record, so the same read holds the short turn, the whole answer and the turns before it, and
/// each joined record names where its run starts, so the page before it reads from there.
#[test]
fn a_page_joins_a_streamed_replys_chunks_and_holds_the_turns_before_it() {
    let mut records: Vec<EventRecord> = Vec::new();
    let mut append = |dir: &str, kind: &str, msg: Value| {
        let seq = records.len() as u64 + 1;
        records.push(EventRecord {
            seq,
            at: seq,
            dir: dir.into(),
            kind: kind.into(),
            msg,
            host_seq: None,
        });
        seq
    };
    let chunk = |kind: &str, text: &str| {
        json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c",
            "update": {"sessionUpdate": kind, "messageId": "m", "content": {"type": "text", "text": text}}}})
    };
    let mut prompts = Vec::new();
    for turn in 0..10 {
        prompts.push(append(
            "mux",
            "user_message",
            json!({"turnId": format!("t{turn}"), "text": "why"}),
        ));
        append("in", "agent_message_chunk", chunk("agent_message_chunk", "because "));
        append("in", "agent_message_chunk", chunk("agent_message_chunk", "of the frame"));
        append("mux", "turn_result", json!({"turnId": format!("t{turn}"), "status": "completed"}));
    }
    let long_prompt =
        append("mux", "user_message", json!({"turnId": "long", "text": "write it all"}));
    append("in", "agent_thought_chunk", chunk("agent_thought_chunk", "First "));
    let first_word =
        append("in", "agent_thought_chunk", chunk("agent_thought_chunk", "the plan.")) + 1;
    let mut answer = String::new();
    let mut last_word = 0;
    for word in 0..3_000 {
        let text = if word % 40 == 39 { "end.\n\n".to_owned() } else { format!("part {word} ") };
        answer += &text;
        last_word = append("in", "agent_message_chunk", chunk("agent_message_chunk", &text));
    }
    append("mux", "turn_result", json!({"turnId": "long", "status": "completed"}));
    let short_prompt = append("mux", "user_message", json!({"turnId": "short", "text": "vgg"}));
    append("in", "agent_message_chunk", chunk("agent_message_chunk", "Done."));
    let end = append("mux", "turn_result", json!({"turnId": "short", "status": "completed"}));
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": end, "eventCount": end,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    for record in &records {
        store.append("c", record).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(config, Box::new(store));
    let open = |join: bool| {
        let mut ask = json!({"sessionId": "c", "beforeSeq": end + 1, "limit": 400,
            "maxBytes": 128 * 1024, "kinds": ["transcript"]});
        if join {
            ask["joinChunks"] = json!(true);
        }
        handle(&hub, method::MUX_EVENTS, &ask, None).unwrap()
    };
    let text = |event: &Value| {
        event["msg"]["params"]["update"]["content"]["text"].as_str().unwrap_or("").to_owned()
    };

    // As logged: the page starts inside the long answer, so the short turn is its only whole turn.
    let logged = open(false);
    let seen = seqs(&logged);
    assert!(seen.contains(&short_prompt) && !seen.contains(&long_prompt), "as logged: {seen:?}");
    assert!(
        logged["events"].as_array().unwrap().iter().all(|e| e["msg"].get("_joinedFrom").is_none())
    );

    let joined = open(true);
    let seen = seqs(&joined);
    assert!(seen.contains(&long_prompt), "the long turn's prompt is in the page: {seen:?}");
    for prompt in &prompts {
        assert!(seen.contains(prompt), "the turns before it are in the page: {seen:?}");
    }
    assert_eq!(joined["hasMore"], false);
    assert!(joined.to_string().len() < 128 * 1024);
    let events = joined["events"].as_array().unwrap();
    // The answer's text is whole and in order, in records that each name where their run starts.
    let words: Vec<&Value> = events
        .iter()
        .filter(|e| {
            e["kind"] == "agent_message_chunk"
                && e["seq"].as_u64().is_some_and(|s| s >= first_word && s <= last_word)
        })
        .collect();
    assert!(words.len() < 8, "the answer is {} records", words.len());
    assert_eq!(words.iter().map(|e| text(e)).collect::<String>(), answer);
    assert_eq!(words[0]["msg"]["_joinedFrom"], first_word);
    assert_eq!(words.last().unwrap()["seq"], last_word);
    for pair in words.windows(2) {
        assert_eq!(
            pair[1]["msg"]["_joinedFrom"].as_u64().unwrap(),
            pair[0]["seq"].as_u64().unwrap() + 1
        );
    }
    // A thought is not joined into the words after it, nor a turn's words into another turn's.
    let thought: Vec<&Value> =
        events.iter().filter(|e| e["kind"] == "agent_thought_chunk").collect();
    assert_eq!(thought.len(), 1);
    assert_eq!(text(thought[0]), "First the plan.");
    let first_turn: Vec<String> = events
        .iter()
        .filter(|e| e["seq"].as_u64().is_some_and(|s| s > prompts[0] && s < prompts[1]))
        .filter(|e| e["kind"] == "agent_message_chunk")
        .map(text)
        .collect();
    assert_eq!(first_turn, ["because of the frame"]);

    // The page before a joined record reads from where its run starts: nothing twice, nothing lost.
    let tail = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "beforeSeq": last_word + 1, "limit": 2, "maxBytes": 128 * 1024,
            "kinds": ["transcript"], "joinChunks": true}),
        None,
    )
    .unwrap();
    assert_eq!(tail["hasMore"], true);
    let tail_events = tail["events"].as_array().unwrap();
    let from = tail_events[0]["msg"]["_joinedFrom"]
        .as_u64()
        .unwrap_or(tail_events[0]["seq"].as_u64().unwrap());
    let before = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "c", "beforeSeq": from, "afterSeq": first_word - 1, "limit": 400,
            "maxBytes": 128 * 1024, "kinds": ["transcript"], "joinChunks": true}),
        None,
    )
    .unwrap();
    let both: String = before["events"]
        .as_array()
        .unwrap()
        .iter()
        .chain(tail_events)
        .filter(|e| e["kind"] == "agent_message_chunk")
        .map(text)
        .collect();
    assert_eq!(both, answer);
}

/// Bytes this thread has read (Linux `rchar`): other tests' reads are not counted.
fn read_bytes() -> u64 {
    std::fs::read_to_string("/proc/thread-self/io")
        .ok()
        .and_then(|io| {
            io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

/// A chat on disk whose newest records are `filler` raw harness lines, a page's transcript kinds
/// sparse among them: 200 reply chunks, then that many lines the transcript page skips.
fn sparse_tail_chat(filler: u64) -> (std::path::PathBuf, Arc<Hub>) {
    let root = std::env::temp_dir().join(format!("acpmux-page-replies-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let writer = crate::store::LocalStore::new(sessions.clone(), 8 << 20).unwrap();
    let mut seq = 0;
    let line = "x".repeat(1000);
    for n in 0..200 + filler {
        seq += 1;
        let (kind, msg) = if n < 200 {
            let update = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "word "}});
            (
                "agent_message_chunk",
                json!({"method": "session/update", "params": {"sessionId": "a", "update": update}}),
            )
        } else {
            ("claude.stream_event", json!({"line": line}))
        };
        let record =
            EventRecord { seq, at: seq, dir: "in".into(), kind: kind.into(), msg, host_seq: None };
        writer.append("c", &record).unwrap();
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        "lastSeq": seq, "eventCount": seq,
    }))
    .unwrap();
    writer.save(&meta).unwrap();
    writer.flush().unwrap();
    drop(writer);
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::LocalStore::new(sessions, 8 << 20).unwrap();
    (root, Hub::new_deferred(config, Box::new(store), crate::mailbox::Mailbox::memory()))
}

/// The app's ask for a chat's newest transcript page, as it sends it.
fn newest_transcript_page() -> Value {
    json!({
        "_meta": {"acpmux": {"personVerified": true, "via": "app"}},
        "sessionId": "c", "beforeSeq": 9007199254740991u64, "limit": 400, "maxBytes": 131072,
        "kinds": ["transcript", "available_commands_update", "usage_update", "config_option_update", "bookmarks"],
    })
}

/// The app asks for a chat's newest page again and again while nothing is appended
/// (cmuxterm-hq#13733: 45 asks read 159 MB in 30 s). The same ask of an unchanged log is answered
/// as it was, with no read; an append makes the next ask read the log and see the new record.
#[test]
fn an_unchanged_chats_newest_page_asked_again_reads_nothing() {
    if !cfg!(target_os = "linux") {
        return; // A thread's reads are counted on Linux only.
    }
    let (root, hub) = sparse_tail_chat(8_000);
    let ask = newest_transcript_page();
    let first_read = read_bytes();
    let first = handle(&hub, method::MUX_EVENTS, &ask, None).unwrap();
    let first_read = read_bytes() - first_read;
    assert_eq!(first["events"].as_array().unwrap().len(), 200);
    assert!(first_read > 4 << 20, "the first ask reads back past the filler: {first_read}");

    let again_read = read_bytes();
    let again = handle(&hub, method::MUX_EVENTS, &ask, None).unwrap();
    let again_read = read_bytes() - again_read;
    assert_eq!(again, first);
    assert!(again_read < 64 << 10, "the same ask read {again_read} bytes of an unchanged log");

    // An authenticated caller can reuse the scan. Its receipt is checked against its own
    // identity, separately from the caller-independent page.
    let lane_read = read_bytes();
    let lane_page = handle(&hub, method::MUX_EVENTS, &ask, Some("lane")).unwrap();
    assert_eq!(lane_page, first);
    assert!(read_bytes() - lane_read < 64 << 10);

    let s = hub.resolve("c").unwrap();
    let update =
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "new"}});
    let appended = hub.append(
        &s,
        "in",
        "agent_message_chunk",
        json!({"method": "session/update", "params": {"sessionId": "a", "update": update}}),
    );
    let after = handle(&hub, method::MUX_EVENTS, &ask, None).unwrap();
    assert_eq!(after["lastSeq"], appended.seq);
    assert_eq!(seqs(&after).last(), Some(&appended.seq), "the page holds the appended record");
    let _ = std::fs::remove_dir_all(&root);
}

/// A chat on disk of `turns` reply chunks of about 2 KB each, as `sparse_tail_chat` makes one.
fn chat_of(turns: u64) -> (std::path::PathBuf, Arc<Hub>) {
    let root = std::env::temp_dir().join(format!("acpmux-page-history-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let writer = crate::store::LocalStore::new(sessions.clone(), 8 << 20).unwrap();
    let text = "word ".repeat(400);
    for seq in 1..=turns {
        let update = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}});
        let record = EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"method": "session/update", "params": {"sessionId": "a", "update": update}}),
            host_seq: None,
        };
        writer.append("c", &record).unwrap();
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        "lastSeq": turns, "eventCount": turns,
    }))
    .unwrap();
    writer.save(&meta).unwrap();
    writer.flush().unwrap();
    drop(writer);
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::LocalStore::new(sessions, 8 << 20).unwrap();
    (root, Hub::new_deferred(config, Box::new(store), crate::mailbox::Mailbox::memory()))
}

/// hq#14027: the bytes of a chat's newest page at 1x and 10x history, asked as a Cloud chat's
/// page reached acpmux before `agent-session-page-bytes-v1` (no `maxBytes`: the 1 MiB default)
/// and with the pane's own 128 KiB budget, which a local chat's page always carried. Prints one
/// `cloud-page-bytes` line per cell; the budgeted page stays the same size as history grows.
#[test]
fn a_chats_newest_page_with_the_panes_budget_stays_constant_with_history() {
    let page = |hub: &Arc<Hub>, budget: Option<u64>| {
        let mut ask = newest_transcript_page();
        match budget {
            Some(bytes) => ask["maxBytes"] = json!(bytes),
            None => {
                ask.as_object_mut().unwrap().remove("maxBytes");
            }
        }
        serde_json::to_vec(&handle(hub, method::MUX_EVENTS, &ask, None).unwrap()).unwrap().len()
    };
    let mut budgeted = Vec::new();
    for (history, turns) in [("1x", 100), ("10x", 1000)] {
        let (root, hub) = chat_of(turns);
        let before = page(&hub, None);
        let after = page(&hub, Some(131_072));
        println!(
            "cloud-page-bytes history={history} records={turns} before={before} after={after}"
        );
        let _ = std::fs::remove_dir_all(&root);
        assert!(after <= 131_072 + 4096, "{history}: {after}");
        budgeted.push((before, after));
    }
    let (before_10x, after_10x) = budgeted[1];
    assert!(before_10x > after_10x, "10x history: {before_10x} vs {after_10x}");
    assert!(after_10x <= budgeted[0].1.max(131_072) + 4096, "the budgeted page grew: {budgeted:?}");
}

/// The app's tail-first ask (`beforeSeq` past the end) of a chat whose log ends in records of a
/// kind it did not ask for: the page holds to `lastSeq`, so the phone never reads again to confirm
/// it is current. It used to stop at the page's newest transcript record, short of `lastSeq`.
#[test]
fn the_newest_page_asked_past_the_end_holds_to_the_logs_last_record() {
    let (root, hub) = sparse_tail_chat(3);
    let last = 203;
    for limit in [400, 10] {
        let mut ask = newest_transcript_page();
        ask["limit"] = json!(limit);
        let page = handle(&hub, method::MUX_EVENTS, &ask, None).unwrap();
        assert_eq!(page["lastSeq"], json!(last), "{page}");
        assert_eq!(*seqs(&page).last().unwrap(), 200, "the filler after it is not transcript");
        assert_eq!(page["pageThrough"], json!(last), "limit {limit}: {}", page["hasMore"]);
    }
    // A page of older records, or a forward one with more to read, holds to its own last record.
    for extra in [json!({"beforeSeq": 150}), json!({"beforeSeq": last}), json!({"afterSeq": 0})] {
        let mut ask = newest_transcript_page();
        ask.as_object_mut().unwrap().remove("beforeSeq");
        ask["limit"] = json!(10);
        ask.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        let page = handle(&hub, method::MUX_EVENTS, &ask, None).unwrap();
        let held = seqs(&page);
        assert_eq!(page["pageThrough"], json!(held.last().unwrap()), "{extra}");
        assert!(*held.last().unwrap() < last, "{extra}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// Immutable historical pages (`beforeSeq <= lastSeq` and `turns` with `cursor <= lastSeq`) stay
/// cached in `PageReplies` as new records append at the tail (updating `lastSeq` in the reply),
/// while tail pages and `promptIndex` still invalidate on tail appends.
#[test]
fn historical_pages_stay_cached_while_tail_grows_and_refresh_last_seq() {
    let (root, hub) = chat_of(24);
    let session = hub.resolve("c").unwrap();
    let initial_last = session.read_meta(|m| m.last_seq);
    assert!(initial_last >= 20, "expected >= 20 initial records, got {initial_last}");
    let bound = initial_last - 6;

    // 1. Prime historical `beforeSeq` page and historical `turns` window strictly before `last`.
    let hist_ask = json!({
        "sessionId": "c",
        "beforeSeq": bound,
        "limit": 10,
        "maxBytes": 131_072,
        "kinds": ["transcript"],
    });
    let first_hist = handle(&hub, method::MUX_EVENTS, &hist_ask, None).unwrap();
    assert_eq!(first_hist["lastSeq"], json!(initial_last));
    let hist_through = first_hist["pageThrough"].clone();
    let hist_events = first_hist["events"].clone();

    let turns_ask = json!({
        "sessionId": "c",
        "turns": 2,
        "cursor": format!("w1.{bound}"),
        "limit": 100,
        "maxBytes": 131_072,
        "kinds": ["transcript"],
    });
    let first_turns = handle(&hub, method::MUX_EVENTS, &turns_ask, None).unwrap();
    assert_eq!(first_turns["lastSeq"], json!(initial_last));
    let turns_events = first_turns["events"].clone();

    // Also prime a tail page (`beforeSeq: u64::MAX`) and a `promptIndex` page.
    let tail_ask = newest_transcript_page();
    let first_tail = handle(&hub, method::MUX_EVENTS, &tail_ask, None).unwrap();
    assert_eq!(first_tail["lastSeq"], json!(initial_last));

    let index_ask = json!({
        "sessionId": "c",
        "promptIndex": true,
        "beforeSeq": bound,
        "limit": 10,
        "maxBytes": 131_072,
    });
    let _ = handle(&hub, method::MUX_EVENTS, &index_ask, None).unwrap();

    // 2. Append new records at the tail (same log_stamp, higher lastSeq).
    for i in 1..=5u64 {
        hub.append(
            &session,
            "in",
            "agent_message_chunk",
            json!({
                "jsonrpc": "2.0",
                "method": method::SESSION_UPDATE,
                "params": {
                    "sessionId": "c",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": format!("tail {i}")}
                    }
                }
            }),
        );
    }
    let grown_last = session.read_meta(|m| m.last_seq);
    assert_eq!(grown_last, initial_last + 5);

    // 3. Historical `beforeSeq` and `cursor` pages MUST hit cache with 0 parsed lines and refreshed `lastSeq`.
    let parsed_before = crate::store::PARSED_LINES.with(|n| n.get());
    let second_hist = handle(&hub, method::MUX_EVENTS, &hist_ask, None).unwrap();
    let parsed_after_hist = crate::store::PARSED_LINES.with(|n| n.get());
    assert_eq!(
        parsed_after_hist, parsed_before,
        "historical beforeSeq page must hit PageReplies without re-scanning the log"
    );
    assert_eq!(second_hist["events"], hist_events);
    assert_eq!(second_hist["pageThrough"], hist_through);
    assert_eq!(second_hist["lastSeq"], json!(grown_last));

    let second_turns = handle(&hub, method::MUX_EVENTS, &turns_ask, None).unwrap();
    let parsed_after_turns = crate::store::PARSED_LINES.with(|n| n.get());
    assert_eq!(
        parsed_after_turns, parsed_after_hist,
        "historical cursor turn window must hit PageReplies without re-scanning the log"
    );
    assert_eq!(second_turns["events"], turns_events);
    assert_eq!(second_turns["lastSeq"], json!(grown_last));

    // 4. Tail page MUST invalidate and include the newly appended records.
    let second_tail = handle(&hub, method::MUX_EVENTS, &tail_ask, None).unwrap();
    assert_eq!(second_tail["lastSeq"], json!(grown_last));
    assert_eq!(*seqs(&second_tail).last().unwrap(), grown_last);

    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn full_access_non_spoken_permission_auto_page_is_cached_with_zero_reparse() {
    let (root, hub) = chat_of(8);
    let session = hub.resolve("c").unwrap();
    hub.append(
        &session,
        "mux",
        "permission_auto",
        json!({
            "fullAccess": "full-access",
            "optionId": "allow",
            "permissionId": "p1",
            "request": {"sessionId": "c", "toolCall": {"title": "run_command", "rawInput": {"cmd": "ls"}}}
        }),
    );
    let ask = newest_transcript_page();
    let first = handle_serialized(&hub, &ask, None, None).unwrap();
    assert!(first.starts_with("{\"lastSeq\":"), "serialized reply must lead with lastSeq");
    let parsed_before = crate::store::PARSED_LINES.with(|n| n.get());
    let second = handle_serialized(&hub, &ask, None, None).unwrap();
    let parsed_after = crate::store::PARSED_LINES.with(|n| n.get());
    assert_eq!(parsed_after, parsed_before, "repeat read must hit PageReplies with 0 parsed lines");
    assert!(Arc::ptr_eq(&first, &second), "exact cache hit must share Arc<String>");
    let _ = std::fs::remove_dir_all(root);
}
