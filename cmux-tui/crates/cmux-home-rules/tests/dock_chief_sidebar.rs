//! Parity with CmuxNextAgentLanes `ChiefSidebar.swift`: menu removals, the unread checks and the
//! subagent link's open plan.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("dock.{name}"), &request).unwrap_or_else(|e| panic!("dock.{name}: {e}"))
}

#[test]
fn menu_removals_match_each_row_kind() {
    let removals = |is_app: bool, is_chief: bool, is_tile: bool| {
        op(
            "chief_sidebar_menu_removals",
            json!({"isApp": is_app, "isChief": is_chief, "isTile": is_tile}),
        )
    };
    assert_eq!(
        removals(false, false, false),
        json!(["sidebar.chief.toggleIdleSubagents", "sidebar.item.hideApp"])
    );
    assert_eq!(removals(true, false, false), json!(["sidebar.chief.toggleIdleSubagents"]));
    // No row offers the subagent fold: no subagent rows draw under the Chief (cmux#65795).
    assert_eq!(
        removals(false, true, false),
        json!(["sidebar.chief.toggleIdleSubagents", "sidebar.item.hideApp"])
    );
    assert_eq!(removals(true, true, false), json!(["sidebar.chief.toggleIdleSubagents"]));
    assert_eq!(
        removals(true, true, true),
        json!(["sidebar.chief.toggleIdleSubagents", "sidebar.item.toggleArchive"])
    );
    // isTile defaults to false, as in Swift.
    assert_eq!(
        op("chief_sidebar_menu_removals", json!({"isApp": true, "isChief": true})),
        json!(["sidebar.chief.toggleIdleSubagents"])
    );
}

#[test]
fn the_chief_is_unread_only_when_its_conversation_is() {
    let unread = json!(["c1", "dm-2"]);
    assert_eq!(
        op("chief_sidebar_is_unread", json!({"chief": "c1", "unread": unread})),
        json!(true)
    );
    assert_eq!(
        op("chief_sidebar_is_unread", json!({"chief": "c9", "unread": unread})),
        json!(false)
    );
    assert_eq!(
        op("chief_sidebar_is_unread", json!({"chief": null, "unread": unread})),
        json!(false)
    );
}

#[test]
fn the_top_row_dots_for_any_unread_chat() {
    assert_eq!(op("chief_sidebar_home_dot", json!({"homeUnread": 0})), json!(false));
    assert_eq!(op("chief_sidebar_home_dot", json!({"homeUnread": 3})), json!(true));
}

fn plan(request: Value) -> Value {
    op("chief_sidebar_link_plan", request)
}

#[test]
fn no_app_host_leaves_the_link_unhandled() {
    assert_eq!(
        plan(json!({"chiefHost": "mac", "shown": true})),
        json!({"steps": [], "then": "unhandled"})
    );
}

#[test]
fn this_home_reveals_then_opens_beside_then_opens_its_workspace() {
    let here = json!({"chiefHost": "mac", "appHost": "mac", "shown": true, "besideTab": "t1", "canOpenRight": true});
    assert_eq!(plan(here), json!({"steps": ["reveal", "openRight"], "then": "openHere"}));
    // No tab beside, or no right-open: straight to the workspace.
    let no_beside = json!({"chiefHost": "mac", "appHost": "mac", "canOpenRight": true});
    assert_eq!(plan(no_beside), json!({"steps": [], "then": "openHere"}));
    let no_right = json!({"chiefHost": "mac", "appHost": "mac", "besideTab": "t1"});
    assert_eq!(plan(no_right), json!({"steps": [], "then": "openHere"}));
}

#[test]
fn another_home_opens_only_a_session_it_keeps() {
    let base =
        json!({"chiefHost": "cloud", "appHost": "mac", "besideTab": "t1", "canOpenRight": true});
    // Never beside: openRight is this home's only.
    assert_eq!(plan(base.clone()), json!({"steps": [], "then": "unhandled"}));
    let mut keeps = base.clone();
    keeps["canCheckKept"] = json!(true);
    assert_eq!(plan(keeps.clone()), json!({"steps": [], "then": "checkKept"}));
    keeps["opening"] = json!(true);
    keeps["shown"] = json!(true);
    assert_eq!(plan(keeps), json!({"steps": ["reveal"], "then": "alreadyOpening"}));
}
