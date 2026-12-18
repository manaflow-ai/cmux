use super::*;

fn tab(id: &str) -> Payload {
    Payload::Tab { id: id.into() }
}

fn strip(ids: &[(&str, Option<&str>)]) -> Vec<StripTab> {
    ids.iter()
        .map(|(id, group)| StripTab {
            id: (*id).into(),
            group_id: group.map(Into::into),
            ..Default::default()
        })
        .collect()
}

#[test]
fn drag_id_is_the_tab_or_group_id() {
    assert_eq!(drag_id(&tab("t1")), "t1");
    assert_eq!(drag_id(&Payload::Group { id: "g".into(), tab_ids: vec!["a".into()] }), "g");
}

// BonsplitDropParityTests.aDropOnItsOwnPaneBodyStays
#[test]
fn a_drop_on_its_own_pane_body_stays() {
    let tabs = strip(&[("a", None), ("b", None), ("c", None)]);
    assert_eq!(
        own_place(&tab("a"), &tabs),
        Some(OwnPlace { index: 0, group: None, ..Default::default() })
    );
    assert_eq!(own_place(&tab("z"), &tabs), None);
}

// BonsplitDropParityTests.aTabKeepsItsGroupAndAGroupDragKeepsNone
#[test]
fn a_tab_keeps_its_group_and_a_group_drag_keeps_none() {
    let tabs = strip(&[("a", None), ("b", Some("g"))]);
    assert_eq!(own_place(&tab("b"), &tabs).unwrap().group.as_deref(), Some("g"));
    let group = Payload::Group { id: "g".into(), tab_ids: vec!["b".into()] };
    assert_eq!(
        own_place(&group, &tabs),
        Some(OwnPlace { index: 1, group: None, ..Default::default() })
    );
    assert_eq!(own_place(&Payload::Group { id: "g".into(), tab_ids: vec![] }, &tabs), None);
}

#[test]
fn sidebar_hits_map_to_drop_kinds() {
    let into = SidebarDrop::IntoWorkspace { id: "w".into() };
    let proposal = sidebar_kind(Some(&into), false).unwrap();
    assert_eq!(proposal.kind, DropKind::Workspace { id: "w".into() });
    assert!(!proposal.refused);
    let gap = SidebarDrop::NewWorkspace { group: Some("g".into()), root_index: Some(3) };
    assert_eq!(
        sidebar_kind(Some(&gap), false).unwrap().kind,
        DropKind::NewWorkspace { group_id: Some("g".into()), index: 3 }
    );
    let unresolved = SidebarDrop::NewWorkspace { group: None, root_index: None };
    assert_eq!(
        sidebar_kind(Some(&unresolved), false).unwrap().kind,
        DropKind::NewWorkspace { group_id: None, index: -1 }
    );
    let group = SidebarDrop::IntoGroup { group: "g".into() };
    assert_eq!(
        sidebar_kind(Some(&group), false).unwrap().kind,
        DropKind::NewWorkspace { group_id: Some("g".into()), index: -1 }
    );
}

#[test]
fn a_refusing_row_still_previews_and_nothing_else_is_no_target() {
    let refused = sidebar_kind(None, true).unwrap();
    assert!(refused.refused);
    assert_eq!(refused.kind, DropKind::NewWorkspace { group_id: None, index: -1 });
    assert_eq!(sidebar_kind(None, false), None);
}

#[test]
fn a_window_point_is_moved_into_the_layout() {
    let bounds = Rect { x: 0.0, y: 0.0, width: 100.0, height: 50.0, ..Default::default() };
    assert_eq!(
        clamp_to_layout(Point { x: -20.0, y: 80.0, ..Default::default() }, bounds),
        Some(Point { x: 0.5, y: 49.5, ..Default::default() })
    );
    assert_eq!(
        clamp_to_layout(Point { x: 40.0, y: 10.0, ..Default::default() }, bounds),
        Some(Point { x: 40.0, y: 10.0, ..Default::default() })
    );
    assert_eq!(
        clamp_to_layout(Point { x: 1.0, y: 1.0, ..Default::default() }, Rect::default()),
        None
    );
}

#[test]
fn layout_targets_map_to_drop_kinds() {
    let center = LayoutTarget::Center { strip_id: "s".into(), tab_count: 4, own: None };
    assert_eq!(
        layout_kind(center),
        DropKind::Strip { strip_id: "s".into(), index: 4, group_id: None }
    );
    let own = LayoutTarget::Center {
        strip_id: "s".into(),
        tab_count: 4,
        own: Some(OwnPlace { index: 1, group: Some("g".into()), ..Default::default() }),
    };
    assert_eq!(
        layout_kind(own),
        DropKind::Strip { strip_id: "s".into(), index: 1, group_id: Some("g".into()) }
    );
    assert_eq!(
        layout_kind(LayoutTarget::Edge { pane_id: "p".into(), edge: Edge::Top }),
        DropKind::NewSplit { pane_id: "p".into(), edge: Edge::Top }
    );
    assert_eq!(
        layout_kind(LayoutTarget::NewColumn { screen_id: "sc".into(), after: None }),
        DropKind::NewColumn { screen_id: "sc".into(), after_column_id: None }
    );
    assert_eq!(
        layout_kind(LayoutTarget::NewDock { screen_id: "sc".into(), edge: "bottom".into() }),
        DropKind::NewDock { screen_id: "sc".into(), edge: "bottom".into() }
    );
}

// HomeLoneDockTests: Home keeps its own tab, the tabs right of its dock move.
#[test]
fn home_keeps_its_own_tab() {
    assert!(stays_put_kind(Some("home")));
    assert!(!stays_put_kind(Some("default")));
    assert!(!stays_put_kind(None));
    assert!(tab_stays_put(Some("home"), true));
    assert!(!tab_stays_put(Some("home"), false));
    assert!(!tab_stays_put(Some("default"), true));
    assert!(menu_removals(false).is_empty());
    assert_eq!(menu_removals(true), &["palette.moveTabToNewWorkspace", "tab.moveToNewWindow"]);
}

#[test]
fn a_merge_takes_one_other_workspace_on_the_same_machine() {
    let facts = MergeFacts {
        ids: vec!["a".into()],
        source_exists: true,
        shown_id: Some("b".into()),
        same_daemon: true,
        ..Default::default()
    };
    assert!(merge_allowed(&facts));
    assert!(!merge_allowed(&MergeFacts { is_group: true, ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { ids: vec!["a".into(), "c".into()], ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { ids: vec![], ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { source_exists: false, ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { source_kind: Some("home".into()), ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { shown_id: None, ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { shown_id: Some("a".into()), ..facts.clone() }));
    assert!(!merge_allowed(&MergeFacts { same_daemon: false, ..facts }));
}

#[test]
fn multi_view_dock_bands_place_beside() {
    let dock = DropKind::NewDock { screen_id: "s".into(), edge: "left".into() };
    let split = DropKind::NewSplit { pane_id: "p".into(), edge: Edge::Left };
    assert!(merge_hit_keeps(&dock, true, false));
    assert!(!merge_hit_keeps(&dock, true, true));
    assert!(merge_hit_keeps(&split, true, true));
    assert!(!merge_hit_keeps(&split, false, false));
}

#[test]
fn an_emptied_workspace_closes_only_when_really_empty() {
    let all = ClosingFacts {
        moved: true,
        exists: true,
        all_empty: true,
        has_daemon: true,
        ..Default::default()
    };
    assert_eq!(finish_closing(all), Closing::Close);
    assert_eq!(finish_closing(ClosingFacts { moved: false, ..all }), Closing::EndClosing);
    assert_eq!(finish_closing(ClosingFacts { exists: false, ..all }), Closing::EndClosing);
    assert_eq!(finish_closing(ClosingFacts { all_empty: false, ..all }), Closing::EndClosing);
    assert_eq!(finish_closing(ClosingFacts { has_daemon: false, ..all }), Closing::EndClosing);
}

#[test]
fn workspace_drag_hit_facts() {
    assert!(whole_group(true, true));
    assert!(!whole_group(true, false));
    assert!(!whole_group(false, true));
    let ids: Vec<String> = vec!["a".into(), "b".into(), "c".into()];
    assert!(drags_all_of_source(&ids, &["a".into(), "c".into()]));
    assert!(!drags_all_of_source(&ids, &["a".into(), "d".into()]));
    assert!(!drags_all_of_source(&ids, &[]));
}

#[test]
fn workspace_highlight_follows_the_outcome() {
    use WorkspaceOutcome::*;
    assert_eq!(workspace_highlight(Cancel, false, true, true), Highlight::None);
    assert_eq!(workspace_highlight(Window, true, true, false), Highlight::None);
    assert_eq!(workspace_highlight(Window, false, true, false), Highlight::Hit);
    assert_eq!(workspace_highlight(WindowAppend, false, false, false), Highlight::WindowFrame);
    assert_eq!(workspace_highlight(WindowAppend, false, true, false), Highlight::Hit);
    assert_eq!(workspace_highlight(Beside, false, true, true), Highlight::Beside);
    assert_eq!(workspace_highlight(Beside, false, true, false), Highlight::Hit);
    assert_eq!(workspace_highlight(NewWindow, false, false, false), Highlight::None);
    assert_eq!(workspace_highlight(MoveWindow, true, true, false), Highlight::Hit);
}

#[test]
fn the_ghost_lands_centered_on_the_target() {
    let target = Rect { x: 100.0, y: 200.0, width: 40.0, height: 20.0, ..Default::default() };
    let card = Rect { x: 0.0, y: 0.0, width: 10.0, height: 8.0, ..Default::default() };
    assert_eq!(
        landing_frame(target, card),
        Rect { x: 115.0, y: 206.0, width: 10.0, height: 8.0, ..Default::default() }
    );
}

#[test]
fn commit_choices() {
    assert_eq!(
        source_workspace_move(Some(LastDropKind::NewWorkspace)),
        SourceMove::AtGapExcludingSelf
    );
    assert_eq!(source_workspace_move(Some(LastDropKind::IntoGroup)), SourceMove::IntoGroup);
    assert_eq!(source_workspace_move(Some(LastDropKind::IntoWorkspace)), SourceMove::Append);
    assert_eq!(source_workspace_move(None), SourceMove::Append);
    assert_eq!(emptied_pane(true, "p"), Some("p"));
    assert_eq!(emptied_pane(false, "p"), None);
    assert_eq!(group_split(true, true), GroupSplit::Behind);
    assert_eq!(group_split(false, true), GroupSplit::New { emptying: true });
    assert_eq!(group_split(false, false), GroupSplit::New { emptying: false });
    assert!(reorder_continues(0, 2, true));
    assert!(!reorder_continues(2, 2, true));
    assert!(!reorder_continues(0, 2, false));
}
