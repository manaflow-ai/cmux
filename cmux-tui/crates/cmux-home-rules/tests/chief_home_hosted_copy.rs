//! Parity with HostedChiefCopy (`importMessages`, `batches`, `sorted`, `encodedSize`, the memory copy's
//! batches and reply rules), through the `chief_home.hosted_copy_*` ops.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: &Value) -> Value {
    call(&format!("chief_home.{name}"), request)
        .unwrap_or_else(|err| panic!("chief_home.{name}: {err}"))
}

/// 2026-10-19T07:00:00Z.
const NOW: f64 = 1_792_393_200.0;

fn import(messages: Value) -> Vec<Value> {
    let r = op(
        "hosted_copy_import_messages",
        &json!({"messages": messages, "user": "user_abc", "chief": "chief_xyz", "localChief": "agent_mux", "now": NOW}),
    );
    r["messages"].as_array().unwrap().clone()
}

fn message(id: &str, seq: u64, author: &str, created: &str) -> Value {
    json!({"id": id, "conversation": "c", "seq": seq, "client_msg_id": format!("k{seq}"), "author": author,
           "parts": [{"type": "text", "text": "hi"}], "created_at": created, "reactions": []})
}

#[test]
fn keeps_the_two_participants_maps_ids_and_numbers_densely() {
    let out = import(json!([
        message("msg_b2", 2, "agent_mux", "2026-10-19T06:00:01.5Z"),
        message("msg_a1", 1, "user_local", "2026-10-19T06:00:00Z"),
        message("msg_c3", 3, "agent_other", "2026-10-19T06:00:02Z"),
    ]));
    assert_eq!(out.len(), 2);
    assert_eq!(
        out[0],
        json!({"id": "msg_a1", "seq": 1, "client_msg_id": "k1", "author": "user_abc",
        "parts": [{"type": "text", "text": "hi"}], "created_at": "2026-10-19T06:00:00.000Z"})
    );
    assert_eq!(out[1]["author"], "chief_xyz");
    assert_eq!(out[1]["seq"], 2);
    assert_eq!(out[1]["created_at"], "2026-10-19T06:00:01.500Z");
}

#[test]
fn ids_take_the_owner_form_and_duplicates_drop() {
    let out = import(json!([
        message("local-7f/x", 1, "user_local", "2026-10-19T06:00:00Z"),
        message("!!!", 2, "user_local", "2026-10-19T06:00:00Z"),
        message("msg_local7fx", 3, "user_local", "2026-10-19T06:00:00Z"),
        message(&format!("m{}", "a".repeat(50)), 4, "user_local", "2026-10-19T06:00:00Z"),
    ]));
    let ids: Vec<&str> = out.iter().map(|m| m["id"].as_str().unwrap()).collect();
    assert_eq!(ids, vec!["msg_local7fx".to_owned(), format!("msg_m{}", "a".repeat(39))]);
}

#[test]
fn times_never_go_back_or_past_now_and_bad_ones_take_the_previous() {
    let out = import(json!([
        message("msg_a", 1, "user_local", "2026-10-19T06:00:05.000Z"),
        message("msg_b", 2, "user_local", "2026-10-19T06:00:01Z"),
        message("msg_c", 3, "user_local", "yesterday"),
        message("msg_d", 4, "user_local", "2027-01-01T00:00:00Z"),
    ]));
    let times: Vec<&str> = out.iter().map(|m| m["created_at"].as_str().unwrap()).collect();
    assert_eq!(
        times,
        [
            "2026-10-19T06:00:05.000Z",
            "2026-10-19T06:00:05.000Z",
            "2026-10-19T06:00:05.000Z",
            "2026-10-19T07:04:00.000Z"
        ]
    );
    let first = import(json!([message("msg_a", 1, "user_local", "nope")]));
    assert_eq!(first[0]["created_at"], "2026-10-19T07:00:00.000Z");
}

#[test]
fn parts_keep_text_and_work_and_an_attachment_becomes_text() {
    let mut m = message("msg_a", 1, "agent_mux", "2026-10-19T06:00:00Z");
    m["parts"] = json!([{"type": "image", "blob": "b"}, {"type": "text", "text": ""}, {"type": "work", "id": "agent_mux"}]);
    let out = import(json!([m.clone()]));
    assert_eq!(out[0]["parts"], json!([{"type": "work", "id": "chief_xyz"}]));
    m["parts"] = json!([{"type": "image"}]);
    assert_eq!(
        import(json!([m.clone()]))[0]["parts"],
        json!([{"type": "text", "text": "[attachment]"}])
    );
    m["parts"] =
        Value::Array((0..20).map(|n| json!({"type": "text", "text": format!("p{n}")})).collect());
    assert_eq!(import(json!([m]))[0]["parts"].as_array().unwrap().len(), 16);
}

#[test]
fn a_retracted_message_has_no_parts_or_reactions_or_edit() {
    let mut m = message("msg_a", 1, "user_local", "2026-10-19T06:00:00Z");
    m["retracted_at"] = json!("2026-10-19T05:00:00Z");
    m["edited_at"] = json!("2026-10-19T06:30:00Z");
    m["reactions"] = json!([{"author": "agent_mux", "part_index": 0, "kind": "like", "at": "2026-10-19T06:00:00Z"}]);
    let out = import(json!([m]));
    assert_eq!(out[0]["parts"], json!([]));
    assert_eq!(out[0]["retracted_at"], "2026-10-19T06:00:00.000Z");
    assert!(out[0].get("edited_at").is_none());
    assert!(out[0].get("reactions").is_none());
}

#[test]
fn client_keys_fall_back_to_the_message_id() {
    let mut a = message("msg_a", 1, "user_local", "2026-10-19T06:00:00Z");
    a["client_msg_id"] = json!("same");
    let mut b = message("msg_b", 2, "user_local", "2026-10-19T06:00:00Z");
    b["client_msg_id"] = json!("same");
    let mut c = message("msg_c", 3, "user_local", "2026-10-19T06:00:00Z");
    c["client_msg_id"] = json!("has space");
    let mut d = message("msg_d", 4, "user_local", "2026-10-19T06:00:00Z");
    d["client_msg_id"] = json!("x".repeat(129));
    let mut e = message("msg_e", 5, "agent_mux", "2026-10-19T06:00:00Z");
    e["client_msg_id"] = json!("same");
    let out = import(json!([a, b, c, d, e]));
    let keys: Vec<&str> = out.iter().map(|m| m["client_msg_id"].as_str().unwrap()).collect();
    assert_eq!(keys, ["same", "msg_b", "msg_c", "msg_d", "same"]);
}

#[test]
fn replies_threads_and_reactions_follow_kept_parts() {
    let mut root = message("msg_root", 1, "user_local", "2026-10-19T06:00:00Z");
    root["parts"] = json!([{"type": "image"}, {"type": "text", "text": "a"}]);
    let mut reply = message("msg_reply", 2, "agent_mux", "2026-10-19T06:00:01Z");
    reply["reply_to"] = json!({"message_id": "msg_root", "part_index": 1});
    reply["thread_root"] = json!("msg_root");
    reply["reactions"] = json!([
        {"author": "user_local", "part_index": 0, "kind": "like", "at": "2026-10-19T05:00:00Z"},
        {"author": "agent_other", "part_index": 0, "kind": "like", "at": "2026-10-19T06:00:02Z"},
        {"author": "user_local", "part_index": 3, "kind": "like", "at": "2026-10-19T06:00:02Z"},
    ]);
    let mut nested = message("msg_nested", 3, "user_local", "2026-10-19T06:00:02Z");
    nested["thread_root"] = json!("msg_reply");
    nested["reply_to"] = json!({"message_id": "msg_root", "part_index": 0});
    let out = import(json!([root, reply, nested]));
    assert_eq!(out[1]["reply_to"], json!({"message_id": "msg_root", "part_index": 0}));
    assert_eq!(out[1]["thread_root"], "msg_root");
    assert_eq!(
        out[1]["reactions"],
        json!([{"author": "user_abc", "part_index": 0, "kind": "like", "at": "2026-10-19T06:00:01.000Z"}])
    );
    assert!(out[2].get("thread_root").is_none(), "a thread reply is no root");
    assert!(out[2].get("reply_to").is_none(), "a dropped part loses the reference");
}

#[test]
fn import_batches_split_at_200_messages_or_700_kb() {
    let small: Vec<Value> = (0..450).map(|n| json!({"seq": n})).collect();
    assert_eq!(
        op("hosted_copy_batches", &json!({"messages": small}))["counts"],
        json!([200, 200, 50])
    );
    let big: Vec<Value> = (0..3).map(|_| json!({"t": "/".repeat(200_000)})).collect();
    // Each is 400 008 bytes with escaped slashes: one per batch.
    assert_eq!(op("hosted_copy_batches", &json!({"messages": big}))["counts"], json!([1, 1, 1]));
    assert_eq!(op("hosted_copy_batches", &json!({"messages": []}))["counts"], json!([0]));
}

#[test]
fn lines_sort_by_their_integer_fields_stably() {
    let lines = json!([
        r#"{"i":3}"#,
        "not json",
        r#"{"i":1,"x":"a"}"#,
        r#"{"i":1,"x":"b"}"#,
        r#"{"i":2.9}"#
    ]);
    assert_eq!(
        op("hosted_copy_sorted", &json!({"lines": lines, "keys": ["i"]}))["lines"],
        json!([
            r#"{"i":1,"x":"a"}"#,
            r#"{"i":1,"x":"b"}"#,
            r#"{"i":2.9}"#,
            r#"{"i":3}"#,
            "not json"
        ])
    );
    let tree = json!([r#"{"l":2,"i":0}"#, r#"{"l":1,"i":5}"#, r#"{"l":1,"i":2}"#]);
    assert_eq!(
        op("hosted_copy_sorted", &json!({"lines": tree, "keys": ["l", "i"]}))["lines"],
        json!([r#"{"l":1,"i":2}"#, r#"{"l":1,"i":5}"#, r#"{"l":2,"i":0}"#])
    );
}

#[test]
fn a_line_costs_its_json_string_and_a_comma() {
    assert_eq!(op("hosted_copy_encoded_size", &json!({"line": "a/b"}))["size"], 6);
    assert_eq!(op("hosted_copy_encoded_size", &json!({"line": "\"\n"}))["size"], 7);
    assert_eq!(op("hosted_copy_encoded_size", &json!({"line": "é"}))["size"], 5);
}

#[test]
fn memory_batches_resume_after_the_count_and_end_done() {
    let main: Vec<String> = (0..4).rev().map(|i| format!(r#"{{"i":{i}}}"#)).collect();
    let tree = vec![r#"{"l":1,"i":0}"#.to_owned()];
    let r = op("hosted_copy_memory_batches", &json!({"main": main, "tree": tree, "count": 2}));
    assert_eq!(
        r["batches"],
        json!([{"main": [r#"{"i":2}"#, r#"{"i":3}"#], "tree": [r#"{"l":1,"i":0}"#], "done": true}])
    );
    // A main line is 12 bytes, the tree line 20: 2 main lines fit in 280 - 256.
    let r = op(
        "hosted_copy_memory_batches",
        &json!({"main": main, "tree": tree, "count": 0, "maxBytes": 280}),
    );
    let sizes: Vec<(usize, usize, bool)> = r["batches"]
        .as_array()
        .unwrap()
        .iter()
        .map(|b| {
            (
                b["main"].as_array().unwrap().len(),
                b["tree"].as_array().unwrap().len(),
                b["done"].as_bool().unwrap(),
            )
        })
        .collect();
    assert_eq!(sizes, [(2, 0, false), (2, 0, false), (0, 1, true)]);
    // A line over the room still goes, alone.
    let r = op("hosted_copy_memory_batches", &json!({"main": main, "count": 0, "maxBytes": 0}));
    assert_eq!(r["batches"].as_array().unwrap().len(), 4);
    let r = op("hosted_copy_memory_batches", &json!({"count": 9}));
    assert_eq!(r["batches"], json!([{"main": [], "tree": [], "done": true}]));
}

#[test]
fn memory_replies_skip_copy_retry_or_fail() {
    let status = |r: Value| op("hosted_copy_memory_status", &r);
    assert_eq!(status(json!({"status": 200, "state": "done"}))["action"], "skip");
    assert_eq!(status(json!({"status": 200, "state": "live"}))["reason"], "live");
    assert_eq!(
        status(json!({"status": 200, "state": "importing"}))["reason"],
        "importing_elsewhere"
    );
    assert_eq!(
        status(json!({"status": 200, "state": "importing", "mayContinue": true}))["action"],
        "copy"
    );
    assert_eq!(status(json!({"status": 200, "state": "empty"}))["action"], "copy");
    assert_eq!(status(json!({"status": 501, "code": "brain_impl"}))["reason"], "brain_impl");
    let failed = status(json!({"status": 500}));
    assert_eq!(
        (failed["action"].clone(), failed["code"].clone()),
        (json!("fail"), json!("http_500"))
    );
    assert_eq!(status(json!({"status": 200}))["code"], "http_200");
    assert_eq!(failed["attempts"], 5);
    assert_eq!(failed["retriesCode"], "memory_retries");

    let refusal = |code: &str, brain: u32, order: u32| {
        op(
            "hosted_copy_memory_refusal",
            &json!({"status": 409, "code": code, "brainOnRetries": brain, "orderRetries": order}),
        )["action"]
            .clone()
    };
    for code in ["memory_not_empty", "memory_import_done", "brain_impl"] {
        assert_eq!(refusal(code, 0, 0), "skip");
    }
    assert_eq!(refusal("brain_on", 1, 0), "brainOff");
    assert_eq!(refusal("brain_on", 2, 0), "fail");
    assert_eq!(refusal("out_of_order", 0, 1), "restart");
    assert_eq!(refusal("out_of_order", 0, 2), "fail");
    assert_eq!(op("hosted_copy_memory_refusal", &json!({"status": 502}))["code"], "http_502");
}

#[test]
fn history_refusals_and_the_brain_probe() {
    let h = |code: &str, first: bool, starts: u32| {
        op("hosted_copy_history_refusal", &json!({"code": code, "first": first, "starts": starts}))
            ["action"]
            .clone()
    };
    assert_eq!(h("conversation_exists", true, 1), "skip");
    assert_eq!(h("forbidden", true, 1), "skip");
    assert_eq!(h("rate_limited", true, 1), "fail");
    assert_eq!(h("import_out_of_order", false, 2), "begin");
    assert_eq!(h("import_out_of_order", false, 3), "fail");
    assert_eq!(h("invalid_import", false, 1), "commit");
    assert_eq!(h("import_stalled", false, 1), "commit");
    assert_eq!(h("server_error", false, 1), "fail");
    let b =
        |status: Value| op("hosted_copy_brains", &json!({"status": status}))["available"].clone();
    assert_eq!(b(json!(403)), json!(true));
    assert_eq!(b(json!(404)), json!(false));
    assert_eq!(b(json!(500)), Value::Null);
    assert_eq!(b(Value::Null), Value::Null);
}
