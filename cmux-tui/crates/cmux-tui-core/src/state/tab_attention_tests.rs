//! tab-attention-v1: an agent marks the tab where the person must act. The
//! mark rides on the tab record (`extra.attention`), never moves focus, and
//! clears on the agent's clear, a browser tab's navigation, or the tab's
//! close; a reopened tab does not bring it back.

use serde_json::json;

use super::tests::{
    changes_after, error_code, mutate, read, revision, send, snapshot, tab_id, terminal_tabs,
};
use crate::mux::*;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;
use crate::workspace_registry::FrontendBrowserRecord;

const REASON: &str = "Confirm GitHub access";

fn browser_tab(mux: &Arc<Mux>) -> SurfaceId {
    let terminal = terminal_tabs(mux, 1)[0];
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let record = FrontendBrowserRecord {
        engine: "webkit".into(),
        url: "https://github.com/settings/apps".into(),
        title: None,
        favicon_url: None,
        profile_id: None,
        owner: None,
    };
    mux.new_frontend_browser_tab(Some(pane), record, None).unwrap().id
}

fn listed_attention(mux: &Mux, tab: &str) -> Value {
    snapshot(mux)["tabs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|listed| listed["id"] == tab)
        .map(|listed| listed["extra"]["attention"].clone())
        .unwrap_or(Value::Null)
}

fn focused(mux: &Mux) -> Option<SurfaceId> {
    mux.active_surface()
}

#[test]
fn an_agent_marks_a_tab_without_moving_focus_and_clears_it() {
    let mux = Mux::new_for_test("state-tab-attention", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let tab = tab_id(&mux, tabs[0]);
    let focus_before = focused(&mux);
    let marked =
        mutate(&mux, "tab.update", json!({"tab": tab, "attention": REASON}), "attention-1");
    assert_eq!(marked["extra"]["attention"]["reason"], REASON);
    assert!(marked["extra"]["attention"]["at_ms"].as_u64().is_some());
    assert_eq!(listed_attention(&mux, &tab)["reason"], REASON);
    assert_eq!(focused(&mux), focus_before, "a request never moves focus");
    let zoomed = mutate(&mux, "tab.update", json!({"tab": tab, "zoom": 1.5}), "attention-2");
    assert_eq!(zoomed["extra"]["attention"]["reason"], REASON, "another field keeps the mark");
    let cleared = mutate(&mux, "tab.update", json!({"tab": tab, "attention": null}), "attention-3");
    assert!(cleared["extra"].get("attention").is_none());
    assert_eq!(cleared["extra"]["zoom"], 1.5);
    let bad_values = [
        json!(""),
        json!("two\nlines"),
        json!("two\u{2028}lines"),
        json!(true),
        json!("x".repeat(201)),
    ];
    for (index, bad) in bad_values.into_iter().enumerate() {
        assert_eq!(
            error_code(send(
                &mux,
                "tab.update",
                json!({"tab": tab, "attention": bad}),
                Some(&format!("attention-bad-{index}"))
            )),
            "validation.invalid",
            "{bad}"
        );
    }
}

#[test]
fn a_browser_tab_drops_its_mark_when_its_page_changes_but_not_on_a_title_change() {
    let mux = Mux::new_for_test("state-tab-attention-nav", SurfaceOptions::default());
    let browser = browser_tab(&mux);
    let tab = tab_id(&mux, browser);
    mutate(&mux, "tab.update", json!({"tab": tab, "attention": REASON}), "attention-nav-1");
    mux.update_frontend_browser_tab(browser, None, Some("GitHub".into()), None).unwrap();
    assert_eq!(listed_attention(&mux, &tab)["reason"], REASON, "a title alone keeps the mark");
    mux.update_frontend_browser_tab(
        browser,
        Some("https://github.com/settings/apps".into()),
        None,
        None,
    )
    .unwrap();
    assert_eq!(listed_attention(&mux, &tab)["reason"], REASON, "the same page keeps the mark");
    mux.update_frontend_browser_tab(browser, Some("https://github.com/".into()), None, None)
        .unwrap();
    assert!(listed_attention(&mux, &tab).is_null(), "another page clears the mark");
    // The agent marks the page the tab is on now; that page's navigation
    // clear, arriving after the mark, keeps it (it decides in its own commit).
    mutate(&mux, "tab.update", json!({"tab": tab, "attention": REASON}), "attention-nav-2");
    assert!(listed_attention(&mux, &tab).get("page").is_none(), "extra.attention shows no page");
    mux.clear_attention_after_navigation(&crate::Actor::Daemon, browser, "https://github.com/");
    assert_eq!(listed_attention(&mux, &tab)["reason"], REASON, "a late clear for its own page");
    // A stale clear for a page the tab already left (two navigations
    // overlapping) keeps the mark the agent set on the page it is on now.
    mux.clear_attention_after_navigation(
        &crate::Actor::Daemon,
        browser,
        "https://github.com/settings/apps",
    );
    assert_eq!(listed_attention(&mux, &tab)["reason"], REASON, "a stale clear dropped the mark");
    mux.update_frontend_browser_tab(browser, Some("https://github.com/x".into()), None, None)
        .unwrap();
    assert!(listed_attention(&mux, &tab).is_null(), "the next page clears it");
}

#[test]
fn a_closed_tab_drops_its_mark_and_a_reopen_does_not_bring_it_back() {
    let mux = Mux::new_for_test("state-tab-attention-close", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let tab = tab_id(&mux, tabs[1]);
    mutate(&mux, "tab.update", json!({"tab": tab, "attention": REASON}), "attention-close-1");
    mutate(&mux, "tab.close", json!({"tab": tab}), "attention-close-2");
    let closed = read(&mux, "closed.list", json!({}));
    let reopened = mutate(
        &mux,
        "closed.reopen",
        json!({"closed": closed[0]["id"].clone()}),
        "attention-close-3",
    );
    let reopened = reopened["tab_ids"][0].as_str().unwrap();
    assert!(listed_attention(&mux, reopened).is_null());
}

#[test]
fn attention_request_identity_clear_is_guarded_and_validated() {
    let mux = Mux::new_for_test("state-attention-request-id", SurfaceOptions::default());
    let tab = tab_id(&mux, terminal_tabs(&mux, 1)[0]);
    let a = mutate(&mux, "tab.update", json!({"tab":tab,"attention":REASON}), "request-a");
    let a_id = a["extra"]["attention"]["request_id"].clone();
    let b = mutate(&mux, "tab.update", json!({"tab":tab,"attention":REASON}), "request-b");
    let b_id = b["extra"]["attention"]["request_id"].clone();
    assert_ne!(a_id, b_id);
    let stale = mutate(
        &mux,
        "tab.update",
        json!({
            "tab":tab,"attention":null,"attention_request_id":a_id,"zoom":1.5
        }),
        "request-stale-clear",
    );
    assert_eq!(stale["extra"]["attention"]["request_id"], b_id);
    assert_eq!(stale["extra"]["zoom"], 1.5);
    // A retry replays the original result, never creates a third identity.
    let replay =
        send(&mux, "tab.update", json!({"tab":tab,"attention":REASON}), Some("request-b")).unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["value"]["extra"]["attention"]["request_id"], b_id);
    for (index, invalid) in [
        Value::Null,
        json!(true),
        json!(""),
        json!("0".repeat(31)),
        json!("0".repeat(33)),
        json!("A".repeat(32)),
        json!("é".repeat(16)),
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!(
            error_code(send(
                &mux,
                "tab.update",
                json!({
                    "tab":tab,"attention":null,"attention_request_id":invalid
                }),
                Some(&format!("request-invalid-{index}"))
            )),
            "validation.invalid"
        );
        assert_eq!(listed_attention(&mux, &tab)["request_id"], b_id);
    }
    for (index, attention) in [Some(json!(REASON)), None].into_iter().enumerate() {
        let mut params = json!({"tab":tab,"attention_request_id":b_id,"zoom":1.0});
        if let Some(value) = attention {
            params["attention"] = value;
        }
        assert_eq!(
            error_code(send(
                &mux,
                "tab.update",
                params,
                Some(&format!("request-wrong-use-{index}"))
            )),
            "validation.invalid"
        );
    }
    let cleared = mutate(
        &mux,
        "tab.update",
        json!({
            "tab":tab,"attention":null,"attention_request_id":b_id
        }),
        "request-current-clear",
    );
    assert!(cleared["extra"].get("attention").is_none());
}

/// The raw tree (what the TUI and other tree clients read) carries a tab's
/// mark as `attention: {reason, at_ms}`, and drops it when the agent clears it,
/// so a frontend draws marks without reading the resource API.
#[test]
fn the_raw_tree_carries_a_tab_attention_mark_until_it_clears() {
    let mux = Mux::new_for_test("state-tab-attention-tree", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let tab = tab_id(&mux, tabs[1]);
    let tree_tab = |mux: &Mux| {
        let decorations = mux.tree_decorations();
        let tree = mux.with_state(|state| crate::tree_wire::workspaces_json(state, &decorations));
        tree["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|workspace| workspace["screens"].as_array().unwrap().iter())
            .flat_map(|screen| screen["panes"].as_array().unwrap().iter())
            .flat_map(|pane| pane["tabs"].as_array().unwrap().iter())
            .find(|listed| listed["surface"] == json!(tabs[1]))
            .cloned()
            .unwrap()
    };
    assert!(tree_tab(&mux)["attention"].is_null());
    // What each `tab.update` tells subscribers: the tab's own `tab-changed`, carrying the mark as
    // the tree has it, and no `tree-changed` (which makes a delta client read the whole tree).
    let events = mux.subscribe();
    let sent = |events: &crate::MuxEventReceiver| {
        let (mut deltas, mut tree_changes) = (Vec::new(), 0);
        for event in events.try_iter() {
            match event {
                crate::MuxEvent::TreeChanged => tree_changes += 1,
                crate::MuxEvent::TreeDelta(delta) => deltas.push(delta),
                _ => {}
            }
        }
        (deltas, tree_changes)
    };
    mutate(&mux, "tab.update", json!({"tab": tab, "attention": REASON}), "attention-tree-1");
    let marked = tree_tab(&mux);
    assert_eq!(marked["attention"]["reason"], REASON);
    assert!(marked["attention"]["at_ms"].as_u64().is_some_and(|at| at > 0));
    assert!(marked["attention"].get("request_id").is_none(), "the tree shows only what is drawn");
    let (deltas, tree_changes) = sent(&events);
    assert_eq!(tree_changes, 0, "an attention mark sent tree-changed");
    assert_eq!(deltas.len(), 1, "an attention mark is one tab-changed: {deltas:?}");
    assert_eq!(deltas[0].kind, crate::TreeDeltaKind::TabChanged);
    assert_eq!(deltas[0].surface, Some(tabs[1]));
    assert_eq!(deltas[0].entity["attention"]["reason"], REASON, "the delta carries the mark");
    mutate(&mux, "tab.update", json!({"tab": tab, "attention": null}), "attention-tree-2");
    assert!(tree_tab(&mux)["attention"].is_null());
    let (deltas, tree_changes) = sent(&events);
    assert_eq!(tree_changes, 0, "clearing an attention mark sent tree-changed");
    assert_eq!(deltas.len(), 1, "a cleared mark is one tab-changed: {deltas:?}");
    assert!(deltas[0].entity["attention"].is_null(), "the delta carries the cleared mark");
    // Zoom, icon and the unread mark are no field of the tree: a commit of only those sends no
    // tree event at all.
    mutate(&mux, "tab.update", json!({"tab": tab, "icon": "🔥"}), "attention-tree-3");
    mutate(&mux, "tab.update", json!({"tab": tab, "marked_unread": true}), "attention-tree-4");
    let (deltas, tree_changes) = sent(&events);
    assert_eq!(
        (deltas.len(), tree_changes),
        (0, 0),
        "an icon or unread mark sent a tree event: {deltas:?}"
    );
}

/// One field update: its name, the tab, the update, and the check of what the event carries.
type TabUpdateCase<'a> = (&'a str, &'a String, serde_json::Value, fn(&serde_json::Value) -> bool);

/// The fields of `tab.update` that no tree lists (zoom, icon, the unread mark, a browser tab's
/// back and forward lists) reach a client through the tab's own record on `session.events`
/// (an upsert of the tab, the stream the app mirrors tab records from), and send no tree event:
/// no `tree-changed` and no tree delta. They never rode on the tree, so the `tree-changed` each
/// commit sent told no client anything, and made every delta client read the whole tree again.
#[test]
fn tab_update_fields_that_no_tree_lists_reach_session_events_and_send_no_tree_event() {
    let mux = Mux::new_for_test("state-tab-update-own-event", SurfaceOptions::default());
    let terminal = tab_id(&mux, terminal_tabs(&mux, 1)[0]);
    let browser = tab_id(&mux, browser_tab(&mux));
    let cases: Vec<TabUpdateCase<'_>> = vec![
        ("zoom", &terminal, json!({"zoom": 1.5}), |extra| extra["zoom"] == 1.5),
        ("icon", &terminal, json!({"icon": "🔥"}), |extra| extra["icon"] == "🔥"),
        ("marked_unread", &terminal, json!({"marked_unread": true}), |extra| {
            extra["marked_unread"] == true
        }),
        (
            "back and forward",
            &browser,
            json!({"back": ["https://example.com"], "forward": []}),
            |extra| extra["back"] == json!(["https://example.com"]),
        ),
    ];
    for (name, tab, fields, shown) in cases {
        let before = revision(&mux);
        let events = mux.subscribe();
        let mut params = fields;
        params["tab"] = json!(tab);
        let value = mutate(&mux, "tab.update", params, &format!("own-event-{name}"));
        assert!(shown(&value["extra"]), "tab.update {name} answered {value}");
        let published = changes_after(&mux, before)
            .into_iter()
            .find(|change| change["resource"] == "tab" && change["id"] == json!(tab));
        let published = published.unwrap_or_else(|| panic!("tab.update {name} published no tab"));
        assert!(
            shown(&published["value"]["extra"]),
            "tab.update {name}: session.events holds {published}"
        );
        let tree_events = events
            .try_iter()
            .filter(|event| {
                matches!(
                    event,
                    crate::MuxEvent::TreeChanged
                        | crate::MuxEvent::TreeDelta(_)
                        | crate::MuxEvent::TreeSelectionChanged(_)
                )
            })
            .count();
        assert_eq!(tree_events, 0, "tab.update {name} sent a tree event");
    }
}
