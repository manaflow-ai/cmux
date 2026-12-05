//! The tab drop target rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8], operation: &CStr) -> (i32, Vec<u8>) {
    let mut output = [0_u8; 16384];
    let mut written = 0_usize;
    // SAFETY: request and output remain live for the call; each pointer has its stated length,
    // the operation is NUL-terminated, and written is a valid exclusive output pointer.
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut written,
        )
    };
    (code, output[..written].to_vec())
}

fn ask(operation: &CStr, facts: Value) -> Value {
    let request = serde_json::to_vec(&facts).unwrap();
    let (code, output) = call(&request, operation);
    assert_eq!(code, OK);
    serde_json::from_slice(&output).unwrap()
}

// BonsplitDropParityTests: a tab's own place keeps its group; a group drag keeps none.
#[test]
fn own_place_matches_the_bonsplit_vectors() {
    let tabs = json!([{"id": "a"}, {"id": "b", "groupId": "g"}]);
    let tab = ask(
        c"window_tab_drop_targets_own_place",
        json!({"payload": {"tab": {"id": "b"}}, "tabs": tabs}),
    );
    assert_eq!(tab["place"], json!({"index": 1, "group": "g"}));
    let group = ask(
        c"window_tab_drop_targets_own_place",
        json!({"payload": {"group": {"id": "g", "tabIds": ["b"]}}, "tabs": tabs}),
    );
    assert_eq!(group["place"], json!({"index": 1, "group": null}));
    let away = ask(
        c"window_tab_drop_targets_own_place",
        json!({"payload": {"tab": {"id": "z"}}, "tabs": tabs}),
    );
    assert_eq!(away["place"], Value::Null);
    let id =
        ask(c"window_tab_drop_targets_drag_id", json!({"group": {"id": "g", "tabIds": ["b"]}}));
    assert_eq!(id["id"], "g");
}

#[test]
fn drop_kinds_answer_in_the_reducer_shape() {
    let gap = ask(
        c"window_tab_drop_targets_sidebar_kind",
        json!({"hit": {"newWorkspace": {"group": "g", "rootIndex": 2}}}),
    );
    assert_eq!(
        gap["proposal"],
        json!({"kind": {"kind": "new_workspace", "group_id": "g", "index": 2}, "refused": false})
    );
    let refused = ask(c"window_tab_drop_targets_sidebar_kind", json!({"refuses": true}));
    assert_eq!(refused["proposal"]["refused"], true);
    assert_eq!(ask(c"window_tab_drop_targets_sidebar_kind", json!({}))["proposal"], Value::Null);
    let center = ask(
        c"window_tab_drop_targets_layout_kind",
        json!({"target": {"center": {"stripId": "s", "tabCount": 3}}}),
    );
    assert_eq!(
        center["kind"],
        json!({"kind": "strip", "strip_id": "s", "index": 3, "group_id": null})
    );
    let edge = ask(
        c"window_tab_drop_targets_layout_kind",
        json!({"target": {"edge": {"paneId": "p", "edge": "left"}}}),
    );
    assert_eq!(edge["kind"], json!({"kind": "new_split", "pane_id": "p", "edge": "left"}));
    let clamped = ask(
        c"window_tab_drop_targets_clamp_to_layout",
        json!({"point": {"x": -5, "y": 90}, "bounds": {"width": 100, "height": 50}}),
    );
    assert_eq!(clamped["point"], json!({"x": 0.5, "y": 49.5}));
}

// HomeLoneDockTests: Home keeps its own tab and drops the promote entries from its menu.
#[test]
fn home_keeps_its_tab_through_the_abi() {
    let home = ask(
        c"window_tab_drop_targets_tab_stays_put",
        json!({"kind": "home", "homeKeepsTab": true}),
    );
    assert_eq!(home["staysPut"], true);
    assert_eq!(
        home["menuRemovals"],
        json!(["palette.moveTabToNewWorkspace", "tab.moveToNewWindow"])
    );
    let right = ask(
        c"window_tab_drop_targets_tab_stays_put",
        json!({"kind": "home", "homeKeepsTab": false}),
    );
    assert_eq!(right["staysPut"], false);
    assert_eq!(right["kindStaysPut"], true);
    assert_eq!(right["menuRemovals"], json!([]));
}

#[test]
fn workspace_merge_and_drag_ops_answer_through_the_abi() {
    let allowed = ask(
        c"window_tab_drop_targets_merge_allowed",
        json!({"ids": ["a"], "sourceExists": true, "shownId": "b", "sameDaemon": true}),
    );
    assert_eq!(allowed["allowed"], true);
    let home = ask(
        c"window_tab_drop_targets_merge_allowed",
        json!({"ids": ["a"], "sourceExists": true, "sourceKind": "home", "shownId": "b", "sameDaemon": true}),
    );
    assert_eq!(home["allowed"], false);
    let keeps = ask(
        c"window_tab_drop_targets_merge_hit_keeps",
        json!({"kind": {"kind": "new_dock", "screen_id": "s", "edge": "left"}, "merges": true, "multiView": true}),
    );
    assert_eq!(keeps["keeps"], false);
    let closing = ask(
        c"window_tab_drop_targets_finish_closing",
        json!({"moved": true, "exists": true, "allEmpty": true, "hasDaemon": true}),
    );
    assert_eq!(closing["closing"], "close");
    let hit = ask(
        c"window_tab_drop_targets_workspace_hit",
        json!({"ids": ["a", "b"], "sourceMembers": ["a", "b"], "isGroup": true, "otherWindow": true}),
    );
    assert_eq!(hit, json!({"wholeGroup": true, "dragsAllOfSource": true}));
    let highlight = ask(
        c"window_tab_drop_targets_workspace_highlight",
        json!({"outcome": "windowAppend", "hasHit": false}),
    );
    assert_eq!(highlight["highlight"], "windowFrame");
    let frame = ask(
        c"window_tab_drop_targets_landing_frame",
        json!({"target": {"x": 100, "y": 200, "width": 40, "height": 20}, "card": {"width": 10, "height": 8}}),
    );
    assert_eq!(frame["frame"], json!({"x": 115.0, "y": 206.0, "width": 10.0, "height": 8.0}));
    let moved =
        ask(c"window_tab_drop_targets_source_workspace_move", json!({"last": "newWorkspace"}));
    assert_eq!(moved["move"], "atGapExcludingSelf");
    let choices = ask(
        c"window_tab_drop_targets_commit_choices",
        json!({"emptiesSourcePane": true, "sourcePaneId": "p", "splitsBehind": false}),
    );
    assert_eq!(choices, json!({"emptiedPane": "p", "groupSplit": {"new": {"emptying": true}}}));
    let more = ask(
        c"window_tab_drop_targets_reorder_continues",
        json!({"moved": 1, "count": 2, "hasStep": true}),
    );
    assert_eq!(more["continues"], true);
    assert_eq!(call(b"{\"payload\": 3}", c"window_tab_drop_targets_own_place").0, ERR_INVALID);
}
