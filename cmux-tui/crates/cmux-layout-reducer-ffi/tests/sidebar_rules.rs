//! `sidebar_rules` through the C ABI, with the request shapes the Swift wrappers encode
//! (`GroupJoinHold`, `SidebarInsertMotion`, `SidebarPlaceholderGrace`, `SidebarSeed`,
//! `SidebarNeedsYou`, `SidebarRowEdits`).

use cmux_layout_reducer_ffi::{ERR_BUFFER, ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};

fn raw(request: &[u8]) -> (i32, Option<Value>) {
    let mut capacity = 4096;
    loop {
        let mut output = vec![0u8; capacity];
        let mut len = 0usize;
        let code = unsafe {
            cmux_layout_reducer_json(
                request.as_ptr(),
                request.len(),
                c"sidebar_rules".as_ptr(),
                output.as_mut_ptr(),
                output.len(),
                &mut len,
            )
        };
        if code == ERR_BUFFER {
            capacity = len.max(capacity * 2);
            continue;
        }
        let body =
            (code == OK).then(|| serde_json::from_slice(&output[..len]).expect("answer is JSON"));
        return (code, body);
    }
}

fn call(request: Value) -> Value {
    let (code, body) = raw(request.to_string().as_bytes());
    assert_eq!(code, OK, "{request}");
    body.expect("reply")
}

#[test]
fn the_swift_request_shapes_are_answered() {
    let pass = call(json!({
        "rule": "join_pass", "catching_up": false,
        "held": { "n": { "group": "lanes", "joined": false } },
        "nodes": [{ "kind": "workspace", "id": "n" }, { "kind": "group", "members": ["b"] }, { "kind": "item" }],
    }));
    assert_eq!(pass["hidden"], json!(["n"]));
    let claim = call(json!({ "rule": "join_claim", "held": pass["held"], "id": "n" }));
    assert_eq!(claim["claimed"], json!(true));
    assert_eq!(claim["held"]["n"]["joined"], json!(true));

    let travel = call(json!({ "rule": "insert_travel", "motion": "snap", "nudge": 6.0 }));
    assert_eq!(travel["travel"], json!(0.0));
    let open = call(json!({
        "rule": "open_frame", "motion": "nudge", "nudge": 6.0,
        "opening": { "x": 8.0, "y": 8.0, "width": 220.0, "height": 0.0 },
        "target": { "x": 8.0, "y": 8.0, "width": 220.0, "height": 28.0 },
    }));
    assert_eq!(open["frame"], json!({ "x": 8.0, "y": 8.0, "width": 220.0, "height": 22.0 }));
    let run = call(
        json!({ "rule": "shortest_run", "rows": [{ "top": 8.0, "bottom": 36.0 }, { "top": 8.0 }] }),
    );
    assert_eq!(run["height"], json!(28.0));

    let labels = call(
        json!({ "rule": "label_plan", "statuses": [null, "authFailed", "connecting", "unreachable"], "quiet_resume": false }),
    );
    assert_eq!(labels["verdicts"], json!(["keep", "reset", "hold", "hold_unless_allowed"]));

    let seed = call(json!({
        "rule": "seed_merge", "launching": true, "failed": [], "unloaded": [],
        "state": { "saved": ["pinned"], "settled": false, "suppressed": [] },
        "live": [{ "id": "machine:m", "has_workspaces": false,
                   "machine": { "id": "m", "local": false, "status": "connecting", "needs_attention": false } }],
    }));
    assert_eq!(seed["order"], json!([{ "saved": "pinned" }, { "live": 0 }]));
    assert_eq!(seed["state"]["suppressed"], json!([]));

    let tray = call(json!({
        "rule": "needs_you",
        "rows": [{ "id": "a", "state": "blocked", "placeholder": false }, { "id": "b", "state": "finished_unread", "placeholder": false }],
        "titles": { "a": "A", "p": "Parent" }, "parents": { "a": "p" },
    }));
    assert_eq!(
        tray,
        json!({ "items": [{ "row": 0, "reason": "waiting", "path": ["Parent"] }], "unread": 1, "first_unread": 1 })
    );

    let added = call(
        json!({ "rule": "fold_add", "folds": { "folds": {}, "serial": 0 }, "group": "g", "collapsed": true, "until_shown": true }),
    );
    let echo = call(json!({ "rule": "fold_echo", "folds": added["folds"], "last": [["g", true]] }));
    assert_eq!(
        echo["writes"],
        json!([{ "group": "g", "collapsed": true, "set_model": false, "confirmed": true }])
    );
}

#[test]
fn a_malformed_request_is_refused() {
    assert_eq!(raw(br#"{"rule":"no_such_rule"}"#).0, ERR_INVALID);
    assert_eq!(raw(b"not json").0, ERR_INVALID);
}
