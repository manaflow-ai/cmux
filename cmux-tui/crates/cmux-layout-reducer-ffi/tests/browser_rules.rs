//! Browser rules through the C ABI. The app asks where a link opens, how an engine event updates
//! a tab, and how URL filtering, agent navigation, downloads and password filling are decided.

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CString;

fn call(op: &str, request: &[u8]) -> (i32, Value) {
    let op = CString::new(op).unwrap();
    let mut output = vec![0u8; 1 << 12];
    let mut len = 0usize;
    // SAFETY: every pointer is live for the call, with its length.
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            op.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body =
        if code == OK { serde_json::from_slice(&output[..len]).unwrap() } else { Value::Null };
    (code, body)
}

#[test]
fn browser_rules_window_decide_inserts_a_middle_click_as_a_background_tab() {
    let request = json!({
        "request": {"kind": 0, "disposition": 4, "sourceBrowser": 11,
                    "url": "https://example.com/", "userGesture": true, "profilePath": "/profile",
                    "persistentProfile": true},
        "candidates": [{"anchor": 7, "profilePath": "/profile", "holdsSource": true,
                        "lastShown": true, "visible": true}],
        "links": {"mapping": {"cmdClick": "linkPlacement"},
                  "click": {"gesture": "middle", "timestamp": 1.0}, "now": 1.0},
    });
    let (code, body) = call("browser_rules_window_decide", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"insert": {"anchor": 7, "disposition": "backgroundTab"}}));
}

#[test]
fn browser_rules_webkit_link_click_opens_cmd_click_where_links_go() {
    let request = json!({"command": true, "button": 0, "mapping": {"cmdClick": "linkPlacement"}});
    let (code, body) =
        call("browser_rules_webkit_link_click", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"open": {"_0": "linkPlacement"}}));
}

#[test]
fn browser_rules_tab_state_apply_ignores_a_superseded_loads_late_failure() {
    let (code, machine) = call("browser_rules_tab_state_new", b"{}");
    assert_eq!(code, OK);
    let request = json!({"machine": machine, "events": [
        {"started": {"_0": {"rawValue": 1}, "url": "https://a.example/"}},
        {"started": {"_0": {"rawValue": 2}, "url": "https://b.example/"}},
        {"failed": {"_0": {"rawValue": 1}, "_1": {"domain": "NSURLErrorDomain", "code": -1009,
                    "message": "offline", "failingURL": "https://a.example/"}}},
        {"committed": {"_0": {"rawValue": 2}}},
    ]});
    let (code, body) =
        call("browser_rules_tab_state_apply", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body["changed"], true);
    let state = &body["machine"]["state"];
    assert_eq!(state["phase"], json!({"committed": {}}));
    assert_eq!(state["url"], "https://b.example/");
    assert_eq!(state["security"], json!({"secure": {}}));
    assert_eq!(state["activeNavigation"], json!({"rawValue": 2}));
}

#[test]
fn browser_rules_url_policies_answer_through_the_c_abi() {
    let request = json!({"blocklist": ["*"], "allowlist": ["example.com"],
                         "urls": ["https://docs.example.com/a", "https://other.org", "about:blank"]});
    let (code, body) =
        call("browser_rules_url_filter_blocks", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!([false, true, false]));

    let (code, body) =
        call("browser_rules_agent_url_refuses", br#"{"url": "chrome://password-manager"}"#);
    assert_eq!(code, OK);
    assert_eq!(body, json!(true));

    let (code, body) =
        call("browser_rules_download_decision", br#"{"isFirst": false, "setting": "ask"}"#);
    assert_eq!(code, OK);
    assert_eq!(body, json!({"ask": {}}));

    let (code, body) = call("browser_rules_password_fill_switch", br#"{"agentDriven": true}"#);
    assert_eq!(code, OK);
    assert_eq!(body, json!({"state": {"allowedByProfile": true, "switchedOff": true}, "value": 0}));
}

#[test]
fn browser_rules_input_key_stroke_gives_a_meta_shortcut_its_editing_command() {
    let request = json!({"key": "z", "code": "KeyZ", "modifiers": ["Meta", "Shift"]});
    let (code, body) =
        call("browser_rules_input_key_stroke", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body["keyCode"], json!(6));
    assert_eq!(body["modifierFlags"], json!((1u64 << 20) | (1u64 << 17)));
    assert_eq!(body["editingCommand"], json!("redo:"));
}

#[test]
fn browser_rules_input_mouse_event_drags_while_a_button_is_held() {
    let request = json!({"held": ["left"], "type": "move", "button": "left"});
    let (code, body) =
        call("browser_rules_input_mouse_event", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"eventType": "leftMouseDragged", "held": ["left"]}));
}

#[test]
fn browser_rules_refuse_a_request_that_is_not_their_json() {
    let (code, _) = call("browser_rules_link_action", br#"{"gesture": "wave"}"#);
    assert_eq!(code, ERR_INVALID);
}

#[test]
fn browser_rules_automation_load_waits_round_trips_a_wait() {
    let step = |waits: Option<&Value>, mut body: Value| {
        if let Some(waits) = waits {
            body["waits"] = waits.clone();
        }
        let (code, reply) =
            call("browser_rules_automation_load_waits", &serde_json::to_vec(&body).unwrap());
        assert_eq!(code, OK);
        reply
    };
    let snap = step(None, json!({"do": "snapshot"}));
    let mut ticket = snap["ticket"].clone();
    ticket["navigation"] = json!(1);
    let reach =
        step(Some(&snap["waits"]), json!({"do": "reach", "target": "load", "ticket": ticket}));
    assert_eq!(reach["reach"], json!({"kind": "pending", "wait": 0}));
    let started = step(
        Some(&reach["waits"]),
        json!({"do": "navigationEvent", "event": {"kind": "started", "id": 1}}),
    );
    let done = step(
        Some(&started["waits"]),
        json!({"do": "navigationEvent", "event": {"kind": "finished", "id": 1}}),
    );
    assert_eq!(done["resolved"], json!([{"wait": 0}]));
}

#[test]
fn browser_rules_automation_cookie_clear_scopes_to_the_site() {
    let request = json!({
        "cookies": [
            {"name": "a", "domain": ".example.com", "path": "/"},
            {"name": "b", "domain": "other.example.com", "path": "/"},
        ],
        "host": "app.example.com",
        "filter": {"name": "a"},
    });
    let (code, body) = call(
        "browser_rules_automation_cookie_clear_matches",
        &serde_json::to_vec(&request).unwrap(),
    );
    assert_eq!(code, OK);
    assert_eq!(body, json!([true, false]));
}

#[test]
fn browser_rules_automation_driver_params_reads_typed_fields() {
    let request = json!({
        "method": "page.fill",
        "params": {"selector": "#q", "value": 3},
        "reads": [{"key": "selector", "read": "string"}, {"key": "value", "read": "string"}],
    });
    let (code, body) =
        call("browser_rules_automation_driver_params", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"error": "page.fill: value: expected a string, got a number"}));
}

#[test]
fn browser_rules_automation_frame_tree_flattens_parents_first() {
    let request =
        json!({"root": {"frameId": "7", "children": [{"frameId": "8", "url": "https://a.test/"}]}});
    let (code, body) =
        call("browser_rules_automation_frame_tree", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(
        body[1],
        json!({"frameId": "8", "parentFrameId": "7", "url": "https://a.test/", "isMain": false})
    );
}

#[test]
fn browser_rules_automation_dialog_respond_types_the_prompt_text() {
    let request = json!({
        "params": {"dialogId": "1", "accept": true, "promptText": "hi"},
        "held": {"kind": "textInput", "message": "name?", "defaultText": "d"},
    });
    let (code, body) =
        call("browser_rules_automation_dialog_respond", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"answer": {"kind": "text", "text": "hi"}}));
}

#[test]
fn browser_rules_automation_console_event_maps_a_pageerror() {
    let request = json!({"body": {"kind": "pageerror", "message": "boom"}});
    let (code, body) =
        call("browser_rules_automation_console_event", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!({"name": "pageerror", "payload": {"message": "boom", "stack": "boom"}}));
}

#[test]
fn browser_rules_linkroute_sign_in_to_close_names_the_one_tab_on_the_provider() {
    let request = json!({
        "tabs": [{"shown": [{"scheme": "https", "host": "example.com"}]},
                 {"shown": [null, {"scheme": "https", "host": "GitHub.com"}]}],
        "host": "github.com", "hosts": [],
    });
    let (code, body) =
        call("browser_rules_linkroute_sign_in_to_close", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    assert_eq!(body, json!(1));
}

#[test]
fn browser_rules_linkroute_is_new_tab_page_knows_the_blank_and_chromium_pages() {
    let (code, body) =
        call("browser_rules_linkroute_is_new_tab_page", br#"{"text":"chrome://newtab/"}"#);
    assert_eq!(code, OK);
    assert_eq!(body, json!(true));
    let (code, _) = call("browser_rules_linkroute_is_new_tab_page", b"{}");
    assert_eq!(code, ERR_INVALID);
}

#[test]
fn browser_rules_history_score_ranks_a_host_prefix_through_the_c_abi() {
    let request = json!({
        "entry": {"url": "https://www.github.com/", "title": "GitHub", "visitCount": 8,
                  "typedCount": 0, "lastVisit": 1000.0},
        "text": "git", "now": 1000.0, "home": "/Users/me",
    });
    let (code, body) = call("browser_rules_history_score", &serde_json::to_vec(&request).unwrap());
    assert_eq!(code, OK);
    // 600 host prefix + log2(8) * 40 + 120 (age 0) + (40 - 10 / 4).
    assert_eq!(body, json!(600.0 + 120.0 + 120.0 + 37.5));

    let (code, body) = call(
        "browser_rules_history_dedupe_key",
        &serde_json::to_vec(&json!({"url": "http://www.Example.com/"})).unwrap(),
    );
    assert_eq!(code, OK);
    assert_eq!(body, json!("example.com"));
}
