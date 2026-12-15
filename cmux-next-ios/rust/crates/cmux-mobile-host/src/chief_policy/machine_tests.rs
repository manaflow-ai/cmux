//! The machine rules, through the public `ChiefPolicy::for_machine()`:
//! every refusal and every narrowing it had before T45.

use super::*;
use crate::chief_policy::ChiefPolicy;

const CHIEF: &str = "conv_01JCHIEF000000000000000000";
const OTHER: &str = "conv_01JOTHER000000000000000000";
const REMOTE: &str = "conv_01JREMOTE00000000000000000";

/// `policy` after the owner's list put CHIEF and OTHER (not REMOTE) in its scope.
fn list(policy: ChiefPolicy) -> ChiefPolicy {
    assert_eq!(policy.evaluate(br#"{"cmd":"conversation-list","id":"m1"}"#), Verdict::Forward);
    let reply = serde_json::json!({"id": "m1", "ok": true, "data": {"conversations": [
        {"id": CHIEF, "participants": [
            {"id": "user_local", "kind": "human", "display_name": "A"},
            {"id": "agent_mux", "kind": "agent", "display_name": "Chief", "agent_class": "mux"}]},
        {"id": OTHER, "participants": [
            {"id": "user_local", "kind": "human", "display_name": "A"},
            {"id": "agent_mux", "kind": "agent", "display_name": "Chief"},
            {"id": "agent_codex-1", "kind": "agent", "display_name": "Codex"}]},
        {"id": REMOTE, "participants": [
            {"id": "user_local", "kind": "human", "display_name": "A"},
            {"id": "remote_ab12", "kind": "human", "display_name": "Phone"}]},
    ]}});
    let narrowed = policy.filter_reply(reply.to_string().as_bytes()).unwrap();
    let narrowed: Value = serde_json::from_slice(&narrowed).unwrap();
    let ids: Vec<&str> = narrowed["data"]["conversations"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, [CHIEF, OTHER]);
    policy
}

fn listed() -> ChiefPolicy {
    list(ChiefPolicy::new().for_machine())
}

fn line(value: Value) -> Vec<u8> {
    value.to_string().into_bytes()
}

fn refused(policy: &ChiefPolicy, value: Value) {
    assert!(matches!(policy.evaluate(&line(value.clone())), Verdict::Refuse(_)), "forwarded {value}");
}

/// Supervised, a question answer needs the peer's signed approval
/// (chief_answers.rs has the signature cases); approval rides only on one.
#[test]
fn a_paired_links_question_answer_needs_its_approval() {
    let trust = crate::pairing::DeviceTrust::default();
    let listed_signed = list(
        ChiefPolicy::signed(crate::chief_answers::AnswerCheck {
            mac: "mac".into(),
            phone: "machine".into(),
            trust: tokio::sync::watch::channel(Some(trust)).1,
            spent: Arc::default(),
        })
        .for_machine(),
    );
    let answer = serde_json::json!({"cmd": "conversation-op", "id": "q1", "conversation": CHIEF,
        "idempotency_key": "k", "op": {"kind": "question.answer", "message_id": "msg_01Q", "part_index": 0,
        "answer": {"selections": {}}}});
    refused(&listed_signed, answer.clone());
    let mut forged = answer.clone();
    forged["id"] = serde_json::json!("q2");
    forged["approval"] = serde_json::json!({"approver": "machine", "nonce": "0123456789abcdef",
        "expiresAt": 1, "signature": "00"});
    refused(&listed_signed, forged);
    let send = serde_json::json!({"cmd": "conversation-op", "id": "q3", "conversation": CHIEF,
        "idempotency_key": "k", "approval": {}, "op": {"kind": "message.send", "client_msg_id": "c",
        "parts": [{"type": "text", "text": "hi"}]}});
    refused(&listed_signed, send);
    // Unsupervised (no keys), an answer passes as before, its approval stripped.
    let plain = listed();
    let mut with_approval = answer;
    with_approval["approval"] = serde_json::json!({});
    match plain.evaluate(&line(with_approval)) {
        Verdict::Rewrite(bytes) => {
            let sent: Value = serde_json::from_slice(&bytes).unwrap();
            assert!(sent.get("approval").is_none());
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn the_ios_chief_session_passes() {
    let policy = listed();
    for value in [
        serde_json::json!({"cmd": "identify", "id": "m0"}),
        serde_json::json!({"cmd": "subscribe", "id": "m2"}),
        serde_json::json!({"cmd": "conversation-snapshot", "id": "m3", "conversation": CHIEF, "tail": 50}),
        serde_json::json!({"cmd": "conversation-history", "id": "m4", "conversation": CHIEF, "before_seq": 9, "limit": 50}),
        serde_json::json!({"cmd": "conversation-thread", "id": "m5", "conversation": CHIEF, "root": "msg_01ABC", "limit": 50}),
        serde_json::json!({"cmd": "conversation-typing", "id": "m6", "conversation": CHIEF, "on": true}),
        serde_json::json!({"cmd": "conversation-search", "id": "m7", "query": "build", "limit": 20}),
        serde_json::json!({"cmd": "conversation-op", "id": "m8", "conversation": CHIEF, "idempotency_key": "c_1",
            "op": {"kind": "message.send", "client_msg_id": "c_1", "parts": [
                {"type": "attachment", "hash": "ab", "name": "IMG.jpg", "mime_type": "image/jpeg", "byte_count": 3, "width": 1, "height": 1},
                {"type": "text", "text": "hi @Chief", "runs": [{"start": 3, "length": 6, "mention": "agent_mux"}]}],
                "reply_to": {"message_id": "msg_01A", "part_index": 0}}}),
        serde_json::json!({"cmd": "conversation-op", "id": "m9", "conversation": CHIEF, "idempotency_key": "k",
            "op": {"kind": "read_cursor.set", "seq": 4}}),
        serde_json::json!({"cmd": "conversation-op", "id": "m10", "conversation": CHIEF, "idempotency_key": "k2",
            "op": {"kind": "reaction.add", "message_id": "msg_01A", "part_index": 0, "reaction": {"tapback": "love"}}}),
        serde_json::json!({"cmd": "conversation-op", "id": "m11", "conversation": CHIEF, "idempotency_key": "k3",
            "op": {"kind": "title.set", "title": "Chief"}}),
        serde_json::json!({"cmd": "conversation-op", "id": "m12", "conversation": CHIEF, "idempotency_key": "k4",
            "op": {"kind": "question.answer", "message_id": "msg_01Q", "part_index": 0, "answer": {"selections": {}}}}),
        serde_json::json!({"cmd": "conversation-attachment-upload", "id": "m13", "op": "begin", "conversation": CHIEF,
            "sha256": "ab", "byte_count": 3, "mime_type": "image/jpeg", "name": "IMG.jpg", "width": 1, "height": 1}),
        serde_json::json!({"cmd": "conversation-attachment-upload", "id": "m14", "op": "chunk", "upload": "u1",
            "piece": "original", "offset": 0, "data": "AAAA"}),
        serde_json::json!({"cmd": "conversation-attachment-upload", "id": "m15", "op": "commit", "upload": "u1"}),
        serde_json::json!({"cmd": "conversation-attachment-read", "id": "m16", "conversation": CHIEF, "hash": "ab",
            "offset": 0, "length": 2097152}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m17", "operation": "chief.engine.get",
            "params": {"machine": "current", "session": "current"}}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m18", "operation": "chief.engine.set",
            "params": {"machine": "current", "session": "current", "model": "opus", "effort": "high"},
            "idempotency_key": "cmux-next-ios-chief-engine-1"}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m19", "operation": "chief.stop",
            "params": {"machine": "current", "session": "current"}, "idempotency_key": "cmux-next-ios-chief-stop-1"}),
    ] {
        assert_eq!(policy.evaluate(&line(value.clone())), Verdict::Forward, "{value}");
    }
}

#[test]
fn conversations_outside_the_scope_are_refused() {
    let policy = listed();
    // Never listed, or listed but with another human (a paired install).
    for conversation in [REMOTE, "conv_01JNEVERLISTED0000000000000"] {
        refused(
            &policy,
            serde_json::json!({"cmd": "conversation-snapshot", "id": 1, "conversation": conversation, "tail": 1}),
        );
        refused(
            &policy,
            serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": conversation,
            "idempotency_key": "k", "op": {"kind": "read_cursor.set", "seq": 1}}),
        );
    }
    // Before any list, nothing is in scope.
    refused(
        &ChiefPolicy::new().for_machine(),
        serde_json::json!({"cmd": "conversation-snapshot", "id": 1, "conversation": CHIEF, "tail": 1}),
    );
    // Ref forms and names are not ids.
    refused(
        &policy,
        serde_json::json!({"cmd": "conversation-snapshot", "id": 1, "conversation": "@1", "tail": 1}),
    );
}

#[test]
fn unlisted_commands_ops_parts_and_command_params_are_refused() {
    let policy = listed();
    for value in [
        serde_json::json!({"cmd": "conversation-agent-token", "id": 1, "participant": "agent_mux"}),
        serde_json::json!({"cmd": "conversation-bind", "id": 1, "participant": "agent_mux", "token": "t"}),
        serde_json::json!({"cmd": "conversation-create", "id": 1, "idempotency_key": "k", "title": "x", "participants": []}),
        serde_json::json!({"cmd": "conversation-import", "id": 1, "conversation": CHIEF, "messages": []}),
        serde_json::json!({"cmd": "conversation-draft", "id": 1, "conversation": CHIEF}),
        serde_json::json!({"cmd": "chief-inspect", "id": 1, "path": "/api/status"}),
        serde_json::json!({"cmd": "cloud-inbox-list", "id": 1}),
        serde_json::json!({"cmd": "send", "id": 1, "surface": 1, "text": "id\n"}),
        serde_json::json!({"cmd": "new-tab", "id": 1, "command": "sh"}),
        serde_json::json!({"cmd": "conversation-snapshot", "id": 1, "conversation": CHIEF, "tail": 1, "command": "id"}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k", "actor": "agent_mux",
            "op": {"kind": "read_cursor.set", "seq": 1}}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
            "op": {"kind": "participants.add", "participant": {"id": "user_x", "kind": "human", "display_name": "x"}}}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
            "op": {"kind": "message.send", "client_msg_id": "k", "parts": [{"type": "work", "session": "s", "status": "done"}]}}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
            "op": {"kind": "message.send", "client_msg_id": "k", "answers": ["msg_01A"], "parts": [{"type": "text", "text": "x"}]}}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
            "op": {"kind": "message.send", "client_msg_id": "k", "parts": [{"type": "text", "text": "x", "command": "id"}]}}),
        serde_json::json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k"}),
        serde_json::json!({"cmd": "conversation-attachment-upload", "id": 1, "op": "chunk", "upload": "u", "conversation": CHIEF}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "pane.run", "params": {}}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "chief.engine.set",
            "params": {"machine": "current", "session": "current", "model": "opus"}, "origin": {"token": "t"}}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "chief.engine.set",
            "params": {"machine": "mac-2", "session": "current", "model": "opus"}}),
        serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "chief.engine.set",
            "params": {"machine": "current", "session": "current", "command": "id"}}),
    ] {
        refused(&policy, value);
    }
}

#[test]
fn events_reach_the_machine_only_in_scope() {
    let policy = listed();
    let event = |conversation: &str| {
        line(serde_json::json!({"event": "conversation-changed", "conversation": conversation, "rev": 2,
            "change": {"kind": "read-cursor", "participant": "agent_mux", "seq": 1}}))
    };
    assert!(policy.filter_reply(&event(CHIEF)).is_some());
    assert!(policy.filter_reply(&event(REMOTE)).is_none());
    // Non-conversation events from the owner daemon never pass.
    assert!(policy.filter_reply(br#"{"event":"terminal-registry-changed"}"#).is_none());
    assert!(policy.filter_reply(br#"{"event":"cloud-inbox-changed","entries":[]}"#).is_none());
    // A new owner-and-agents conversation joins the scope; a widened one leaves it.
    let new = "conv_01JNEW00000000000000000000";
    let announce = |participants: Value| {
        line(serde_json::json!({"event": "conversation-changed", "conversation": new, "rev": 1,
            "change": {"kind": "conversation", "conversation": {"id": new, "participants": participants}}}))
    };
    let own =
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "agent_mux", "kind": "agent"}]);
    assert!(policy.filter_reply(&announce(own)).is_some());
    assert_eq!(
        policy.evaluate(&line(
            serde_json::json!({"cmd": "conversation-snapshot", "id": 2, "conversation": new, "tail": 1})
        )),
        Verdict::Forward
    );
    let widened =
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "remote_x", "kind": "human"}]);
    assert!(policy.filter_reply(&announce(widened)).is_none());
    refused(
        &policy,
        serde_json::json!({"cmd": "conversation-snapshot", "id": 3, "conversation": new, "tail": 1}),
    );
}

#[test]
fn search_hits_are_narrowed() {
    let policy = listed();
    assert_eq!(
        policy.evaluate(br#"{"cmd":"conversation-search","id":"s1","query":"x","limit":5}"#),
        Verdict::Forward
    );
    let reply = serde_json::json!({"id": "s1", "ok": true, "data": {"hits": [
        {"conversation": CHIEF, "seq": 1}, {"conversation": REMOTE, "seq": 2}]}});
    let narrowed: Value =
        serde_json::from_slice(&policy.filter_reply(reply.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(narrowed["data"]["hits"].as_array().unwrap().len(), 1);
    // Other replies pass untouched.
    assert_eq!(policy.evaluate(br#"{"cmd":"ping","id":"m9"}"#), Verdict::Forward);
    let plain = br#"{"id":"m9","ok":true,"data":{}}"#;
    assert_eq!(policy.filter_reply(plain).unwrap(), plain.to_vec());
}

/// A reply is matched to one request: an id cannot wait twice, so a
/// second list (or a ping) cannot take the narrowed list's place.
#[test]
fn ids_are_never_reused_while_waiting() {
    let policy = listed();
    assert_eq!(policy.evaluate(br#"{"cmd":"ping","id":7}"#), Verdict::Forward);
    assert!(matches!(policy.evaluate(br#"{"cmd":"conversation-list","id":7}"#), Verdict::Refuse(_)));
    assert!(matches!(policy.evaluate(br#"{"cmd":"conversation-list"}"#), Verdict::Refuse(_)));
    assert!(matches!(policy.evaluate(br#"{"cmd":"conversation-list","id":{"x":1}}"#), Verdict::Refuse(_)));
    // The ping's reply frees the id; a reply nobody waits for is dropped.
    assert!(policy.filter_reply(br#"{"id":7,"ok":true,"data":{}}"#).is_some());
    assert!(policy.filter_reply(br#"{"id":7,"ok":true,"data":{"conversations":[]}}"#).is_none());
    assert_eq!(policy.evaluate(br#"{"cmd":"conversation-list","id":7}"#), Verdict::Forward);
    let unfiltered = serde_json::json!({"id": 7, "ok": true, "data": {"conversations": [
        {"id": REMOTE, "participants": [{"id": "user_local", "kind": "human"}, {"id": "remote_ab", "kind": "human"}]}]}});
    let narrowed: Value =
        serde_json::from_slice(&policy.filter_reply(unfiltered.to_string().as_bytes()).unwrap()).unwrap();
    assert!(narrowed["data"]["conversations"].as_array().unwrap().is_empty());
    // A new list replaces the scope: CHIEF is no longer listed.
    refused(
        &policy,
        serde_json::json!({"cmd": "conversation-snapshot", "id": 8, "conversation": CHIEF, "tail": 1}),
    );
    assert!(policy.filter_reply(br#"{"event":"overflow"}"#).is_some());
}

#[test]
fn scope_rule() {
    let p = |v: Value| in_scope(&serde_json::json!({"participants": v}));
    assert!(p(
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "agent_mux", "kind": "agent"}])
    ));
    assert!(!p(serde_json::json!([{"id": "agent_mux", "kind": "agent"}])));
    assert!(!p(
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "user_2", "kind": "human"}])
    ));
    assert!(!p(
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "agent_mux", "kind": "human"}])
    ));
    assert!(!p(
        serde_json::json!([{"id": "user_local", "kind": "human"}, {"id": "agent_../x", "kind": "agent"}])
    ));
}

/// A windowed `home-inbox` (the first screen, or the rows one event
/// names) is cut after the scope narrowed the owner's rows: the owner gets
/// the plain request, and positions and `total` count only the
/// conversations the machine sees.
#[test]
fn home_inbox_windows_are_cut_after_the_scope() {
    let policy = listed();
    let rows = || {
        serde_json::json!([
            {"id": OTHER, "owner": "local", "kind": "channel", "name": "Build", "pinned": true},
            {"id": REMOTE, "owner": "local", "kind": "direct", "name": "Phone", "pinned": false},
            {"id": CHIEF, "owner": "local", "kind": "chief", "name": "Chief", "pinned": false},
        ])
    };
    let forwarded = |verdict: Verdict| -> Value {
        match verdict {
            Verdict::Rewrite(bytes) => serde_json::from_slice(&bytes).unwrap(),
            other => panic!("not rewritten: {other:?}"),
        }
    };
    let reply = |id: &str| {
        let reply = serde_json::json!({"id": id, "ok": true, "data": {"me": "user_local", "rows": rows()}});
        serde_json::from_slice::<Value>(&policy.filter_reply(reply.to_string().as_bytes()).unwrap()).unwrap()
    };
    let ids = |data: &Value| -> Vec<String> {
        data["rows"].as_array().unwrap().iter().map(|r| r["id"].as_str().unwrap().to_owned()).collect()
    };

    // The first window: the owner reads its whole list, the machine gets one row of two.
    let sent = forwarded(policy.evaluate(&line(
        serde_json::json!({"cmd": "home-inbox", "id": "w1", "owners": ["local"], "limit": 1}),
    )));
    assert_eq!(sent, serde_json::json!({"cmd": "home-inbox", "id": "w1", "owners": ["local"]}));
    let first = reply("w1");
    assert_eq!(ids(&first["data"]), [OTHER]);
    assert_eq!(first["data"]["total"], 2);
    assert_eq!(first["data"]["offset"], 0);
    // The next window starts after the rows the scope dropped.
    let _ = forwarded(policy.evaluate(&line(
        serde_json::json!({"cmd": "home-inbox", "id": "w2", "owners": ["local"], "offset": 1, "limit": 5}),
    )));
    let next = reply("w2");
    assert_eq!(ids(&next["data"]), [CHIEF]);
    assert_eq!(next["data"]["total"], 2);

    // The rows an event names, each at its index in the machine's list; one out of scope never shows.
    let _ = forwarded(policy.evaluate(&line(
        serde_json::json!({"cmd": "home-inbox", "id": "w3", "owners": ["local"], "ids": [CHIEF, REMOTE]}),
    )));
    let some = reply("w3");
    assert_eq!(ids(&some["data"]), [CHIEF]);
    assert_eq!(some["data"]["rows"][0]["index"], 1);
    assert_eq!(some["data"]["total"], 2);
    // The order of the machine's whole list, as the phone computes it (MacHomeRows.orderDigest).
    let digest = |ids: &[&str]| {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in ids.iter().flat_map(|id| id.bytes().chain(std::iter::once(b'\n'))) {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3);
        }
        format!("{hash:x}")
    };
    assert_eq!(some["data"]["order"], digest(&[OTHER, CHIEF]));
    assert_ne!(some["data"]["order"], digest(&[CHIEF, OTHER]));

    // No window: the whole narrowed list, as before.
    assert_eq!(
        policy.evaluate(&line(serde_json::json!({"cmd": "home-inbox", "id": "w4", "owners": ["local"]}))),
        Verdict::Forward
    );
    assert_eq!(reply("w4")["data"].get("total"), None);

    for value in [
        serde_json::json!({"cmd": "home-inbox", "id": "b1", "owners": ["local"], "limit": 0}),
        serde_json::json!({"cmd": "home-inbox", "id": "b2", "owners": ["local"], "limit": 501}),
        serde_json::json!({"cmd": "home-inbox", "id": "b3", "owners": ["local"], "limit": "20"}),
        serde_json::json!({"cmd": "home-inbox", "id": "b4", "owners": ["local"], "offset": 20}),
        serde_json::json!({"cmd": "home-inbox", "id": "b5", "owners": ["local"], "ids": []}),
        serde_json::json!({"cmd": "home-inbox", "id": "b6", "owners": ["local"], "ids": ["../etc"]}),
        serde_json::json!({"cmd": "home-inbox", "id": "b7", "owners": ["local"], "ids": [CHIEF], "limit": 1}),
        serde_json::json!({"cmd": "home-inbox", "id": "b8", "owners": ["cloud"], "limit": 1}),
    ] {
        refused(&policy, value);
    }
}

/// Home on a machine shows the Mac's Home list (`home-inbox`, local
/// owner only) narrowed to the scope, and the person's own pin and
/// unread mark of a Chief conversation in scope (`conversation-inbox-op`).
#[test]
fn home_inbox_and_list_state_stay_in_scope() {
    let policy = listed();
    assert_eq!(
        policy.evaluate(&line(serde_json::json!({"cmd": "home-inbox", "id": "h1", "owners": ["local"]}))),
        Verdict::Forward
    );
    let reply = serde_json::json!({"id": "h1", "ok": true, "data": {"me": "user_local", "cloud": "not_asked", "rows": [
        {"id": OTHER, "owner": "local", "kind": "channel", "name": "Build", "unread": 1, "activity_at": "2026-10-21T10:00:00.000Z",
         "pinned": true, "marked_unread": false, "muted": false},
        {"id": REMOTE, "owner": "local", "kind": "direct", "name": "Phone", "unread": 3, "activity_at": "2026-10-21T09:00:00.000Z",
         "pinned": false, "marked_unread": false, "muted": false},
        {"id": CHIEF, "owner": "local", "kind": "chief", "name": "Chief", "unread": 0, "activity_at": "2026-10-21T08:00:00.000Z",
         "chief_state": "idle", "pinned": false, "marked_unread": false, "muted": false},
        {"id": "conv_01JCLOUD0000000000000000000", "owner": "cloud", "kind": "direct", "name": "user_x", "unread": 0,
         "activity_at": "2026-10-21T07:00:00.000Z", "pinned": false, "marked_unread": false, "muted": false},
    ]}});
    let narrowed: Value =
        serde_json::from_slice(&policy.filter_reply(reply.to_string().as_bytes()).unwrap()).unwrap();
    let ids: Vec<&str> =
        narrowed["data"]["rows"].as_array().unwrap().iter().map(|r| r["id"].as_str().unwrap()).collect();
    // The owner's order, only conversations between the owner and agents.
    assert_eq!(ids, [OTHER, CHIEF]);
    assert_eq!(narrowed["data"]["me"], "user_local");
    // The Cloud owner's rows are never asked for over the link.
    refused(&policy, serde_json::json!({"cmd": "home-inbox", "id": "h2"}));
    refused(&policy, serde_json::json!({"cmd": "home-inbox", "id": "h3", "owners": ["local", "cloud"]}));
    refused(&policy, serde_json::json!({"cmd": "home-inbox", "id": "h4", "owners": ["cloud"]}));
    refused(&policy, serde_json::json!({"cmd": "home-inbox", "id": "h5", "owners": "local"}));

    for op in [
        serde_json::json!({"kind": "inbox.pin", "pinned": true, "position": 1_790_000_000_000_u64}),
        serde_json::json!({"kind": "inbox.pin", "pinned": false}),
        serde_json::json!({"kind": "inbox.mark_unread", "unread": true}),
    ] {
        assert_eq!(
            policy
                .evaluate(&line(serde_json::json!({"cmd": "conversation-inbox-op", "id": format!("p{op}"),
                "conversation": CHIEF, "op": op}))),
            Verdict::Forward,
            "{op}"
        );
    }
    for value in [
        // Out of scope, or no conversation.
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x1", "conversation": REMOTE,
            "op": {"kind": "inbox.pin", "pinned": true}}),
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x2", "op": {"kind": "inbox.pin", "pinned": true}}),
        // Mute is the Cloud owner's; unknown kinds and fields are refused.
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x3", "conversation": CHIEF,
            "op": {"kind": "inbox.mute", "muted": true}}),
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x4", "conversation": CHIEF,
            "op": {"kind": "inbox.pin", "pinned": true, "participant": "agent_mux"}}),
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x5", "conversation": CHIEF,
            "op": {"kind": "inbox.mark_unread", "unread": "yes"}}),
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x6", "conversation": CHIEF, "op": "inbox.pin"}),
        serde_json::json!({"cmd": "conversation-inbox-op", "id": "x7", "conversation": CHIEF,
            "op": {"kind": "inbox.pin", "pinned": true}, "actor": "agent_mux"}),
    ] {
        refused(&policy, value);
    }

    // The person's list state comes back as its event, in scope only.
    let changed = |conversation: &str, participant: &str| {
        line(serde_json::json!({"event": "conversation-inbox-changed", "conversation": conversation,
            "participant": participant, "pinned": true, "marked_unread": false}))
    };
    assert!(policy.filter_reply(&changed(CHIEF, "user_local")).is_some());
    assert!(policy.filter_reply(&changed(REMOTE, "user_local")).is_none());
    assert!(policy.filter_reply(&changed(CHIEF, "agent_mux")).is_none());
    let unnamed = line(serde_json::json!({"event": "conversation-inbox-changed", "conversation": CHIEF,
        "pinned": true, "marked_unread": false}));
    assert!(policy.filter_reply(&unnamed).is_none());

    // A row with no owner (an owner before Cloud rows) is local; it still needs the scope.
    assert_eq!(policy.evaluate(br#"{"cmd":"home-inbox","id":"h6","owners":["local"]}"#), Verdict::Forward);
    let reply = serde_json::json!({"id": "h6", "ok": true, "data": {"me": "user_local", "rows": [
        {"id": CHIEF, "kind": "chief", "name": "Chief", "unread": 0, "activity_at": "x", "pinned": false, "marked_unread": false},
        {"id": REMOTE, "kind": "direct", "name": "P", "unread": 0, "activity_at": "x", "pinned": false, "marked_unread": false},
    ]}});
    let narrowed: Value =
        serde_json::from_slice(&policy.filter_reply(reply.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(narrowed["data"]["rows"].as_array().unwrap().len(), 1);

    // A new owner-and-agents conversation the owner announces joins the rows too.
    let new = "conv_01JNEWHOME0000000000000000";
    let announce = line(serde_json::json!({"event": "conversation-changed", "conversation": new, "rev": 1,
        "change": {"kind": "conversation", "conversation": {"id": new, "participants": [
            {"id": "user_local", "kind": "human"}, {"id": "agent_mux", "kind": "agent"}]}}}));
    assert!(policy.filter_reply(&announce).is_some());
    assert_eq!(policy.evaluate(br#"{"cmd":"home-inbox","id":"h7","owners":["local"]}"#), Verdict::Forward);
    let reply = serde_json::json!({"id": "h7", "ok": true, "data": {"me": "user_local", "rows": [
        {"id": new, "owner": "local", "kind": "chief", "name": "Chief 2", "unread": 1, "activity_at": "x",
         "pinned": false, "marked_unread": false}]}});
    let narrowed: Value =
        serde_json::from_slice(&policy.filter_reply(reply.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(narrowed["data"]["rows"][0]["id"], new);
}
