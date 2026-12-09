//! Ports of the app's SidebarDragGeometry tests (GroupDrop, EdgeReorder,
//! GroupHeaderTarget, NestedGroupAlignment) plus the transliterated vectors.

use super::*;

#[path = "sidebar_drag_geometry_end_tests.rs"]
mod end;
#[path = "sidebar_drag_geometry_header_tests.rs"]
mod header;

fn slot(key: &str, kind: SlotKind, parent: Option<&str>, y: f64, height: f64) -> Slot {
    Slot {
        key: key.to_owned(),
        item: (kind != SlotKind::Section).then(|| key.to_owned()),
        section: "s".to_owned(),
        parent: parent.map(str::to_owned),
        frame: Rect { x: 0.0, y, width: 200.0, height },
        kind,
        collapsed: false,
    }
}

fn acc(before: bool, into: bool, after: bool, refusal: Option<&str>) -> Acceptance {
    Acceptance { before, into, after, refusal: refusal.map(str::to_owned) }
}

fn before(item: &str, parent: Option<&str>) -> Target {
    Target {
        section: "s".to_owned(),
        parent: parent.map(str::to_owned),
        before: Some(item.to_owned()),
        after: None,
        index: None,
    }
}

fn after(item: &str, parent: Option<&str>) -> Target {
    Target {
        section: "s".to_owned(),
        parent: parent.map(str::to_owned),
        before: None,
        after: Some(item.to_owned()),
        index: None,
    }
}

fn into(parent: &str) -> Target {
    Target {
        section: "s".to_owned(),
        parent: Some(parent.to_owned()),
        before: None,
        after: None,
        index: None,
    }
}

fn first_in_section() -> Target {
    Target { section: "s".to_owned(), parent: None, before: None, after: None, index: Some(0) }
}

fn group_slots() -> Vec<Slot> {
    vec![
        slot("s", SlotKind::Section, None, 0.0, 20.0),
        slot("w1", SlotKind::Row, None, 20.0, 20.0),
        slot("g1", SlotKind::Group, None, 40.0, 20.0),
        slot("m1", SlotKind::Row, Some("g1"), 60.0, 20.0),
        slot("m2", SlotKind::Row, Some("g1"), 80.0, 20.0),
        slot("g2", SlotKind::Group, None, 100.0, 20.0),
        slot("m3", SlotKind::Row, Some("g2"), 120.0, 20.0),
    ]
}

fn group_drag_table() -> HashMap<String, Acceptance> {
    let mut table = HashMap::new();
    table.insert("s".to_owned(), acc(false, true, false, None));
    table.insert("w1".to_owned(), acc(true, false, true, None));
    table.insert("g1".to_owned(), acc(true, false, true, None));
    table.insert("g2".to_owned(), acc(true, false, true, None));
    for member in ["m1", "m2", "m3"] {
        table.insert(member.to_owned(), acc(false, false, false, Some("nesting")));
    }
    table
}

fn target_at(geometry: &Geometry, y: f64) -> Option<Target> {
    geometry.hit(100.0, y).and_then(|h| h.target)
}

#[test]
fn group_drag_over_members_goes_around_the_group() {
    let geometry = Geometry::new(&group_slots(), group_drag_table());
    assert_eq!(target_at(&geometry, 65.0), Some(before("g1", None)));
    assert_eq!(target_at(&geometry, 85.0), Some(after("g1", None)));
    for y in [50.0, 58.0, 42.0] {
        assert_eq!(target_at(&geometry, y), Some(before("g1", None)), "y {y}");
    }
    assert_eq!(target_at(&geometry, 135.0), Some(after("g2", None)));
    assert_eq!(target_at(&geometry, 110.0), Some(before("g2", None)));
    assert_eq!(target_at(&geometry, 25.0), Some(before("w1", None)));
    assert_eq!(target_at(&geometry, 35.0), Some(after("w1", None)));
    assert_eq!(target_at(&geometry, 5.0), Some(first_in_section()));
}

#[test]
fn group_drag_never_nests() {
    let geometry = Geometry::new(&group_slots(), group_drag_table());
    let targets: Vec<Target> =
        (0..140).filter_map(|y| target_at(&geometry, f64::from(y))).collect();
    assert_eq!(targets.len(), 140);
    assert!(targets.iter().all(|t| t.parent.is_none()));
}

#[test]
fn an_empty_table_accepts_every_place() {
    let geometry = Geometry::new(&group_slots(), HashMap::new());
    assert_eq!(target_at(&geometry, 50.0), Some(into("g1")));
    assert_eq!(target_at(&geometry, 65.0), Some(before("m1", Some("g1"))));
    assert_eq!(target_at(&geometry, 25.0), Some(before("w1", None)));
}

#[test]
fn a_refused_group_keeps_the_members_refusal() {
    let mut table = group_drag_table();
    table.insert("g1".to_owned(), acc(false, false, false, Some("cross_machine")));
    let geometry = Geometry::new(&group_slots(), table);
    let hit = geometry.hit(100.0, 65.0).expect("hit");
    assert_eq!(hit.target, None);
    assert_eq!(hit.refusal.as_deref(), Some("nesting"));
}

fn edge_slots() -> Vec<Slot> {
    vec![
        slot("s", SlotKind::Section, None, 0.0, 20.0),
        slot("a", SlotKind::Row, None, 20.0, 20.0),
        slot("b", SlotKind::Row, None, 40.0, 40.0),
        slot("c", SlotKind::Row, None, 80.0, 20.0),
        slot("g", SlotKind::Group, None, 100.0, 20.0),
        slot("m1", SlotKind::Row, Some("g"), 120.0, 20.0),
        slot("m2", SlotKind::Row, Some("g"), 140.0, 20.0),
    ]
}

fn edge_target(
    geometry: &Geometry,
    top: f64,
    height: f64,
    up: bool,
    gap_y: f64,
    current: Option<&Target>,
    reversing: bool,
) -> Option<Target> {
    let y =
        geometry.edge_y(top, top + height, 100.0, up, Some(gap_y), height, current, reversing)?;
    target_at(geometry, y)
}

#[test]
fn edge_reorder_uses_the_leading_edge() {
    let geometry = Geometry::new(&edge_slots(), HashMap::new());
    assert_eq!(
        edge_target(&geometry, 80.0, 20.0, true, 80.0, None, false),
        Some(before("c", None))
    );
    assert_eq!(
        edge_target(&geometry, 80.0, 20.0, false, 80.0, None, false),
        Some(before("c", None))
    );
    assert_eq!(edge_target(&geometry, 61.0, 20.0, true, 80.0, None, false), Some(after("b", None)));
    assert_eq!(
        edge_target(&geometry, 59.0, 20.0, true, 80.0, None, false),
        Some(before("b", None))
    );
    assert_eq!(
        edge_target(&geometry, 59.0, 20.0, false, 40.0, None, false),
        Some(before("b", None))
    );
    assert_eq!(
        edge_target(&geometry, 61.0, 20.0, false, 40.0, None, false),
        Some(after("b", None))
    );
    assert_eq!(
        edge_target(&geometry, 89.0, 60.0, false, 80.0, None, false),
        Some(before("c", None))
    );
    assert_eq!(
        edge_target(&geometry, 91.0, 60.0, false, 80.0, None, false),
        Some(after("c", None))
    );
    assert_eq!(edge_target(&geometry, 31.0, 60.0, true, 40.0, None, false), Some(after("a", None)));
    assert_eq!(
        edge_target(&geometry, 29.0, 60.0, true, 40.0, None, false),
        Some(before("a", None))
    );
    assert_eq!(
        edge_target(&geometry, 131.0, 20.0, true, 140.0, None, false),
        Some(after("m1", Some("g")))
    );
    assert_eq!(
        edge_target(&geometry, 129.0, 20.0, true, 140.0, None, false),
        Some(before("m1", Some("g")))
    );
}

#[test]
fn a_turning_back_drag_holds_until_past_the_hysteresis() {
    let geometry = Geometry::new(&edge_slots(), HashMap::new());
    let current = before("b", None);
    assert_eq!(
        geometry.edge_y(61.0, 81.0, 100.0, false, Some(40.0), 20.0, Some(&current), true),
        None
    );
    let past = 61.0 + hysteresis(40.0);
    assert_eq!(past, 69.0);
    assert_eq!(
        edge_target(&geometry, past, 20.0, false, 40.0, Some(&current), true),
        Some(after("b", None))
    );
    assert_eq!(
        edge_target(&geometry, 61.0, 20.0, false, 40.0, Some(&current), false),
        Some(after("b", None))
    );
}

#[test]
fn an_open_header_bottom_quarter_goes_before_its_first_member() {
    let slots = vec![
        slot("w1", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        slot("m1", SlotKind::Row, Some("g"), 40.0, 20.0),
        slot("m2", SlotKind::Row, Some("g"), 60.0, 20.0),
        slot("w2", SlotKind::Row, None, 80.0, 20.0),
    ];
    let geometry = Geometry::new(&slots, HashMap::new());
    assert_eq!(target_at(&geometry, 38.0), Some(before("m1", Some("g"))));
    assert_eq!(target_at(&geometry, 30.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 22.0), Some(before("g", None)));
}

#[test]
fn a_closed_header_bottom_quarter_goes_after_it() {
    let slots = vec![
        slot("w1", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        slot("w2", SlotKind::Row, None, 40.0, 20.0),
    ];
    let geometry = Geometry::new(&slots, HashMap::new());
    assert_eq!(target_at(&geometry, 38.0), Some(after("g", None)));

    let mut header = slot("g", SlotKind::Group, None, 20.0, 20.0);
    header.collapsed = true;
    let collapsed = vec![
        slot("w1", SlotKind::Row, None, 0.0, 20.0),
        header,
        slot("m1", SlotKind::Row, Some("g"), 40.0, 20.0),
        slot("w2", SlotKind::Row, None, 60.0, 20.0),
    ];
    let geometry = Geometry::new(&collapsed, HashMap::new());
    assert_eq!(target_at(&geometry, 38.0), Some(after("g", None)));
}

#[test]
fn indent_offsets_cap_at_the_visual_levels() {
    let indent = Indent {
        step: 8.0,
        minimum_label_width: 150.0,
        max_visual_levels: 6,
        indents_top_level: false,
    };
    assert_eq!(indent.offset(3, f64::INFINITY), 16.0);
    assert_eq!(indent.offset(99, f64::MAX), 6.0 * 8.0);
    assert_eq!(indent.offset(0, 400.0), 0.0);
    assert_eq!(indent.visual_cap(100.0), 1);
    let zero = Indent { step: 0.0, ..indent };
    assert_eq!(zero.visual_cap(400.0), 0);
    assert_eq!(zero.level_at_x(40.0, 400.0, 1, 4), 1);
}

#[test]
fn nested_level_counts_enclosing_groups() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("h", SlotKind::Group, Some("g"), 20.0, 20.0),
        slot("m", SlotKind::Row, Some("h"), 40.0, 20.0),
    ];
    let geometry = Geometry::new(&slots, HashMap::new());
    let levels: Vec<i64> = slots.iter().map(|s| geometry.level(s)).collect();
    assert_eq!(levels, vec![0, 1, 2]);
}

#[test]
fn the_outline_drops_after_the_ancestor_the_x_picks() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("h", SlotKind::Group, Some("g"), 20.0, 20.0),
        slot("m", SlotKind::Row, Some("h"), 40.0, 20.0),
        slot("w", SlotKind::Row, None, 60.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    let indent = Indent {
        step: 16.0,
        minimum_label_width: 150.0,
        max_visual_levels: 6,
        indents_top_level: true,
    };
    geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0 });
    // Bottom half of m, at m's own level: stays after m.
    assert_eq!(geometry.hit(40.0, 55.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    // Left of h's level: after h, in g.
    assert_eq!(geometry.hit(17.0, 55.0).and_then(|h| h.target), Some(after("h", Some("g"))));
    // At the list's edge too: the outermost group is left by the card's place under the row, not by the
    // pointer's x over it.
    assert_eq!(geometry.hit(0.0, 55.0).and_then(|h| h.target), Some(after("h", Some("g"))));
    assert_eq!(geometry.hit(0.0, 59.75).and_then(|h| h.target), Some(after("g", None)));
}

/// The user, 2026-12-08, could reach a group's last place only by a drop before its last member and a second
/// drag. One group ends at the row: on the row the drop is after the row, in the group, wherever the pointer's
/// x is. The pointer within half an indent step of the list's leading edge used to mean "after the group", a
/// second rule on another axis that nothing on screen showed.
#[test]
fn where_one_group_ends_the_pointers_x_picks_nothing() {
    for top_level in [false, true] {
        let slots = vec![
            slot("g", SlotKind::Group, None, 0.0, 20.0),
            slot("m", SlotKind::Row, Some("g"), 20.0, 20.0),
            slot("w", SlotKind::Row, None, 40.0, 20.0),
        ];
        let mut geometry = Geometry::new(&slots, HashMap::new());
        let indent = Indent {
            step: 16.0,
            minimum_label_width: 150.0,
            max_visual_levels: 6,
            indents_top_level: top_level,
        };
        geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0 });
        for x in [0.0, 4.0, 7.0, 8.0, 17.0, 100.0, 299.0] {
            for y in [30.0, 35.0, 39.0] {
                let got = geometry.hit(x, y).and_then(|h| h.target);
                assert_eq!(got, Some(after("m", Some("g"))), "x {x} y {y} top level {top_level}");
            }
        }
    }
}

/// The list's indent: a top-level group's members step in by nothing, so x cannot tell "last in the group" from
/// "after the group".
fn flat_outline() -> Outline {
    let indent = Indent {
        step: 16.0,
        minimum_label_width: 150.0,
        max_visual_levels: 6,
        indents_top_level: false,
    };
    Outline { indent, leading: 0.0, width: 300.0 }
}

/// Aziz 2026-12-07: "a workspace can be dragged to most positions but not to the final position". The list ended
/// with an open group, and a drop on its last row went into the group wherever the pointer was (short of the
/// leftmost 8 points): no row follows whose upper half means "after the group".
#[test]
fn under_the_last_row_of_a_group_that_ends_the_list_the_drop_is_after_the_group() {
    let slots = vec![
        slot("w", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        slot("m1", SlotKind::Row, Some("g"), 40.0, 20.0),
        slot("m2", SlotKind::Row, Some("g"), 60.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    // The lower half of the last member: last in the group.
    assert_eq!(target_at(&geometry, 75.0), Some(after("m2", Some("g"))));
    // Its bottom edge (the card in the gap it opened) and anything under it: the last position of the list.
    for y in [80.0, 95.0, 400.0] {
        assert_eq!(target_at(&geometry, y), Some(after("g", None)), "y {y}");
    }
}

#[test]
fn under_the_last_row_the_drop_leaves_every_group_that_ends_there() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("h", SlotKind::Group, Some("g"), 20.0, 20.0),
        slot("m", SlotKind::Row, Some("h"), 40.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    // On the row, x still picks among the levels the list draws apart.
    assert_eq!(geometry.hit(40.0, 55.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    // Under it: out of both, whatever the x.
    assert_eq!(geometry.hit(40.0, 60.0).and_then(|h| h.target), Some(after("g", None)));
    // A group that refuses the drop after it keeps the drop in the outermost one that takes it.
    let mut table = HashMap::new();
    table.insert("g".to_owned(), acc(true, true, false, None));
    for key in ["h", "m"] {
        table.insert(key.to_owned(), acc(true, true, true, None));
    }
    let mut refusing = Geometry::new(&slots, table);
    refusing.outline = Some(flat_outline());
    assert_eq!(refusing.hit(40.0, 60.0).and_then(|h| h.target), Some(after("h", Some("g"))));
}

#[test]
fn a_row_followed_by_another_keeps_its_last_position_inside_the_group() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("m", SlotKind::Row, Some("g"), 20.0, 20.0),
        slot("w", SlotKind::Row, None, 40.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    assert_eq!(target_at(&geometry, 39.0), Some(after("m", Some("g"))));
    // The next row's upper half is "after the group" there, as before.
    assert_eq!(target_at(&geometry, 40.0), Some(before("w", None)));
}

#[test]
fn under_an_open_empty_group_that_ends_the_list_the_drop_is_after_the_group() {
    let slots = vec![
        slot("w", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        Slot {
            item: Some("g".to_owned()),
            ..slot("empty:g", SlotKind::EmptyGroup, Some("g"), 40.0, 20.0)
        },
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    assert_eq!(target_at(&geometry, 50.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 60.0), Some(after("g", None)));
}

/// Aziz's recording of 2026-12-07: of five releases under a group's last member, four landed outside the group.
/// The drop "last in the group" opens its gap where the card's bottom edge already is, and with the gap taken out
/// that edge reads as the group's bottom edge: the next mouse move took the row out again.
#[test]
fn a_card_in_the_gap_of_a_groups_last_place_stays_in_the_group() {
    let slots = vec![
        slot("w", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        slot("m1", SlotKind::Row, Some("g"), 40.0, 20.0),
        slot("m2", SlotKind::Row, Some("g"), 60.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    let last = after("m2", Some("g"));
    let out = after("g", None);
    // Moving down with the gap between m1 and m2 (60): the bottom edge passes m2's middle, last in the group.
    assert_eq!(edge_target(&geometry, 71.0, 20.0, false, 60.0, None, false), Some(last.clone()));
    // The gap is under m2 now (80, to 100) and the card is over it: still last in the group, resting in the gap
    // (80) and past it, until its centre is 0.7 of the gap down (94).
    for top in [71.0, 75.0, 79.5, 80.0, 83.5] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 80.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // The card's centre is past that line: after the group, the list's last position.
    for top in [84.0, 90.0] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 80.0, Some(&last), false),
            Some(out.clone()),
            "top {top}"
        );
    }
    // A card that is out stays out while its top is in the gap or under it, moving either way.
    for (top, up) in [(81.0, false), (85.0, true), (80.0, true), (80.0, false)] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, up, 80.0, Some(&out), false),
            Some(out.clone()),
            "top {top} up {up}"
        );
    }
    // Its top edge over the gap's top edge again: back into the group, moving either way.
    assert_eq!(
        edge_target(&geometry, 79.0, 20.0, true, 80.0, Some(&out), false),
        Some(last.clone())
    );
    assert_eq!(edge_target(&geometry, 71.0, 20.0, false, 80.0, Some(&out), false), Some(last));
}

#[test]
fn a_card_leaves_a_groups_last_place_a_quarter_row_past_resting_in_the_gap() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("m", SlotKind::Row, Some("g"), 20.0, 20.0),
        slot("w", SlotKind::Row, None, 40.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    let last = after("m", Some("g"));
    let out = before("w", None);
    // The gap under m (40, to 60), the card over it or in it: last in the group.
    for top in [25.0, 39.0, 40.0, 43.0] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 40.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // Its centre 0.7 of the gap down (54): after the group, which is before the next row.
    for top in [44.0, 50.0] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 40.0, Some(&last), false),
            Some(out.clone()),
            "top {top}"
        );
    }
    // Coming back up from there, the top edge in the gap keeps the card out; over m's lower half it is in.
    assert_eq!(
        edge_target(&geometry, 45.0, 20.0, true, 40.0, Some(&out), false),
        Some(out.clone())
    );
    assert_eq!(edge_target(&geometry, 35.0, 20.0, true, 40.0, Some(&out), false), Some(last));
    // Out, and going on down: the next place is the next row's, when the card's centre passes its middle.
    assert_eq!(
        edge_target(&geometry, 59.0, 20.0, false, 40.0, Some(&out), false),
        Some(out.clone())
    );
    assert_eq!(
        edge_target(&geometry, 60.0, 20.0, false, 40.0, Some(&out), false),
        Some(after("w", None))
    );
}

#[test]
fn in_the_gap_of_a_nested_last_place_x_still_picks_the_level() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("h", SlotKind::Group, Some("g"), 20.0, 20.0),
        slot("m", SlotKind::Row, Some("h"), 40.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    let indent = Indent {
        step: 16.0,
        minimum_label_width: 150.0,
        max_visual_levels: 6,
        indents_top_level: true,
    };
    geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0 });
    // The drop shown is after h in g, the gap is under m (60) and the card's bottom edge (70) is in it: the
    // geometry is asked on m's lower half, where x picks the level among the places inside g.
    let middle = after("h", Some("g"));
    let y = geometry.edge_y(50.0, 70.0, 17.0, false, Some(60.0), 20.0, Some(&middle), false);
    assert_eq!(y, Some(59.0));
    assert_eq!(geometry.hit(17.0, 59.0).and_then(|h| h.target), Some(middle.clone()));
    assert_eq!(geometry.hit(40.0, 59.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    // The outermost group is not one of them: at the list's edge the drop is still after h, in g.
    assert_eq!(geometry.hit(0.0, 59.0).and_then(|h| h.target), Some(middle));
    // After the outermost group, a card whose top is over the gap's top edge again is asked on m's lower half
    // too (x picks the level there); with its top in the gap or under it, it stays after the group.
    let outer = after("g", None);
    assert_eq!(
        geometry.edge_y(50.0, 70.0, 17.0, false, Some(60.0), 20.0, Some(&outer), false),
        Some(59.0)
    );
    assert_eq!(
        geometry.edge_y(61.0, 81.0, 17.0, false, Some(60.0), 20.0, Some(&outer), false),
        Some(60.0)
    );
}

#[test]
fn a_gap_that_ends_no_group_is_asked_as_before() {
    let mut geometry = Geometry::new(&edge_slots(), HashMap::new());
    geometry.outline = Some(flat_outline());
    let asked = |top: f64, gap: f64, current: &Target| {
        geometry.edge_y(top, top + 20.0, 100.0, false, Some(gap), 20.0, Some(current), false)
    };
    // Between two loose rows.
    assert_eq!(asked(70.0, 80.0, &after("b", None)), Some(80.0));
    // Right under an open header: the group's first place.
    assert_eq!(asked(110.0, 120.0, &before("m1", Some("g"))), Some(120.0));
    // Between two members: m1 does not end the group.
    assert_eq!(asked(130.0, 140.0, &after("m1", Some("g"))), Some(140.0));
    // Under the last member, the same question is held on the member's lower half...
    let last = after("m2", Some("g"));
    assert_eq!(asked(150.0, 160.0, &last), Some(159.0));
    // ...while the card's centre is between the member's middle and the line across the gap (174): past it the
    // group's bottom edge is asked, over it the edge itself.
    assert_eq!(asked(160.0, 160.0, &last), Some(159.0));
    assert_eq!(asked(170.0, 160.0, &last), Some(160.0));
    assert_eq!(asked(135.0, 160.0, &last), Some(155.0));
    // Without the outline no rule reads the bottom edge, so nothing is held.
    let plain = Geometry::new(&edge_slots(), HashMap::new());
    assert_eq!(
        plain.edge_y(150.0, 170.0, 100.0, false, Some(160.0), 20.0, Some(&last), false),
        Some(160.0)
    );
}

/// A row's height and the spacing between rows in the lists below, as the app draws them (a gap moves what is
/// under it by a row and the spacing).
const H: f64 = 20.0;
const S: f64 = 4.0;
/// The app's rows: Default (30 tall, 2 apart) and Comfortable (32 tall, 2 apart).
const DEFAULT_ROWS: (f64, f64) = (30.0, 2.0);
const COMFORTABLE_ROWS: (f64, f64) = (32.0, 2.0);

type Listed<'a> = (&'a str, SlotKind, Option<&'a str>);

/// Rows `height` tall and `spacing` apart, top to bottom.
fn sized(rows: &[Listed<'_>], (height, spacing): (f64, f64)) -> Vec<Slot> {
    rows.iter()
        .enumerate()
        .map(|(index, (key, kind, parent))| {
            slot(key, *kind, *parent, index as f64 * (height + spacing), height)
        })
        .collect()
}

/// Rows `H` tall and `S` apart, top to bottom.
fn spaced(rows: &[Listed<'_>]) -> Vec<Slot> {
    sized(rows, (H, S))
}

/// `slots` as a list that draws a top-level group's members at the group's own x.
fn listed(slots: &[Slot]) -> Geometry {
    let mut geometry = Geometry::new(slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    geometry
}

/// `a`, the open group `g` with `m1` and `m2`, then `w` and `z`; `rest` false ends the list with the group.
fn end_rows(rest: bool) -> Vec<Listed<'static>> {
    let mut rows = vec![
        ("a", SlotKind::Row, None),
        ("g", SlotKind::Group, None),
        ("m1", SlotKind::Row, Some("g")),
        ("m2", SlotKind::Row, Some("g")),
    ];
    if rest {
        rows.extend([("w", SlotKind::Row, None), ("z", SlotKind::Row, None)]);
    }
    rows
}

/// `end_rows` with rows `H` tall and `S` apart: `m2` is 72 to 92, `w` 96 to 116.
fn end_geometry(rest: bool) -> Geometry {
    listed(&spaced(&end_rows(rest)))
}

/// A drag of a one-row card as the app runs it: every move asks `edge_y` with the gap the list shows for the
/// drop it holds, then `hit`.
struct Drag<'a> {
    geometry: &'a Geometry,
    current: Option<Target>,
    changed_up: Option<bool>,
    top: f64,
    up: bool,
    /// The card's height and the spacing between rows.
    rows: (f64, f64),
}

impl<'a> Drag<'a> {
    fn new(geometry: &'a Geometry, top: f64) -> Self {
        Self::sized(geometry, top, (H, S))
    }

    fn sized(geometry: &'a Geometry, top: f64, rows: (f64, f64)) -> Self {
        Self { geometry, current: None, changed_up: None, top, up: false, rows }
    }

    /// A drag that holds `place` from its lift, as the app's does with its rows' own place: the card rests in
    /// the gap that place shows.
    fn held(geometry: &'a Geometry, place: Target) -> Self {
        Self::held_sized(geometry, place, (H, S))
    }

    fn held_sized(geometry: &'a Geometry, place: Target, rows: (f64, f64)) -> Self {
        let mut drag = Self::sized(geometry, 0.0, rows);
        drag.top = drag.gap(&place).expect("the place has a gap");
        drag.current = Some(place);
        drag
    }

    /// Where the list opens the gap for `target`: over the row the drop is before, or the spacing under the row
    /// (a group: its last member) the drop is after.
    fn gap(&self, target: &Target) -> Option<f64> {
        let slots: Vec<&Slot> = self.geometry.lines.iter().flatten().collect();
        if let Some(key) = &target.before {
            return slots.iter().find(|s| s.key == *key).map(|s| s.frame.min_y());
        }
        let key = target.after.as_ref()?;
        let own = slots.iter().find(|s| s.key == *key)?;
        let bottom = slots
            .iter()
            .filter(|s| s.parent.as_deref() == Some(key.as_str()))
            .map(|s| s.frame.max_y())
            .fold(own.frame.max_y(), f64::max);
        Some(bottom + self.rows.1)
    }

    /// Moves the card's top to `top` with the pointer at `x`: the drop it holds then.
    fn moved(&mut self, top: f64, x: f64) -> Option<&Target> {
        if top != self.top {
            self.up = top < self.top;
        }
        self.top = top;
        let (height, spacing) = self.rows;
        let gap = self.current.as_ref().and_then(|target| self.gap(target));
        let reversing = self.changed_up.is_some_and(|was| was != self.up);
        let asked = self.geometry.edge_y(
            top,
            top + height,
            x,
            self.up,
            gap,
            height + spacing,
            self.current.as_ref(),
            reversing,
        );
        if let Some(y) = asked {
            let target = self.geometry.hit(x, y).and_then(|hit| hit.target);
            if target != self.current {
                self.changed_up = Some(self.up);
            }
            self.current = target;
        }
        self.current.as_ref()
    }

    /// Moves the card's top to `top` with the pointer at `x`: the place it holds then.
    fn to(&mut self, top: f64, x: f64) -> &'static str {
        place(self.moved(top, x))
    }

    /// Drags to `top` a point at a time with the pointer at `x`: the drop held after each point.
    fn walk(&mut self, top: f64, x: f64) -> Vec<Option<Target>> {
        let mut drops = Vec::new();
        while self.top != top {
            let next = if top > self.top { self.top + 1.0 } else { self.top - 1.0 };
            drops.push(self.moved(next, x).cloned());
        }
        drops
    }

    /// Drags to `top` a point at a time with the pointer at `x`: the place held after each point.
    fn sweep(&mut self, top: f64, x: f64) -> Vec<&'static str> {
        self.walk(top, x).iter().map(|drop| place(drop.as_ref())).collect()
    }
}

/// A drop in `end_rows`, by the place it means: `last` in the group, `after` the group (which is also
/// "before w"), or another place.
fn place(target: Option<&Target>) -> &'static str {
    match target {
        Some(target) if *target == after("m2", Some("g")) => "last",
        Some(target) if *target == after("g", None) || *target == before("w", None) => "after",
        _ => "else",
    }
}

/// As `place`, with the place before the group's last member named too (which is also "after m1").
fn end_place(target: Option<&Target>) -> &'static str {
    match target {
        Some(target) if *target == before("m2", Some("g")) || *target == after("m1", Some("g")) => {
            "before last"
        }
        other => place(other),
    }
}

/// `places` as runs: each place and for how many points it was held.
fn runs(places: &[&'static str]) -> Vec<(&'static str, usize)> {
    let mut runs: Vec<(&'static str, usize)> = Vec::new();
    for place in places {
        match runs.last_mut() {
            Some((last, count)) if last == place => *count += 1,
            _ => runs.push((place, 1)),
        }
    }
    runs
}

/// How long `place` was held in `runs`; it must have been held in one stretch.
fn held(runs: &[(&'static str, usize)], place: &str) -> usize {
    let stretches: Vec<usize> =
        runs.iter().filter(|(name, _)| *name == place).map(|(_, count)| *count).collect();
    assert!(stretches.len() <= 1, "{place} came back: {runs:?}");
    stretches.first().copied().unwrap_or(0)
}

/// The places of `runs` in the order they were held, without the ones `place` does not name.
fn order(runs: &[(&'static str, usize)]) -> Vec<&'static str> {
    runs.iter().map(|(name, _)| *name).filter(|name| *name != "else").collect()
}

/// The user, 2026-12-08: "the boundary between the end of a group and the row after it can be split into half
/// so that the upper part assumes placement in the group while the bottom half assumes placement outside the
/// group after it". The card walks across a group's end a point at a time, down and then up, on the app's
/// Default rows and its Comfortable ones. It reads exactly three places in order, none skipped and none coming
/// back: before the last member, last in the group, after the group. Each of the two at the boundary is held
/// for at least half a row, and the numbers are written out so that a change to where a row gives way cannot
/// shrink a band unseen.
///
/// Before: coming up, "last in the group" began with the card's top over the last member itself and a card
/// resting in the gap was after the group; coming down, "after the group" began a full row past the last
/// member, with the card's centre past the whole gap.
#[test]
fn a_one_point_walk_across_a_groups_end_reads_three_places_in_order_both_ways() {
    // Rows, then the points "last" and "after" are held coming down, then "after" and "last" coming up.
    for (rows, down, up) in
        [(DEFAULT_ROWS, (23, 24), (15, 17)), (COMFORTABLE_ROWS, (24, 26), (16, 18))]
    {
        let (height, spacing) = rows;
        let pitch = height + spacing;
        let geometry = listed(&sized(&end_rows(true), rows));
        // The gap under the last member, where a card that is last in the group or after it rests.
        let rest = 4.0 * pitch;
        let named = |drops: &[Option<Target>]| {
            let places: Vec<&'static str> =
                drops.iter().map(|drop| end_place(drop.as_ref())).collect();
            runs(&places)
        };

        // Down, from over the group's header to under the row that follows the group.
        let mut drag = Drag::sized(&geometry, pitch, rows);
        let before_rest = named(&drag.walk(rest, 100.0));
        assert_eq!(drag.to(rest, 100.0), "last", "{rows:?}: resting in the gap, coming down");
        let path = [before_rest, named(&drag.walk(6.0 * pitch, 100.0))].concat();
        let path =
            runs(&path.iter().flat_map(|(name, count)| vec![*name; *count]).collect::<Vec<_>>());
        assert_eq!(order(&path), ["before last", "last", "after"], "{rows:?} down: {path:?}");
        assert_eq!((held(&path, "last"), held(&path, "after")), down, "{rows:?} down: {path:?}");
        assert!(held(&path, "before last") > 0, "{rows:?} down: {path:?}");
        assert!(down.0 as f64 >= height / 2.0 && down.1 as f64 >= height / 2.0);

        // Up, from under the list to over the group's header.
        let mut drag = Drag::sized(&geometry, 7.0 * pitch, rows);
        let before_rest = named(&drag.walk(rest, 100.0));
        assert_eq!(drag.to(rest, 100.0), "after", "{rows:?}: resting in the gap, coming up");
        assert_eq!(drag.to(rest - 1.0, 100.0), "last", "{rows:?}: a point over rest, coming up");
        let path = [before_rest, vec![("last", 1)], named(&drag.walk(pitch, 100.0))].concat();
        let path =
            runs(&path.iter().flat_map(|(name, count)| vec![*name; *count]).collect::<Vec<_>>());
        assert_eq!(order(&path), ["after", "last", "before last"], "{rows:?} up: {path:?}");
        assert_eq!((held(&path, "after"), held(&path, "last")), up, "{rows:?} up: {path:?}");
        assert!(held(&path, "before last") > 0, "{rows:?} up: {path:?}");
        assert!(up.0 as f64 >= height / 2.0 && up.1 as f64 >= height / 2.0);
    }
}

/// Between the two lines a card keeps the place it came with, so a hand that stops there, or turns there,
/// flips nothing: a card that is last in the group stays so down to a quarter of a row past resting in the gap,
/// and a card that is after the group stays so up to resting in the gap.
#[test]
fn between_the_two_lines_at_a_groups_end_a_card_keeps_the_place_it_came_with() {
    for rows in [DEFAULT_ROWS, COMFORTABLE_ROWS] {
        let (height, spacing) = rows;
        let pitch = height + spacing;
        let geometry = listed(&sized(&end_rows(true), rows));
        let rest = 4.0 * pitch;
        // In, coming down: to 7 points past rest, back to the last member's middle, and down again.
        let mut drag = Drag::sized(&geometry, pitch, rows);
        drag.walk(rest - 5.0, 100.0);
        for top in [rest + 7.0, rest - spacing - height / 2.0, rest + 7.0, rest] {
            let places = drag.sweep(top, 100.0);
            assert!(places.iter().all(|place| *place == "last"), "{rows:?} to {top}: {places:?}");
        }
        // A point further it is after the group, and stays so back up to rest and down to the next row.
        assert_eq!(drag.to(rest + 8.0, 100.0), "after", "{rows:?}");
        for top in [rest, rest + pitch - 1.0, rest] {
            let places = drag.sweep(top, 100.0);
            assert!(places.iter().all(|place| *place == "after"), "{rows:?} to {top}: {places:?}");
        }
        // A point over rest it is last in the group again.
        assert_eq!(drag.to(rest - 1.0, 100.0), "last", "{rows:?}");
    }
}

/// The same boundary on the rows the tests below use (20 tall, 4 apart): coming down "last in the group" and
/// "after the group" are held 17 points each, coming up 10 and 14.
#[test]
fn a_groups_end_keeps_half_a_row_for_each_of_its_two_places() {
    let geometry = end_geometry(true);
    let mut drag = Drag::new(&geometry, 20.0);
    let path = runs(&drag.sweep(140.0, 100.0));
    assert_eq!(order(&path), ["last", "after"], "{path:?}");
    assert_eq!((held(&path, "last"), held(&path, "after")), (17, 17), "{path:?}");
    let mut drag = Drag::new(&geometry, 150.0);
    let path = runs(&drag.sweep(30.0, 100.0));
    assert_eq!(order(&path), ["after", "last"], "{path:?}");
    assert_eq!((held(&path, "after"), held(&path, "last")), (10, 14), "{path:?}");
}

/// What follows the group is another group's header, open or folded. Coming down: last in the first group,
/// then between the two, then into the second (its header's middle band, as on every header). Coming up the
/// mirror. There the header stays lit while the card's centre is on its middle half (the header's own file),
/// 15 points more of the way up than the card's top is on it, and the ten points left before the first group's
/// last row gives way are shared: between the two, then last in the first group.
#[test]
fn a_group_right_after_a_group_reads_last_in_the_first_then_between_them_then_into_the_second() {
    for folded in [false, true] {
        let mut rows = end_rows(false);
        rows.push(("k", SlotKind::Group, None));
        if !folded {
            rows.push(("n1", SlotKind::Row, Some("k")));
        }
        rows.push(("z", SlotKind::Row, None));
        let mut slots = sized(&rows, DEFAULT_ROWS);
        for slot in slots.iter_mut().filter(|slot| slot.key == "k") {
            slot.collapsed = folded;
        }
        let geometry = listed(&slots);
        let pitch = DEFAULT_ROWS.0 + DEFAULT_ROWS.1;
        let named = |drops: &[Option<Target>]| {
            let places: Vec<&'static str> = drops
                .iter()
                .map(|drop| match drop {
                    Some(drop) if *drop == after("m2", Some("g")) => "last",
                    Some(drop) if *drop == after("g", None) || *drop == before("k", None) => {
                        "between"
                    }
                    Some(drop) if *drop == into("k") => "into",
                    _ => "else",
                })
                .collect();
            runs(&places)
        };
        let mut drag = Drag::sized(&geometry, pitch, DEFAULT_ROWS);
        let down = named(&drag.walk(5.0 * pitch, 100.0));
        assert_eq!(order(&down), ["last", "between", "into"], "folded {folded} down: {down:?}");
        assert_eq!(
            (held(&down, "last"), held(&down, "between")),
            (23, 17),
            "folded {folded} down: {down:?}"
        );
        let mut drag = Drag::sized(&geometry, 9.0 * pitch, DEFAULT_ROWS);
        let up = named(&drag.walk(pitch, 100.0));
        assert_eq!(order(&up), ["into", "between", "last"], "folded {folded} up: {up:?}");
        assert_eq!(
            (held(&up, "into"), held(&up, "between"), held(&up, "last")),
            (30, 5, 5),
            "folded {folded} up: {up:?}"
        );
    }
}

/// A group that ends the list: the same two places. Coming down, everything past the line is after the group;
/// coming up from under the list, a card is after the group until its top is over the gap's top edge.
#[test]
fn a_group_that_ends_the_list_keeps_both_places() {
    let geometry = listed(&sized(&end_rows(false), DEFAULT_ROWS));
    let pitch = DEFAULT_ROWS.0 + DEFAULT_ROWS.1;
    let named = |drops: &[Option<Target>]| {
        let places: Vec<&'static str> = drops.iter().map(|drop| end_place(drop.as_ref())).collect();
        runs(&places)
    };
    let mut drag = Drag::sized(&geometry, pitch, DEFAULT_ROWS);
    let down = named(&drag.walk(10.0 * pitch, 100.0));
    assert_eq!(order(&down), ["before last", "last", "after"], "{down:?}");
    assert_eq!(held(&down, "last"), 23, "{down:?}");
    assert_eq!(down.last().map(|(name, _)| *name), Some("after"), "{down:?}");
    assert!(held(&down, "after") >= 150, "{down:?}");
    let mut drag = Drag::sized(&geometry, 10.0 * pitch, DEFAULT_ROWS);
    let up = named(&drag.walk(pitch, 100.0));
    assert_eq!(order(&up), ["after", "last", "before last"], "{up:?}");
    assert_eq!(held(&up, "last"), 17, "{up:?}");
    assert!(held(&up, "after") >= 150, "{up:?}");
}

/// A group that ends a section, with some space and then the next section's heading under it: the same two
/// places coming down.
#[test]
fn a_group_that_ends_a_section_keeps_both_places() {
    let (height, spacing) = DEFAULT_ROWS;
    let pitch = height + spacing;
    let mut slots = sized(&end_rows(false), DEFAULT_ROWS);
    // Half a row of space, then the next section's heading and its one row.
    let heading = 4.0 * pitch + height / 2.0;
    slots.push(Slot {
        section: "t".to_owned(),
        ..slot("t", SlotKind::Section, None, heading, height)
    });
    slots.push(Slot {
        section: "t".to_owned(),
        ..slot("v", SlotKind::Row, None, heading + pitch, height)
    });
    let geometry = listed(&slots);
    let named = |drops: &[Option<Target>]| {
        let places: Vec<&'static str> = drops.iter().map(|drop| end_place(drop.as_ref())).collect();
        runs(&places)
    };
    let mut drag = Drag::sized(&geometry, pitch, DEFAULT_ROWS);
    let down = named(&drag.walk(4.0 * pitch + 20.0, 100.0));
    assert_eq!(order(&down), ["before last", "last", "after"], "{down:?}");
    assert_eq!(held(&down, "last"), 23, "{down:?}");
    assert!(held(&down, "after") >= 12, "{down:?}");
}

/// An open empty group draws a row under its header: on it the drop is in the group, under it after the group.
/// A folded group's header takes the drop on its middle band, and its lower quarter is after the group.
#[test]
fn an_open_empty_group_and_a_folded_one_keep_their_places() {
    let slots = vec![
        slot("w", SlotKind::Row, None, 0.0, 30.0),
        slot("g", SlotKind::Group, None, 32.0, 30.0),
        Slot {
            item: Some("g".to_owned()),
            ..slot("empty:g", SlotKind::EmptyGroup, Some("g"), 64.0, 30.0)
        },
        slot("z", SlotKind::Row, None, 96.0, 30.0),
    ];
    let geometry = listed(&slots);
    for y in [64.0, 79.0, 93.0] {
        assert_eq!(target_at(&geometry, y), Some(into("g")), "y {y}");
    }
    assert_eq!(target_at(&geometry, 94.0), Some(after("g", None)));
    assert_eq!(target_at(&geometry, 96.0), Some(before("z", None)));

    let mut header = slot("g", SlotKind::Group, None, 32.0, 30.0);
    header.collapsed = true;
    let folded = vec![
        slot("w", SlotKind::Row, None, 0.0, 30.0),
        header,
        slot("z", SlotKind::Row, None, 64.0, 30.0),
    ];
    let geometry = listed(&folded);
    assert_eq!(target_at(&geometry, 35.0), Some(before("g", None)));
    assert_eq!(target_at(&geometry, 47.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 58.0), Some(after("g", None)));
    assert_eq!(target_at(&geometry, 63.0), Some(after("g", None)));
    assert_eq!(target_at(&geometry, 64.0), Some(before("z", None)));
}

/// A card of two rows: the lines scale with the gap it opens, so both places keep more than half a row.
#[test]
fn a_card_of_two_rows_keeps_both_places_at_a_groups_end() {
    let (height, spacing) = DEFAULT_ROWS;
    let pitch = height + spacing;
    let geometry = listed(&sized(&end_rows(true), DEFAULT_ROWS));
    let last = after("m2", Some("g"));
    let out = before("w", None);
    let (rest, card, gap) = (4.0 * pitch, 2.0 * height + spacing, 2.0 * pitch);
    let ask = |top: f64, up: bool, current: &Target| {
        let y = geometry.edge_y(top, top + card, 100.0, up, Some(rest), gap, Some(current), false);
        y.and_then(|y| target_at(&geometry, y)).map(|drop| place(Some(&drop)))
    };
    // Coming down, last in the group until the card's centre is 0.7 of its gap down: 13 points past rest.
    assert_eq!(ask(rest, false, &last), Some("last"));
    assert_eq!(ask(rest + 13.0, false, &last), Some("last"));
    assert_eq!(ask(rest + 14.0, false, &last), Some("after"));
    // Coming up, after the group until its top is over the gap's top edge.
    assert_eq!(ask(rest + 14.0, true, &out), Some("after"));
    assert_eq!(ask(rest, true, &out), Some("after"));
    assert_eq!(ask(rest - 1.0, true, &out), Some("last"));
    assert_eq!(ask(rest - spacing - height / 2.0, true, &last), Some("last"));
}

/// Where nothing takes the drop after the group, the gap under its last member means one place, and that place
/// keeps the whole gap: a card that is last in the group stays so until its centre is past the gap.
#[test]
fn where_nothing_takes_the_drop_after_the_group_its_last_place_keeps_the_whole_gap() {
    let (height, spacing) = DEFAULT_ROWS;
    let pitch = height + spacing;
    let slots = sized(&end_rows(true), DEFAULT_ROWS);
    let mut table = HashMap::new();
    for key in ["a", "m1", "m2", "z"] {
        table.insert(key.to_owned(), acc(true, false, true, None));
    }
    // The group takes the rows into it and nothing beside it; the row under it takes nothing before it.
    table.insert("g".to_owned(), acc(false, true, false, None));
    table.insert("w".to_owned(), acc(false, false, true, None));
    let mut geometry = Geometry::new(&slots, table);
    geometry.outline = Some(flat_outline());
    let last = after("m2", Some("g"));
    let rest = 4.0 * pitch;
    let ask = |top: f64| {
        let y =
            geometry.edge_y(top, top + height, 100.0, false, Some(rest), pitch, Some(&last), false);
        y.and_then(|y| target_at(&geometry, y))
    };
    for top in [rest, rest + 8.0, rest + 16.0] {
        assert_eq!(ask(top), Some(last.clone()), "top {top}");
    }
}

/// A card resting in the gap it opened under the last member, coming down, is in the group, with room either
/// way.
#[test]
fn a_card_resting_in_the_gap_under_the_last_member_is_in_the_group() {
    let geometry = end_geometry(true);
    let mut drag = Drag::new(&geometry, 20.0);
    drag.sweep(86.0, 100.0);
    assert_eq!(drag.to(86.0, 100.0), "last");
    // The gap is 96 to 120: the card exactly in it, then a quarter of a row lower, then as far higher as the
    // last member's middle.
    for top in [96.0, 102.0, 87.0, 82.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "last"), "to {top}: {:?}", runs(&places));
    }
}

/// Between the two lines a turn flips nothing: a card that left by its centre passing the line comes back in
/// only when its top is over the gap's top edge again, and a card that is in stays in.
#[test]
fn a_turn_at_a_groups_end_flips_nothing() {
    let geometry = end_geometry(true);
    let mut drag = Drag::new(&geometry, 20.0);
    drag.sweep(112.0, 100.0);
    assert_eq!(drag.to(112.0, 100.0), "after");
    for top in [96.0, 112.0, 96.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "after"), "to {top}: {:?}", runs(&places));
    }
    assert_eq!(drag.to(95.0, 100.0), "last");
    // Up to the last member's middle (82): over it the row rule moves the member.
    for top in [102.0, 82.0, 102.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "last"), "to {top}: {:?}", runs(&places));
    }
}

/// The midpoint rule (2026-10-20) is every row's: going up, a row gives way once the card's top is over its
/// middle. At a group's end "last in the group" was held until the card's centre was there, so the last member
/// moved after a row and the spacing of travel, twice any other row's, and in a group of two "first in the
/// group" was a band of a few points (the app's `aMemberMovesUpInsideItsGroup`: the last member's top a point
/// over the middle of the member above goes before that member).
#[test]
fn going_up_a_groups_last_member_gives_way_where_every_row_does() {
    let geometry = end_geometry(true);
    let first = Some(before("m2", Some("g")));
    // How many points up from rest a card that holds `place` keeps it.
    let travel = |place: Target| {
        let mut drag = Drag::held(&geometry, place.clone());
        let mut points = 0;
        while drag.current.as_ref() == Some(&place) {
            points += 1;
            drag.to(drag.top - 1.0, 100.0);
        }
        (points, drag.current)
    };
    // The group's own last member (the base has it out; its place is after `m2`): half a row and the spacing,
    // as for the list's last row going over the row above it.
    let (own, then) = travel(after("m2", Some("g")));
    assert_eq!((own as f64, then), (S + H / 2.0 + 1.0, first.clone()));
    let (plain, _) = travel(after("z", None));
    assert_eq!(own, plain);
    // A row that comes up into the end: after the group, last in it, then before the last member.
    let mut drag = Drag::new(&geometry, 150.0);
    let path = runs(&drag.sweep(81.0, 100.0));
    assert_eq!(order(&path), ["after", "last"], "{path:?}");
    assert_eq!((held(&path, "after"), held(&path, "last")), (10, 14), "{path:?}");
    assert_eq!(drag.current, first, "{path:?}");
    // A member taken down to the end (lifted from before `m2`) and turned back: it stays the last until its
    // top is over the member's middle by the turning-back margin (4 of the row's 20 points), then goes
    // before it.
    let mut drag = Drag::held(&geometry, before("m2", Some("g")));
    drag.sweep(96.0, 100.0);
    assert_eq!(drag.to(96.0, 100.0), "last");
    let back = runs(&drag.sweep(78.0, 100.0));
    assert_eq!(back, [("last", 18)], "{back:?}");
    drag.to(77.0, 100.0);
    assert_eq!(drag.current, first);
    // A group of two with its last member lifted: `a`, `g` (24 to 44), `m1` (48 to 68), `w`, `z`. The card
    // rests at 72. "First in the group" holds from its top a point over `m1`'s middle (57) to the header's
    // lower quarter (40): half the member, the spacing and that quarter, 18 points. Held until the card's
    // centre was over the middle, it was the 8 points from 47. At 39 the header's middle band takes the drop
    // into the group.
    let pair = listed(&spaced(&[
        ("a", SlotKind::Row, None),
        ("g", SlotKind::Group, None),
        ("m1", SlotKind::Row, Some("g")),
        ("w", SlotKind::Row, None),
        ("z", SlotKind::Row, None),
    ]));
    let (last, first) = (after("m1", Some("g")), before("m1", Some("g")));
    let mut drag = Drag::held(&pair, last.clone());
    assert_eq!(drag.top, 72.0);
    for top in (58..72).rev() {
        drag.to(f64::from(top), 100.0);
        assert_eq!(drag.current.as_ref(), Some(&last), "top {top}");
    }
    for top in (40..58).rev() {
        drag.to(f64::from(top), 100.0);
        assert_eq!(drag.current.as_ref(), Some(&first), "top {top}");
    }
    drag.to(39.0, 100.0);
    assert_eq!(drag.current, Some(into("g")));
}

/// A fast drag skips the half row where the row rule says "last in the group": the first place it is asked at
/// is the group's bottom edge or the next row's upper half. The card's place decides, not which events came:
/// coming down with its centre over the line across the gap the drop would open, it is in the group, and past
/// that line after it.
#[test]
fn a_card_that_lands_on_a_groups_end_in_one_move_reads_the_place_the_walk_reads() {
    let geometry = end_geometry(true);
    for (top, want) in
        [(97.0, "last"), (100.0, "last"), (102.0, "last"), (103.0, "after"), (112.0, "after")]
    {
        let mut drag = Drag::new(&geometry, 20.0);
        drag.sweep(70.0, 100.0);
        assert_eq!(drag.to(top, 100.0), want, "down to {top}");
    }
    // Coming up in one move from under the list: after the group once the row under it has given way, with the
    // card's top in the gap or under it; last in the group with its top over the gap's top edge.
    for (top, want) in [(105.0, "after"), (96.0, "after"), (95.0, "last"), (84.0, "last")] {
        let mut drag = Drag::new(&geometry, 170.0);
        drag.sweep(160.0, 100.0);
        assert_eq!(drag.to(top, 100.0), want, "up to {top}");
    }
}

/// `end_geometry` as the base of a drag whose rows were lifted from under `m2` (the gap at 96, where the card
/// rests), with the drop that puts them back as the app names it: `home`.
fn home_geometry(home: &Target) -> Geometry {
    let mut geometry = end_geometry(true);
    geometry.home = Some(home.clone());
    geometry
}

/// The row right under an open group is pressed and moved up: the gesture that puts the next row into the group
/// above it. It stays after the group for 7 points of travel (the spacing and a sixth of the last member:
/// past the 6 a press must travel before it is a drag, so the drag's first reading is its own place), then it is
/// the group's last for half a row: the last member gives way that sixth later for it. On the app's Default
/// rows and its Comfortable ones.
///
/// Before, it joined with a quarter of the last member under the card and the member gave way at its middle
/// as for every card, which left "last in the group" a quarter of a row.
#[test]
fn the_row_under_a_group_joins_it_after_a_presss_travel_and_is_its_last_for_half_a_row() {
    for (rows, held_after, held_last) in [(DEFAULT_ROWS, 7, 15), (COMFORTABLE_ROWS, 7, 16)] {
        let (height, spacing) = rows;
        let pitch = height + spacing;
        for home in [after("g", None), before("w", None)] {
            let mut geometry = listed(&sized(&end_rows(true), rows));
            geometry.home = Some(home.clone());
            let mut drag = Drag::held_sized(&geometry, home, rows);
            assert_eq!(drag.top, 4.0 * pitch);
            let places: Vec<&'static str> =
                drag.walk(3.0 * pitch, 100.0).iter().map(|drop| end_place(drop.as_ref())).collect();
            let path = runs(&places);
            assert_eq!(order(&path), ["after", "last", "before last"], "{rows:?}: {path:?}");
            assert_eq!(
                (held(&path, "after"), held(&path, "last")),
                (held_after, held_last),
                "{rows:?}: {path:?}"
            );
            assert!(held_last as f64 >= height / 2.0);
        }
    }
}

/// The same on the rows the tests below use (20 tall, 4 apart): after the group for 7 points, last in it for 10.
#[test]
fn a_row_under_a_group_joins_it_with_a_sixth_of_the_last_member_under_the_card() {
    for home in [after("g", None), before("w", None)] {
        let geometry = home_geometry(&home);
        let mut drag = Drag::held(&geometry, home);
        let path = runs(&drag.sweep(89.0, 100.0));
        assert_eq!(path, [("after", 7)], "up to a sixth of the member");
        assert_eq!(drag.to(88.0, 100.0), "last");
        // From there to a sixth over the member's middle (82), where the member gives way for this card.
        let path = runs(&drag.sweep(79.0, 100.0));
        assert_eq!(path, [("last", 9)]);
        drag.to(78.0, 100.0);
        assert_eq!(drag.current, Some(before("m2", Some("g"))));
    }
}

/// Driven in a running copy on 2026-12-08: the row under a group, dragged up into the group and brought back to
/// where it was pressed, still read "last in the group", and a release there made it a member. A card clear of
/// the last member again is after the group, its own place; so is one that went far up the list and came back.
#[test]
fn a_row_under_a_group_brought_back_to_its_place_is_after_the_group_again() {
    for home in [after("g", None), before("w", None)] {
        for turn in [75.0, 30.0] {
            let geometry = home_geometry(&home);
            let mut drag = Drag::held(&geometry, home.clone());
            drag.sweep(turn, 100.0);
            let back = runs(&drag.sweep(96.0, 100.0));
            assert_eq!(order(&back), ["last", "after"], "turn at {turn}: {back:?}");
            // Clear of the member (its bottom edge is 92): 92 to 96.
            assert_eq!(back.last(), Some(&("after", 5)), "turn at {turn}: {back:?}");
            assert_eq!(drag.to(96.0, 100.0), "after", "turn at {turn}");
        }
    }
}

/// A turn between the two thresholds flips nothing there either: in from 88 up, out from 92 down.
#[test]
fn a_turn_between_joining_and_leaving_flips_nothing_for_a_row_from_under_the_group() {
    let home = after("g", None);
    let geometry = home_geometry(&home);
    let mut drag = Drag::held(&geometry, home);
    for top in [89.0, 96.0, 89.0, 91.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "after"), "to {top}: {:?}", runs(&places));
    }
    drag.sweep(89.0, 100.0);
    assert_eq!(drag.to(88.0, 100.0), "last");
    for top in [91.0, 88.0, 91.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "last"), "to {top}: {:?}", runs(&places));
    }
    assert_eq!(drag.to(92.0, 100.0), "after");
}

/// The mirror: a group's own last member, dragged down until it is after the group (its centre past the gap,
/// 14 points) and brought back, is the last member again once the card is back in the gap it left (96 to 120).
/// It stayed "after the group" at the point it was pressed at, until its top was over the member above.
#[test]
fn a_groups_last_member_brought_back_to_its_place_is_the_last_member_again() {
    let home = after("m2", Some("g"));
    for turn in [112.0, 150.0] {
        let geometry = home_geometry(&home);
        let mut drag = Drag::held(&geometry, home.clone());
        let out = runs(&drag.sweep(turn, 100.0));
        assert_eq!(out.first(), Some(&("last", 13)), "turn at {turn}: {out:?}");
        assert!(held(&out, "after") >= 2, "turn at {turn}: {out:?}");
        let back = runs(&drag.sweep(96.0, 100.0));
        // Back in its gap: the card's bottom at the gap's (120), its top at 100.
        assert_eq!(back.last(), Some(&("last", 5)), "turn at {turn}: {back:?}");
        assert!(held(&back, "after") >= 1, "turn at {turn}: {back:?}");
        assert_eq!(drag.to(96.0, 100.0), "last", "turn at {turn}");
    }
}

/// Which events came does not decide: a card that lands over its rows' own place in one move reads that place,
/// from above and from below.
#[test]
fn a_card_that_lands_on_its_own_place_in_one_move_reads_that_place() {
    for (home, want) in [(after("g", None), "after"), (after("m2", Some("g")), "last")] {
        for from in [40.0, 150.0] {
            for top in [93.0, 96.0, 99.0] {
                let geometry = home_geometry(&home);
                let mut drag = Drag::held(&geometry, home.clone());
                drag.sweep(from, 100.0);
                assert_eq!(drag.to(top, 100.0), want, "from {from} to {top}");
            }
        }
    }
}

/// A drag whose rows came from elsewhere reads the end by the two lines, whatever place the app named for it:
/// the place named is this drag's alone.
#[test]
fn a_card_from_elsewhere_reads_a_groups_end_by_the_two_lines() {
    for home in [None, Some(after("a", None)), Some(before("z", None))] {
        let mut geometry = end_geometry(true);
        geometry.home = home;
        let mut drag = Drag::new(&geometry, 20.0);
        let down = runs(&drag.sweep(140.0, 100.0));
        assert_eq!((held(&down, "last"), held(&down, "after")), (17, 17), "{down:?}");
        let mut drag = Drag::new(&geometry, 150.0);
        let up = runs(&drag.sweep(30.0, 100.0));
        assert_eq!((held(&up, "after"), held(&up, "last")), (10, 14), "{up:?}");
    }
}

/// The place travels in the request, beside the outline: the same question, with it and without it.
#[test]
fn the_request_names_the_place_the_rows_came_from() {
    let ask = |home: Option<Target>| {
        let geometry = end_geometry(true);
        let request = Request {
            slots: geometry.lines.iter().flatten().cloned().collect(),
            acceptance: HashMap::new(),
            outline: geometry.outline,
            home,
            queries: vec![Query::EdgeY {
                top: 91.0,
                bottom: 111.0,
                x: 100.0,
                moving_up: true,
                gap_y: Some(96.0),
                gap_height: 24.0,
                current: Some(after("g", None)),
                reversing: false,
            }],
        };
        let sent = serde_json::to_string(&request).expect("request");
        let read: Request = serde_json::from_str(&sent).expect("the request reads back");
        respond(&read).answers
    };
    // Its top a point over the last member: in the group for a card from elsewhere (asked on the member),
    // still after the group for the row that was lifted from under it (asked at the member's bottom edge).
    assert_eq!(ask(None), [Answer::EdgeY { edge_y: Some(91.0) }]);
    assert_eq!(ask(Some(after("g", None))), [Answer::EdgeY { edge_y: Some(92.0) }]);
}

/// A request that still carries the retired start x reads: the field is skipped.
#[test]
fn an_outline_with_the_retired_start_x_still_reads() {
    let sent = r#"{"indent":{"step":16.0},"leading":0.0,"width":300.0,"grab_x":120.0}"#;
    let outline: Outline = serde_json::from_str(sent).expect("the outline reads");
    assert_eq!(outline.width, 300.0);
}

/// A row of the list over a pinned group: it may join the group and never rests beside it, so the header's top
/// and bottom quarters, which mean "before" and "after" the group, were a band where no drop was shown.
#[test]
fn a_header_that_refuses_its_sides_takes_the_drop_into_its_group() {
    let mut table = HashMap::new();
    table.insert("g".to_owned(), acc(false, true, false, None));
    for row in ["w1", "m1", "w2"] {
        table.insert(row.to_owned(), acc(true, false, true, None));
    }
    let open = vec![
        slot("w1", SlotKind::Row, None, 0.0, 20.0),
        slot("g", SlotKind::Group, None, 20.0, 20.0),
        slot("m1", SlotKind::Row, Some("g"), 40.0, 20.0),
        slot("w2", SlotKind::Row, None, 60.0, 20.0),
    ];
    let geometry = Geometry::new(&open, table.clone());
    assert_eq!(target_at(&geometry, 22.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 30.0), Some(into("g")));
    // An open header's bottom quarter is its first member's place, as for any group.
    assert_eq!(target_at(&geometry, 38.0), Some(before("m1", Some("g"))));

    let mut header = slot("g", SlotKind::Group, None, 20.0, 20.0);
    header.collapsed = true;
    let folded = vec![
        slot("w1", SlotKind::Row, None, 0.0, 20.0),
        header,
        slot("w2", SlotKind::Row, None, 40.0, 20.0),
    ];
    let geometry = Geometry::new(&folded, table.clone());
    for y in [22.0, 30.0, 38.0] {
        assert_eq!(target_at(&geometry, y), Some(into("g")), "y {y}");
    }

    // A header that takes nothing stays refused, with its reason.
    table.insert("g".to_owned(), acc(false, false, false, Some("cross_machine")));
    let geometry = Geometry::new(&folded, table);
    let hit = geometry.hit(100.0, 22.0).expect("hit");
    assert_eq!(hit.target, None);
    assert_eq!(hit.refusal.as_deref(), Some("cross_machine"));
}

const VECTORS: &str = include_str!("../../../../schemas/sidebar-drag-geometry/vectors.json");

#[test]
fn geometry_vectors_match_the_swift_transliteration() {
    let doc: serde_json::Value = serde_json::from_str(VECTORS).expect("vectors");
    let cases = doc["geometry"].as_array().expect("geometry cases");
    assert!(cases.len() >= 50);
    for (index, case) in cases.iter().enumerate() {
        let request: Request = serde_json::from_value(case.clone()).expect("request");
        let reply = serde_json::to_value(respond(&request)).expect("reply");
        let expected = &case["answers"];
        let answers = reply["answers"].as_array().expect("answers");
        for (q, (got, want)) in
            answers.iter().zip(expected.as_array().expect("expected")).enumerate()
        {
            assert!(
                same(got, want),
                "case {index} query {q}: {:?}\ngot {got}\nwant {want}",
                case["queries"][q]
            );
        }
        assert_eq!(answers.len(), expected.as_array().map_or(0, Vec::len));
    }
}

#[test]
fn indent_vectors_match_the_swift_transliteration() {
    let doc: serde_json::Value = serde_json::from_str(VECTORS).expect("vectors");
    for (index, case) in doc["indent"].as_array().expect("indent cases").iter().enumerate() {
        let indent: Indent = serde_json::from_value(case["indent"].clone()).expect("indent");
        let width = case["width"].as_f64().expect("width");
        let level = case["level"].as_i64().expect("level");
        let (low, high) =
            (case["low"].as_i64().expect("low"), case["high"].as_i64().expect("high"));
        let x = case["x"].as_f64().expect("x");
        assert_eq!(
            indent.visual_cap(width),
            case["visual_cap"].as_i64().expect("cap"),
            "case {index}"
        );
        assert_eq!(
            indent.offset(level, width),
            case["offset"].as_f64().expect("offset"),
            "case {index}"
        );
        assert_eq!(
            indent.level_at_x(x, width, low, high),
            case["level_at_x"].as_i64().expect("lx"),
            "case {index}"
        );
    }
}

/// JSON equality that reads every number as f64 (Python writes 20.0 where serde may write 20).
fn same(a: &serde_json::Value, b: &serde_json::Value) -> bool {
    use serde_json::Value;
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64(),
        (Value::Array(x), Value::Array(y)) => {
            x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same(p, q))
        }
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w)))
        }
        _ => a == b,
    }
}
