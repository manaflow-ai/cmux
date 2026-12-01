//! Parity with AgentPriorityChats and HiddenChatPages (the Swift they replaced), through `chat_pages.*`.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chat_pages.{name}"), &request)
        .unwrap_or_else(|e| panic!("chat_pages.{name}: {e}"))
}

#[test]
fn merge_keeps_the_first_store_and_tags_by_machine() {
    let reply = op(
        "priority_merge",
        json!({"groups": [
            {"sort": true, "tag": "Mac", "items": [
                {"id": "b"}, {"id": "a", "peer": "p1", "peerName": "Studio"}, {"id": "c", "peer": "p2"}]},
            {"sort": true, "tag": "Mac", "items": [{"id": "a"}, {"id": "d"}]},
            {"tag": "Linux", "items": [{"id": "d"}, {"id": "z"}, {"id": "y"}, {"id": "skipped", "skip": true}]},
        ]}),
    );
    // Sorted within a store; a repeated id stays where it first came; remote order as given.
    assert_eq!(reply["ids"], json!(["a", "b", "c", "d", "z", "y"]));
    assert_eq!(
        reply["tags"],
        json!({"a": "Studio", "b": "Mac", "c": "p2", "d": "Mac", "z": "Linux", "y": "Linux"})
    );
}

#[test]
fn merge_leaves_a_lane_untagged_when_nothing_names_its_machine() {
    let reply = op(
        "priority_merge",
        json!({"groups": [{"items": [{"id": "a"}, {"id": "b", "peer": "p"}]}]}),
    );
    assert_eq!(reply["ids"], json!(["a", "b"]));
    assert_eq!(reply["tags"], json!({"b": "p"}));
}

#[test]
fn merge_skips_what_an_earlier_store_lists_or_that_has_no_lane() {
    let reply = op(
        "priority_merge",
        json!({"groups": [
            {"sort": true, "items": [{"id": "w2"}, {"id": "w1", "skip": true}, {"id": "w0"}]},
            {"items": [{"id": "w0"}, {"id": "r1"}, {"id": "w2"}]},
        ]}),
    );
    assert_eq!(reply["ids"], json!(["w0", "w2", "r1"]));
}

#[test]
fn move_swaps_with_the_neighbor_and_stays_at_the_ends() {
    let order = json!(["a", "b", "c"]);
    let r = op("priority_move", json!({"order": order, "id": "b", "step": -1}));
    assert_eq!(r, json!({"found": true, "order": ["b", "a", "c"]}));
    let r = op("priority_move", json!({"order": order, "id": "b", "step": 1}));
    assert_eq!(r, json!({"found": true, "order": ["a", "c", "b"]}));
    let r = op("priority_move", json!({"order": order, "id": "a", "step": -1}));
    assert_eq!(r, json!({"found": true, "order": null}));
    let r = op("priority_move", json!({"order": order, "id": "c", "step": 1}));
    assert_eq!(r, json!({"found": true, "order": null}));
    let r = op("priority_move", json!({"order": order, "id": "x", "step": 1}));
    assert_eq!(r, json!({"found": false, "order": null}));
}

#[test]
fn project_is_the_last_path_component_never_empty_or_root() {
    for (cwd, name) in [
        (json!("/Users/me/src/cmux"), json!("cmux")),
        (json!("/Users/me/src/cmux/"), json!("cmux")),
        (json!("cmux"), json!("cmux")),
        (json!("/"), Value::Null),
        (json!("//"), Value::Null),
        (json!(""), Value::Null),
        (Value::Null, Value::Null),
    ] {
        assert_eq!(op("priority_project", json!({"cwd": cwd}))["name"], name, "{cwd}");
    }
}

fn keeps(extra: Value) -> Value {
    let mut base = json!({"settingEnabled": true, "may": true, "turnsKnown": true, "busy": false});
    for (k, v) in extra.as_object().unwrap() {
        base[k] = v.clone();
    }
    base
}

#[test]
fn a_hidden_idle_chat_may_go_and_each_reason_keeps_it_in_order() {
    let page = |extra| op("hidden_keeps_page", keeps(extra));
    assert_eq!(page(json!({})), Value::Null);
    assert_eq!(page(json!({"settingEnabled": false, "excessNewTab": true})), "disabled");
    assert_eq!(
        page(json!({"settingEnabled": false})),
        Value::Null,
        "a chat goes with the setting off"
    );
    assert_eq!(page(json!({"heldAwake": true, "may": false})), "keeps_state");
    assert_eq!(page(json!({"may": false, "pairedFace": true})), "unsupported");
    assert_eq!(page(json!({"pairedFace": true, "pinned": true})), "paired_face");
    assert_eq!(page(json!({"pinned": true, "turnsKnown": false})), "pinned");
    assert_eq!(page(json!({"pinned": true, "includesPinned": true})), Value::Null);
    assert_eq!(page(json!({"turnsKnown": false, "busy": true})), "agent_turns_unknown");
    assert_eq!(page(json!({"busy": true})), "agent_busy");
}

#[test]
fn a_hidden_page_freezes_unless_something_keeps_it_awake() {
    let awake = |extra| op("hidden_keeps_awake", keeps(extra));
    assert_eq!(awake(json!({})), Value::Null);
    assert_eq!(awake(json!({"settingEnabled": false})), "disabled");
    assert_eq!(awake(json!({"heldAwake": true})), "disabled");
    assert_eq!(awake(json!({"may": false})), "unsupported");
    assert_eq!(awake(json!({"pairedFace": true})), "paired_face");
    assert_eq!(awake(json!({"pinned": true})), "pinned");
    assert_eq!(awake(json!({"turnsKnown": false})), "agent_turns_unknown");
    assert_eq!(awake(json!({"busy": true})), "agent_busy");
}

#[test]
fn the_idle_wait_follows_memory_pressure_and_is_floored() {
    let t = |pressure: &str, setting: Value| {
        op(
            "hidden_chat_threshold",
            json!({"idleWait": 60.0, "idleReleaseUnderWarning": 30.0, "minimumHidden": 10.0,
                   "pressure": pressure, "settingThreshold": setting}),
        )
    };
    assert_eq!(t("normal", Value::Null), json!({"idle": 60.0, "chat": 60.0}));
    assert_eq!(t("warning", Value::Null), json!({"idle": 30.0, "chat": 30.0}));
    assert_eq!(t("critical", Value::Null), json!({"idle": 0.0, "chat": 10.0}));
    assert_eq!(t("normal", json!(20.0)), json!({"idle": 60.0, "chat": 20.0}));
    assert_eq!(t("normal", json!(120.0)), json!({"idle": 60.0, "chat": 60.0}));
    assert_eq!(t("normal", json!(2.0)), json!({"idle": 60.0, "chat": 10.0}));
}

fn release(pages: Value) -> Value {
    op(
        "hidden_plan_release",
        json!({"pages": pages, "chatThreshold": 60.0, "minimumHidden": 10.0,
                                      "warmHidden": 2, "onScreenRecheck": 1.0}),
    )
}

#[test]
fn the_two_newest_hidden_chats_stay_warm_and_the_rest_go_after_the_minimum() {
    let plan = release(json!([
        {"key": "newest", "hiddenFor": 11.0},
        {"key": "second", "hiddenFor": 12.0},
        {"key": "old", "hiddenFor": 13.0},
        {"key": "oldest", "hiddenFor": 14.0},
    ]));
    // Least recently seen first; the warm two wait their 60 s.
    assert_eq!(plan["release"], json!(["oldest", "old"]));
    assert_eq!(plan["next"], 48.0);
}

#[test]
fn a_chat_is_due_at_once_when_archived_or_its_workspace_hibernates_but_a_new_tab_is_not() {
    let plan = release(json!([
        {"key": "archived", "hiddenFor": 0.0, "archived": true},
        {"key": "workspace", "hiddenFor": 0.0, "workspaceDue": true},
        {"key": "tab", "hiddenFor": 0.0, "archived": true, "excessNewTab": true},
    ]));
    assert_eq!(plan["release"], json!(["archived", "workspace"]));
    assert_eq!(plan["next"], 10.0);
}

#[test]
fn a_kept_page_waits_for_its_retry_and_a_window_page_is_looked_at_again() {
    let plan = release(json!([
        {"key": "waiting", "hiddenFor": 100.0, "retryIn": 7.5},
        {"key": "due", "hiddenFor": 100.0, "retryIn": -1.0},
        {"key": "window", "hiddenFor": 75.0, "keptOnScreen": true},
        {"key": "window2", "hiddenFor": 70.0, "keptOnScreen": true},
    ]));
    assert_eq!(plan["clearRetry"], json!(["due"]));
    assert_eq!(plan["release"], json!(["due"]));
    // The retry's 7.5 s, and the window pages overdue by 15 s and 10 s: backed off by how long.
    assert_eq!(plan["next"], 7.5);
}

#[test]
fn an_overdue_window_page_backs_off_by_its_lateness() {
    let plan = release(json!([{"key": "window", "hiddenFor": 75.0, "keptOnScreen": true}]));
    assert_eq!(plan["release"], json!([]));
    assert_eq!(plan["next"], 15.0);
    let plan = release(json!([{"key": "window", "hiddenFor": 60.5, "keptOnScreen": true}]));
    assert_eq!(plan["next"], 1.0);
}

#[test]
fn a_release_names_its_cause_and_whether_it_needs_a_frame() {
    let begin = |extra: Value| {
        let mut req = json!({"hidden": 61.7, "forWorkspace": false, "newTab": false, "archived": false,
                             "minimumHidden": 10.0, "discardsAutomatically": false, "pressure": "normal"});
        for (k, v) in extra.as_object().unwrap() {
            req[k] = v.clone();
        }
        op("hidden_begin_release", req)
    };
    assert_eq!(
        begin(json!({})),
        json!({"hiddenFor": 61, "cause": "idle-chat timeout hidden=61s", "requiresFrame": false})
    );
    assert_eq!(
        begin(json!({"archived": true, "pressure": "critical"})),
        json!({"hiddenFor": 61, "cause": "archived-chat memory-pressure=critical hidden=61s", "requiresFrame": false})
    );
    assert_eq!(
        begin(json!({"forWorkspace": true})),
        json!({"hiddenFor": 61, "cause": "workspace-idle hidden=61s", "requiresFrame": false})
    );
    // The setting asked for it (past its own wait), short of discarding on its own: a first frame is needed.
    assert_eq!(
        begin(json!({"settingThreshold": 30.0})),
        json!({"hiddenFor": 61, "cause": "timeout hidden=61s", "requiresFrame": true})
    );
    assert_eq!(
        begin(json!({"settingThreshold": 30.0, "discardsAutomatically": true}))["requiresFrame"],
        false
    );
    // A New Tab beyond the cap follows the setting, not the idle release.
    assert_eq!(begin(json!({"newTab": true, "archived": true}))["cause"], "timeout hidden=61s");
}

#[test]
fn a_hidden_page_freezes_after_the_threshold_from_the_later_of_its_hide_and_its_wake() {
    let plan = |pages: Value| {
        op("hidden_plan_freeze", json!({"pages": pages, "threshold": 30.0, "onScreenRecheck": 1.0}))
    };
    let r = plan(json!([
        {"id": "due", "hiddenFor": 31.0},
        {"id": "soon", "hiddenFor": 20.0},
        {"id": "woke", "hiddenFor": 100.0, "awakeFor": 5.0},
        {"id": "window", "hiddenFor": 40.0, "keptOnScreen": true},
        {"id": "making", "hiddenFor": 30.0, "controlMissing": true},
    ]));
    assert_eq!(r["freeze"], json!(["due"]));
    // soon: 10 s; woke: 25 s; window: overdue 10 s; making: floor of 1 s.
    assert_eq!(r["next"], 1.0);
    let r = plan(
        json!([{"id": "soon", "hiddenFor": 20.0}, {"id": "woke", "hiddenFor": 100.0, "awakeFor": 5.0}]),
    );
    assert_eq!(r, json!({"freeze": [], "next": 10.0}));
    assert_eq!(plan(json!([])), json!({"freeze": [], "next": null}));
}
