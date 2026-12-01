use super::*;

fn s(text: &str) -> String {
    text.to_owned()
}

#[test]
fn guards_refuse_in_the_swift_order() {
    let ok = MoveGuard { same_machine: true, ..Default::default() };
    assert_eq!(refusal(ok), None);
    assert_eq!(
        refusal(MoveGuard { crosses_incognito: true, ..Default::default() }),
        Some(Refusal::OtherMachine)
    );
    assert_eq!(
        refusal(MoveGuard { crosses_incognito: true, chat_dock_refuses: true, ..ok }),
        Some(Refusal::Incognito)
    );
    assert_eq!(refusal(MoveGuard { chat_dock_refuses: true, ..ok }), Some(Refusal::ChatDock));
}

#[test]
fn a_tab_departs_only_from_another_pane_with_a_controller() {
    assert!(departs(Some("p1"), Some("p2"), true));
    assert!(departs(Some("p1"), None, true));
    assert!(!departs(Some("p1"), Some("p1"), true));
    assert!(!departs(None, None, true));
    assert!(!departs(Some("p1"), None, false));
}

#[test]
fn an_emptied_pane_closes_unless_an_app_local_tab_stays() {
    let strip = [
        StripTab { id: s("t"), in_store: false, ..Default::default() },
        StripTab { id: s("u"), in_store: true, ..Default::default() },
    ];
    assert!(departure_closes_pane(true, 0, &strip, "t"));
    assert!(!departure_closes_pane(false, 0, &strip, "t"));
    assert!(!departure_closes_pane(true, 1, &strip, "t"));
    let local = [StripTab { id: s("page"), in_store: false, ..Default::default() }];
    assert!(!departure_closes_pane(true, 0, &local, "t"));
}

#[test]
fn only_terminals_and_frontend_browser_tabs_respawn() {
    let tab = |kind: &str| RespawnFacts { kind: s(kind), ..Default::default() };
    assert_eq!(respawn(&tab("pty")), Respawn::Terminal);
    let browser = RespawnFacts { frontend_owned: true, engine_open: true, ..tab("browser") };
    assert_eq!(respawn(&browser), Respawn::Browser);
    assert_eq!(respawn(&RespawnFacts { incognito: true, ..browser.clone() }), Respawn::None);
    assert_eq!(respawn(&RespawnFacts { frontend_owned: false, ..browser.clone() }), Respawn::None);
    assert_eq!(respawn(&RespawnFacts { engine_open: false, ..browser }), Respawn::None);
    for kind in ["remoteTerminal", "conversation", "other"] {
        assert_eq!(respawn(&tab(kind)), Respawn::None, "{kind}");
    }
}

#[test]
fn workspace_moves_route_by_machine_and_intent() {
    let base = WorkspaceMove { destination_known: true, same_daemon: true, ..Default::default() };
    assert_eq!(
        workspace_route(WorkspaceMove { crosses_incognito: true, ..base }),
        WorkspaceRoute::RefusedIncognito
    );
    assert_eq!(
        workspace_route(WorkspaceMove { destination_known: false, ..base }),
        WorkspaceRoute::Gone
    );
    assert_eq!(
        workspace_route(WorkspaceMove { same_daemon: false, ..base }),
        WorkspaceRoute::Remote
    );
    assert_eq!(workspace_route(WorkspaceMove { has_intent: true, ..base }), WorkspaceRoute::Intent);
    assert_eq!(workspace_route(base), WorkspaceRoute::Plain { departs: true });
    assert_eq!(
        workspace_route(WorkspaceMove { stays: true, ..base }),
        WorkspaceRoute::Plain { departs: false }
    );
}

#[test]
fn name_inputs_follow_the_tab_kind() {
    assert_eq!(name_kind("conversation", false), NameKind::Page);
    assert_eq!(name_kind("pty", true), NameKind::Page);
    assert_eq!(name_kind("pty", false), NameKind::Terminal);
    assert_eq!(name_kind("browser", false), NameKind::Browser);
    assert_eq!(name_kind("remoteTerminal", false), NameKind::RemoteTerminal);
    assert_eq!(name_kind("other", false), NameKind::Terminal);
    assert!(reads_page_title("browser", false));
    assert!(!reads_page_title("browser", true));
    assert!(!reads_page_title("pty", false));
    assert_eq!(own_name_source(true, true, true), OwnName::None);
    assert_eq!(own_name_source(false, true, true), OwnName::App);
    assert_eq!(own_name_source(false, false, true), OwnName::Page);
    assert_eq!(own_name_source(false, false, false), OwnName::Home);
    let generic = [s("Home"), s("Chief")];
    assert_eq!(home_own_name("Home", &generic), None);
    assert_eq!(home_own_name("Fix login", &generic), Some(s("Fix login")));
}

#[test]
fn a_whole_pane_moves_to_an_edge_column_or_dock() {
    let edge = Target::Pane { pane: s("p2"), zone: Zone::Left };
    assert_eq!(pane_move(&edge, "p1"), PaneMove::Split { pane: s("p2"), edge: Zone::Left });
    assert_eq!(pane_move(&edge, "p2"), PaneMove::Refused, "its own pane");
    assert_eq!(
        pane_move(&Target::Pane { pane: s("p2"), zone: Zone::Center }, "p1"),
        PaneMove::Refused
    );
    let column = Target::NewColumn { screen: s("s"), after: Some(s("c1")) };
    assert_eq!(pane_move(&column, "p1"), PaneMove::Column { screen: s("s"), after: s("c1") });
    assert_eq!(
        pane_move(&Target::NewColumn { screen: s("s"), after: None }, "p1"),
        PaneMove::Refused
    );
    let dock = Target::NewDock { screen: s("s"), edge: s("right") };
    assert_eq!(pane_move(&dock, "p1"), PaneMove::Dock { screen: s("s"), edge: s("right") });
}

#[test]
fn a_pane_drag_starts_on_empty_strip_space() {
    let press = PanePress { on_empty_strip: true, stays_put: true, ..Default::default() };
    assert!(pane_drag_starts(press));
    assert!(!pane_drag_starts(PanePress { on_empty_strip: false, ..press }), "a tab's press");
    assert!(
        !pane_drag_starts(PanePress { stays_put: false, ..press }),
        "the top row moves the window"
    );
    assert!(pane_drag_starts(PanePress { stays_put: false, option: true, ..press }));
    for blocked in [
        PanePress { command: true, ..press },
        PanePress { control: true, ..press },
        PanePress { shift: true, ..press },
    ] {
        assert!(!pane_drag_starts(blocked));
    }
    let top = PanePress { option: true, stays_put: false, ..press };
    assert!(pane_drag_claims(top, true));
    assert!(!pane_drag_claims(top, false));
    assert!(!pane_drag_claims(PanePress { option: false, ..press }, true));
}

#[test]
fn a_pane_drag_release_swaps_moves_or_does_nothing() {
    let center = Target::Pane { pane: s("p2"), zone: Zone::Center };
    assert_eq!(pane_release(true, Some(&center), "p1"), PaneRelease::Swap { with: s("p2") });
    assert_eq!(pane_release(true, Some(&center), "p2"), PaneRelease::Nothing, "its own pane");
    assert_eq!(
        pane_release(false, Some(&center), "p1"),
        PaneRelease::Nothing,
        "Escape disarmed it"
    );
    assert_eq!(pane_release(true, None, "p1"), PaneRelease::Nothing);
    let edge = Target::Pane { pane: s("p2"), zone: Zone::Top };
    assert_eq!(pane_release(true, Some(&edge), "p1"), PaneRelease::Move);
    let dock = Target::NewDock { screen: s("s"), edge: s("left") };
    assert_eq!(pane_release(true, Some(&dock), "p1"), PaneRelease::Move);
    assert!(!pane_drag_shows(Some(&edge), "p2"));
    assert!(pane_drag_shows(Some(&dock), "p2"));
}

#[test]
fn link_drag_events_track_open_or_end() {
    assert_eq!(
        link_event(LinkEvent::Dragged),
        LinkStep { update: true, finish: None, consumes: true, ..Default::default() }
    );
    assert_eq!(
        link_event(LinkEvent::Up),
        LinkStep { update: true, finish: Some(true), consumes: true, ..Default::default() }
    );
    assert_eq!(
        link_event(LinkEvent::Down),
        LinkStep { update: false, finish: Some(false), consumes: false, ..Default::default() }
    );
    assert_eq!(
        link_event(LinkEvent::Key { code: ESCAPE_KEY }),
        LinkStep { update: false, finish: Some(false), consumes: true, ..Default::default() }
    );
    assert_eq!(link_event(LinkEvent::Key { code: 0 }), LinkStep::default());
    assert_eq!(link_event(LinkEvent::Other), LinkStep::default());
    assert!(link_begins(false, false, true));
    assert!(!link_begins(true, false, true));
    assert!(!link_begins(false, true, true));
    assert!(!link_begins(false, false, false));
}

#[test]
fn link_hover_shows_a_plan_only_inside_a_layout_target() {
    assert_eq!(link_hover(false, true, true, true), LinkHover::None);
    assert_eq!(link_hover(true, false, true, true), LinkHover::Cancel);
    assert_eq!(link_hover(true, true, false, true), LinkHover::Wait);
    assert_eq!(link_hover(true, true, true, false), LinkHover::Hide);
    assert_eq!(link_hover(true, true, true, true), LinkHover::Plan);
}

#[test]
fn a_reveal_selects_in_the_showing_window_or_claims_into_the_fallback() {
    let facts = RevealFacts {
        shows_workspace: true,
        makes_key: true,
        workspace: Some(s("ws")),
        fallback: Some(s("w1")),
        fallback_lists: false,
        owner: Some(s("w2")),
        open: vec![s("w1"), s("w2")],
        ..Default::default()
    };
    assert_eq!(
        reveal_plan(&facts),
        RevealPlan {
            select_in: Some(s("w2")),
            claim_in: None,
            bring_to_front: Some(s("w2")),
            ..Default::default()
        }
    );
    let guest = RevealFacts { fallback_lists: true, ..facts.clone() };
    assert_eq!(reveal_plan(&guest).select_in, Some(s("w1")), "a guest window that lists it");
    let closed = RevealFacts { open: vec![s("w1")], ..facts.clone() };
    assert_eq!(
        reveal_plan(&closed),
        RevealPlan {
            select_in: None,
            claim_in: Some(s("w1")),
            bring_to_front: Some(s("w1")),
            ..Default::default()
        }
    );
    let quiet = RevealFacts { shows_workspace: false, makes_key: false, ..facts.clone() };
    assert_eq!(reveal_plan(&quiet), RevealPlan::default());
    let no_workspace = RevealFacts { workspace: None, ..facts };
    assert_eq!(
        reveal_plan(&no_workspace),
        RevealPlan {
            select_in: None,
            claim_in: None,
            bring_to_front: Some(s("w1")),
            ..Default::default()
        }
    );
}

#[test]
fn the_landing_window_prefers_the_drop_then_the_acting_window() {
    let facts = LandingFacts {
        has_workspace: true,
        preferring: Some(s("drop")),
        preferring_lists: true,
        acting: Some(s("owner")),
        acting_open: true,
        tab_acting: Some(s("now")),
        ..Default::default()
    };
    assert_eq!(landing_window(&facts), Some(s("drop")));
    let unlisted = LandingFacts { preferring_lists: false, ..facts.clone() };
    assert_eq!(landing_window(&unlisted), Some(s("owner")));
    let closed = LandingFacts { acting_open: false, ..unlisted };
    assert_eq!(landing_window(&closed), Some(s("now")));
    let none = LandingFacts { has_workspace: false, ..facts };
    assert_eq!(landing_window(&none), Some(s("now")));
}

/// The Swift's `VerticalTabListLayoutTests` model: p1 p2 (pinned), a, w1 w2 (Work), l1 (Later), b.
fn list() -> VerticalDrop {
    let tab = |id: &str, pinned: bool, group: Option<&str>| ListTab {
        id: s(id),
        is_pinned: pinned,
        group_id: group.map(s),
        ..Default::default()
    };
    VerticalDrop {
        tabs: vec![
            tab("p1", true, None),
            tab("p2", true, None),
            tab("a", false, None),
            tab("w1", false, Some("work")),
            tab("w2", false, Some("work")),
            tab("l1", false, Some("later")),
            tab("b", false, None),
        ],
        has_groups: true,
        ..Default::default()
    }
}

fn reorder(id: &str, from: usize, to: usize) -> Option<ListIntent> {
    Some(ListIntent::Reorder { id: s(id), from, to })
}

#[test]
fn vertical_drops_reorder_within_the_same_group_or_none() {
    let drop = list();
    assert_eq!(drop.intent("b", 2, None), reorder("b", 6, 2));
    assert_eq!(drop.intent("a", 3, None), None, "its own place");
    assert_eq!(drop.intent("a", 0, None), None, "an unpinned tab stays after the pinned ones");
    assert_eq!(drop.intent("w2", 3, Some("work")), reorder("w2", 4, 3));
    assert_eq!(drop.intent("missing", 0, None), None);
}

#[test]
fn vertical_drops_join_and_leave_groups() {
    let drop = list();
    assert_eq!(
        drop.intent("a", 4, Some("work")),
        Some(ListIntent::AddToGroup { id: s("a"), group: s("work"), index: 3 })
    );
    assert_eq!(
        drop.intent("w1", 7, None),
        Some(ListIntent::RemoveFromGroup { id: s("w1"), index: 6 })
    );
    assert_eq!(
        drop.intent("w2", 5, None),
        Some(ListIntent::RemoveFromGroup { id: s("w2"), index: 4 }),
        "dropped just after its group, it leaves the group in place"
    );
}

#[test]
fn vertical_pinned_drops_stay_pinned() {
    let drop = list();
    assert_eq!(drop.intent("p1", 6, None), reorder("p1", 0, 1));
    assert_eq!(drop.intent("p2", 0, None), reorder("p2", 1, 0));
}

#[test]
fn a_vertical_selection_moves_together_when_there_are_no_groups() {
    let drop = VerticalDrop {
        tabs: (0..6).map(|i| ListTab { id: format!("t{i}"), ..Default::default() }).collect(),
        selection: [s("t1"), s("t3")].into_iter().collect(),
        has_groups: false,
        ..Default::default()
    };
    assert!(drop.moves_selection("t1") && !drop.moves_selection("t2"));
    let order = ["t0", "t2", "t4", "t5", "t1", "t3"].map(s).to_vec();
    assert_eq!(drop.intent("t1", 6, None), Some(ListIntent::ReorderTabs { order }));
    let gathered = ["t0", "t1", "t3", "t2", "t4", "t5"].map(s).to_vec();
    assert_eq!(drop.intent("t1", 1, None), Some(ListIntent::ReorderTabs { order: gathered }));
    let together =
        VerticalDrop { selection: [s("t1"), s("t2")].into_iter().collect(), ..drop.clone() };
    assert_eq!(together.intent("t1", 1, None), None, "the order stays");
    let grouped = VerticalDrop { has_groups: true, ..drop };
    assert!(!grouped.moves_selection("t1"));
}

#[test]
fn the_sidebar_filter_needs_every_token_ignoring_case_and_accents() {
    let rows = [
        FilterRow {
            id: s("1"),
            title: s("Fíx Login"),
            folder_line: Some(s("~/app")),
            ..Default::default()
        },
        FilterRow {
            id: s("2"),
            title: s("Deploy"),
            status: Some(s("Running")),
            ..Default::default()
        },
        FilterRow { id: s("1"), title: s("fix again"), ..Default::default() },
    ];
    assert_eq!(filter_matches("   ", &rows), None);
    assert_eq!(filter_matches("FIX", &rows), Some(vec![s("1")]));
    assert_eq!(filter_matches("fix app", &rows), Some(vec![s("1")]));
    assert_eq!(filter_matches("deploy running", &rows), Some(vec![s("2")]));
    assert_eq!(filter_matches("deploy login", &rows), Some(vec![]));
    assert_eq!(filter_matches("ＦＩＸ", &rows), Some(vec![s("1")]), "width-insensitive");
}
