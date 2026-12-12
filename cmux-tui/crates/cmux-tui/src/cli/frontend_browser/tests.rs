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

#[test]
fn an_agents_first_tab_starts_its_group_and_later_tabs_join_it() {
    let none = json!([]);
    assert_eq!(agent_group_plan(&none, "tab_new", "slack-setup"), AgentGroup::Starts);
    let groups = json!({"value": [
        {"id": "tg_person", "name": "Reading", "tab_ids": ["tab_a"]},
        {"id": "tg_agent", "name": "slack-setup", "tab_ids": ["tab_b"]},
    ]});
    assert_eq!(
        agent_group_plan(&groups, "tab_new", "slack-setup"),
        AgentGroup::Joins("tg_agent".into())
    );
    // Another agent's group is not this one's.
    assert_eq!(agent_group_plan(&groups, "tab_new", "other-agent"), AgentGroup::Starts);
    // A tab already in a group (it opened right after a grouped tab) stays there.
    let joined = json!([{"id": "tg_person", "name": "Reading", "tab_ids": ["tab_a", "tab_new"]}]);
    assert_eq!(agent_group_plan(&joined, "tab_new", "slack-setup"), AgentGroup::Stays);
}

#[test]
fn an_agents_group_has_a_short_one_line_name_and_a_stable_colour() {
    assert_eq!(agent_group_name("  slack-setup \nsecond line").as_deref(), Some("slack-setup"));
    assert_eq!(agent_group_name(" \n "), None);
    // Controls go before the first line with text is picked.
    assert_eq!(agent_group_name("\u{7}\nagent-b").as_deref(), Some("agent-b"));
    let long_a = format!("{}a", "x".repeat(60));
    let long_b = format!("{}b", "x".repeat(60));
    let (a, b) = (agent_group_name(&long_a).unwrap(), agent_group_name(&long_b).unwrap());
    assert_eq!(a.chars().count(), 48);
    assert_ne!(a, b, "a long shared prefix keeps two groups");
    // The step key is short and deterministic for any open key.
    let key = "k".repeat(128);
    assert_eq!(agent_group_key(&key), agent_group_key(&key));
    assert!(agent_group_key(&key).len() <= 128);
    assert_ne!(agent_group_key("a"), agent_group_key("b"));
    let colour = agent_group_color("slack-setup");
    assert_eq!(colour, agent_group_color("slack-setup"));
    assert!(AGENT_GROUP_COLORS.contains(&colour));
    // Grey reads as no colour: never an agent's.
    let names = (0..64).map(|n| format!("agent-{n}")).collect::<Vec<_>>();
    assert!(names.iter().all(|name| agent_group_color(name) != "grey"));
    let colours =
        names.iter().map(|name| agent_group_color(name)).collect::<std::collections::HashSet<_>>();
    assert_eq!(colours.len(), AGENT_GROUP_COLORS.len(), "every colour is used");
}

#[test]
fn two_opens_at_once_start_one_agent_group() {
    // Each open reads the pane's groups and starts one when its agent has none; the lock makes
    // that read and create one step, so two opens at the same instant start one group.
    let dir = tempfile::tempdir().unwrap();
    let groups = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let opens: Vec<_> = (0..4)
        .map(|_| {
            let (dir, groups) = (dir.path().to_path_buf(), groups.clone());
            std::thread::spawn(move || {
                let held = with_agent_group_lock(&dir, std::time::Duration::from_secs(5));
                assert!(held.is_some());
                let none = !groups.lock().unwrap().iter().any(|g| g == "claude-sr2");
                std::thread::sleep(std::time::Duration::from_millis(50));
                if none {
                    groups.lock().unwrap().push("claude-sr2".to_owned());
                }
            })
        })
        .collect();
    for open in opens {
        open.join().unwrap();
    }
    assert_eq!(*groups.lock().unwrap(), vec!["claude-sr2".to_owned()]);
}

#[test]
fn a_held_agent_group_lock_is_waited_for_only_so_long() {
    let dir = tempfile::tempdir().unwrap();
    let held = with_agent_group_lock(dir.path(), std::time::Duration::from_secs(1));
    assert!(held.is_some());
    let start = std::time::Instant::now();
    assert!(with_agent_group_lock(dir.path(), std::time::Duration::from_millis(100)).is_none());
    assert!(start.elapsed() < std::time::Duration::from_secs(2));
    drop(held);
    assert!(with_agent_group_lock(dir.path(), std::time::Duration::from_millis(100)).is_some());
}
