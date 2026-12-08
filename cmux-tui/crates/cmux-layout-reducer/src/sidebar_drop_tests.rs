use super::*;
use std::collections::{HashMap, HashSet};

fn machine(id: &str) -> SectionId {
    SectionId::Machine { id: id.to_string() }
}
fn workspace(id: &str, machine: &str) -> Workspace {
    Workspace { id: id.to_string(), machine: machine.to_string() }
}
fn sections() -> Vec<Section> {
    vec![
        Section {
            id: SectionId::Pinned,
            machine: None,
            nodes: vec![Node::Workspace { workspace: workspace("p1", "local") }],
        },
        Section {
            id: machine("local"),
            machine: Some("local".into()),
            nodes: vec![
                Node::Workspace { workspace: workspace("a", "local") },
                Node::Group {
                    id: "g1".into(),
                    machine: Some("local".into()),
                    workspaces: vec![
                        workspace("g1", "local"),
                        workspace("g2", "local"),
                        workspace("g3", "local"),
                    ],
                },
                Node::Workspace { workspace: workspace("b", "local") },
                Node::Group {
                    id: "g2".into(),
                    machine: Some("local".into()),
                    workspaces: vec![workspace("h1", "local"), workspace("h2", "local")],
                },
                // The drag origin remains in the authoritative tree even when
                // its row is excluded from the drop layout.
                Node::Workspace { workspace: workspace("c", "local") },
            ],
        },
        Section {
            id: machine("cloud"),
            machine: Some("cloud".into()),
            nodes: vec![
                Node::Workspace { workspace: workspace("x", "cloud") },
                Node::Workspace { workspace: workspace("y", "cloud") },
            ],
        },
    ]
}

#[allow(clippy::too_many_arguments)] // one positional fixture per Row field, as the Swift tests built them
fn row(
    key: RowKey,
    y: f64,
    section: SectionId,
    group: Option<&str>,
    sibling_index: i32,
    parent_index: Option<i32>,
    is_last_in_group: bool,
    is_collapsed: bool,
    child_count: i32,
) -> Row {
    Row {
        key,
        y,
        height: 10.0,
        section,
        group: group.map(str::to_string),
        sibling_index,
        parent_index,
        is_last_in_group,
        is_collapsed,
        child_count,
    }
}
fn rows() -> Vec<Row> {
    vec![
        row(
            RowKey::Section { id: SectionId::Pinned },
            0.0,
            SectionId::Pinned,
            None,
            0,
            None,
            false,
            false,
            1,
        ),
        row(
            RowKey::Workspace { id: "p1".into() },
            12.0,
            SectionId::Pinned,
            None,
            0,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Section { id: machine("local") },
            24.0,
            machine("local"),
            None,
            0,
            None,
            false,
            false,
            4,
        ),
        row(
            RowKey::Workspace { id: "a".into() },
            36.0,
            machine("local"),
            None,
            0,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Group { id: "g1".into() },
            48.0,
            machine("local"),
            Some("g1"),
            1,
            None,
            false,
            false,
            3,
        ),
        row(
            RowKey::Workspace { id: "g1".into() },
            60.0,
            machine("local"),
            Some("g1"),
            0,
            Some(1),
            false,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "g2".into() },
            72.0,
            machine("local"),
            Some("g1"),
            1,
            Some(1),
            false,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "g3".into() },
            84.0,
            machine("local"),
            Some("g1"),
            2,
            Some(1),
            true,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "b".into() },
            96.0,
            machine("local"),
            None,
            2,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Group { id: "g2".into() },
            108.0,
            machine("local"),
            Some("g2"),
            3,
            None,
            false,
            true,
            0,
        ),
        row(
            RowKey::Section { id: machine("cloud") },
            120.0,
            machine("cloud"),
            None,
            0,
            None,
            false,
            false,
            2,
        ),
        row(
            RowKey::Workspace { id: "x".into() },
            132.0,
            machine("cloud"),
            None,
            0,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "y".into() },
            144.0,
            machine("cloud"),
            None,
            1,
            None,
            false,
            false,
            0,
        ),
    ]
}
fn request(y: f64, payload: Payload) -> Request {
    Request {
        y,
        payload,
        rows: rows(),
        sections: sections(),
        ungrouped_first: false,
        group_edge_fraction: GROUP_EDGE_FRACTION,
        group_exit_fraction: GROUP_EXIT_FRACTION,
        section_top_fraction: SECTION_TOP_FRACTION,
        workspace_onto_start: 0.0,
        workspace_onto_end: 0.0,
        move_to: vec![],
    }
}

fn request_with_rows(y: f64, payload: Payload, rows: Vec<Row>, sections: Vec<Section>) -> Request {
    Request { y, payload, rows, sections, ..request(0.0, Payload::Workspaces { ids: vec![] }) }
}

fn rows_without(excluded: &[&str], excluded_group: Option<&str>) -> Vec<Row> {
    let excluded: HashSet<&str> = excluded.iter().copied().collect();
    let mut rows = rows();
    rows.retain(|row| match &row.key {
        RowKey::Workspace { id } => !excluded.contains(id.as_str()),
        RowKey::Group { id } => Some(id.as_str()) != excluded_group,
        _ => true,
    });
    let mut y = 0.0;
    for row in &mut rows {
        row.y = y;
        y += row.height + 2.0;
    }
    let mut top_level = HashMap::<SectionId, i32>::new();
    let mut child_index = HashMap::<String, i32>::new();
    let mut group_parent = HashMap::<String, i32>::new();
    for row in &mut rows {
        match &row.key {
            RowKey::Section { id } => {
                row.child_count = 0;
                top_level.insert(id.clone(), 0);
            }
            RowKey::Group { id } => {
                let index = top_level.entry(row.section.clone()).or_insert(0);
                row.sibling_index = *index;
                *index += 1;
                group_parent.insert(id.clone(), row.sibling_index);
                child_index.insert(id.clone(), 0);
                row.child_count = sections()
                    .iter()
                    .find_map(|section| {
                        section.nodes.iter().find_map(|node| match node {
                            Node::Group { id: group_id, workspaces, .. } if group_id == id => {
                                Some(workspaces.len() as i32)
                            }
                            _ => None,
                        })
                    })
                    .unwrap_or(row.child_count);
            }
            RowKey::Workspace { .. } if row.group.is_none() => {
                let index = top_level.entry(row.section.clone()).or_insert(0);
                row.sibling_index = *index;
                *index += 1;
            }
            RowKey::Workspace { .. } => {
                let group = row.group.clone().unwrap();
                row.sibling_index = *child_index.entry(group.clone()).or_insert(0);
                *child_index.get_mut(&group).unwrap() += 1;
                row.parent_index = group_parent.get(&group).copied();
            }
            _ => {}
        }
    }
    for row in &mut rows {
        if let RowKey::Section { id } = &row.key {
            row.child_count = top_level.get(id).copied().unwrap_or_default();
        }
    }
    rows
}
fn tab_request(y: f64, source_machine: Option<&str>) -> TabRequest {
    TabRequest {
        y,
        rows: rows(),
        sections: sections(),
        source_machine: source_machine.map(str::to_string),
        group_edge_fraction: GROUP_EDGE_FRACTION,
        group_exit_fraction: GROUP_EXIT_FRACTION,
        section_top_fraction: SECTION_TOP_FRACTION,
        tab_into_start: TAB_INTO_START,
        tab_into_end: TAB_INTO_END,
    }
}

#[test]
fn workspace_drop_preserves_edge_and_group_rules() {
    assert_eq!(
        resolve(&request(97.0, Payload::Workspaces { ids: vec!["a".into()] })),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(
        resolve(&request(75.0, Payload::Workspaces { ids: vec!["a".into()] })),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 1 })
    );
    assert_eq!(
        resolve(&request(112.0, Payload::Workspaces { ids: vec!["a".into()] })),
        Some(Target::IntoGroup { group: "g2".into() })
    );
}

#[test]
fn group_drag_treats_expanded_group_as_one_block() {
    assert_eq!(
        resolve(&request(55.0, Payload::Group { id: "g2".into() })),
        Some(Target::Position { section: machine("local"), group: None, index: 1 })
    );
    assert_eq!(
        resolve(&request(90.0, Payload::Group { id: "g2".into() })),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(resolve(&request(136.0, Payload::Group { id: "g2".into() })), None);
}

#[test]
fn tab_drop_stays_on_source_machine() {
    assert_eq!(
        resolve_tab_drop(&tab_request(97.0, Some("local"))),
        Some(TabDrop::NewWorkspace { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(resolve_tab_drop(&tab_request(137.0, Some("local"))), None);
    assert_eq!(
        resolve_tab_drop(&tab_request(137.0, Some("cloud"))),
        Some(TabDrop::IntoWorkspace { workspace: "x".into() })
    );
}

#[test]
fn gaps_and_ungrouped_first_are_stable() {
    assert_eq!(base_y(50.0, Some(100.0), 40.0), Some(50.0));
    assert_eq!(base_y(120.0, Some(100.0), 40.0), None);
    assert_eq!(base_y(160.0, Some(100.0), 40.0), Some(120.0));
    let mut request = request(105.0, Payload::Workspaces { ids: vec!["a".into()] });
    request.ungrouped_first = true;
    assert_eq!(
        resolve(&request),
        Some(Target::Position { section: machine("local"), group: None, index: 0 })
    );
}

#[test]
fn tab_refusals_name_their_reason() {
    assert_eq!(
        tab_drop_refusal(&tab_request(137.0, Some("local"))).map(|value| value.reason),
        Some(Refusal::OtherMachine)
    );
    assert_eq!(
        tab_drop_refusal(&tab_request(13.0, Some("local"))).map(|value| value.reason),
        Some(Refusal::PinnedArea)
    );
}

#[test]
fn drop_math_covers_row_edges_and_group_boundaries() {
    let sections = sections();
    let rows = rows_without(&["c"], None);
    let row_y = |id: &str, fraction: f64| {
        let row = rows.iter().find(|row| row.key == RowKey::Workspace { id: id.into() }).unwrap();
        row.y + row.height * fraction
    };
    let target = |id: &str, fraction: f64, moving: &[&str]| {
        let rows = rows_without(moving, None);
        let row = rows.iter().find(|row| row.key == RowKey::Workspace { id: id.into() }).unwrap();
        resolve(&request_with_rows(
            row.y + row.height * fraction,
            Payload::Workspaces { ids: moving.iter().map(|id| (*id).into()).collect() },
            rows,
            sections.clone(),
        ))
    };
    assert_eq!(
        target("b", 0.2, &["c"]),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(
        target("b", 0.7, &["c"]),
        Some(Target::Position { section: machine("local"), group: None, index: 3 })
    );
    assert_eq!(
        target("g2", 0.3, &["a"]),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 1 })
    );
    assert_eq!(
        target("g2", 0.6, &["a"]),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 2 })
    );
    assert_eq!(
        target("g3", 0.6, &["a"]),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 3 })
    );
    assert_eq!(
        target("g3", 0.9, &["a"]),
        Some(Target::Position { section: machine("local"), group: None, index: 1 })
    );
    let _ = row_y("b", 0.2);
}

#[test]
fn drop_math_covers_headers_sections_and_clamping() {
    let sections = sections();
    let rows = rows_without(&["a"], None);
    let row_y = |key: RowKey, fraction: f64| {
        let row = rows.iter().find(|row| row.key == key).unwrap();
        row.y + row.height * fraction
    };
    let resolve_at = |y: f64| {
        resolve(&request_with_rows(
            y,
            Payload::Workspaces { ids: vec!["a".into()] },
            rows.clone(),
            sections.clone(),
        ))
    };
    assert_eq!(
        resolve_at(row_y(RowKey::Group { id: "g2".into() }, 0.1)),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Group { id: "g2".into() }, 0.5)),
        Some(Target::IntoGroup { group: "g2".into() })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Group { id: "g2".into() }, 0.9)),
        Some(Target::Position { section: machine("local"), group: None, index: 3 })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Group { id: "g1".into() }, 0.2)),
        // The layout excludes a, so g1 is the first top-level node.
        Some(Target::Position { section: machine("local"), group: None, index: 0 })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Group { id: "g1".into() }, 0.7)),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 0 })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Section { id: machine("local") }, 0.8)),
        Some(Target::Position { section: machine("local"), group: None, index: 0 })
    );
    assert_eq!(
        resolve_at(row_y(RowKey::Section { id: machine("local") }, 0.1)),
        Some(Target::Position { section: SectionId::Pinned, group: None, index: 1 })
    );
    assert_eq!(
        resolve(&request_with_rows(
            rows.last().unwrap().max_y() + 500.0,
            Payload::Workspaces { ids: vec!["a".into()] },
            rows.clone(),
            sections.clone(),
        )),
        None
    );
    assert_eq!(base_y(160.0, None, 0.0), Some(160.0));
}

#[test]
fn group_drag_and_cross_machine_targets_match_swift() {
    let sections = sections();
    let rows = rows_without(&["c"], Some("g2"));
    let g1 = rows.iter().find(|row| row.key == RowKey::Group { id: "g1".into() }).unwrap();
    let g3 = rows.iter().find(|row| row.key == RowKey::Workspace { id: "g3".into() }).unwrap();
    let top = g1.y;
    let bottom = g3.max_y();
    let request_at = |y| {
        request_with_rows(y, Payload::Group { id: "g2".into() }, rows.clone(), sections.clone())
    };
    assert_eq!(
        resolve(&request_at(top + (bottom - top) * 0.3)),
        Some(Target::Position { section: machine("local"), group: None, index: 1 })
    );
    assert_eq!(
        resolve(&request_at(top + (bottom - top) * 0.7)),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    let cloud = rows.iter().find(|row| row.key == RowKey::Workspace { id: "x".into() }).unwrap();
    assert_eq!(resolve(&request_at(cloud.y + cloud.height / 2.0)), None);
}

#[test]
fn a_chat_that_can_move_drops_on_another_machine() {
    let sections = sections();
    let rows = rows_without(&["b"], None);
    let x = rows.iter().find(|row| row.key == RowKey::Workspace { id: "x".into() }).unwrap();
    let at = |ids: Vec<&str>, move_to: Vec<&str>| Request {
        move_to: move_to.into_iter().map(str::to_owned).collect(),
        ..request_with_rows(
            x.y + x.height * 0.9,
            Payload::Workspaces { ids: ids.into_iter().map(str::to_owned).collect() },
            rows.clone(),
            sections.clone(),
        )
    };
    // Over Cloud's rows: refused for a row that cannot move there, as before; a slot in Cloud's section for a
    // chat whose Move to… lists it.
    assert_eq!(resolve(&at(vec!["b"], vec![])), None);
    assert_eq!(resolve(&at(vec!["b"], vec!["elsewhere"])), None);
    assert_eq!(
        resolve(&at(vec!["b"], vec!["cloud"])),
        Some(Target::Position { section: machine("cloud"), group: None, index: 1 })
    );
    // Two rows never move together: a move is one chat's.
    assert_eq!(resolve(&at(vec!["a", "b"], vec!["cloud"])), None);
    // A machine's remote group is that machine; a document group or another row is no move.
    let host = Target::IntoGroup { group: "host:cloud".into() };
    assert!(is_move(&host, &["b".into()], &sections, &["cloud".into()]));
    assert!(!is_move(&host, &["x".into()], &sections, &["cloud".into()]), "already there");
    let group = Target::IntoGroup { group: "g1".into() };
    assert!(!is_move(&group, &["x".into()], &sections, &["local".into()]));
    let onto = Target::OntoWorkspace { workspace: "x".into() };
    assert!(!is_move(&onto, &["b".into()], &sections, &["cloud".into()]));
}

#[test]
fn external_tab_drop_covers_edges_middle_and_refusals() {
    for (id, fraction, expected) in [
        ("b", 0.5, Some(TabDrop::IntoWorkspace { workspace: "b".into() })),
        (
            "b",
            0.1,
            Some(TabDrop::NewWorkspace { section: machine("local"), group: None, index: 2 }),
        ),
        (
            "b",
            0.9,
            Some(TabDrop::NewWorkspace { section: machine("local"), group: None, index: 3 }),
        ),
        ("g2", 0.3, Some(TabDrop::IntoWorkspace { workspace: "g2".into() })),
        (
            "g2",
            0.9,
            Some(TabDrop::NewWorkspace {
                section: machine("local"),
                group: Some("g1".into()),
                index: 2,
            }),
        ),
    ] {
        let row =
            rows().into_iter().find(|row| row.key == RowKey::Workspace { id: id.into() }).unwrap();
        assert_eq!(
            resolve_tab_drop(&tab_request(row.y + row.height * fraction, Some("local"))),
            expected
        );
    }
    let x = rows().into_iter().find(|row| row.key == RowKey::Workspace { id: "x".into() }).unwrap();
    assert_eq!(resolve_tab_drop(&tab_request(x.y + x.height / 2.0, Some("local"))), None);
    assert_eq!(
        resolve_tab_drop(&tab_request(x.y + x.height / 2.0, Some("cloud"))),
        Some(TabDrop::IntoWorkspace { workspace: "x".into() })
    );
    let p1 =
        rows().into_iter().find(|row| row.key == RowKey::Workspace { id: "p1".into() }).unwrap();
    assert_eq!(
        resolve_tab_drop(&tab_request(p1.y + p1.height / 2.0, Some("local"))),
        Some(TabDrop::IntoWorkspace { workspace: "p1".into() })
    );
    assert_eq!(resolve_tab_drop(&tab_request(p1.y + p1.height * 0.1, Some("local"))), None);
    assert_eq!(
        tab_drop_refusal(&tab_request(p1.y + p1.height * 0.1, Some("local"))).unwrap().reason,
        Refusal::PinnedArea
    );
    assert_eq!(
        resolve_tab_drop(&tab_request(p1.y + p1.height / 2.0, None)),
        Some(TabDrop::IntoWorkspace { workspace: "p1".into() })
    );
}

#[test]
fn tab_drop_refusal_covers_every_row_coordinate() {
    for source in [Some("local"), Some("cloud")] {
        let rows = rows();
        let bottom = rows.last().unwrap().max_y() + 40.0;
        let mut y = -20.0;
        while y < bottom {
            let request = tab_request(y, source);
            let drop = resolve_tab_drop(&request);
            let refusal = tab_drop_refusal(&request);
            assert_ne!(drop.is_some(), refusal.is_some(), "y={y} source={source:?}");
            y += 2.0;
        }
    }
}

#[test]
fn ungrouped_first_remaps_only_top_level_slots() {
    let sections = vec![Section {
        id: machine("local"),
        machine: Some("local".into()),
        nodes: vec![
            Node::Workspace { workspace: workspace("a", "local") },
            Node::Workspace { workspace: workspace("b", "local") },
            Node::Group {
                id: "g1".into(),
                machine: Some("local".into()),
                workspaces: vec![workspace("g1", "local"), workspace("g2", "local")],
            },
        ],
    }];
    let rows = vec![
        row(
            RowKey::Section { id: machine("local") },
            0.0,
            machine("local"),
            None,
            0,
            None,
            false,
            false,
            3,
        ),
        row(
            RowKey::Workspace { id: "b".into() },
            12.0,
            machine("local"),
            None,
            0,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Group { id: "g1".into() },
            24.0,
            machine("local"),
            Some("g1"),
            1,
            None,
            false,
            false,
            2,
        ),
        row(
            RowKey::Workspace { id: "g1".into() },
            36.0,
            machine("local"),
            Some("g1"),
            0,
            Some(1),
            false,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "g2".into() },
            48.0,
            machine("local"),
            Some("g1"),
            1,
            Some(1),
            true,
            false,
            0,
        ),
    ];
    let mut request = request_with_rows(
        200.0,
        Payload::Workspaces { ids: vec!["a".into()] },
        rows.clone(),
        sections.clone(),
    );
    request.ungrouped_first = true;
    assert_eq!(
        resolve(&request),
        Some(Target::Position { section: machine("local"), group: None, index: 1 })
    );
    let g1_row = rows.iter().find(|row| row.key == RowKey::Workspace { id: "g1".into() }).unwrap();
    let mut into = request_with_rows(
        g1_row.y + 1.0,
        Payload::Workspaces { ids: vec!["a".into()] },
        rows.clone(),
        sections.clone(),
    );
    into.ungrouped_first = true;
    assert_eq!(
        resolve(&into),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 0 })
    );
    let mut without = request_with_rows(
        200.0,
        Payload::Workspaces { ids: vec!["a".into()] },
        into.rows,
        sections,
    );
    without.ungrouped_first = false;
    assert_eq!(
        resolve(&without),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
}

#[test]
fn headerless_machine_list_still_accepts_top_drop() {
    let section = machine("local");
    let sections = vec![Section {
        id: section.clone(),
        machine: Some("local".into()),
        nodes: vec![
            Node::Workspace { workspace: workspace("a", "local") },
            Node::Workspace { workspace: workspace("b", "local") },
        ],
    }];
    let rows = vec![
        row(
            RowKey::Workspace { id: "a".into() },
            0.0,
            section.clone(),
            None,
            0,
            None,
            false,
            false,
            0,
        ),
        row(
            RowKey::Workspace { id: "b".into() },
            12.0,
            section.clone(),
            None,
            1,
            None,
            false,
            false,
            0,
        ),
    ];
    assert_eq!(
        resolve(&request_with_rows(
            0.0,
            Payload::Workspaces { ids: vec!["b".into()] },
            rows,
            sections
        )),
        Some(Target::Position { section, group: None, index: 0 })
    );
}

#[test]
fn empty_group_machine_is_optional_in_the_wire_shape() {
    let section = Section {
        id: machine("local"),
        machine: Some("local".into()),
        nodes: vec![Node::Group { id: "empty".into(), machine: None, workspaces: vec![] }],
    };
    let json = serde_json::to_string(&section).unwrap();
    let decoded: Section = serde_json::from_str(&json).unwrap();
    assert_eq!(decoded, section);
}

/// Swift `previousExpandedSection` takes the section header right above and
/// answers nil when it is collapsed; it never skips past a collapsed section
/// to an expanded one further up.
#[test]
fn a_collapsed_previous_section_is_not_skipped_for_the_one_above_it() {
    let mut rows: Vec<Row> = rows()
        .into_iter()
        .filter(|row| row.section != machine("local") || matches!(row.key, RowKey::Section { .. }))
        .collect();
    for row in &mut rows {
        if row.key == (RowKey::Section { id: machine("local") }) {
            row.is_collapsed = true;
        }
    }
    let mut y = 0.0;
    for row in &mut rows {
        row.y = y;
        y += row.height + 2.0;
    }
    let cloud =
        rows.iter().find(|row| row.key == RowKey::Section { id: machine("cloud") }).unwrap();
    let request = request_with_rows(
        cloud.y + cloud.height * 0.1,
        Payload::Workspaces { ids: vec!["y".into()] },
        rows,
        sections(),
    );
    assert_eq!(
        resolve(&request),
        Some(Target::Position { section: machine("cloud"), group: None, index: 0 })
    );
}

/// Swift expandedGroupHeaderZones and sectionHeaderTargetsTopOrPreviousSectionEnd
/// (ec4d1034372^) drag c: a stays at index 0, so the expanded G1 header is
/// index 1, and the top of the local header is the end of pinned.
#[test]
fn expanded_group_header_zones_while_dragging_c_match_swift() {
    let rows = rows_without(&["c"], None);
    let resolve_c = |key: RowKey, fraction: f64| {
        let row = rows.iter().find(|row| row.key == key).unwrap();
        resolve(&request_with_rows(
            row.y + row.height * fraction,
            Payload::Workspaces { ids: vec!["c".into()] },
            rows.clone(),
            sections(),
        ))
    };
    assert_eq!(
        resolve_c(RowKey::Group { id: "g1".into() }, 0.2),
        Some(Target::Position { section: machine("local"), group: None, index: 1 })
    );
    assert_eq!(
        resolve_c(RowKey::Group { id: "g1".into() }, 0.7),
        Some(Target::Position { section: machine("local"), group: Some("g1".into()), index: 0 })
    );
    assert_eq!(
        resolve_c(RowKey::Section { id: machine("local") }, 0.1),
        Some(Target::Position { section: SectionId::Pinned, group: None, index: 1 })
    );
}

/// Drop onto a row's middle (Lawrence 2026-10-05, the Arc/Dia sidebar): a
/// workspace dragged onto the middle band of an ungrouped workspace row makes
/// a group of the two; the band's edges keep the reorder gap. Rows here: b at
/// y 96..106 (loose, local), g2 at 72..82 (in group g1), x at 132..142 (cloud),
/// p1 at 12..22 (pinned).
fn onto(y: f64, ids: &[&str]) -> Option<Target> {
    let mut request =
        request(y, Payload::Workspaces { ids: ids.iter().map(|id| (*id).to_string()).collect() });
    request.workspace_onto_start = 0.3;
    request.workspace_onto_end = 0.7;
    resolve(&request)
}

#[test]
fn a_workspace_dropped_on_a_loose_rows_middle_targets_that_row() {
    assert_eq!(onto(101.0, &["a"]), Some(Target::OntoWorkspace { workspace: "b".into() }));
    assert_eq!(onto(101.0, &["a", "c"]), Some(Target::OntoWorkspace { workspace: "b".into() }));
}

#[test]
fn the_band_edges_keep_the_reorder_gap() {
    assert_eq!(
        onto(97.0, &["a"]),
        Some(Target::Position { section: machine("local"), group: None, index: 2 })
    );
    assert_eq!(
        onto(105.0, &["a"]),
        Some(Target::Position { section: machine("local"), group: None, index: 3 })
    );
}

#[test]
fn no_onto_target_for_grouped_pinned_other_machine_or_itself() {
    // A row inside a group keeps the in-group gap.
    assert!(!matches!(onto(77.0, &["a"]), Some(Target::OntoWorkspace { .. })));
    // A pinned row is no group anchor.
    assert!(!matches!(onto(17.0, &["a"]), Some(Target::OntoWorkspace { .. })));
    // Another machine's row refuses a local workspace.
    assert!(!matches!(onto(137.0, &["a"]), Some(Target::OntoWorkspace { .. })));
    // The row itself (its own drag) is no target.
    assert!(!matches!(onto(101.0, &["b"]), Some(Target::OntoWorkspace { .. })));
}

#[test]
fn without_the_band_the_middle_of_a_row_is_a_gap() {
    assert_eq!(
        resolve(&request(101.0, Payload::Workspaces { ids: vec!["a".into()] })),
        Some(Target::Position { section: machine("local"), group: None, index: 3 })
    );
}

#[test]
fn tab_drop_targets_pinned_workspace_groups_and_refuses_top_level() {
    let sec_pinned = SectionId::Custom { id: "sec_pinned".into() };
    let sections = vec![
        Section {
            id: sec_pinned.clone(),
            machine: None,
            nodes: vec![
                Node::Group {
                    id: "gp".into(),
                    machine: Some("local".into()),
                    workspaces: vec![workspace("m1", "local")],
                },
                Node::Group {
                    id: "gc".into(),
                    machine: Some("local".into()),
                    workspaces: vec![workspace("m2", "local")],
                },
                Node::Group {
                    id: "gcloud".into(),
                    machine: Some("cloud".into()),
                    workspaces: vec![workspace("cm1", "cloud")],
                },
            ],
        },
        Section {
            id: machine("local"),
            machine: Some("local".into()),
            nodes: vec![Node::Workspace { workspace: workspace("u1", "local") }],
        },
    ];
    let rows = vec![
        Row {
            key: RowKey::Group { id: "gp".into() },
            y: 0.0,
            height: 10.0,
            section: sec_pinned.clone(),
            group: Some("gp".into()),
            sibling_index: 0,
            parent_index: None,
            is_last_in_group: false,
            is_collapsed: false,
            child_count: 1,
        },
        Row {
            key: RowKey::Workspace { id: "m1".into() },
            y: 12.0,
            height: 10.0,
            section: sec_pinned.clone(),
            group: Some("gp".into()),
            sibling_index: 0,
            parent_index: Some(0),
            is_last_in_group: true,
            is_collapsed: false,
            child_count: 0,
        },
        Row {
            key: RowKey::Group { id: "gc".into() },
            y: 24.0,
            height: 10.0,
            section: sec_pinned.clone(),
            group: Some("gc".into()),
            sibling_index: 1,
            parent_index: None,
            is_last_in_group: false,
            is_collapsed: true,
            child_count: 1,
        },
        Row {
            key: RowKey::Group { id: "gcloud".into() },
            y: 36.0,
            height: 10.0,
            section: sec_pinned.clone(),
            group: Some("gcloud".into()),
            sibling_index: 2,
            parent_index: None,
            is_last_in_group: false,
            is_collapsed: true,
            child_count: 1,
        },
        Row {
            key: RowKey::Workspace { id: "u1".into() },
            y: 48.0,
            height: 10.0,
            section: machine("local"),
            group: None,
            sibling_index: 0,
            parent_index: None,
            is_last_in_group: false,
            is_collapsed: false,
            child_count: 0,
        },
    ];
    let tab_at = |y: f64, source: Option<&str>| TabRequest {
        y,
        rows: rows.clone(),
        sections: sections.clone(),
        source_machine: source.map(str::to_string),
        group_edge_fraction: 0.25,
        group_exit_fraction: 0.25,
        section_top_fraction: 0.35,
        tab_into_start: 0.25,
        tab_into_end: 0.75,
    };

    // Open pinned group header: top edge refuses (top-level Pinned), lower part opens slot 0 inside gp.
    assert_eq!(resolve_tab_drop(&tab_at(1.0, Some("local"))), None);
    assert_eq!(
        tab_drop_refusal(&tab_at(1.0, Some("local"))).map(|r| r.reason),
        Some(Refusal::PinnedArea)
    );
    assert_eq!(
        resolve_tab_drop(&tab_at(6.0, Some("local"))),
        Some(TabDrop::NewWorkspace {
            section: sec_pinned.clone(),
            group: Some("gp".into()),
            index: 0,
        })
    );

    // Member m1 of pinned group gp: middle drops into workspace, top/bottom edges drop in gp.
    assert_eq!(
        resolve_tab_drop(&tab_at(17.0, Some("local"))),
        Some(TabDrop::IntoWorkspace { workspace: "m1".into() })
    );
    assert_eq!(
        resolve_tab_drop(&tab_at(13.0, Some("local"))),
        Some(TabDrop::NewWorkspace {
            section: sec_pinned.clone(),
            group: Some("gp".into()),
            index: 0,
        })
    );
    assert_eq!(
        resolve_tab_drop(&tab_at(21.0, Some("local"))),
        Some(TabDrop::NewWorkspace {
            section: sec_pinned,
            group: Some("gp".into()),
            index: 1,
        })
    );

    // Collapsed pinned group gc: middle drops into group; edges refuse as PinnedArea.
    assert_eq!(
        resolve_tab_drop(&tab_at(29.0, Some("local"))),
        Some(TabDrop::IntoGroup { group: "gc".into() })
    );
    assert_eq!(resolve_tab_drop(&tab_at(25.0, Some("local"))), None);
    assert_eq!(
        tab_drop_refusal(&tab_at(25.0, Some("local"))).map(|r| r.reason),
        Some(Refusal::PinnedArea)
    );

    // Another machine's pinned group refuses local tab as OtherMachine.
    assert_eq!(resolve_tab_drop(&tab_at(41.0, Some("local"))), None);
    assert_eq!(
        tab_drop_refusal(&tab_at(41.0, Some("local"))).map(|r| r.reason),
        Some(Refusal::OtherMachine)
    );
    assert_eq!(
        resolve_tab_drop(&tab_at(41.0, Some("cloud"))),
        Some(TabDrop::IntoGroup { group: "gcloud".into() })
    );

    // Internal workspace drag fallback (`resolve`) must also refuse top-level Custom (no accidental pin)
    // and keep the bottom edge of a pinned group's last member inside the group.
    let ws_at = |y: f64| Request {
        y,
        payload: Payload::Workspaces { ids: vec!["u1".into()] },
        rows: rows.clone(),
        sections: sections.clone(),
        ungrouped_first: false,
        group_edge_fraction: 0.25,
        group_exit_fraction: 0.25,
        section_top_fraction: 0.35,
        workspace_onto_start: 0.0,
        workspace_onto_end: 0.0,
        move_to: vec![],
    };
    assert_eq!(resolve(&ws_at(1.0)), None, "top edge of pinned group header refuses");
    assert_eq!(
        resolve(&ws_at(21.0)),
        Some(Target::Position {
            section: SectionId::Custom { id: "sec_pinned".into() },
            group: Some("gp".into()),
            index: 1,
        }),
        "bottom edge of pinned group's last member stays in gp instead of pinning top-level"
    );
}
