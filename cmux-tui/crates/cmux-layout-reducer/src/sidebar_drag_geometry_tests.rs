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
    // The gap is under m2 now (80) and the same edge (91) is inside it: still last in the group, to its end.
    for top in [71.0, 75.0, 79.5] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 80.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // The edge passes the gap (100): after the group, the list's last position.
    assert_eq!(
        edge_target(&geometry, 80.0, 20.0, false, 80.0, Some(&last), false),
        Some(out.clone())
    );
    // A card that is out stays out while it is in the gap, moving either way.
    assert_eq!(
        edge_target(&geometry, 71.0, 20.0, false, 80.0, Some(&out), false),
        Some(out.clone())
    );
    assert_eq!(edge_target(&geometry, 85.0, 20.0, true, 80.0, Some(&out), false), Some(out));
    // Moving up, its top edge on m2's lower half: back into the group.
    assert_eq!(
        edge_target(&geometry, 79.0, 20.0, true, 80.0, Some(&after("g", None)), false),
        Some(last)
    );
}

#[test]
fn a_card_leaves_a_groups_last_place_by_passing_the_gap() {
    let slots = vec![
        slot("g", SlotKind::Group, None, 0.0, 20.0),
        slot("m", SlotKind::Row, Some("g"), 20.0, 20.0),
        slot("w", SlotKind::Row, None, 40.0, 20.0),
    ];
    let mut geometry = Geometry::new(&slots, HashMap::new());
    geometry.outline = Some(flat_outline());
    let last = after("m", Some("g"));
    let out = before("w", None);
    // The gap under m (40), the card's bottom edge in it: last in the group.
    for top in [25.0, 39.0] {
        assert_eq!(
            edge_target(&geometry, top, 20.0, false, 40.0, Some(&last), false),
            Some(last.clone()),
            "top {top}"
        );
    }
    // Past the gap the edge is on the next row's upper half: after the group.
    assert_eq!(
        edge_target(&geometry, 40.0, 20.0, false, 40.0, Some(&last), false),
        Some(out.clone())
    );
    // Coming back up from there, the top edge in the gap keeps the card out; over m's lower half it is in.
    assert_eq!(
        edge_target(&geometry, 45.0, 20.0, true, 40.0, Some(&out), false),
        Some(out.clone())
    );
    assert_eq!(edge_target(&geometry, 35.0, 20.0, true, 40.0, Some(&out), false), Some(last));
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
    // geometry is asked on m's lower half, where x picks the level.
    let middle = after("h", Some("g"));
    let y = geometry.edge_y(50.0, 70.0, 17.0, false, Some(60.0), 20.0, Some(&middle), false);
    assert_eq!(y, Some(59.0));
    assert_eq!(geometry.hit(17.0, 59.0).and_then(|h| h.target), Some(middle));
    assert_eq!(geometry.hit(40.0, 59.0).and_then(|h| h.target), Some(after("m", Some("h"))));
    assert_eq!(geometry.hit(0.0, 59.0).and_then(|h| h.target), Some(after("g", None)));
    // After the outermost group nothing holds the card: the gap is asked as before.
    let outer = after("g", None);
    assert_eq!(
        geometry.edge_y(50.0, 70.0, 17.0, false, Some(60.0), 20.0, Some(&outer), false),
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
    // ...only while the edge is in the gap: past it the gap is taken out, over it the edge itself is asked.
    assert_eq!(asked(160.0, 160.0, &last), Some(160.0));
    assert_eq!(asked(135.0, 160.0, &last), Some(155.0));
    // Without the outline no rule reads the bottom edge, so nothing is held.
    let plain = Geometry::new(&edge_slots(), HashMap::new());
    assert_eq!(
        plain.edge_y(150.0, 170.0, 100.0, false, Some(160.0), 20.0, Some(&last), false),
        Some(160.0)
    );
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
