//! Parity with `SidebarDragLook.init`'s pass, each answer worked out from the Swift.

use super::*;

fn ws(id: &str) -> Node {
    Node::Workspace { id: id.into(), archived: false }
}

fn archived_ws(id: &str) -> Node {
    Node::Workspace { id: id.into(), archived: true }
}

fn group(id: &str, parent: Option<&str>, collapsed: bool, members: &[(&str, bool)]) -> Node {
    Node::Group {
        id: id.into(),
        parent: parent.map(Into::into),
        collapsed,
        archived: false,
        workspaces: members
            .iter()
            .map(|(id, archived)| Member { id: (*id).into(), archived: *archived })
            .collect(),
        item_archived: false,
    }
}

fn section(nodes: Vec<Node>) -> Section {
    Section { splits: false, nodes }
}

fn request(sections: Vec<Section>, moving: &[&str], rows: Vec<u32>) -> Request {
    Request {
        archive: false,
        active: None,
        moving: moving.iter().map(|s| (*s).into()).collect(),
        sections,
        row_sections: rows,
    }
}

#[test]
fn dragged_rows_come_in_document_order_with_where_they_leave() {
    let r = respond(&request(
        vec![
            section(vec![ws("b"), group("g", None, false, &[("a", false), ("c", false)])]),
            section(vec![ws("d")]),
        ],
        &["c", "d", "b"],
        vec![0, 0, 0, 0, 1, 1],
    ));
    assert_eq!(
        r.moving,
        [
            Moving { section: 0, node: 0, member: None },
            Moving { section: 0, node: 1, member: Some(1) },
            Moving { section: 1, node: 0, member: None },
        ]
    );
    assert_eq!(r.groups, [Place { id: "g".into(), section: 0, node: 1 }]);
    assert_eq!(
        r.loose_leaving,
        [Leaving { section: 0, count: 1 }, Leaving { section: 1, count: 1 }]
    );
    // Section 1 has one node and loses it: the splice refuses.
    assert!(r.empties_a_section);
    assert!(!r.repeats);
    assert_eq!(
        r.section_rows,
        [Run { section: 0, lower: 0, upper: 4 }, Run { section: 1, lower: 4, upper: 6 }]
    );
}

#[test]
fn a_workspace_listed_twice_repeats() {
    let r = respond(&request(
        vec![section(vec![ws("a"), group("g", None, false, &[("a", false)])])],
        &["x"],
        vec![],
    ));
    assert!(r.repeats);
    assert!(r.moving.is_empty());
    assert!(!r.empties_a_section);
}

#[test]
fn a_group_under_a_collapsed_one_hides_its_section() {
    let r = respond(&request(
        vec![
            section(vec![
                group("p", None, true, &[]),
                group("c", Some("p"), false, &[]),
                group("d", Some("c"), false, &[]),
            ]),
            section(vec![group("q", None, false, &[]), group("e", Some("q"), false, &[])]),
        ],
        &[],
        vec![],
    ));
    assert_eq!(r.hiding_sections, [0]);
    assert_eq!(r.subgroup_parents, ["c", "p", "q"]);
}

#[test]
fn a_broken_run_has_no_rows() {
    // Section 0's rows are split by section 1's (the Archive row is Pinned's): it has no run.
    let r = respond(&request(vec![], &[], vec![0, 0, 1, 0, 2]));
    assert_eq!(
        r.section_rows,
        [Run { section: 1, lower: 2, upper: 3 }, Run { section: 2, lower: 4, upper: 5 }]
    );
}

#[test]
fn the_archive_split_and_archive_bound_groups() {
    let mut req = request(
        vec![
            Section { splits: true, nodes: vec![ws("a"), archived_ws("act")] },
            Section { splits: true, nodes: vec![archived_ws("z")] },
            Section {
                splits: true,
                nodes: vec![
                    group("g", None, false, &[("m", true), ("n", true)]),
                    group("h", Some("g"), false, &[]),
                ],
            },
            Section {
                splits: false,
                nodes: vec![
                    group("k", None, false, &[("o", true), ("p", false)]),
                    group("l", Some("k"), false, &[]),
                    group("free", None, false, &[("q", false)]),
                    Node::Item { archived: true },
                ],
            },
            Section { splits: true, nodes: vec![Node::Item { archived: true }] },
        ],
        &[],
        vec![],
    );
    req.archive = true;
    req.active = Some("act".into());
    let r = respond(&req);
    // The active archived row stays: section 0 hides nothing. Section 1's archived row, section 2's group of only
    // archived rows, and section 4's archived item are split out; section 3 does not split.
    assert_eq!(r.hiding_sections, [1, 2, 4]);
    assert_eq!(r.archive_bound, ["g", "h", "k", "l"]);
    req.archive = false;
    assert!(respond(&req).archive_bound.is_empty());
}

#[test]
fn a_group_listed_twice_keeps_the_last_place() {
    let r = respond(&request(
        vec![
            section(vec![group("g", None, false, &[])]),
            section(vec![ws("a"), group("g", None, false, &[])]),
        ],
        &[],
        vec![],
    ));
    assert_eq!(r.groups, [Place { id: "g".into(), section: 1, node: 1 }]);
}

#[test]
fn the_reply_round_trips_the_app_json() {
    let json = br#"{"archive":false,"moving":["a"],"sections":[{"splits":false,"nodes":[{"kind":"workspace","id":"a"},{"kind":"workspace","id":"b"},{"kind":"group","id":"g","workspaces":[{"id":"c"}],"itemArchived":false},{"kind":"item"}]}],"rowSections":[0,0,0]}"#;
    let req: Request = serde_json::from_slice(json).unwrap();
    let r = respond(&req);
    let out = serde_json::to_value(&r).unwrap();
    assert_eq!(out["moving"], serde_json::json!([{"section":0,"node":0}]));
    assert_eq!(out["looseLeaving"], serde_json::json!([{"section":0,"count":1}]));
    assert_eq!(out["sectionRows"], serde_json::json!([{"section":0,"lower":0,"upper":3}]));
    assert_eq!(out["emptiesASection"], serde_json::json!(false));
}

#[test]
fn a_move_that_empties_a_section_and_groups_bound_by_an_item_or_their_own_mark() {
    let mut req = request(
        vec![
            section(vec![ws("a"), ws("b")]),
            section(vec![ws("c"), group("g", None, false, &[("d", false)])]),
        ],
        &["a", "b", "d"],
        vec![0, 0, 1, 1, 1],
    );
    let r = respond(&req);
    // Section 0 loses both its nodes; a group member leaving is no loose row.
    assert!(r.empties_a_section);
    assert_eq!(r.loose_leaving, [Leaving { section: 0, count: 2 }]);
    req.moving = vec!["a".into()];
    assert!(!respond(&req).empties_a_section);

    let marked = |archived: bool, item_archived: bool| Node::Group {
        id: "x".into(),
        parent: None,
        collapsed: false,
        archived,
        workspaces: vec![Member { id: "w".into(), archived: false }],
        item_archived,
    };
    for (archived, item_archived, bound, hides) in
        [(false, true, true, false), (true, false, true, true), (false, false, false, false)]
    {
        let mut req = request(
            vec![Section { splits: true, nodes: vec![marked(archived, item_archived)] }],
            &[],
            vec![],
        );
        req.archive = true;
        let r = respond(&req);
        assert_eq!(!r.archive_bound.is_empty(), bound, "archived={archived} item={item_archived}");
        // Only the group's own mark (or every member archived) takes it out of a split list whole.
        assert_eq!(
            !r.hiding_sections.is_empty(),
            hides,
            "archived={archived} item={item_archived}"
        );
    }
}
