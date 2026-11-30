//! The tab move rules (`TabMoves`, `PaneSwapDrag`, `LinkDragSession`, `DropReveal+Apply`,
//! `VerticalTabDrop`, the sidebar filter) must reach the app through the shipped JSON ABI.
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

fn tab(id: &str, pinned: bool, group: Option<&str>) -> Value {
    json!({"id": id, "isPinned": pinned, "groupId": group})
}

/// `VerticalTabListLayoutTests`' model: p1 p2 (pinned), a, w1 w2 (work), l1 (later), b.
fn vertical(id: &str, index: i64, group: Option<&str>) -> Value {
    let tabs = [
        tab("p1", true, None),
        tab("p2", true, None),
        tab("a", false, None),
        tab("w1", false, Some("work")),
        tab("w2", false, Some("work")),
        tab("l1", false, Some("later")),
        tab("b", false, None),
    ];
    let facts = json!({"list": {"tabs": tabs, "hasGroups": true}, "id": id, "index": index,
        "group": group});
    ask(c"window_tab_moves_vertical_drop", facts)["intent"].clone()
}

#[test]
fn move_guards_and_departures_answer_through_the_abi() {
    let refusal = |facts: Value| ask(c"window_tab_moves_refusal", facts)["refusal"].clone();
    assert_eq!(refusal(json!({})), json!("otherMachine"));
    assert_eq!(refusal(json!({"sameMachine": true, "crossesIncognito": true})), json!("incognito"));
    assert_eq!(refusal(json!({"sameMachine": true, "chatDockRefuses": true})), json!("chatDock"));
    assert_eq!(refusal(json!({"sameMachine": true})), Value::Null);
    let departs = |facts: Value| ask(c"window_tab_moves_departs", facts)["departs"].clone();
    assert_eq!(
        departs(json!({"located": "w1", "target": "w2", "hasController": true})),
        json!(true)
    );
    assert_eq!(
        departs(json!({"located": "w1", "target": "w1", "hasController": true})),
        json!(false)
    );
    let closes =
        |facts: Value| ask(c"window_tab_moves_departure_closes_pane", facts)["closes"].clone();
    let strip = json!([{"id": "t1", "inStore": false}, {"id": "t2", "inStore": true}]);
    assert_eq!(
        closes(json!({"closesPane": true, "paneTabCount": 0, "strip": strip, "departing": "t1"})),
        json!(true)
    );
    assert_eq!(
        closes(json!({"closesPane": true, "paneTabCount": 0, "strip": strip, "departing": "t2"})),
        json!(false),
        "another app-local tab keeps the pane"
    );
    let respawn = |facts: Value| ask(c"window_tab_moves_respawn", facts)["respawn"].clone();
    assert_eq!(respawn(json!({"kind": "pty"})), json!("terminal"));
    assert_eq!(
        respawn(json!({"kind": "browser", "frontendOwned": true, "engineOpen": true})),
        json!("browser")
    );
    assert_eq!(
        respawn(json!({"kind": "browser", "frontendOwned": true, "incognito": true,
        "engineOpen": true})),
        json!("none")
    );
    let route = |facts: Value| ask(c"window_tab_moves_workspace_route", facts);
    assert_eq!(route(json!({"crossesIncognito": true})), json!("refusedIncognito"));
    assert_eq!(route(json!({})), json!("gone"));
    assert_eq!(route(json!({"destinationKnown": true})), json!("remote"));
    assert_eq!(
        route(json!({"destinationKnown": true, "sameDaemon": true, "hasIntent": true})),
        json!("intent")
    );
    assert_eq!(
        route(json!({"destinationKnown": true, "sameDaemon": true, "stays": true})),
        json!({"plain": {"departs": false}})
    );
}

#[test]
fn workspace_names_answer_through_the_abi() {
    let name = ask(c"window_tab_moves_name_kind", json!({"kind": "browser"}));
    assert_eq!(name, json!({"nameKind": "browser", "readsPageTitle": true}));
    let name = ask(c"window_tab_moves_name_kind", json!({"kind": "browser", "incognito": true}));
    assert_eq!(name["readsPageTitle"], json!(false));
    let name = ask(c"window_tab_moves_name_kind", json!({"kind": "conversation"}));
    assert_eq!(name["nameKind"], json!("page"));
    let name = ask(c"window_tab_moves_name_kind", json!({"kind": "remoteTerminal"}));
    assert_eq!(name["nameKind"], json!("remoteTerminal"));
    let own = ask(c"window_tab_moves_own_name", json!({"agentSession": true}));
    assert_eq!(own["source"], json!("none"));
    let own = ask(c"window_tab_moves_own_name", json!({"title": "Home", "generic": ["Home"]}));
    assert_eq!(own, json!({"source": "home", "home": null}));
    let own = ask(c"window_tab_moves_own_name", json!({"title": "Plan", "generic": ["Home"]}));
    assert_eq!(own["home"], json!("Plan"));
}

#[test]
fn pane_swap_drags_answer_through_the_abi() {
    let moved =
        |target| ask(c"window_tab_moves_pane_move", json!({"target": target, "source": "p1"}));
    assert_eq!(
        moved(json!({"kind": "pane", "pane": "p2", "zone": "left"})),
        json!({"kind": "split", "pane": "p2", "edge": "left"})
    );
    assert_eq!(
        moved(json!({"kind": "pane", "pane": "p2", "zone": "center"})),
        json!({"kind": "refused"})
    );
    assert_eq!(
        moved(json!({"kind": "pane", "pane": "p1", "zone": "top"})),
        json!({"kind": "refused"})
    );
    assert_eq!(
        moved(json!({"kind": "newColumn", "screen": "s", "after": "c1"})),
        json!({"kind": "column", "screen": "s", "after": "c1"})
    );
    assert_eq!(moved(json!({"kind": "newColumn", "screen": "s"})), json!({"kind": "refused"}));
    assert_eq!(
        moved(json!({"kind": "newDock", "screen": "s", "edge": "left"})),
        json!({"kind": "dock", "screen": "s", "edge": "left"})
    );
    let press = |press: Value, strip: bool| {
        ask(c"window_tab_moves_pane_press", json!({"press": press, "stripDragsPanes": strip}))
    };
    assert_eq!(
        press(json!({"onEmptyStrip": true, "staysPut": true}), true),
        json!({"starts": true, "claims": false})
    );
    assert_eq!(
        press(json!({"onEmptyStrip": true, "option": true}), true),
        json!({"starts": true, "claims": true})
    );
    assert_eq!(
        press(json!({"onEmptyStrip": true, "staysPut": true, "command": true}), true),
        json!({"starts": false, "claims": false})
    );
    assert_eq!(press(json!({"onEmptyStrip": true}), true)["starts"], json!(false), "top row");
    let release = |armed: bool, target: Value| {
        ask(
            c"window_tab_moves_pane_release",
            json!({"armed": armed, "target": target, "own": "p1"}),
        )
    };
    assert_eq!(
        release(true, json!({"kind": "pane", "pane": "p2", "zone": "center"})),
        json!({"shows": true, "release": {"kind": "swap", "with": "p2"}})
    );
    assert_eq!(
        release(true, json!({"kind": "newDock", "screen": "s", "edge": "right"})),
        json!({"shows": true, "release": {"kind": "move"}})
    );
    assert_eq!(
        release(true, json!({"kind": "pane", "pane": "p1", "zone": "left"})),
        json!({"shows": false, "release": {"kind": "nothing"}})
    );
    assert_eq!(
        release(false, json!({"kind": "pane", "pane": "p2", "zone": "center"}))["release"],
        json!({"kind": "nothing"})
    );
    assert_eq!(release(true, Value::Null), json!({"shows": false, "release": {"kind": "nothing"}}));
}

#[test]
fn link_drags_answer_through_the_abi() {
    let step = |event: Value| ask(c"window_tab_moves_link_event", json!({"event": event}));
    assert_eq!(
        step(json!({"kind": "dragged"})),
        json!({"update": true, "finish": null, "consumes": true})
    );
    assert_eq!(
        step(json!({"kind": "up"})),
        json!({"update": true, "finish": true, "consumes": true})
    );
    assert_eq!(
        step(json!({"kind": "down"})),
        json!({"update": false, "finish": false, "consumes": false})
    );
    assert_eq!(
        step(json!({"kind": "key", "code": 53})),
        json!({"update": false, "finish": false, "consumes": true})
    );
    assert_eq!(
        step(json!({"kind": "key", "code": 12})),
        json!({"update": false, "finish": null, "consumes": false})
    );
    let begins = ask(c"window_tab_moves_link_begins", json!({"linkDrags": true}));
    assert_eq!(begins["begins"], json!(true));
    let begins =
        ask(c"window_tab_moves_link_begins", json!({"tabDragging": true, "linkDrags": true}));
    assert_eq!(begins["begins"], json!(false));
    let hover = |facts: Value| ask(c"window_tab_moves_link_hover", facts)["hover"].clone();
    assert_eq!(hover(json!({})), json!("none"));
    assert_eq!(hover(json!({"hasLayout": true})), json!("cancel"));
    assert_eq!(hover(json!({"hasLayout": true, "inside": true})), json!("wait"));
    assert_eq!(hover(json!({"hasLayout": true, "inside": true, "hasTarget": true})), json!("hide"));
    assert_eq!(
        hover(json!({"hasLayout": true, "inside": true, "hasTarget": true, "hasPlan": true})),
        json!("plan")
    );
}

#[test]
fn reveals_answer_through_the_abi() {
    let plan = ask(
        c"window_tab_moves_reveal_plan",
        json!({"showsWorkspace": true, "makesKey": true, "workspace": "ws", "fallback": "w1",
            "owner": "w2", "open": ["w1", "w2"]}),
    );
    assert_eq!(plan, json!({"selectIn": "w2", "claimIn": null, "bringToFront": "w2"}));
    let plan = ask(
        c"window_tab_moves_reveal_plan",
        json!({"showsWorkspace": true, "makesKey": true, "workspace": "ws", "fallback": "w1",
            "owner": "gone", "open": ["w1"]}),
    );
    assert_eq!(plan, json!({"selectIn": null, "claimIn": "w1", "bringToFront": "w1"}));
    let landing = |facts: Value| ask(c"window_tab_moves_landing_window", facts)["window"].clone();
    assert_eq!(
        landing(json!({"hasWorkspace": true, "preferring": "w1", "preferringLists": true,
            "acting": "w2", "actingOpen": true, "tabActing": "w3"})),
        json!("w1")
    );
    assert_eq!(
        landing(
            json!({"hasWorkspace": true, "preferring": "w1", "acting": "w2", "actingOpen": true,
            "tabActing": "w3"})
        ),
        json!("w2")
    );
    assert_eq!(
        landing(json!({"acting": "w2", "actingOpen": true, "tabActing": "w3"})),
        json!("w3")
    );
}

fn reorder(id: &str, from: usize, to: usize) -> Value {
    json!({"kind": "reorder", "id": id, "from": from, "to": to})
}

#[test]
fn vertical_drops_match_the_swift_vectors() {
    assert_eq!(vertical("b", 2, None), reorder("b", 6, 2));
    assert_eq!(vertical("a", 3, None), Value::Null);
    assert_eq!(vertical("a", 0, None), Value::Null);
    assert_eq!(vertical("w2", 3, Some("work")), reorder("w2", 4, 3));
    assert_eq!(
        vertical("a", 4, Some("work")),
        json!({"kind": "addToGroup", "id": "a", "group": "work", "index": 3})
    );
    assert_eq!(vertical("w1", 7, None), json!({"kind": "removeFromGroup", "id": "w1", "index": 6}));
    assert_eq!(vertical("w2", 5, None), json!({"kind": "removeFromGroup", "id": "w2", "index": 4}));
    assert_eq!(vertical("p1", 6, None), reorder("p1", 0, 1));
    assert_eq!(vertical("p2", 0, None), reorder("p2", 1, 0));
    let tabs: Vec<Value> = (0..6).map(|i| tab(&format!("t{i}"), false, None)).collect();
    let selected = ask(
        c"window_tab_moves_vertical_drop",
        json!({"list": {"tabs": tabs, "selection": ["t1", "t3"]}, "id": "t1", "index": 6}),
    );
    assert_eq!(
        selected["intent"],
        json!({"kind": "reorderTabs", "order": ["t0", "t2", "t4", "t5", "t1", "t3"]})
    );
}

#[test]
fn the_sidebar_filter_answers_through_the_abi() {
    let rows = json!([
        {"id": "1", "title": "Fíx Login", "folderLine": "~/app"},
        {"id": "2", "title": "Deploy", "status": "Running"},
        {"id": "1", "title": "fix again"},
    ]);
    let ids = |query: &str| {
        ask(c"window_tab_moves_sidebar_filter", json!({"query": query, "rows": rows}))["ids"]
            .clone()
    };
    assert_eq!(ids("   "), Value::Null);
    assert_eq!(ids("FIX"), json!(["1"]));
    assert_eq!(ids("fix app"), json!(["1"]));
    assert_eq!(ids("deploy running"), json!(["2"]));
    assert_eq!(ids("ＦＩＸ"), json!(["1"]));
}

#[test]
fn a_tab_moves_request_with_no_facts_is_invalid() {
    assert_eq!(call(b"not json", c"window_tab_moves_reveal_plan").0, ERR_INVALID);
    assert_eq!(call(b"{}", c"window_tab_moves_unknown").0, ERR_INVALID);
}
