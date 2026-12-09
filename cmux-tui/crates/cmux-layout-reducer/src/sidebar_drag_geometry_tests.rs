//! Ports of the app's SidebarDragGeometry tests (GroupDrop, EdgeReorder,
//! GroupHeaderTarget, NestedGroupAlignment) plus the transliterated vectors.

use super::*;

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
    Acceptance { before, into, after, clamped: false, refusal: refusal.map(str::to_owned) }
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
    geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0, grab_x: None });
    // Bottom half of m, at m's own level: stays after m.
    assert_eq!(geometry.hit(40.0, 55.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    // Left of h's level: after h, in g.
    assert_eq!(geometry.hit(17.0, 55.0).and_then(|h| h.target), Some(after("h", Some("g"))));
    // At the edge: after g, top level.
    assert_eq!(geometry.hit(0.0, 55.0).and_then(|h| h.target), Some(after("g", None)));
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
    Outline { indent, leading: 0.0, width: 300.0, grab_x: None }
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
    // (80) and past it, until its centre passes the gap's bottom.
    for top in [71.0, 75.0, 79.5, 80.0, 85.0, 89.5] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 80.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // The card's centre passes the gap's bottom (100): after the group, the list's last position.
    assert_eq!(
        edge_target(&geometry, 90.0, 20.0, false, 80.0, Some(&last), false),
        Some(out.clone())
    );
    // A card that is out stays out while its top is under m2's bottom edge, moving either way.
    assert_eq!(
        edge_target(&geometry, 81.0, 20.0, false, 80.0, Some(&out), false),
        Some(out.clone())
    );
    assert_eq!(
        edge_target(&geometry, 85.0, 20.0, true, 80.0, Some(&out), false),
        Some(out.clone())
    );
    // Its top edge over m2 again: back into the group, moving either way.
    assert_eq!(
        edge_target(&geometry, 79.0, 20.0, true, 80.0, Some(&out), false),
        Some(last.clone())
    );
    assert_eq!(edge_target(&geometry, 71.0, 20.0, false, 80.0, Some(&out), false), Some(last));
}

#[test]
fn a_card_leaves_a_groups_last_place_by_its_centre_passing_the_gap() {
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
    for top in [25.0, 39.0, 40.0, 49.0] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 40.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // Its centre past the gap's bottom (60): after the group, which is before the next row.
    assert_eq!(
        edge_target(&geometry, 50.0, 20.0, false, 40.0, Some(&last), false),
        Some(out.clone())
    );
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
    geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0, grab_x: None });
    // The drop shown is after h in g, the gap is under m (60) and the card's bottom edge (70) is in it: the
    // geometry is asked on m's lower half, where x picks the level.
    let middle = after("h", Some("g"));
    let y = geometry.edge_y(50.0, 70.0, 17.0, false, Some(60.0), 20.0, Some(&middle), false);
    assert_eq!(y, Some(59.0));
    assert_eq!(geometry.hit(17.0, 59.0).and_then(|h| h.target), Some(middle));
    assert_eq!(geometry.hit(40.0, 59.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    assert_eq!(geometry.hit(0.0, 59.0).and_then(|h| h.target), Some(after("g", None)));
    // After the outermost group, a card whose top is over m again is asked on m's lower half too (x picks the
    // level there); with its top under m's bottom edge it stays after the group.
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
    // ...while the card's centre is between the member's middle and the gap's bottom (180): past it the group's
    // bottom edge is asked, over it the edge itself.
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

/// Rows `H` tall and `S` apart, top to bottom.
fn spaced(rows: &[(&str, SlotKind, Option<&str>)]) -> Vec<Slot> {
    rows.iter()
        .enumerate()
        .map(|(index, (key, kind, parent))| slot(key, *kind, *parent, index as f64 * (H + S), H))
        .collect()
}

/// `a`, the open group `g` with `m1` and `m2` (72 to 92), then `w` (96 to 116) and `z`; `rest` false ends the
/// list with the group. `grab_x` as the app sends it: the pointer's x where the drag began.
fn end_geometry(rest: bool, grab_x: Option<f64>) -> Geometry {
    let mut rows = vec![
        ("a", SlotKind::Row, None),
        ("g", SlotKind::Group, None),
        ("m1", SlotKind::Row, Some("g")),
        ("m2", SlotKind::Row, Some("g")),
    ];
    if rest {
        rows.extend([("w", SlotKind::Row, None), ("z", SlotKind::Row, None)]);
    }
    let mut geometry = Geometry::new(&spaced(&rows), HashMap::new());
    geometry.outline = Some(Outline { grab_x, ..flat_outline() });
    geometry
}

/// A drag of a card `H` tall as the app runs it: every move asks `edge_y` with the gap the list shows for the
/// drop it holds, then `hit`.
struct Drag<'a> {
    geometry: &'a Geometry,
    current: Option<Target>,
    changed_up: Option<bool>,
    top: f64,
    up: bool,
}

impl<'a> Drag<'a> {
    fn new(geometry: &'a Geometry, top: f64) -> Self {
        Self { geometry, current: None, changed_up: None, top, up: false }
    }

    /// A drag that holds `place` from its lift, as the app's does with its rows' own place: the card rests in
    /// the gap that place shows.
    fn held(geometry: &'a Geometry, place: Target) -> Self {
        let mut drag = Self::new(geometry, 0.0);
        drag.top = drag.gap(&place).expect("the place has a gap");
        drag.current = Some(place);
        drag
    }

    /// Where the list opens the gap for `target`: over the row the drop is before, or `S` under the row (a
    /// group: its last member) the drop is after.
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
        Some(bottom + S)
    }

    /// Moves the card's top to `top` with the pointer at `x`: the place it holds then.
    fn to(&mut self, top: f64, x: f64) -> &'static str {
        if top != self.top {
            self.up = top < self.top;
        }
        self.top = top;
        let gap = self.current.as_ref().and_then(|target| self.gap(target));
        let reversing = self.changed_up.is_some_and(|was| was != self.up);
        let asked = self.geometry.edge_y(
            top,
            top + H,
            x,
            self.up,
            gap,
            H + S,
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
        place(self.current.as_ref())
    }

    /// Drags to `top` a point at a time with the pointer at `x`: the place held after each point.
    fn sweep(&mut self, top: f64, x: f64) -> Vec<&'static str> {
        let mut places = Vec::new();
        while self.top != top {
            let next = if top > self.top { self.top + 1.0 } else { self.top - 1.0 };
            places.push(self.to(next, x));
        }
        places
    }
}

/// A drop in `end_geometry`, by the place it means: `last` in the group, `after` the group (which is also
/// "before w"), or another place.
fn place(target: Option<&Target>) -> &'static str {
    match target {
        Some(target) if *target == after("m2", Some("g")) => "last",
        Some(target) if *target == after("g", None) || *target == before("w", None) => "after",
        _ => "else",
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

/// The user, 2026-12-08: "dragging in a boundary between the end of a workspace group and the workspace after
/// the entire group (out of the group) lets you go in the workspace group at the end of it or after the
/// workspace group". Coming down, "last in the group" lasted half a row and ended the moment the card sat in
/// the gap it had opened. It is the default now, for a full row; "after the group" follows for half a row.
#[test]
fn coming_down_a_groups_end_is_last_in_the_group_for_a_row_then_after_it_for_half_a_row() {
    for grab_x in [None, Some(100.0)] {
        let geometry = end_geometry(true, grab_x);
        let mut drag = Drag::new(&geometry, 20.0);
        let path = runs(&drag.sweep(140.0, 100.0));
        let (last, out) = (held(&path, "last"), held(&path, "after"));
        assert!(last as f64 >= H, "last in the group held {last} points: {path:?}");
        assert!(out as f64 >= H / 2.0, "after the group held {out} points: {path:?}");
        let order: Vec<&str> =
            path.iter().map(|(name, _)| *name).filter(|name| *name != "else").collect();
        assert_eq!(order, ["last", "after"], "{path:?}");
    }
}

/// The same boundary from below: "after the group" first, then "last in the group" for half a row. Going up
/// the last member gives way where every row does, with the card's top over its middle
/// (`going_up_a_groups_last_member_gives_way_where_every_row_does`).
#[test]
fn coming_up_to_a_groups_end_is_after_it_for_half_a_row_then_last_in_it_for_half_a_row() {
    for grab_x in [None, Some(100.0)] {
        let geometry = end_geometry(true, grab_x);
        let mut drag = Drag::new(&geometry, 150.0);
        let path = runs(&drag.sweep(30.0, 100.0));
        let (last, out) = (held(&path, "last"), held(&path, "after"));
        assert!(out as f64 >= H / 2.0, "after the group held {out} points: {path:?}");
        assert!(last as f64 >= H / 2.0, "last in the group held {last} points: {path:?}");
        let order: Vec<&str> =
            path.iter().map(|(name, _)| *name).filter(|name| *name != "else").collect();
        assert_eq!(order, ["after", "last"], "{path:?}");
    }
}

/// Classic cmux's lesson (a header's lower half was once reachable only through the horizontal lane, and the
/// group "looked undroppable"): no place at a group's end needs the sideways move. With the pointer's x never
/// moving, and with no start x sent at all, both places are met going down and going up.
#[test]
fn both_places_at_a_groups_end_are_reached_without_a_sideways_move() {
    for grab_x in [None, Some(100.0)] {
        let geometry = end_geometry(true, grab_x);
        for (from, to) in [(20.0, 140.0), (150.0, 30.0)] {
            let mut drag = Drag::new(&geometry, from);
            let places = drag.sweep(to, 100.0);
            assert!(places.contains(&"last"), "{from} to {to}: {:?}", runs(&places));
            assert!(places.contains(&"after"), "{from} to {to}: {:?}", runs(&places));
        }
    }
}

/// A card resting in the gap it opened under the last member is in the group, with room either way.
#[test]
fn a_card_resting_in_the_gap_under_the_last_member_is_in_the_group() {
    let geometry = end_geometry(true, None);
    let mut drag = Drag::new(&geometry, 20.0);
    drag.sweep(86.0, 100.0);
    assert_eq!(drag.to(86.0, 100.0), "last");
    // The gap is 96 to 120: the card exactly in it, then half a row less a point lower, then as far higher.
    for top in [96.0, 105.0, 87.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "last"), "to {top}: {:?}", runs(&places));
    }
}

/// Between the two thresholds a turn flips nothing: a card that left by its centre passing the gap's bottom
/// comes back in only when its top is over the last member again, and a card that is in stays in.
#[test]
fn a_turn_at_a_groups_end_flips_nothing() {
    let geometry = end_geometry(true, None);
    let mut drag = Drag::new(&geometry, 20.0);
    drag.sweep(112.0, 100.0);
    assert_eq!(drag.to(112.0, 100.0), "after");
    for top in [93.0, 112.0, 93.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "after"), "to {top}: {:?}", runs(&places));
    }
    assert_eq!(drag.to(91.0, 100.0), "last");
    // Up to the last member's middle (82): over it the row rule moves the member.
    for top in [109.0, 82.0, 109.0] {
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
    let geometry = end_geometry(true, None);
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
    let order: Vec<&str> =
        path.iter().map(|(name, _)| *name).filter(|name| *name != "else").collect();
    assert_eq!(order, ["after", "last"], "{path:?}");
    assert_eq!((held(&path, "after"), held(&path, "last")), (14, 10), "{path:?}");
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
    let mut pair = Geometry::new(
        &spaced(&[
            ("a", SlotKind::Row, None),
            ("g", SlotKind::Group, None),
            ("m1", SlotKind::Row, Some("g")),
            ("w", SlotKind::Row, None),
            ("z", SlotKind::Row, None),
        ]),
        HashMap::new(),
    );
    pair.outline = Some(flat_outline());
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

/// A group that ends the list: a full row for its last place, and everything below is after the group.
#[test]
fn a_group_that_ends_the_list_keeps_a_row_for_its_last_place() {
    let geometry = end_geometry(false, None);
    let mut drag = Drag::new(&geometry, 20.0);
    let path = runs(&drag.sweep(220.0, 100.0));
    let last = held(&path, "last");
    assert!(last as f64 >= H, "last in the group held {last} points: {path:?}");
    assert_eq!(path.last().map(|(name, _)| *name), Some("after"), "{path:?}");
    assert!(held(&path, "after") >= 100, "{path:?}");
}

/// A fast drag skips the half row where the row rule says "last in the group": the first place it is asked at
/// is the group's bottom edge or the next row's upper half. The card's place decides, not which events came:
/// with its centre over the gap the drop would open, it is in the group.
#[test]
fn a_card_that_lands_on_a_groups_end_in_one_move_is_in_the_group() {
    let geometry = end_geometry(true, None);
    for (top, want) in [(97.0, "last"), (100.0, "last"), (109.0, "last"), (112.0, "after")] {
        let mut drag = Drag::new(&geometry, 20.0);
        drag.sweep(70.0, 100.0);
        assert_eq!(drag.to(top, 100.0), want, "top {top}");
    }
}

/// The outliner's sideways move (NSOutlineView, Sidebery; classic cmux's lane): the pointer one indent step
/// (16 here) or more to the left of where the drag began means "after the group" for the whole boundary,
/// going down and going up.
#[test]
fn a_pointer_moved_left_of_the_drags_start_is_after_the_group_for_the_whole_boundary() {
    let geometry = end_geometry(true, Some(100.0));
    for (from, to) in [(20.0, 140.0), (150.0, 30.0)] {
        let mut drag = Drag::new(&geometry, from);
        let path = runs(&drag.sweep(to, 84.0));
        assert_eq!(held(&path, "last"), 0, "{from} to {to}: {path:?}");
        let out = held(&path, "after");
        assert!(out as f64 >= H + S, "{from} to {to}: after the group held {out} points: {path:?}");
    }
    // A point short of the step, the y rule alone decides.
    let mut drag = Drag::new(&geometry, 20.0);
    let path = runs(&drag.sweep(140.0, 85.0));
    assert!(held(&path, "last") as f64 >= H, "{path:?}");
}

/// The sideways move is given back when the pointer comes back: under a step the y rule decides again. One
/// threshold, both ways: a second, nearer one for the way back would keep a hand that had drifted half a step
/// left from ever reaching "last in the group" from below.
#[test]
fn the_sideways_move_is_given_back_when_the_pointer_comes_back() {
    let geometry = end_geometry(true, Some(100.0));
    let mut drag = Drag::new(&geometry, 20.0);
    drag.sweep(90.0, 100.0);
    assert_eq!(drag.to(90.0, 100.0), "last");
    assert_eq!(drag.to(90.0, 85.0), "last");
    assert_eq!(drag.to(90.0, 84.0), "after");
    assert_eq!(drag.to(90.0, 60.0), "after");
    assert_eq!(drag.to(90.0, 85.0), "last");
    // A hand that drifted left by less than a step still meets both places coming up.
    let mut drag = Drag::new(&geometry, 150.0);
    let path = runs(&drag.sweep(30.0, 86.0));
    assert!(held(&path, "after") as f64 >= H / 2.0, "{path:?}");
    assert!(held(&path, "last") as f64 >= H / 2.0, "{path:?}");
    // Without the start x the pointer's distance from it means nothing.
    let plain = end_geometry(true, None);
    let mut drag = Drag::new(&plain, 20.0);
    drag.sweep(90.0, 100.0);
    assert_eq!(drag.to(90.0, 60.0), "last");
}

/// `end_geometry` as the base of a drag whose rows were lifted from under `m2` (the gap at 96, where the card
/// rests), with the drop that puts them back as the app names it: `home`.
fn home_geometry(home: &Target) -> Geometry {
    let mut geometry = end_geometry(true, None);
    geometry.home = Some(home.clone());
    geometry
}

/// The row right under an open group, pressed and moved up by less than a quarter of the last member (5 of its
/// 20 points, past the 4 between them), stays after the group; a point more and it is the group's last. It
/// joined at the first point its top was over the member: 2 points up in the app, under the 6 a press must
/// travel before it is a drag, so the drag's first reading was already "last in the group".
#[test]
fn a_row_under_a_group_joins_it_with_a_quarter_of_the_last_member_under_the_card() {
    for home in [after("g", None), before("w", None)] {
        let geometry = home_geometry(&home);
        let mut drag = Drag::held(&geometry, home);
        let path = runs(&drag.sweep(87.0, 100.0));
        assert_eq!(path, [("after", 9)], "up to a quarter of the member");
        assert_eq!(drag.to(86.0, 100.0), "last");
        // From the quarter to the member's middle (82), where the member gives way as every row does.
        let path = runs(&drag.sweep(82.0, 100.0));
        assert_eq!(path, [("last", 4)]);
        drag.to(81.0, 100.0);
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
            let order: Vec<&str> =
                back.iter().map(|(name, _)| *name).filter(|name| *name != "else").collect();
            assert_eq!(order, ["last", "after"], "turn at {turn}: {back:?}");
            // Clear of the member (its bottom edge is 92): 92 to 96.
            assert_eq!(back.last(), Some(&("after", 5)), "turn at {turn}: {back:?}");
            assert_eq!(drag.to(96.0, 100.0), "after", "turn at {turn}");
        }
    }
}

/// A turn between the two thresholds flips nothing there either: in from 86 up, out from 92 down.
#[test]
fn a_turn_between_joining_and_leaving_flips_nothing_for_a_row_from_under_the_group() {
    let home = after("g", None);
    let geometry = home_geometry(&home);
    let mut drag = Drag::held(&geometry, home);
    for top in [87.0, 96.0, 87.0, 91.0] {
        let places = drag.sweep(top, 100.0);
        assert!(places.iter().all(|place| *place == "after"), "to {top}: {:?}", runs(&places));
    }
    assert_eq!(drag.to(86.0, 100.0), "last");
    for top in [91.0, 86.0, 91.0] {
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

/// A drag whose rows came from elsewhere reads the end as before: the place named is this drag's alone.
#[test]
fn a_card_from_elsewhere_reads_a_groups_end_as_before() {
    for home in [None, Some(after("a", None)), Some(before("z", None))] {
        let mut geometry = end_geometry(true, None);
        geometry.home = home;
        let mut drag = Drag::new(&geometry, 20.0);
        let down = runs(&drag.sweep(140.0, 100.0));
        assert_eq!((held(&down, "last"), held(&down, "after")), (24, 10), "{down:?}");
        let mut drag = Drag::new(&geometry, 150.0);
        let up = runs(&drag.sweep(30.0, 100.0));
        assert_eq!((held(&up, "after"), held(&up, "last")), (14, 10), "{up:?}");
    }
}

/// The place travels in the request, beside the outline: the same question, with it and without it.
#[test]
fn the_request_names_the_place_the_rows_came_from() {
    let ask = |home: Option<Target>| {
        let geometry = end_geometry(true, None);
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
    let mut mismatches = Vec::new();
    for (index, case) in cases.iter().enumerate() {
        let request: Request = serde_json::from_value(case.clone()).expect("request");
        let reply = serde_json::to_value(respond(&request)).expect("reply");
        let expected = &case["answers"];
        let answers = reply["answers"].as_array().expect("answers");
        for (q, (got, want)) in
            answers.iter().zip(expected.as_array().expect("expected")).enumerate()
        {
            if !same(got, want) {
                mismatches.push(format!(
                    "case {index} query {q}: {:?}\ngot {got}\nwant {want}",
                    case["queries"][q]
                ));
            }
        }
        assert_eq!(answers.len(), expected.as_array().map_or(0, Vec::len));
    }
    assert!(mismatches.is_empty(), "{} mismatches:\n{}", mismatches.len(), mismatches.join("\n"));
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
