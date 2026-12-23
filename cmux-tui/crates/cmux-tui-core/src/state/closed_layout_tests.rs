//! Reopen restores layouts (Leo 2026-10-19: "reopening tabs/workspaces
//! doesn't restore their layouts"). Close then reopen gives back the same
//! split tree (directions, shares, nesting), each pane's tabs in order with
//! its selected tab and pins, the focused and zoomed pane, the shown
//! screen, and a workspace's color, icon and title.

use serde_json::{Value, json};

use super::tests::{error_code, mutate, read, send, tab_id};
use crate::mux::*;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;
use crate::{Node, SplitDir};

/// A named terminal tab in `pane`.
fn named_tab(mux: &Arc<Mux>, pane: PaneId, name: &str) -> SurfaceId {
    let surface = mux.new_tab(Some(pane), None, None).unwrap().id;
    assert!(mux.rename_surface(surface, name.to_string()));
    surface
}

fn pane_of(mux: &Mux, surface: SurfaceId) -> PaneId {
    mux.with_state(|state| state.pane_of(surface).unwrap())
}

/// A split of `pane` holding one new tab named `name`.
fn split_named(mux: &Arc<Mux>, pane: PaneId, dir: SplitDir, name: &str) -> PaneId {
    let surface = mux.split(pane, dir, None).unwrap().id;
    assert!(mux.rename_surface(surface, name.to_string()));
    pane_of(mux, surface)
}

/// The layout of every screen of the workspace named `name`, by tab names:
/// splits with direction and share, each pane's tabs (with pins), selected
/// tab, focus and zoom; and the shown screen.
fn layout_of(mux: &Arc<Mux>, name: &str) -> Value {
    let (screens, active) = mux.with_state(|state| {
        let workspace = state
            .workspaces
            .iter()
            .find(|workspace| workspace.name == name)
            .unwrap_or_else(|| panic!("no workspace named {name}"));
        let screens = workspace
            .screens
            .iter()
            .map(|screen| {
                let panes = |pane: PaneId| {
                    let tabs = state.panes[&pane]
                        .tabs
                        .iter()
                        .map(|tab| state.resource_indexes.tab_ids[tab].to_string())
                        .collect::<Vec<_>>();
                    (tabs, state.panes[&pane].active_tab)
                };
                (describe_with(&screen.root, &panes), screen.active_pane, screen.zoomed_pane)
            })
            .collect::<Vec<_>>();
        (screens, workspace.active_screen)
    });
    let tab = |id: &str| read(mux, "tab.get", json!({"tab": id}));
    let screens = screens
        .into_iter()
        .map(|(tree, focused, zoomed)| name_tree(&tree, focused, zoomed, &tab))
        .collect::<Vec<_>>();
    json!({"screens": screens, "shown": active})
}

/// The split tree with each leaf's pane, tab ids and selected index.
enum Tree {
    Leaf(PaneId, Vec<String>, usize),
    Split(String, i64, Box<Tree>, Box<Tree>),
}

fn describe_with(node: &Node, panes: &impl Fn(PaneId) -> (Vec<String>, usize)) -> Tree {
    match node {
        Node::Leaf(pane) => {
            let (tabs, active) = panes(*pane);
            Tree::Leaf(*pane, tabs, active)
        }
        Node::Split { dir, ratio, a, b, .. } => Tree::Split(
            format!("{dir:?}"),
            (ratio * 100.0).round() as i64,
            Box::new(describe_with(a, panes)),
            Box::new(describe_with(b, panes)),
        ),
        Node::Stack { expanded, .. } => {
            let (tabs, active) = panes(*expanded);
            Tree::Leaf(*expanded, tabs, active)
        }
    }
}

fn name_tree(
    tree: &Tree,
    focused: PaneId,
    zoomed: Option<PaneId>,
    tab: &impl Fn(&str) -> Value,
) -> Value {
    match tree {
        Tree::Leaf(pane, tabs, active) => {
            let tabs = tabs
                .iter()
                .map(|id| {
                    let tab = tab(id);
                    let pin = if tab["extra"]["pinned"] == true { "pin:" } else { "" };
                    format!("{pin}{}", tab["name"].as_str().unwrap_or("?"))
                })
                .collect::<Vec<_>>();
            json!({
                "tabs": tabs,
                "active": active,
                "focused": *pane == focused,
                "zoomed": Some(*pane) == zoomed,
            })
        }
        Tree::Split(dir, ratio, a, b) => json!({
            "dir": dir,
            "ratio": ratio,
            "a": name_tree(a, focused, zoomed, tab),
            "b": name_tree(b, focused, zoomed, tab),
        }),
    }
}

/// A workspace `name` whose screen is
/// `[a1 a2* a3] | ([b1 b2] / [c1*])` at uneven shares, with `a3` pinned and
/// the `c` pane focused. Answers the workspace and its first tab.
fn nested_workspace(mux: &Arc<Mux>, name: &str) -> (WorkspaceId, SurfaceId) {
    let first = mux.new_workspace(Some(name.to_string()), None).unwrap().id;
    assert!(mux.rename_surface(first, "a1".into()));
    let a = pane_of(mux, first);
    named_tab(mux, a, "a2");
    let a3 = named_tab(mux, a, "a3");
    let b = split_named(mux, a, SplitDir::Right, "b1");
    named_tab(mux, b, "b2");
    let c = split_named(mux, b, SplitDir::Down, "c1");
    assert!(mux.set_ratio(a, SplitDir::Right, 0.3));
    assert!(mux.set_ratio(c, SplitDir::Down, 0.7));
    mutate(mux, "tab.pin", json!({"tab": tab_id(mux, a3)}), &format!("pin-{name}"));
    mux.select_tab(Some(a), Some(1), None);
    mux.select_tab(Some(b), Some(0), None);
    assert!(mux.focus_pane(c));
    let workspace = mux.with_state(|state| {
        let (index, _) = state.screen_of(a).unwrap();
        state.workspaces[index].id
    });
    (workspace, first)
}

fn workspace_public_id(mux: &Mux, workspace: WorkspaceId) -> String {
    mux.with_state(|state| {
        let index = state.workspace_index(workspace).unwrap();
        state.workspaces[index].public_id.to_string()
    })
}

#[test]
fn a_reopened_workspace_has_its_nested_splits_tabs_pins_selection_and_focus() {
    let mux = Mux::new_for_test("closed-layout-workspace", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, _) = nested_workspace(&mux, "nested");
    let before = layout_of(&mux, "nested");
    // The fixture is the layout it means to be.
    let screen = &before["screens"][0];
    assert_eq!(screen["dir"], "Right", "{before}");
    assert_eq!(screen["ratio"], 30, "{before}");
    assert_eq!(screen["a"]["tabs"], json!(["pin:a3", "a1", "a2"]), "{before}");
    assert_eq!(screen["b"]["dir"], "Down", "{before}");
    assert_eq!(screen["b"]["b"]["focused"], true, "{before}");

    let id = workspace_public_id(&mux, workspace);
    mutate(&mux, "workspace.close", json!({"workspace": id}), "close");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(layout_of(&mux, "nested"), before);
}

#[test]
fn a_reopened_workspace_shows_its_shown_screen_zoom_and_presentation() {
    let mux = Mux::new_for_test("closed-layout-screens", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, _) = nested_workspace(&mux, "two");
    // A second screen with a zoomed split, shown when the workspace closes:
    // the first screen's focus stays as it was.
    let second = mux.new_screen(Some(workspace), None).unwrap().id;
    assert!(mux.rename_surface(second, "s1".into()));
    let s = pane_of(&mux, second);
    let t = split_named(&mux, s, SplitDir::Right, "t1");
    assert!(mux.focus_pane(s));
    mux.zoom_pane(Some(t), ZoomMode::On).unwrap();
    let id = workspace_public_id(&mux, workspace);
    let params =
        json!({"workspace": id, "title": "Two", "color": "#336699", "icon": "server.rack"});
    mutate(&mux, "workspace.update", params, "present");
    let before = layout_of(&mux, "two");
    assert_eq!(before["shown"], 1, "{before}");
    assert_eq!(before["screens"][1]["b"]["zoomed"], true, "{before}");

    mutate(&mux, "workspace.close", json!({"workspace": id}), "close");
    let reopened = mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(layout_of(&mux, "two"), before);
    let workspace = super::tests::snapshot(&mux)["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["id"] == reopened["workspace_id"])
        .cloned()
        .unwrap_or_else(|| panic!("the reopened workspace is listed: {reopened}"));
    assert_eq!(workspace["extra"]["title"], "Two", "{workspace}");
    assert_eq!(workspace["extra"]["color"], "#336699", "{workspace}");
    assert_eq!(workspace["extra"]["icon"], "server.rack", "{workspace}");
}

/// A `cmux://workspace/` link to a closed workspace (cmux#25572): `closed.reopen
/// {workspace}` names it by the `ws_` id it had and reopens it with its layout, even
/// when newer closes came after it; a live or unknown id is not in the history.
#[test]
fn a_closed_workspace_reopens_by_the_id_it_had() {
    let mux = Mux::new_for_test("closed-layout-by-id", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, _) = nested_workspace(&mux, "linked");
    let before = layout_of(&mux, "linked");
    let id = workspace_public_id(&mux, workspace);
    mutate(&mux, "workspace.close", json!({"workspace": id}), "close-linked");
    // A newer close: Cmd-Shift-T would reopen this one, the link must not.
    let (newer, _) = nested_workspace(&mux, "newer");
    let newer = workspace_public_id(&mux, newer);
    mutate(&mux, "workspace.close", json!({"workspace": newer}), "close-newer");

    let reopened = mutate(&mux, "closed.reopen", json!({"workspace": id}), "reopen-linked");
    assert_eq!(reopened["kind"], "workspace", "{reopened}");
    assert_eq!(layout_of(&mux, "linked"), before);
    let named = mux.with_state(|state| {
        state
            .workspaces
            .iter()
            .find(|open| open.name == "linked")
            .map(|open| open.public_id.to_string())
    });
    assert_eq!(named.as_deref(), reopened["workspace_id"].as_str(), "{reopened}");

    // Reopened already, open, or never a workspace here: not in the history.
    let keeper = mux.with_state(|state| {
        state.workspaces.iter().find(|open| open.name == "keeper").unwrap().public_id.to_string()
    });
    for (gone, key) in [
        (id.as_str(), "again"),
        (keeper.as_str(), "live"),
        ("ws_00000000000000000000000000000000", "unknown"),
    ] {
        let reply = send(&mux, "closed.reopen", json!({"workspace": gone}), Some(key));
        assert_eq!(error_code(reply), "resource.not_found", "{gone}");
    }
    // The newer close stays in the history.
    let reply = send(&mux, "closed.reopen", json!({"workspace": newer}), Some("reopen-newer"));
    assert!(reply.is_ok(), "{reply:?}");
}

#[test]
fn a_reopened_screen_comes_back_in_its_splits_and_its_place() {
    let mux = Mux::new_for_test("closed-layout-screen", SurfaceOptions::default());
    let (workspace, _) = nested_workspace(&mux, "screens");
    let closing = mux.new_screen(Some(workspace), None).unwrap().id;
    assert!(mux.rename_surface(closing, "x1".into()));
    let x = pane_of(&mux, closing);
    let y = split_named(&mux, x, SplitDir::Down, "y1");
    named_tab(&mux, y, "y2");
    assert!(mux.set_ratio(y, SplitDir::Down, 0.25));
    mux.select_tab(Some(y), Some(0), None);
    // A third screen after it, so its place is in the middle.
    mux.new_screen(Some(workspace), None).unwrap();
    assert!(mux.focus_pane(y));
    let before = layout_of(&mux, "screens");
    let slot = mux.with_state(|state| {
        let (workspace, screen) = state.screen_of(x).unwrap();
        state.workspaces[workspace].screens[screen].id
    });
    assert!(mux.close_screen(slot).unwrap());
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    let after = layout_of(&mux, "screens");
    assert_eq!(after["screens"], before["screens"]);
    assert_eq!(after["shown"], 1, "the reopened screen is shown: {after}");
}

/// A closed tab whose pane is gone in between comes back in a pane split
/// off its neighbor as before, at the same share (cx-gzh.32).
#[test]
fn a_reopened_tab_whose_pane_closed_splits_its_neighbor_again() {
    let mux = Mux::new_for_test("closed-layout-tab", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    nested_workspace(&mux, "tab");
    let before = layout_of(&mux, "tab");
    let c1 = mux.with_state(|state| {
        let workspace = state.workspaces.iter().find(|workspace| workspace.name == "tab").unwrap();
        let screen = &workspace.screens[0];
        screen.active_pane
    });
    let surface = mux.with_state(|state| state.panes[&c1].tabs[0]);
    assert!(mux.close_surface(surface).unwrap());
    assert_ne!(layout_of(&mux, "tab"), before, "the pane closed with its tab");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(layout_of(&mux, "tab"), before);
}

/// `name`'s first pane holding one tab `l1`, split right into `r1`, which
/// is split down into `d1`: `l | (r / d)`, with `l` at 0.3 of the width.
fn left_of_a_stack(mux: &Arc<Mux>, name: &str) -> (SurfaceId, PaneId, PaneId, PaneId) {
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let first = mux.new_workspace(Some(name.to_string()), None).unwrap().id;
    assert!(mux.rename_surface(first, "l1".into()));
    let l = pane_of(mux, first);
    let r = split_named(mux, l, SplitDir::Right, "r1");
    let d = split_named(mux, r, SplitDir::Down, "d1");
    assert!(mux.set_ratio(l, SplitDir::Right, 0.3));
    (first, l, r, d)
}

/// A closed pane whose sibling was a split (`l` beside `r / d`) reopens
/// beside the whole split, full height at its share of the width, not
/// split off the one pane of it that it touched (`(l | r) / d`).
#[test]
fn a_reopened_pane_beside_a_split_splits_off_all_of_it_again() {
    let mux = Mux::new_for_test("closed-layout-beside-split", SurfaceOptions::default());
    let (l1, l, _, _) = left_of_a_stack(&mux, "beside");
    assert!(mux.focus_pane(l));
    let before = layout_of(&mux, "beside");
    assert!(mux.close_surface(l1).unwrap());
    assert_ne!(layout_of(&mux, "beside"), before, "the pane closed with its tab");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(layout_of(&mux, "beside"), before);
}

/// Close a pane, then the neighbor it was split off: two reopens put the
/// neighbor back and then the first pane split off it again, not as a tab
/// of whichever pane has the focus.
#[test]
fn two_closed_panes_reopen_in_their_splits_one_after_the_other() {
    let mux = Mux::new_for_test("closed-layout-two-panes", SurfaceOptions::default());
    let (_, _, r, d) = left_of_a_stack(&mux, "two");
    let (r1, d1) = mux.with_state(|state| (state.panes[&r].tabs[0], state.panes[&d].tabs[0]));
    assert!(mux.focus_pane(d));
    let before = layout_of(&mux, "two");
    assert!(mux.close_surface(d1).unwrap());
    assert!(mux.close_surface(r1).unwrap());
    mutate(&mux, "closed.reopen", json!({}), "reopen-r");
    mutate(&mux, "closed.reopen", json!({}), "reopen-d");
    assert_eq!(layout_of(&mux, "two"), before);
}

/// A record made before layouts were kept (no `layout`) still reopens, in
/// one pane, in order.
#[test]
fn a_screen_record_without_a_layout_reopens_in_one_pane() {
    let shape = super::closed_screen_layout::Shape::of(&json!({
        "name": null,
        "tabs": [{"kind": "terminal"}, {"kind": "terminal"}],
    }));
    assert!(shape.is_none());
}

/// A pane none of whose tabs is kept drops out with its split; its
/// sibling takes the space.
#[test]
fn a_pane_with_no_kept_tab_drops_out_of_the_reopened_tree() {
    use super::closed_screen_layout::Shape;
    let screen = json!({
        "tabs": [{"kind": "terminal"}, {"kind": "terminal"}],
        "layout": {"kind": "split", "direction": "right", "ratio": 0.4,
            "first": {"kind": "leaf", "pane": "p1"},
            "second": {"kind": "split", "direction": "down", "ratio": 0.5,
                "first": {"kind": "leaf", "pane": "p2"},
                "second": {"kind": "leaf", "pane": "p3"}}},
        "panes": {"p1": {"tabs": [0], "active": 0}, "p3": {"tabs": [1], "active": 0}},
    });
    let Some(Shape::Split { edge, share, first, second }) = Shape::of(&screen) else {
        panic!("a split of two panes");
    };
    assert_eq!(edge, TabDropEdge::Right);
    assert!((share - 0.6).abs() < 1e-6, "{share}");
    assert!(matches!(*first, Shape::Leaf { ref tabs, .. } if tabs == &[0]));
    assert!(matches!(*second, Shape::Leaf { ref tabs, .. } if tabs == &[1]));
}

/// A browser tab named `name` in `pane`.
fn named_browser(mux: &Arc<Mux>, pane: PaneId, name: &str) -> SurfaceId {
    let record = crate::workspace_registry::FrontendBrowserRecord {
        engine: "cef".into(),
        url: format!("https://example.com/{name}"),
        title: None,
        favicon_url: None,
        profile_id: None,
        owner: None,
    };
    let surface = mux.new_frontend_browser_tab(Some(pane), record, None).unwrap().id;
    assert!(mux.rename_surface(surface, name.to_string()));
    surface
}

/// The terminal a reopened screen starts with stands for the first
/// terminal record. When the first pane holds only browser tabs, that
/// terminal belongs on the other side of a split: it moves there, and the
/// first pane is filled before it leaves. Pins of tabs other than that
/// terminal come back too.
#[test]
fn a_reopened_workspace_whose_first_pane_has_no_terminal_keeps_its_splits() {
    let mux = Mux::new_for_test("closed-layout-browser-first", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let terminal = mux.new_workspace(Some("web".into()), None).unwrap().id;
    assert!(mux.rename_surface(terminal, "t1".into()));
    let a = pane_of(&mux, terminal);
    let w1 = named_browser(&mux, a, "w1");
    named_browser(&mux, a, "w2");
    mux.move_tab_to_split(terminal, a, TabDropEdge::Right, Some(0.35), None).unwrap();
    let t = pane_of(&mux, terminal);
    named_tab(&mux, t, "t2");
    mutate(&mux, "tab.pin", json!({"tab": tab_id(&mux, w1)}), "pin-w1");
    mux.select_tab(Some(a), Some(1), None);
    mux.select_tab(Some(t), Some(0), None);
    assert!(mux.focus_pane(a));
    let before = layout_of(&mux, "web");
    let screen = &before["screens"][0];
    assert_eq!(screen["dir"], "Right", "{before}");
    assert_eq!(screen["a"]["tabs"], json!(["pin:w1", "w2"]), "{before}");
    assert_eq!(screen["b"]["tabs"], json!(["t1", "t2"]), "{before}");

    let workspace = mux.with_state(|state| {
        let (index, _) = state.screen_of(a).unwrap();
        state.workspaces[index].id
    });
    let id = workspace_public_id(&mux, workspace);
    mutate(&mux, "workspace.close", json!({"workspace": id}), "close");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    assert_eq!(layout_of(&mux, "web"), before);
}

/// The splits a reopen rebuilds are not the user's moves: layout undo right
/// after it has nothing to fold back.
#[test]
fn layout_undo_after_a_reopen_leaves_the_reopened_splits() {
    let mux = Mux::new_for_test("closed-layout-undo", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, _) = nested_workspace(&mux, "undo");
    let before = layout_of(&mux, "undo");
    let id = workspace_public_id(&mux, workspace);
    mutate(&mux, "workspace.close", json!({"workspace": id}), "close");
    mutate(&mux, "closed.reopen", json!({}), "reopen");
    let focused = mux.with_state(|state| {
        let workspace = state.workspaces.iter().find(|workspace| workspace.name == "undo").unwrap();
        workspace.screens[0].active_pane
    });
    // Unconfirmed, so a rebuilt split left on the stack would answer with a
    // confirmation preview instead of this error.
    let error = mux.undo_layout(focused, None, false).unwrap_err();
    assert_eq!(error.downcast_ref::<LayoutUndoError>(), Some(&LayoutUndoError::Unavailable));
    assert_eq!(layout_of(&mux, "undo"), before);
}

/// A conversation tab (an agent pane, or a viewer page) of `record` in `pane`,
/// or moved into a new pane split right of it at 0.4 of the width, named `name`.
fn named_conversation(
    mux: &Arc<Mux>,
    pane: PaneId,
    split: bool,
    record: Value,
    name: &str,
) -> SurfaceId {
    use crate::state::conversation_tabs::ConversationTabTarget;
    use crate::state::conversation_tabs_store::ConversationTabRecord;
    let record = ConversationTabRecord::from_wire(&record).unwrap();
    let target = ConversationTabTarget::Pane(Some(pane));
    let surface = mux
        .new_conversation_tab_as(&crate::Actor::local_user(), target, record, None, None, None)
        .unwrap()
        .surface
        .id;
    assert!(mux.rename_surface(surface, name.to_string()));
    if split {
        mux.move_tab_to_split(surface, pane, TabDropEdge::Right, Some(0.4), None).unwrap();
    }
    surface
}

/// Two agent panes side by side; close the right one, then Reopen Closed: it
/// opens straight in its split on the right, under its own id, at its share,
/// in one `pane-added`. The left (main) pane never lists it, so no client
/// plays a tab open there before the right side opens (Leo 2026-11-07: "it
/// should just reopen on the right straight up").
#[test]
fn a_reopened_right_agent_pane_opens_in_its_split_never_in_the_main_pane() {
    let records = [
        json!({"agent_session": {"host": "install:mac-test", "session": "ses-right"}}),
        json!({"page": "markdown", "route": "/notes/plan.md"}),
    ];
    for (index, right_record) in records.into_iter().enumerate() {
        let mux = Mux::new_for_test("closed-layout-right-agent", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let first = mux.new_workspace(Some("agents".into()), None).unwrap().id;
        let left = pane_of(&mux, first);
        let left_agent =
            json!({"agent_session": {"host": "install:mac-test", "session": "ses-left"}});
        named_conversation(&mux, left, false, left_agent, "left");
        let right = named_conversation(&mux, left, true, right_record, "right");
        let right_pane = pane_of(&mux, right);
        assert_ne!(right_pane, left);
        let right_id = mux.with_state(|state| state.resource_indexes.tab_ids[&right].to_string());
        let before = layout_of(&mux, "agents");
        assert!(mux.close_surface(right).unwrap());
        assert_ne!(layout_of(&mux, "agents"), before, "the right pane closed with its tab");

        let events = mux.subscribe();
        let reopened = mutate(&mux, "closed.reopen", json!({}), &format!("reopen-{index}"));
        assert_eq!(reopened["tab_ids"][0], right_id, "it comes back under its own id");
        let deltas = events
            .try_iter()
            .filter_map(|event| match event {
                MuxEvent::TreeDelta(delta) => Some(delta),
                _ => None,
            })
            .collect::<Vec<_>>();
        let in_main = deltas
            .iter()
            .filter(|delta| delta.pane == Some(left))
            .filter(|delta| {
                matches!(delta.kind, TreeDeltaKind::TabAdded | TreeDeltaKind::TabClosed)
            })
            .collect::<Vec<_>>();
        assert!(in_main.is_empty(), "the main pane never lists the reopened tab: {in_main:?}");
        let added = deltas
            .iter()
            .filter(|delta| delta.kind == TreeDeltaKind::PaneAdded)
            .collect::<Vec<_>>();
        assert_eq!(added.len(), 1, "one pane-added: {deltas:?}");
        let tabs = added[0].entity["tabs"].as_array().unwrap();
        assert_eq!(
            tabs.len(),
            1,
            "the new pane holds the tab when it appears: {}",
            added[0].entity
        );
        assert_eq!(layout_of(&mux, "agents"), before, "back in its split at its share");
        // Layout undo right after has nothing to fold back: it never closes the reopened tab.
        let reopened_pane = pane_of(
            &mux,
            mux.with_state(|state| {
                state.resource_indexes.tabs[&TabPublicId::parse(right_id.clone()).unwrap()]
            }),
        );
        let error = mux.undo_layout(reopened_pane, None, false).unwrap_err();
        assert_eq!(error.downcast_ref::<LayoutUndoError>(), Some(&LayoutUndoError::Unavailable));
        assert_eq!(layout_of(&mux, "agents"), before, "the undo left the reopened pane");
        mux.shutdown();
    }
}

/// Snapshot of a workspace's active screen viewport columns: `(width_pct, dock)`
/// for each column, so tests can assert exact column widths and dock flags.
fn viewport_columns_of(mux: &Mux, name: &str) -> Vec<(i64, Option<crate::model::ColumnDock>)> {
    mux.with_state(|state| {
        let workspace = state
            .workspaces
            .iter()
            .find(|workspace| workspace.name == name)
            .unwrap_or_else(|| panic!("no workspace named {name}"));
        let screen = workspace.active_screen_ref().expect("active screen");
        screen
            .layout_columns
            .iter()
            .map(|column| ((column.width * 100.0).round() as i64, column.dock))
            .collect()
    })
}

/// A workspace with a left-docked `agent_chat` column at 0.5 width and a
/// scrolling browser column at 1.0 width (visually 50/50) must reopen as the
/// same viewport columns, not as the 1/3 vs 2/3 compatibility split projection.
#[test]
fn a_reopened_workspace_preserves_docked_viewport_columns_and_half_half_widths() {
    let mux = Mux::new_for_test("closed-layout-viewport-dock", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let first = mux.new_workspace(Some("chat-browser".into()), None).unwrap().id;
    assert!(mux.rename_surface(first, "shell".into()));
    let left = pane_of(&mux, first);
    let chat = named_conversation(
        &mux,
        left,
        false,
        json!({"agent_session": {"host": "install:mac-test", "session": "ses-oauth"}}),
        "chat",
    );
    let browser = named_browser(&mux, left, "pr");
    let right = mux.move_tab_to_column(browser, left, None, Some(1.0), None, None).unwrap().pane;
    assert!(mux.set_viewport_pane_width(left, 0.5));
    let chat_dock = crate::model::ColumnDock {
        role: Some(crate::model::DockRole::AgentChat),
        ..crate::model::ColumnDock::new(
            crate::model::DockEdge::Left,
            crate::model::DockMode::Docked,
        )
    };
    mux.set_column_dock(left, Some(chat_dock), None).unwrap();
    mux.select_tab(Some(left), Some(1), None);
    assert!(mux.focus_pane(left));
    assert_eq!(pane_of(&mux, chat), left);
    assert_eq!(pane_of(&mux, browser), right);

    let before_columns = viewport_columns_of(&mux, "chat-browser");
    let before_layout = layout_of(&mux, "chat-browser");
    assert_eq!(before_columns, vec![(50, Some(chat_dock)), (100, None)]);

    let workspace = mux.with_state(|state| {
        let (index, _) = state.screen_of(left).unwrap();
        state.workspaces[index].id
    });
    assert!(mux.close_workspace(workspace));

    mutate(&mux, "closed.reopen", json!({}), "reopen-viewport-dock");

    assert_eq!(
        viewport_columns_of(&mux, "chat-browser"),
        before_columns,
        "reopened workspace must keep its viewport columns, 0.5/1.0 widths, and agent_chat dock"
    );
    assert_eq!(layout_of(&mux, "chat-browser"), before_layout);
    let focused = mux.with_state(|state| {
        state
            .workspaces
            .iter()
            .find(|workspace| workspace.name == "chat-browser")
            .and_then(|workspace| workspace.active_screen_ref())
            .map(|screen| screen.active_pane)
            .unwrap()
    });
    let error = mux.undo_layout(focused, None, false).unwrap_err();
    assert_eq!(error.downcast_ref::<LayoutUndoError>(), Some(&LayoutUndoError::Unavailable));
    mux.shutdown();
}

/// Closing and reopening a single screen preserves viewport column widths,
/// inner splits inside a column, and a top band dock stored in
/// `resource_column_docks`.
#[test]
fn a_reopened_screen_preserves_viewport_columns_with_inner_splits_and_band_dock() {
    let mux = Mux::new_for_test("closed-layout-viewport-screen", SurfaceOptions::default());
    let anchor = mux.new_workspace(Some("multi".into()), None).unwrap().id;
    let anchor = pane_of(&mux, anchor);
    let workspace = mux.with_state(|state| {
        let (index, _) = state.screen_of(anchor).unwrap();
        state.workspaces[index].id
    });
    let first = mux.new_screen(Some(workspace), None).unwrap().id;
    assert!(mux.rename_surface(first, "c0-top".into()));
    let col0_top = pane_of(&mux, first);
    let col1_tab = named_tab(&mux, col0_top, "c1");
    let col1 =
        mux.move_tab_to_column(col1_tab, col0_top, None, Some(0.6), None, None).unwrap().pane;
    let col2_tab = named_tab(&mux, col0_top, "c2-band");
    let col2 =
        mux.move_tab_to_column(col2_tab, col0_top, None, Some(0.35), None, None).unwrap().pane;
    assert!(mux.set_viewport_pane_width(col0_top, 0.4));
    let top_dock =
        crate::model::ColumnDock::new(crate::model::DockEdge::Top, crate::model::DockMode::Docked);
    mux.set_column_dock(col2, Some(top_dock), None).unwrap();
    let col0_bottom = split_named(&mux, col0_top, SplitDir::Down, "c0-bottom");
    assert!(mux.set_ratio(col0_bottom, SplitDir::Down, 0.7));
    assert!(mux.focus_pane(col1));

    let before_columns = viewport_columns_of(&mux, "multi");
    let before_layout = layout_of(&mux, "multi");
    assert_eq!(before_columns, vec![(40, None), (60, None), (35, Some(top_dock))]);

    let screen = mux.with_state(|state| {
        let (wi, si) = state.screen_of(col0_top).unwrap();
        state.workspaces[wi].screens[si].id
    });
    assert!(mux.close_screen(screen).unwrap());

    mutate(&mux, "closed.reopen", json!({}), "reopen-viewport-screen");

    assert_eq!(viewport_columns_of(&mux, "multi"), before_columns);
    assert_eq!(layout_of(&mux, "multi"), before_layout);
    mux.shutdown();
}

/// A full-window helper named `name` (a page tab in the pinned dock Home's own
/// page sits in, alone on its screen): its workspace and its tab.
fn window_helper(mux: &Arc<Mux>, name: &str) -> (WorkspaceId, SurfaceId) {
    use crate::state::conversation_tabs::ConversationTabTarget;
    use crate::state::conversation_tabs_store::ConversationTabRecord;
    let actor = crate::Actor::local_user();
    let mutation = crate::WorkspaceMutation::local("test", actor.clone());
    let workspace = mux
        .create_empty_workspace_with_mutation(Some(name.into()), None, None, None, &mutation, true)
        .unwrap()
        .workspace;
    let record = ConversationTabRecord::from_wire(
        &json!({"page": "remote-layer", "route": "launch:/Applications/Helper.app"}),
    )
    .unwrap();
    let helper = mux
        .new_conversation_tab_as(
            &actor,
            ConversationTabTarget::Workspace(workspace),
            record,
            None,
            None,
            None,
        )
        .unwrap()
        .surface
        .id;
    let pane = pane_of(mux, helper);
    mux.move_tab_to_column(helper, pane, None, Some(0.5), Some(helper_dock()), None).unwrap();
    (workspace, helper)
}

fn helper_dock() -> crate::model::ColumnDock {
    crate::model::ColumnDock {
        role: Some(crate::model::DockRole::AgentChat),
        pinned: true,
        ..crate::model::ColumnDock::new(
            crate::model::DockEdge::Left,
            crate::model::DockMode::Docked,
        )
    }
}

fn public_tabs_of(mux: &Mux, name: &str) -> Vec<String> {
    mux.with_state(|state| {
        let workspace =
            state.workspaces.iter().find(|workspace| workspace.name == name).expect("reopened");
        workspace
            .screens
            .iter()
            .flat_map(|screen| screen.root.pane_ids_vec())
            .flat_map(|pane| state.panes[&pane].tabs.clone())
            .map(|tab| state.resource_indexes.tab_ids[&tab].to_string())
            .collect()
    })
}

/// A full-window helper is a workspace with one page tab in a pinned dock
/// column alone. Closed and reopened it fills its window again: the same tab,
/// still pinned, and no shell it never had beside it.
#[test]
fn a_reopened_full_window_helper_fills_its_workspace_again() {
    let mux = Mux::new_for_test("closed-layout-window-helper", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, helper) = window_helper(&mux, "helper");
    let tab = tab_id(&mux, helper);
    let before = viewport_columns_of(&mux, "helper");
    assert_eq!(before.len(), 1);
    assert_eq!(before[0].1, Some(helper_dock()));
    assert!(mux.close_workspace(workspace));

    let reopened = mutate(&mux, "closed.reopen", json!({}), "reopen-window-helper");
    assert_eq!(reopened["tab_ids"], json!([tab]), "{reopened}");
    assert_eq!(viewport_columns_of(&mux, "helper"), before, "one pinned column, as it was");
    assert_eq!(public_tabs_of(&mux, "helper"), vec![tab]);
    mux.shutdown();
}

/// With a pane open beside it, both come back: the helper in its pinned dock,
/// the terminal in its column.
#[test]
fn a_reopened_full_window_helper_keeps_the_pane_beside_it() {
    let mux = Mux::new_for_test("closed-layout-window-helper-pane", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let (workspace, helper) = window_helper(&mux, "helper");
    let shell = mux.new_pane_right(pane_of(&mux, helper), 0.5, Some((80, 24))).unwrap().id;
    assert!(mux.rename_surface(shell, "shell".into()));
    let tabs = vec![tab_id(&mux, helper), tab_id(&mux, shell)];
    assert_eq!(public_tabs_of(&mux, "helper"), tabs);
    let before = viewport_columns_of(&mux, "helper");
    assert_eq!(before.len(), 2);
    assert_eq!(before[0].1, Some(helper_dock()));
    assert!(mux.close_workspace(workspace));

    // By the helper tab's id, as its `cmux://tab/` link asks: the whole workspace comes back.
    mutate(&mux, "closed.reopen", json!({"tab": tabs[0]}), "reopen-window-helper-pane");
    assert_eq!(viewport_columns_of(&mux, "helper"), before);
    let after = public_tabs_of(&mux, "helper");
    assert_eq!(after.len(), 2, "the helper and its terminal, nothing else: {after:?}");
    assert_eq!(after[0], tabs[0], "the helper is first, under its own id");
    mux.shutdown();
}
