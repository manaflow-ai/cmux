//! `_acpmux/events` with `lean: true` (`hub/lean.rs`): the page without what no reader draws,
//! folding to what the whole page folds to.

use super::*;
use crate::store::{EventRecord, MemoryStore, SessionMeta, Store};
use std::collections::BTreeMap;

const SUBAGENT: &str = "sub-1";

fn update(seq: u64, update: Value) -> EventRecord {
    let kind = update["sessionUpdate"].as_str().unwrap().to_owned();
    let msg = json!({"jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": "agent-own-id", "update": update}});
    EventRecord { seq, at: 1000 + seq, dir: "in".into(), kind, msg, host_seq: None }
}

fn mux(seq: u64, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: 1000 + seq, dir: "mux".into(), kind: kind.into(), msg, host_seq: None }
}

fn text(text: &str) -> Value {
    json!([{"type": "content", "content": {"type": "text", "text": text}}])
}

/// A Codex turn as its log holds it: a command whose output snapshots the store and an earlier
/// page fold left notes on, a command still running with only its increment, titles and plan
/// limits a newer one replaces, a subagent's reply and a pi command's appended output.
fn records() -> Vec<EventRecord> {
    let mut sub_chunk = update(
        13,
        json!({"sessionUpdate": "agent_message_chunk", "messageId": "m1",
            "content": {"type": "text", "text": "subagent says"}}),
    );
    sub_chunk.msg["params"]["_meta"] = json!({"acpmux": {"subagent": SUBAGENT}});
    vec![
        mux(1, "user_message", json!({"promptId": "p1", "turnId": "t1", "text": "go"})),
        update(
            2,
            json!({"sessionUpdate": "tool_call", "toolCallId": "c1", "kind": "execute",
                "title": "ls", "status": "in_progress",
                "rawInput": {"command": "ls", "commandLine": "/bin/zsh -lc ls", "cwd": "/w"},
                "locations": [
                    {"path": "/w/a", "_meta": {"acpmux": {"canonicalPath": "/w/a"}}},
                    {"path": "/w/b", "line": 3,
                        "_meta": {"acpmux": {"canonicalPath": "/real/w/b"}}}]}),
        ),
        update(
            3,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1",
                "content": text("a\n"), "_meta": {"terminal_output_delta": {"data": "a\n"}}}),
        ),
        update(
            4,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1",
                "_meta": {"acpmux": {"supersededContent": 40, "droppedOutputDelta": 2}}}),
        ),
        update(
            5,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1",
                "_meta": {"acpmux": {"supersededContent": 40},
                    "terminal_output_delta": {"data": "b\n"}}}),
        ),
        update(6, json!({"sessionUpdate": "session_info_update", "title": "old title"})),
        mux(7, "usage_limits", json!({"usageLimits": {"plan": "pro", "windows": []}})),
        update(
            8,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed",
                "content": text("a\nb\n"), "_meta": {"terminal_output_delta": {"data": ""}}}),
        ),
        update(
            9,
            json!({"sessionUpdate": "tool_call", "toolCallId": "c2", "kind": "execute",
                "title": "tail -f log", "status": "in_progress",
                "rawInput": {"command": "tail -f log", "commandLine": "/bin/zsh -lc 'tail -f log'"}}),
        ),
        update(
            10,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c2",
                "_meta": {"terminal_output_delta": {"data": "running\n"}}}),
        ),
        update(11, json!({"sessionUpdate": "session_info_update", "title": "new title"})),
        mux(12, "usage_limits", json!({"usageLimits": {"plan": "pro", "windows": [{"id": "w"}]}})),
        sub_chunk,
        update(
            14,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c3", "status": "completed",
                "_meta": {"terminal_output": {"data": "pi output\n"}}}),
        ),
    ]
}

fn hub() -> Arc<Hub> {
    let store = MemoryStore::default();
    let records = records();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "lastSeq": records.len(), "eventCount": records.len(),
    }))
    .unwrap();
    store.save(&meta).unwrap();
    for record in &records {
        store.append("c", record).unwrap();
    }
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    Hub::new_deferred(config, Box::new(store), crate::mailbox::Mailbox::memory())
}

fn read(hub: &Arc<Hub>, extra: Value) -> Value {
    let mut params = json!({"sessionId": "c", "limit": 100, "kinds": ["transcript"]});
    for (key, value) in extra.as_object().unwrap() {
        params[key] = value.clone();
    }
    handle(hub, method::MUX_EVENTS, &params, None).unwrap()
}

/// The phone's history page: newest first, bounded by bytes.
fn page(hub: &Arc<Hub>, lean: bool) -> Value {
    read(hub, json!({"beforeSeq": 1000, "maxBytes": 1 << 20, "lean": lean}))
}

fn events(page: &Value) -> &Vec<Value> {
    page["events"].as_array().unwrap()
}

fn seqs(page: &Value) -> Vec<u64> {
    events(page).iter().map(|e| e["seq"].as_u64().unwrap()).collect()
}

fn by_seq(page: &Value, seq: u64) -> &Value {
    events(page).iter().find(|e| e["seq"] == seq).unwrap()
}

/// What a reader draws from a page, folded as the phone and the web client fold it
/// (cmux-next-ios `ACPModel`, `AcpmuxRecords`): each call's fields replaced when present, pi's
/// output appended, the newest title, every message, and each record's time it draws from.
fn drawn(page: &Value) -> Value {
    let mut calls: BTreeMap<String, serde_json::Map<String, Value>> = BTreeMap::new();
    let mut title = Value::Null;
    let mut lines = Vec::new();
    for event in events(page) {
        let kind = event["kind"].as_str().unwrap();
        if event["dir"] == "mux" {
            if kind != "usage_limits" {
                lines.push(json!([event["seq"], event["at"], kind, event["msg"]]));
            }
            continue;
        }
        let update = &event["msg"]["params"]["update"];
        let owner = event["msg"]["params"]["_meta"]["acpmux"]["subagent"].clone();
        match kind {
            "tool_call" | "tool_call_update" => {
                let call =
                    calls.entry(update["toolCallId"].as_str().unwrap().to_owned()).or_default();
                call.insert("owner".into(), owner);
                for field in ["title", "kind", "status", "content", "rawOutput"] {
                    if let Some(value) = update.get(field) {
                        call.insert(field.into(), value.clone());
                    }
                }
                if let Some(command) = update.pointer("/rawInput/command") {
                    call.insert("command".into(), command.clone());
                }
                if let Some(locations) = update.get("locations").and_then(Value::as_array) {
                    let shown: Vec<Value> =
                        locations.iter().map(|l| json!([l["path"], l["line"]])).collect();
                    call.insert("locations".into(), json!(shown));
                }
                if let Some(cut) = update.pointer("/_meta/acpmux/cut") {
                    call.insert("cut".into(), cut.clone());
                }
                if let Some(Value::String(part)) = update.pointer("/_meta/terminal_output/data") {
                    let so_far = call.entry("terminalOutput").or_insert_with(|| json!(""));
                    *so_far = json!(format!("{}{part}", so_far.as_str().unwrap()));
                }
            }
            "session_info_update" => {
                if let Some(t) = update.get("title") {
                    title = t.clone();
                }
            }
            _ => lines.push(json!([event["seq"], event["at"], owner, update])),
        }
    }
    json!({"calls": calls, "title": title, "lines": lines})
}

/// The phone's lean page leaves out what no reader draws and draws the same chat.
#[test]
fn a_lean_page_draws_what_the_whole_page_draws_without_what_no_reader_reads() {
    let hub = hub();
    let whole = page(&hub, false);
    let lean = page(&hub, true);

    assert_eq!(lean["lean"], json!(true));
    assert!(whole.get("lean").is_none(), "a page that did not ask says nothing: {whole}");
    assert_eq!(drawn(&lean), drawn(&whole));

    // Left out: an update that says only what was left out of it, one whose output a newer one
    // holds, and a title and plan limits a newer one replaces.
    assert_eq!(seqs(&lean), vec![1, 2, 8, 9, 10, 11, 12, 13, 14]);
    for seq in [6, 7] {
        assert!(seqs(&whole).contains(&seq), "the whole page keeps {seq}: {:?}", seqs(&whole));
    }

    // The envelope's repeats go; every record's time stays.
    for event in events(&lean) {
        assert!(event.get("sessionId").is_none(), "{event}");
        assert!(event["msg"].get("jsonrpc").is_none(), "{event}");
        assert!(event["msg"].pointer("/params/sessionId").is_none(), "{event}");
        assert_eq!(event["at"], json!(1000 + event["seq"].as_u64().unwrap()));
    }
    assert!(events(&whole).iter().all(|e| e["sessionId"] == "c"));

    // A command's shell line goes beside its command; a location's own path stays, and its
    // canonical path only where it says something the path does not.
    let start = &by_seq(&lean, 2)["msg"]["params"]["update"];
    assert_eq!(start["rawInput"], json!({"command": "ls", "cwd": "/w"}));
    assert_eq!(
        start["locations"],
        json!([{"path": "/w/a"},
            {"path": "/w/b", "line": 3, "_meta": {"acpmux": {"canonicalPath": "/real/w/b"}}}])
    );

    // The finished command's increment is in its output; the running one's is all there is.
    assert!(by_seq(&lean, 8)["msg"]["params"]["update"].get("_meta").is_none());
    assert_eq!(
        by_seq(&lean, 10)["msg"]["params"]["update"]["_meta"]["terminal_output_delta"]["data"],
        "running\n"
    );
    // A subagent's records still say whose they are; pi's output part stays.
    assert_eq!(by_seq(&lean, 13)["msg"]["params"]["_meta"]["acpmux"]["subagent"], SUBAGENT);
    assert_eq!(
        by_seq(&lean, 14)["msg"]["params"]["update"]["_meta"]["terminal_output"]["data"],
        "pi output\n"
    );
}

/// A lean read forward (a tapped cut output, a catch-up) trims each record on its own: newer
/// records it has not read yet replace nothing.
#[test]
fn a_lean_read_forward_trims_each_record_and_keeps_what_only_newer_records_replace() {
    let hub = hub();
    let lean = read(&hub, json!({"afterSeq": 0, "lean": true}));
    assert_eq!(lean["lean"], json!(true));
    assert_eq!(seqs(&lean), vec![1, 2, 3, 6, 7, 8, 9, 10, 11, 12, 13, 14]);
    // Seq 3 holds its own output: its increment goes, its output stays.
    let own = &by_seq(&lean, 3)["msg"]["params"]["update"];
    assert_eq!(own["content"], text("a\n"));
    assert!(own.get("_meta").is_none(), "{own}");
    assert!(events(&lean).iter().all(|e| e.get("sessionId").is_none()));
}

/// The whole-turn window the phone reads older turns with goes lean the same way.
#[test]
fn a_lean_turn_window_goes_lean() {
    let hub = hub();
    let lean = read(&hub, json!({"turns": 1, "maxBytes": 1 << 20, "lean": true}));
    let whole = read(&hub, json!({"turns": 1, "maxBytes": 1 << 20}));
    assert_eq!(lean["lean"], json!(true));
    assert_eq!(drawn(&lean), drawn(&whole));
    assert!(!seqs(&lean).contains(&4) && !seqs(&lean).contains(&6), "{:?}", seqs(&lean));
    assert!(events(&lean).iter().all(|e| e.get("sessionId").is_none()));
}
