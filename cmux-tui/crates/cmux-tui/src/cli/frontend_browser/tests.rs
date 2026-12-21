//! Where an app-rendered browser tab goes and which tab the app made
//! (the end-to-end paths are in tests/browser_open_app.rs).

use serde_json::{Map, Value, json};

use super::*;

fn object(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

#[test]
fn no_parent_means_no_named_pane() {
    let route = object(json!({"machine": "current", "session": "current"}));
    let params =
        object(json!({"url": "https://a.test", "machine": "current", "session": "current"}));
    assert_eq!(named_parents(&route, &params), None);
}

#[test]
fn a_named_workspace_resolves_to_its_current_screen_pane_and_tab() {
    let route = object(json!({"session": "current"}));
    let params = object(json!({"workspace": "ws_a"}));
    assert_eq!(
        Value::Object(with_current_below(named_parents(&route, &params).unwrap())),
        json!({"session": "current", "workspace": "ws_a", "screen": "current",
               "pane": "current", "tab": "current"})
    );
}

#[test]
fn a_named_pane_keeps_its_parents_and_gets_the_current_tab() {
    // The daemon-read screen and workspace of the named pane are parents too;
    // only the levels below the pane become `current`.
    let selector = object(json!({"workspace": "ws_a", "screen": "screen_b", "pane": "pane_c"}));
    assert_eq!(
        Value::Object(with_current_below(selector)),
        json!({"workspace": "ws_a", "screen": "screen_b", "pane": "pane_c", "tab": "current"})
    );
}

#[test]
fn only_a_workspace_or_screen_with_no_pane_named_leaves_the_pane_to_the_app() {
    let route = object(json!({"session": "current"}));
    let names = |params: Value| names_no_pane(&route, &object(params));
    assert!(names(json!({"workspace": "ws_a"})));
    assert!(names(json!({"screen": "screen_b"})));
    assert!(!names(json!({"workspace": "ws_a", "pane": "pane_c"})));
    assert!(!names(json!({"pane": "pane_c"})));
    assert!(!names(json!({"url": "https://a.test"})));
}

#[test]
fn the_created_tab_is_the_first_tab_id_in_created() {
    let reply = json!({"created": ["ws_x", "tab_new", "tab_other"]});
    assert_eq!(created_tab(&reply).as_deref(), Some("tab_new"));
    assert_eq!(created_tab(&json!({"created": []})), None);
    assert_eq!(created_tab(&json!({"ran": true})), None);
}

#[test]
fn open_browser_targets_a_tab_of_the_pane_or_nothing() {
    let params = open_browser_params("https://a.test", None, Some("tab_c"));
    assert_eq!(params["action"], "openBrowser");
    assert_eq!(params["args"], json!({"url": "https://a.test"}));
    assert_eq!(params["target"], "tab:tab_c");
    assert_eq!(params["wait"], true);
    assert!(open_browser_params("https://a.test", None, None).get("target").is_none());
}

#[test]
fn open_browser_passes_an_asked_engine_and_no_engine_otherwise() {
    let chromium = open_browser_params("https://a.test", Some("cef"), None);
    assert_eq!(chromium["args"], json!({"url": "https://a.test", "engine": "cef"}));
    let webkit = open_browser_params("https://a.test", Some("webkit"), None);
    assert_eq!(webkit["args"]["engine"], "webkit");
    // No engine: the app's `browser.defaultEngine` decides.
    assert!(open_browser_params("https://a.test", None, None)["args"].get("engine").is_none());
}

#[test]
fn only_a_run_the_app_never_started_counts_as_never_ran() {
    let refused = |error: Value| never_ran(&Failure::Resource(error));
    assert!(refused(
        json!({"code": "unavailable", "details": {"reason": "This page has no tabs."}})
    ));
    assert!(refused(json!({"code": "busy", "details": {"state": "not_run"}})));
    assert!(refused(json!({"code": "timeout", "details": {"not_run": true}})));
    assert!(!refused(json!({"code": "timeout", "details": {"state": "in_progress"}})));
    assert!(!refused(json!({"code": "operation.failed", "details": {}})));
    assert!(!never_ran(&Failure::Transport("broken pipe".into())));
}

/// The app refused the run because it cannot place the caller (an agent whose
/// chat and workspace are gone): that refusal is final. Opening the tab on the
/// daemon's default pane instead put agents' tabs in the focused workspace,
/// Home (user, 2026-11-18). Only a window that shows a page (no focused pane)
/// falls back there.
#[test]
fn a_caller_the_app_cannot_place_never_opens_on_the_default_pane() {
    let fallback = |error: Value| opens_on_default_pane(&Failure::Resource(error));
    assert!(!fallback(json!({"code": "caller_unavailable",
        "details": {"agent_session": "a1", "not_run": true, "state": "rejected"}})));
    assert!(fallback(
        json!({"code": "unavailable", "details": {"reason": "This page has no tabs."}})
    ));
    assert!(!fallback(json!({"code": "operation.failed", "details": {}})));
}

#[test]
fn the_default_pane_is_the_daemons_current_one() {
    let route = object(json!({"machine": "current", "session": "current"}));
    let selector = default_pane_tab(&route);
    for key in ["machine", "session", "workspace", "screen", "pane", "tab"] {
        assert_eq!(selector[key], "current", "{key}");
    }
}

#[test]
fn a_failed_reveal_names_the_workspace_and_the_reason() {
    let line = reveal_failure("ws_a", &json!({"code": "unavailable", "message": "no window"}));
    assert_eq!(line, "cmux: tab opened in ws_a, but the window could not show it: no window");
    let line = reveal_failure("ws_a", &json!({"code": "app.unreachable"}));
    assert!(line.ends_with(": app.unreachable"), "{line}");
}

/// `cmux tab create browser --session X` from an agent in a plain terminal
/// drops the caller's own session terminal_id but keeps its agent claim so
/// `browser.agents.openSignedOut` still applies.
#[test]
fn other_session_caller_keeps_agent_claim_without_terminal() {
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |key: &str| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    };
    assert_eq!(
        other_session_caller_from(env(&[("CMUX_TUI_TERMINAL_ID", "t1"), ("CLAUDECODE", "1")])),
        json!({"agent": "claude"})
    );
    assert_eq!(
        other_session_caller_from(env(&[("CMUX_AGENT_SESSION", "s1"), ("CLAUDECODE", "1")])),
        json!({"agent_session": "s1", "agent": "claude"})
    );
    assert_eq!(other_session_caller_from(env(&[("CMUX_TUI_TERMINAL_ID", "t1")])), Value::Null);
}
