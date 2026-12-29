//! The `check_frame` JSON op (src/ffi.rs `check_frame_op`), the one call the
//! Swift relay's `AgentPaneTransport.checkOne` makes: every case of
//! tests/cases/check.json with the pane's state sent the way Swift sends it,
//! and each line that Swift logs from the reply (`initialize_keys`,
//! `unknown_params`, `rule`, `session`).

use cmux_agent_pane_policy::ffi::{ERR_INVALID, call};
use serde_json::{Map, Value, json};
use std::path::Path;

/// A case's `state` as the request Swift builds from its snapshot.
fn request(case: &Value) -> Value {
    let s = &case["state"];
    let questions: Vec<&str> = s["questions"]
        .as_array()
        .map(|a| a.iter().map(|q| q.as_str().unwrap()).collect())
        .unwrap_or_default();
    let mut denies = Map::new();
    for d in s["denies"].as_array().unwrap() {
        let entry = denies.entry(d[0].as_str().unwrap()).or_insert_with(|| json!({}));
        entry[d[1].as_str().unwrap()] = json!(true);
    }
    let mut asked = Map::new();
    for q in questions {
        let entry = denies.entry(q).or_insert_with(|| json!({}));
        entry["allow_once"] = json!(false);
        // The question's item ids are this frame's `answers` keys (tests/ffi.rs).
        let keys: Vec<String> = serde_json::from_str::<Value>(case["text"].as_str().unwrap())
            .ok()
            .and_then(|f| f["params"]["answers"].as_object().map(|a| a.keys().cloned().collect()))
            .unwrap_or_default();
        asked.insert(q.to_owned(), json!(keys));
    }
    json!({
        "text": case["text"],
        "is_first": s["first"],
        "remote_wire": s.get("remote_wire").cloned().unwrap_or(json!(false)),
        "local_app_token": s["token"],
        "mode_fields": s["mode_fields"],
        "scope": {"sessions": s["sessions"], "handoff_sources": {}, "owned_handoffs": []},
        "denies": denies,
        "questions": asked,
    })
}

#[test]
fn runs_the_check_corpus_with_the_host_deciding_the_click() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/cases/check.json");
    let cases: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let cases = cases.as_array().unwrap();
    assert_eq!(cases.len(), 84);
    let mut click_cases = 0;
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let mut got = call("check_frame", &request(case)).unwrap();
        for key in ["initialize_keys", "unknown_params", "rule", "session", "cause"] {
            got.as_object_mut().unwrap().remove(key);
        }
        let expect = &case["expect"];
        // The click is the host's (Swift `answerAllowed`, on the main actor):
        // a click-only frame comes back checked with `needs_click`, and
        // `needs_gesture` only from its gesture rule.
        let clicked = expect["refuse"] == "transport.gesture_required"
            || expect["facts"]["needs_click"] == true;
        if !clicked {
            assert_eq!(&got, expect, "{name}");
            continue;
        }
        click_cases += 1;
        assert_eq!(got["facts"]["needs_click"], true, "{name}");
        if expect.get("frame").is_some() {
            assert_eq!(got["frame"], expect["frame"], "{name}");
        }
    }
    assert!(click_cases >= 5, "the click-only cases ran: {click_cases}");
}

fn check(text: &str, extra: Value) -> Value {
    let mut request = json!({"text": text, "is_first": false, "scope": {"sessions": ["s1"]}});
    for (k, v) in extra.as_object().unwrap() {
        request[k] = v.clone();
    }
    call("check_frame", &request).unwrap()
}

#[test]
fn names_the_initialize_opt_ins_and_the_dropped_params_apart() {
    let got = check(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"_meta":{"acpmux":{"futureOptIn":true}}}}"#,
        json!({"is_first": true, "local_app_token": "t"}),
    );
    assert_eq!(got["initialize_keys"], json!(["futureOptIn"]));
    assert_eq!(got["frame"]["params"]["_meta"]["acpmux"]["localAppToken"], "t");
    assert!(got["frame"]["params"]["_meta"]["acpmux"].get("futureOptIn").is_none());
    let got = check(
        r#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"s1","prompt":[],"futureTopLevel":1}}"#,
        json!({}),
    );
    assert_eq!(got["unknown_params"], json!(["futureTopLevel"]));
    assert_eq!(got["initialize_keys"], json!([]));
    assert_eq!(got["rule"], Value::Null);
}

#[test]
fn a_refusal_names_its_rule_session_and_ticket() {
    // The answers rule: answers for no pending question.
    let got = check(
        r#"{"jsonrpc":"2.0","id":3,"method":"_acpmux/permission_respond","params":{"sessionId":"s1","permissionId":"p","optionId":"o","answers":{"q":"a"},"_meta":{"cmuxGesture":"tk"}}}"#,
        json!({}),
    );
    assert_eq!(got["refuse"], "transport.intent_invalid");
    assert_eq!(got["rule"], "answers");
    assert_eq!(got["session"], "s1");
    assert_eq!(got["spend"], "tk");
    // A session outside the scope wins over the rules, and spends the ticket.
    let got = check(
        r#"{"jsonrpc":"2.0","id":4,"method":"_acpmux/permission_respond","params":{"sessionId":"s9","permissionId":"p","optionId":"o","answers":{"q":"a"},"_meta":{"cmuxGesture":"tk"}}}"#,
        json!({}),
    );
    assert_eq!(got["refuse"], "transport.session_not_in_pane");
    assert_eq!(got["rule"], Value::Null);
    assert_eq!(got["spend"], "tk");
    assert_eq!(got["id"], "4");
}

#[test]
fn a_permission_answer_is_the_hosts_click_and_its_deny_needs_no_gesture() {
    let text = r#"{"jsonrpc":"2.0","id":5,"method":"_acpmux/permission_respond","params":{"sessionId":"s1","permissionId":"p1","optionId":"no","_meta":{"cmuxGesture":"tk"}}}"#;
    let allow = check(text, json!({}));
    assert_eq!(allow["facts"]["needs_click"], true);
    assert_eq!(allow["facts"]["needs_gesture"], true);
    assert_eq!(allow["facts"]["ticket"], "tk");
    assert_eq!(allow["facts"]["pick"]["params"]["optionId"], "no");
    assert!(allow["frame"]["params"].get("_meta").is_none());
    let deny = check(text, json!({"denies": {"p1": {"no": true}}}));
    assert_eq!(deny["facts"]["needs_gesture"], false);
    assert_eq!(deny["facts"]["needs_click"], false);
}

#[test]
fn the_scope_decides_attach_and_a_foreign_source() {
    let attach = check(
        r#"{"jsonrpc":"2.0","id":6,"method":"_acpmux/attach","params":{"sessionId":"s2"}}"#,
        json!({}),
    );
    assert_eq!(attach["facts"]["attach_session"], "s2");
    let fork = r#"{"jsonrpc":"2.0","id":7,"method":"_acpmux/handoff_start","params":{"sessionId":"s1","handoffId":"h1"}}"#;
    let foreign = check(fork, json!({}));
    {
        assert_eq!(foreign["facts"]["foreign_source"], true, "{foreign}");
        assert_eq!(foreign["facts"]["handoff_id"], "h1");
        let owned = check(fork, json!({"scope": {"sessions": ["s1"], "owned_handoffs": ["h1"]}}));
        assert_eq!(owned["facts"]["foreign_source"], false);
        let sourced = check(
            fork,
            json!({"scope": {"sessions": ["s1", "s3"], "handoff_sources": {"h1": "s3"}}}),
        );
        assert_eq!(sourced["facts"]["foreign_source"], false);
    }
}

#[test]
fn a_hosted_start_keeps_its_mode_and_gets_the_same_checks_as_session_new() {
    for (harness, mode) in [("cmux", "free"), ("cmux-models", "free_zdr"), ("cloud-v2", "zdr")] {
        let mut msg = json!({"jsonrpc":"2.0","id":8,"method":"chat.inference.new","params":{
            "cwd":"/tmp","mcpServers":[], "_meta":{"acpmux":{"harness":harness,
            "model":"particle-ai/particle-1","inferenceMode":mode}}}});
        for remote in [false, true] {
            let state = json!({"remote_wire":remote});
            let got = check(&msg.to_string(), state.clone());
            let mut ordinary = msg.clone();
            ordinary["method"] = json!("session/new");
            let route = ordinary["params"]["_meta"]["acpmux"].as_object_mut().unwrap();
            route.remove("inferenceMode");
            let plain = check(&ordinary.to_string(), state);
            assert_eq!(got["frame"]["method"], "session/new", "{got}");
            assert_eq!(got["frame"]["params"], msg["params"]);
            assert_eq!(got["facts"], plain["facts"]);
            assert_eq!(got["facts"]["needs_path_check"], true);
        }
        // A stale page using the plain start cannot silently drop the mode.
        msg["method"] = json!("session/new");
        assert!(check(&msg.to_string(), json!({})).get("refuse").is_some());
    }
}

#[test]
fn inference_retargets_keep_every_mode_on_the_checked_wire_frame() {
    for mode in ["free", "free_zdr", "zdr"] {
        for (method, mut params) in [
            ("session/set_model", json!({"sessionId":"s1","modelId":"particle-ai/particle-1"})),
            (
                "acp.session.fork",
                json!({"sessionId":"s1","live":true,"harness":"cloud-v2","routeId":null,"model":"claude/particle-ai/particle-1"}),
            ),
        ] {
            params["_meta"] = json!({"acpmux":{"inferenceMode":mode}});
            let msg = json!({"jsonrpc":"2.0","id":8,"method":method,"params":params});
            let got = check(&msg.to_string(), json!({}));
            assert_eq!(got["frame"], msg, "{got}");
            assert_eq!(got["facts"]["method"], method, "{got}");
        }
    }
}

#[test]
fn a_hosted_start_requires_a_valid_route_and_cannot_bypass_the_start_rules() {
    for meta in [
        json!({}),
        json!({"harness":"cmux"}),
        json!({"harness":"cmux","inferenceMode":"auto"}),
        json!({"harness":"claude","inferenceMode":"free"}),
        json!({"harness":"cmux","inferenceMode":"free","peer":"other"}),
        json!({"harness":"cloud-v2","inferenceMode":"free","cloudRegistryId":"other"}),
        json!({"harness":"cloud-v2","inferenceMode":"free","adopt":{"harness":"claude"}}),
        json!({"harness":"cmux","inferenceMode":"zdr","model":"--help"}),
    ] {
        let msg = json!({"jsonrpc":"2.0","id":8,"method":"chat.inference.new",
            "params":{"_meta":{"acpmux":meta}}});
        let got = check(&msg.to_string(), json!({}));
        assert!(got.get("refuse").is_some(), "{got}");
    }
}

#[test]
fn a_session_new_starts_here_only_off_a_remote_wire() {
    let text = r#"{"jsonrpc":"2.0","id":8,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[]}}"#;
    let local = check(text, json!({}));
    let remote = check(text, json!({"remote_wire": true}));
    {
        assert_eq!(local["facts"]["starts_local_session"], true, "{local}");
        assert_eq!(local["facts"]["needs_path_check"], true);
        assert_eq!(remote["facts"]["starts_local_session"], false);
    }
}

#[test]
fn a_bad_request_is_invalid() {
    let bad = [
        json!({}),
        json!({"text": 1, "is_first": false}),
        json!({"text": "{}", "is_first": "no"}),
        json!({"text": "{}", "is_first": false, "remote_wire": 1}),
        json!({"text": "{}", "is_first": false, "local_app_token": 1}),
        json!({"text": "{}", "is_first": false, "mode_fields": "x"}),
        json!({"text": "{}", "is_first": false, "scope": []}),
        json!({"text": "{}", "is_first": false, "scope": {"sessions": [1]}}),
        json!({"text": "{}", "is_first": false, "scope": {"handoff_sources": {"h": 1}}}),
        json!({"text": "{}", "is_first": false, "denies": {"p": {"o": "yes"}}}),
        json!({"text": "{}", "is_first": false, "questions": {"p": "q"}}),
    ];
    for request in bad {
        assert_eq!(call("check_frame", &request), Err(ERR_INVALID), "{request}");
    }
    // A frame that is not JSON is a refusal, not a bad request.
    let got = call("check_frame", &json!({"text": "{", "is_first": false})).unwrap();
    assert_eq!(got["refuse"], "transport.invalid_frame");
}
