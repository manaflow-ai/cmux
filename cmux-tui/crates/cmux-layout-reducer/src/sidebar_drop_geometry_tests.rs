//! Ported from the app's `SidebarDragGeometryGroupDropTests`,
//! `SidebarDragGeometryEdgeReorderTests`, `SidebarDragGroupHeaderTargetTests`
//! and the outliner part of `SidebarNestedGroupAlignmentTests`.

use super::*;

fn rect(y: f64) -> Frame {
    Frame::new(0.0, y, 200.0, 20.0)
}
fn rect_h(y: f64, height: f64) -> Frame {
    Frame::new(0.0, y, 200.0, height)
}
fn slot(key: &str, parent: Option<&str>, frame: Frame, kind: Kind) -> Slot {
    Slot {
        key: key.into(),
        item: (kind != Kind::Section).then(|| key.into()),
        section: "s".into(),
        parent: parent.map(Into::into),
        frame,
        kind,
        collapsed: false,
    }
}
fn accept(before: bool, into: bool, after: bool, refusal: Option<&str>) -> Acceptance {
    Acceptance { before, into, after, refusal: refusal.map(Into::into) }
}
fn t(before: Option<&str>, after: Option<&str>, parent: Option<&str>) -> Target {
    Target {
        section: "s".into(),
        parent: parent.map(Into::into),
        before: before.map(Into::into),
        after: after.map(Into::into),
        index: None,
    }
}
fn before(item: &str) -> Target {
    t(Some(item), None, None)
}
fn after(item: &str) -> Target {
    t(None, Some(item), None)
}
fn first_in_section() -> Target {
    Target { section: "s".into(), index: Some(0), ..Target::default() }
}
fn into(group: &str) -> Target {
    t(None, None, Some(group))
}

// MARK: dragged groups drop between groups (SidebarDragGeometryGroupDropTests)

/// Home's section header 0..20; loose `w1` 20..40; group `g1` 40..60 with `m1` 60..80 and `m2` 80..100; group
/// `g2` 100..120 with `m3` 120..140.
fn group_slots() -> Vec<Slot> {
    vec![
        slot("s", None, rect(0.0), Kind::Section),
        slot("w1", None, rect(20.0), Kind::Row),
        slot("g1", None, rect(40.0), Kind::Group),
        slot("m1", Some("g1"), rect(60.0), Kind::Row),
        slot("m2", Some("g1"), rect(80.0), Kind::Row),
        slot("g2", None, rect(100.0), Kind::Group),
        slot("m3", Some("g2"), rect(120.0), Kind::Row),
    ]
}

/// What `drag_begin` gives for a dragged group: no member row of a group and no group header's middle takes it.
fn group_drag() -> HashMap<String, Acceptance> {
    HashMap::from([
        ("s".into(), accept(false, true, false, None)),
        ("w1".into(), accept(true, false, true, None)),
        ("g1".into(), accept(true, false, true, None)),
        ("m1".into(), accept(false, false, false, Some("nesting"))),
        ("m2".into(), accept(false, false, false, Some("nesting"))),
        ("g2".into(), accept(true, false, true, None)),
        ("m3".into(), accept(false, false, false, Some("nesting"))),
    ])
}

fn probe(y: f64, acceptance: HashMap<String, Acceptance>) -> Option<Hit> {
    Geometry::new(group_slots(), acceptance).hit(100.0, y)
}

#[test]
fn dragged_group_drops_between_groups() {
    let cases = [
        // A member row in the upper half of g1's block (40..100): before g1.
        (65.0, before("g1")),
        // The lower half: after g1, between g1 and g2.
        (85.0, after("g1")),
        // g1's header middle and its bottom band: before g1 (the header is the block's top).
        (50.0, before("g1")),
        (58.0, before("g1")),
        // g1's header top band: before g1, as before.
        (42.0, before("g1")),
        // The last group's last member: after g2, the list's end.
        (135.0, after("g2")),
        // g2's header: before g2, between g1 and g2.
        (110.0, before("g2")),
        // A loose row keeps its halves.
        (25.0, before("w1")),
        (35.0, after("w1")),
        // The section header: first in the section, the top of the list under Home.
        (5.0, first_in_section()),
    ];
    for (y, expected) in cases {
        let hit = probe(y, group_drag()).unwrap_or_else(|| panic!("no hit at {y}"));
        assert_eq!(hit.target, Some(expected), "at {y}");
        assert_eq!(hit.refusal, None, "at {y}");
    }
}

#[test]
fn every_gap_between_groups_is_reachable() {
    let targets: Vec<Target> = (0..140)
        .filter_map(|y| probe(f64::from(y), group_drag()).and_then(|hit| hit.target))
        .collect();
    assert_eq!(targets.len(), 140);
    for expected in [first_in_section(), after("w1"), after("g1"), before("g2"), after("g2")] {
        assert!(targets.contains(&expected), "{expected:?} is never reached");
    }
    assert!(targets.iter().all(|target| target.parent.is_none()));
}

#[test]
fn dragged_workspace_still_drops_into_and_inside_groups() {
    // A workspace drag (empty table: every place takes it) keeps the into band and the member slots.
    assert_eq!(probe(50.0, HashMap::new()).and_then(|hit| hit.target), Some(into("g1")));
    assert_eq!(
        probe(65.0, HashMap::new()).and_then(|hit| hit.target),
        Some(t(Some("m1"), None, Some("g1")))
    );
    assert_eq!(probe(25.0, HashMap::new()).and_then(|hit| hit.target), Some(before("w1")));
}

#[test]
fn group_that_takes_nothing_stays_refused() {
    // Another machine's group whose header sides are refused too: the member row stays refused.
    let mut table = group_drag();
    table.insert("g1".into(), accept(false, false, false, Some("cross_machine")));
    let refused = probe(65.0, table).unwrap_or_else(|| panic!("no hit"));
    assert_eq!(refused.target, None);
    assert_eq!(refused.refusal.as_deref(), Some("nesting"));
}

#[test]
fn a_refused_slot_without_a_reason_says_refused() {
    let mut table = group_drag();
    table.insert("w1".into(), accept(false, false, false, None));
    let refused = probe(25.0, table).unwrap_or_else(|| panic!("no hit"));
    assert_eq!(refused.target, None);
    assert_eq!(refused.refusal.as_deref(), Some("refused"));
}

#[test]
fn a_header_the_table_lacks_takes_the_drop() {
    let mut table = group_drag();
    table.remove("s");
    assert_eq!(probe(5.0, table).and_then(|hit| hit.target), Some(first_in_section()));
}

// MARK: the midpoint rule (SidebarDragGeometryEdgeReorderTests)

/// The list without the dragged card: section header 0..20; loose `a` 20..40; tall loose `b` 40..80; loose `c`
/// 80..100; group `g` 100..120 with members `m1` 120..140 and `m2` 140..160.
fn edge_geometry() -> Geometry {
    Geometry::new(
        vec![
            slot("s", None, rect_h(0.0, 20.0), Kind::Section),
            slot("a", None, rect_h(20.0, 20.0), Kind::Row),
            slot("b", None, rect_h(40.0, 40.0), Kind::Row),
            slot("c", None, rect_h(80.0, 20.0), Kind::Row),
            slot("g", None, rect_h(100.0, 20.0), Kind::Group),
            slot("m1", Some("g"), rect_h(120.0, 20.0), Kind::Row),
            slot("m2", Some("g"), rect_h(140.0, 20.0), Kind::Row),
        ],
        HashMap::new(),
    )
}

/// The drop for a card `height` tall with its top at `top`, the gap open at `gap_y` (as tall as the card): none
/// when the drop holds, else the hit's target.
fn edge_target(
    top: f64,
    height: f64,
    up: bool,
    gap_y: f64,
    current: Option<Target>,
    reversing: bool,
) -> Option<Option<Target>> {
    let geometry = edge_geometry();
    let edge = Edge {
        top,
        bottom: top + height,
        x: 100.0,
        moving_up: up,
        gap_y: Some(gap_y),
        gap_height: height,
        current,
        reversing,
    };
    let y = geometry.edge_y(&edge)?;
    Some(geometry.hit(100.0, y).and_then(|hit| hit.target))
}

fn moved(top: f64, up: bool, gap_y: f64) -> Option<Option<Target>> {
    edge_target(top, 20.0, up, gap_y, None, false)
}

#[test]
fn a_card_at_rest_stays() {
    assert_eq!(moved(80.0, true, 80.0), Some(Some(before("c"))));
    assert_eq!(moved(80.0, false, 80.0), Some(Some(before("c"))));
}

#[test]
fn up_swaps_when_the_top_edge_passes_the_middle_above() {
    assert_eq!(moved(61.0, true, 80.0), Some(Some(after("b"))));
    assert_eq!(moved(59.0, true, 80.0), Some(Some(before("b"))));
}

#[test]
fn down_swaps_when_the_bottom_edge_passes_the_middle_below() {
    assert_eq!(moved(59.0, false, 40.0), Some(Some(before("b"))));
    assert_eq!(moved(61.0, false, 40.0), Some(Some(after("b"))));
}

#[test]
fn a_tall_card_moves_down_by_its_bottom_edge() {
    // The gap at 80 (between b and c): c is drawn at 140..160, its middle at 150.
    assert_eq!(edge_target(89.0, 60.0, false, 80.0, None, false), Some(Some(before("c"))));
    assert_eq!(edge_target(91.0, 60.0, false, 80.0, None, false), Some(Some(after("c"))));
}

#[test]
fn a_tall_card_moves_up_by_its_top_edge() {
    // The gap at 40 (between a and b): a's middle is at 30.
    assert_eq!(edge_target(31.0, 60.0, true, 40.0, None, false), Some(Some(after("a"))));
    assert_eq!(edge_target(29.0, 60.0, true, 40.0, None, false), Some(Some(before("a"))));
}

#[test]
fn a_member_moves_up_inside_its_group() {
    // The gap at 140 (between m1 and m2): m1's middle is at 130.
    assert_eq!(moved(131.0, true, 140.0), Some(Some(t(None, Some("m1"), Some("g")))));
    assert_eq!(moved(129.0, true, 140.0), Some(Some(t(Some("m1"), None, Some("g")))));
}

#[test]
fn turning_back_needs_the_margin() {
    let swapped = before("b");
    let margin = hysteresis(40.0);
    // Just past the middle: held.
    assert_eq!(edge_target(61.0, 20.0, false, 40.0, Some(swapped.clone()), true), None);
    // Past the middle by the margin: back after b.
    assert_eq!(
        edge_target(61.0 + margin, 20.0, false, 40.0, Some(swapped.clone()), true),
        Some(Some(after("b")))
    );
    // The same point, still moving the way it swapped: no margin.
    assert_eq!(edge_target(61.0, 20.0, false, 40.0, Some(swapped), false), Some(Some(after("b"))));
}

#[test]
fn a_reversing_drag_already_at_its_drop_is_not_held() {
    assert_eq!(
        edge_target(80.0, 20.0, false, 80.0, Some(before("c")), true),
        Some(Some(before("c")))
    );
}

#[test]
fn hysteresis_is_a_fifth_of_the_row_up_to_eight_points() {
    assert_eq!(hysteresis(20.0), 4.0);
    assert_eq!(hysteresis(100.0), MAX_HYSTERESIS);
    assert_eq!(hysteresis(-5.0), 0.0);
}

#[test]
fn base_y_removes_the_open_gap() {
    assert_eq!(base_y(30.0, Some(40.0), 20.0), 30.0);
    assert_eq!(base_y(70.0, Some(40.0), 20.0), 50.0);
    // Inside the gap: the gap's top.
    assert_eq!(base_y(45.0, Some(40.0), 20.0), 40.0);
    assert_eq!(base_y(45.0, None, 20.0), 45.0);
}

// MARK: group headers (SidebarDragGroupHeaderTargetTests)

/// Loose `w1` 0..20; open group `g` 20..40 with `m1` 40..60 and `m2` 60..80; loose `w2` 80..100.
fn header_slots() -> Vec<Slot> {
    vec![
        slot("w1", None, rect(0.0), Kind::Row),
        slot("g", None, rect(20.0), Kind::Group),
        slot("m1", Some("g"), rect(40.0), Kind::Row),
        slot("m2", Some("g"), rect(60.0), Kind::Row),
        slot("w2", None, rect(80.0), Kind::Row),
    ]
}

fn target_at(geometry: &Geometry, y: f64) -> Option<Target> {
    geometry.hit(100.0, y).and_then(|hit| hit.target)
}

#[test]
fn an_open_headers_bottom_band_drops_before_its_first_member() {
    let geometry = Geometry::new(header_slots(), HashMap::new());
    // 38: the header's bottom quarter, right over m1.
    assert_eq!(target_at(&geometry, 38.0), Some(t(Some("m1"), None, Some("g"))));
    // The header's middle still drops into the group, its top quarter before it.
    assert_eq!(target_at(&geometry, 30.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 22.0), Some(before("g")));
}

#[test]
fn a_closed_headers_bottom_band_still_drops_after_the_group() {
    let closed: Vec<Slot> = header_slots()
        .into_iter()
        .filter(|slot| slot.parent.is_none())
        .map(|mut slot| {
            if slot.key == "w2" {
                slot.frame = rect(40.0);
            }
            slot
        })
        .collect();
    assert_eq!(target_at(&Geometry::new(closed, HashMap::new()), 38.0), Some(after("g")));
}

#[test]
fn a_collapsed_header_with_a_kept_member_still_drops_after_the_group() {
    let kept: Vec<Slot> = header_slots()
        .into_iter()
        .filter(|slot| slot.key != "m2")
        .map(|mut slot| {
            if slot.key == "g" {
                slot.collapsed = true;
            }
            if slot.key == "w2" {
                slot.frame = rect(60.0);
            }
            slot
        })
        .collect();
    assert_eq!(target_at(&Geometry::new(kept, HashMap::new()), 38.0), Some(after("g")));
}

// MARK: tiles, sections, empty groups and beside

#[test]
fn tiles_on_one_line_split_left_and_right() {
    let slots = vec![
        slot("s", None, rect(0.0), Kind::Section),
        slot("t1", None, Frame::new(0.0, 20.0, 50.0, 30.0), Kind::Tile),
        slot("t2", None, Frame::new(50.0, 20.0, 50.0, 30.0), Kind::Tile),
        slot("t3", None, Frame::new(100.0, 20.0, 50.0, 30.0), Kind::Tile),
        slot("t4", None, Frame::new(0.0, 50.0, 50.0, 30.0), Kind::Tile),
    ];
    let geometry = Geometry::new(slots, HashMap::new());
    let at = |x: f64, y: f64| geometry.hit(x, y).and_then(|hit| hit.target);
    assert_eq!(at(10.0, 30.0), Some(before("t1")));
    assert_eq!(at(40.0, 30.0), Some(after("t1")));
    assert_eq!(at(60.0, 30.0), Some(before("t2")));
    assert_eq!(at(140.0, 30.0), Some(after("t3")));
    // Past the last tile of the line: the line's last tile.
    assert_eq!(at(400.0, 30.0), Some(after("t3")));
    // The next line.
    assert_eq!(at(10.0, 60.0), Some(before("t4")));
}

#[test]
fn an_empty_group_row_drops_into_its_group() {
    let mut empty = slot("g-empty", Some("g"), rect(40.0), Kind::EmptyGroup);
    empty.item = Some("g".into());
    let slots = vec![slot("g", None, rect(20.0), Kind::Group), empty];
    let geometry = Geometry::new(slots, HashMap::new());
    assert_eq!(geometry.hit(100.0, 45.0).map(|hit| hit.zone), Some(Zone::Into));
    assert_eq!(target_at(&geometry, 45.0), Some(into("g")));
}

#[test]
fn above_and_below_the_slots_hit_the_nearest_line() {
    let geometry = Geometry::new(header_slots(), HashMap::new());
    assert_eq!(target_at(&geometry, -40.0), Some(before("w1")));
    assert_eq!(target_at(&geometry, 400.0), Some(after("w2")));
    assert_eq!(Geometry::new(Vec::new(), HashMap::new()).hit(0.0, 0.0), None);
}

#[test]
fn the_hit_names_the_slot_as_given() {
    let geometry = Geometry::new(header_slots().into_iter().rev().collect(), HashMap::new());
    let hit = geometry.hit(100.0, 5.0).unwrap_or_else(|| panic!("no hit"));
    assert_eq!(geometry.slots().get(hit.slot).map(|slot| slot.key.as_str()), Some("w1"));
}

#[test]
fn beside_drops_right_before_or_after_a_key() {
    let geometry = Geometry::new(group_slots(), group_drag());
    assert_eq!(geometry.beside("g2", false).and_then(|hit| hit.target), Some(before("g2")));
    assert_eq!(geometry.beside("g1", true).and_then(|hit| hit.target), Some(after("g1")));
    // A section's slot: first in it.
    assert_eq!(geometry.beside("s", true).and_then(|hit| hit.target), Some(first_in_section()));
    // A refused place, or a key the list lacks: none.
    assert_eq!(geometry.beside("m1", false), None);
    assert_eq!(geometry.beside("nope", false), None);
}

// MARK: levels and the outliner rule (SidebarNestedGroupAlignmentTests, SidebarIndent)

/// Group `a` 0..20 holding `w` 20..40 and group `b` 40..60, which holds `x` 60..80 and group `c` 80..100,
/// which holds `y` 100..120; loose `z` 120..140.
fn nested_slots() -> Vec<Slot> {
    vec![
        slot("a", None, rect(0.0), Kind::Group),
        slot("w", Some("a"), rect(20.0), Kind::Row),
        slot("b", Some("a"), rect(40.0), Kind::Group),
        slot("x", Some("b"), rect(60.0), Kind::Row),
        slot("c", Some("b"), rect(80.0), Kind::Group),
        slot("y", Some("c"), rect(100.0), Kind::Row),
        slot("z", None, rect(120.0), Kind::Row),
    ]
}

fn outline() -> Option<Outline> {
    Some(Outline { indent: Indent::new(8.0), leading: 10.0, width: 400.0 })
}

#[test]
fn levels_follow_the_group_tree() {
    let geometry = Geometry::new(nested_slots(), HashMap::new());
    let levels: Vec<i32> = geometry.slots().iter().map(|slot| geometry.level(slot)).collect();
    assert_eq!(levels, vec![0, 1, 1, 2, 2, 3, 0]);
    let into = Hit { slot: 4, zone: Zone::Into, target: None, refusal: None };
    assert_eq!(geometry.drop_level(&into), 3);
    let after = Hit { slot: 4, zone: Zone::After, target: None, refusal: None };
    assert_eq!(geometry.drop_level(&after), 2);
}

#[test]
fn the_outliner_rule_picks_the_ancestor_by_x() {
    let geometry = Geometry::new(nested_slots(), HashMap::new()).with_outline(outline());
    let below_y = |x: f64| geometry.hit(10.0 + x, 118.0).and_then(|hit| hit.target);
    // At y's own level (3: two steps in) the drop stays after y in c.
    assert_eq!(below_y(17.0), Some(t(None, Some("y"), Some("c"))));
    // One step in: level 2, after c in b.
    assert_eq!(below_y(9.0), Some(t(None, Some("c"), Some("b"))));
    // Level 1 (the rest of the first step): after b in a.
    assert_eq!(below_y(5.0), Some(t(None, Some("b"), Some("a"))));
    // The first half step: level 0, after a at the top.
    assert_eq!(below_y(1.0), Some(after("a")));
}

#[test]
fn without_the_outline_the_bottom_edge_keeps_its_row() {
    let geometry = Geometry::new(nested_slots(), HashMap::new());
    assert_eq!(
        geometry.hit(11.0, 118.0).and_then(|hit| hit.target),
        Some(t(None, Some("y"), Some("c")))
    );
}

#[test]
fn the_outliner_rule_never_lands_inside_a_block_above() {
    let geometry = Geometry::new(nested_slots(), HashMap::new()).with_outline(outline());
    // Below x: b's subtree goes on under it (c, y), so only x's own place qualifies.
    assert_eq!(
        geometry.hit(11.0, 78.0).and_then(|hit| hit.target),
        Some(t(None, Some("x"), Some("b")))
    );
}

#[test]
fn an_open_headers_after_is_inside_its_block() {
    let geometry = Geometry::new(nested_slots(), HashMap::new()).with_outline(outline());
    // c's bottom quarter: before its first member y, whatever the x.
    assert_eq!(
        geometry.hit(11.0, 98.0).and_then(|hit| hit.target),
        Some(t(Some("y"), None, Some("c")))
    );
}

/// The list's own indent: a top-level group's members step in by nothing, so x cannot tell "last in the group"
/// from "after the group".
fn flat_outline() -> Option<Outline> {
    Some(Outline { indent: Indent::new(16.0), leading: 0.0, width: 300.0 })
}

/// Aziz 2026-12-07: "a workspace can be dragged to most positions but not to the final position". The list ended
/// with an open group, and a drop on its last row went into the group wherever the pointer was (short of the
/// leftmost 8 points): no row follows whose upper half means "after the group".
#[test]
fn under_the_last_row_of_a_group_that_ends_the_list_the_drop_is_after_the_group() {
    let slots = vec![
        slot("w", None, rect(0.0), Kind::Row),
        slot("g", None, rect(20.0), Kind::Group),
        slot("m1", Some("g"), rect(40.0), Kind::Row),
        slot("m2", Some("g"), rect(60.0), Kind::Row),
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(flat_outline());
    // The lower half of the last member: last in the group.
    assert_eq!(target_at(&geometry, 75.0), Some(t(None, Some("m2"), Some("g"))));
    // Its bottom edge (the card in the gap it opened) and anything under it: the last position of the list.
    for y in [80.0, 95.0, 400.0] {
        assert_eq!(target_at(&geometry, y), Some(after("g")), "y {y}");
    }
}

#[test]
fn under_the_last_row_the_drop_leaves_every_group_that_ends_there() {
    let slots = vec![
        slot("g", None, rect(0.0), Kind::Group),
        slot("h", Some("g"), rect(20.0), Kind::Group),
        slot("m", Some("h"), rect(40.0), Kind::Row),
    ];
    let geometry = Geometry::new(slots.clone(), HashMap::new()).with_outline(flat_outline());
    // On the row, x still picks among the levels the list draws apart.
    assert_eq!(
        geometry.hit(40.0, 55.0).and_then(|hit| hit.target),
        Some(t(None, Some("m"), Some("h")))
    );
    // Under it: out of both, whatever the x.
    assert_eq!(geometry.hit(40.0, 60.0).and_then(|hit| hit.target), Some(after("g")));
    // A group that refuses the drop after it keeps the drop in the outermost one that takes it.
    let table = HashMap::from([
        ("g".into(), accept(true, true, false, None)),
        ("h".into(), accept(true, true, true, None)),
        ("m".into(), accept(true, true, true, None)),
    ]);
    let refusing = Geometry::new(slots, table).with_outline(flat_outline());
    assert_eq!(
        refusing.hit(40.0, 60.0).and_then(|hit| hit.target),
        Some(t(None, Some("h"), Some("g")))
    );
}

#[test]
fn a_row_followed_by_another_keeps_its_last_position_inside_the_group() {
    let slots = vec![
        slot("g", None, rect(0.0), Kind::Group),
        slot("m", Some("g"), rect(20.0), Kind::Row),
        slot("w", None, rect(40.0), Kind::Row),
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(flat_outline());
    assert_eq!(target_at(&geometry, 39.0), Some(t(None, Some("m"), Some("g"))));
    // The next row's upper half is "after the group" there, as before.
    assert_eq!(target_at(&geometry, 40.0), Some(before("w")));
}

#[test]
fn under_an_open_empty_group_that_ends_the_list_the_drop_is_after_the_group() {
    let mut empty = slot("g-empty", Some("g"), rect(40.0), Kind::EmptyGroup);
    empty.item = Some("g".into());
    let slots = vec![
        slot("w", None, rect(0.0), Kind::Row),
        slot("g", None, rect(20.0), Kind::Group),
        empty,
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(flat_outline());
    assert_eq!(target_at(&geometry, 50.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 60.0), Some(after("g")));
}

/// The y a 20-point card with its top at `top`, moving down (or `up`), is asked at, with the gap open at `gap_y`
/// and the drop `current` shown.
fn asked(
    geometry: &Geometry,
    top: f64,
    up: bool,
    gap_y: f64,
    current: Option<&Target>,
) -> Option<f64> {
    geometry.edge_y(&Edge {
        top,
        bottom: top + 20.0,
        x: 100.0,
        moving_up: up,
        gap_y: Some(gap_y),
        gap_height: 20.0,
        current: current.cloned(),
        reversing: false,
    })
}

/// The drop that card shows next.
fn shown(
    geometry: &Geometry,
    top: f64,
    up: bool,
    gap_y: f64,
    current: Option<&Target>,
) -> Option<Target> {
    let y = asked(geometry, top, up, gap_y, current)?;
    geometry.hit(100.0, y).and_then(|hit| hit.target)
}

/// Aziz's recording of 2026-12-07: of five releases under a group's last member, four landed outside the group.
/// The drop "last in the group" opens its gap where the card's bottom edge already is, and with the gap taken out
/// that edge reads as the group's bottom edge: the next mouse move took the row out again.
#[test]
fn a_card_in_the_gap_of_a_groups_last_place_stays_in_the_group() {
    let slots = vec![
        slot("w", None, rect(0.0), Kind::Row),
        slot("g", None, rect(20.0), Kind::Group),
        slot("m1", Some("g"), rect(40.0), Kind::Row),
        slot("m2", Some("g"), rect(60.0), Kind::Row),
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(flat_outline());
    let last = t(None, Some("m2"), Some("g"));
    let out = after("g");
    // Moving down with the gap between m1 and m2 (60): the bottom edge passes m2's middle, last in the group.
    assert_eq!(shown(&geometry, 71.0, false, 60.0, None), Some(last.clone()));
    // The gap is under m2 now (80) and the same edge (91) is inside it: still last in the group, to its end.
    for top in [71.0, 75.0, 79.5] {
        assert_eq!(
            shown(&geometry, top, false, 80.0, Some(&last)),
            Some(last.clone()),
            "top {top}"
        );
    }
    // The edge passes the gap (100): after the group, the list's last position.
    assert_eq!(shown(&geometry, 80.0, false, 80.0, Some(&last)), Some(out.clone()));
    // A card that is out stays out while it is in the gap, moving either way.
    assert_eq!(shown(&geometry, 71.0, false, 80.0, Some(&out)), Some(out.clone()));
    assert_eq!(shown(&geometry, 85.0, true, 80.0, Some(&out)), Some(out.clone()));
    // Moving up, its top edge on m2's lower half: back into the group.
    assert_eq!(shown(&geometry, 79.0, true, 80.0, Some(&out)), Some(last));
}

#[test]
fn a_card_leaves_a_groups_last_place_by_passing_the_gap() {
    let slots = vec![
        slot("g", None, rect(0.0), Kind::Group),
        slot("m", Some("g"), rect(20.0), Kind::Row),
        slot("w", None, rect(40.0), Kind::Row),
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(flat_outline());
    let last = t(None, Some("m"), Some("g"));
    let out = before("w");
    // The gap under m (40), the card's bottom edge in it: last in the group.
    for top in [25.0, 39.0] {
        assert_eq!(
            shown(&geometry, top, false, 40.0, Some(&last)),
            Some(last.clone()),
            "top {top}"
        );
    }
    // Past the gap the edge is on the next row's upper half: after the group.
    assert_eq!(shown(&geometry, 40.0, false, 40.0, Some(&last)), Some(out.clone()));
    // Coming back up from there, the top edge in the gap keeps the card out; over m's lower half it is in.
    assert_eq!(shown(&geometry, 45.0, true, 40.0, Some(&out)), Some(out.clone()));
    assert_eq!(shown(&geometry, 35.0, true, 40.0, Some(&out)), Some(last));
}

#[test]
fn in_the_gap_of_a_nested_last_place_x_still_picks_the_level() {
    let geometry = Geometry::new(nested_slots(), HashMap::new()).with_outline(outline());
    // The drop shown is after c in b, the gap is under y (120) and the card's bottom edge (130) is in it: the
    // geometry is asked on y's lower half, where x picks the level.
    let middle = t(None, Some("c"), Some("b"));
    assert_eq!(asked(&geometry, 110.0, false, 120.0, Some(&middle)), Some(119.0));
    let at = |x: f64| geometry.hit(10.0 + x, 119.0).and_then(|hit| hit.target);
    assert_eq!(at(9.0), Some(middle));
    assert_eq!(at(17.0), Some(t(None, Some("y"), Some("c"))));
    assert_eq!(at(1.0), Some(after("a")));
    // After the outermost group nothing holds the card: the gap is asked as before.
    assert_eq!(asked(&geometry, 110.0, false, 120.0, Some(&after("a"))), Some(120.0));
}

#[test]
fn a_gap_that_ends_no_group_is_asked_as_before() {
    let geometry = edge_geometry().with_outline(flat_outline());
    // Between two loose rows.
    assert_eq!(asked(&geometry, 70.0, false, 80.0, Some(&after("b"))), Some(80.0));
    // Right under an open header: the group's first place.
    let first = t(Some("m1"), None, Some("g"));
    assert_eq!(asked(&geometry, 110.0, false, 120.0, Some(&first)), Some(120.0));
    // Between two members: m1 does not end the group.
    let second = t(None, Some("m1"), Some("g"));
    assert_eq!(asked(&geometry, 130.0, false, 140.0, Some(&second)), Some(140.0));
    // Under the last member, the same question is held on the member's lower half...
    let last = t(None, Some("m2"), Some("g"));
    assert_eq!(asked(&geometry, 150.0, false, 160.0, Some(&last)), Some(159.0));
    // ...only while the edge is in the gap: past it the gap is taken out, over it the edge itself is asked.
    assert_eq!(asked(&geometry, 160.0, false, 160.0, Some(&last)), Some(160.0));
    assert_eq!(asked(&geometry, 135.0, false, 160.0, Some(&last)), Some(155.0));
    // Without the outline no rule reads the bottom edge, so nothing is held.
    assert_eq!(asked(&edge_geometry(), 150.0, false, 160.0, Some(&last)), Some(160.0));
}

/// A row of the list over a pinned group: it may join the group and never rests beside it, so the header's top
/// and bottom quarters, which mean "before" and "after" the group, were a band where no drop was shown.
#[test]
fn a_header_that_refuses_its_sides_takes_the_drop_into_its_group() {
    let table = |group: Acceptance| {
        HashMap::from([
            ("g".into(), group),
            ("w1".into(), accept(true, false, true, None)),
            ("m1".into(), accept(true, false, true, None)),
            ("w2".into(), accept(true, false, true, None)),
        ])
    };
    let joins = accept(false, true, false, None);
    let open = vec![
        slot("w1", None, rect(0.0), Kind::Row),
        slot("g", None, rect(20.0), Kind::Group),
        slot("m1", Some("g"), rect(40.0), Kind::Row),
        slot("w2", None, rect(60.0), Kind::Row),
    ];
    let geometry = Geometry::new(open, table(joins.clone()));
    assert_eq!(target_at(&geometry, 22.0), Some(into("g")));
    assert_eq!(target_at(&geometry, 30.0), Some(into("g")));
    // An open header's bottom quarter is its first member's place, as for any group.
    assert_eq!(target_at(&geometry, 38.0), Some(t(Some("m1"), None, Some("g"))));

    let mut header = slot("g", None, rect(20.0), Kind::Group);
    header.collapsed = true;
    let folded = vec![
        slot("w1", None, rect(0.0), Kind::Row),
        header,
        slot("w2", None, rect(40.0), Kind::Row),
    ];
    let geometry = Geometry::new(folded.clone(), table(joins));
    for y in [22.0, 30.0, 38.0] {
        assert_eq!(target_at(&geometry, y), Some(into("g")), "y {y}");
    }

    // A header that takes nothing stays refused, with its reason.
    let refused = accept(false, false, false, Some("cross_machine"));
    let hit = Geometry::new(folded, table(refused)).hit(100.0, 22.0);
    assert_eq!(hit.as_ref().and_then(|hit| hit.target.clone()), None);
    assert_eq!(hit.and_then(|hit| hit.refusal), Some("cross_machine".into()));
}

#[test]
fn the_indent_level_at_x() {
    let indent = Indent::new(8.0);
    // Level 0 shares level 1's x: the first half step is 0, the rest of the step 1, then one per step.
    assert_eq!(indent.level_at_x(0.0, 400.0, 0, 5), 0);
    assert_eq!(indent.level_at_x(3.9, 400.0, 0, 5), 0);
    assert_eq!(indent.level_at_x(4.0, 400.0, 0, 5), 1);
    assert_eq!(indent.level_at_x(8.0, 400.0, 0, 5), 2);
    assert_eq!(indent.level_at_x(16.0, 400.0, 0, 5), 3);
    // Clamped to the range.
    assert_eq!(indent.level_at_x(100.0, 400.0, 0, 3), 3);
    assert_eq!(indent.level_at_x(-100.0, 400.0, 2, 3), 2);
    // A zero step picks the range's low end.
    assert_eq!(Indent::new(0.0).level_at_x(50.0, 400.0, 1, 4), 1);
}

#[test]
fn the_indent_level_at_x_with_top_level_indent() {
    let indent = Indent { indents_top_level: true, ..Indent::new(8.0) };
    assert_eq!(indent.level_at_x(3.9, 400.0, 0, 5), 0);
    assert_eq!(indent.level_at_x(4.0, 400.0, 0, 5), 1);
    assert_eq!(indent.level_at_x(12.0, 400.0, 0, 5), 2);
}

#[test]
fn past_the_cap_the_deepest_level_wins() {
    let indent = Indent::new(8.0);
    // 166 pt wide: (166 - 150) / 8 = 2 steps fit.
    assert_eq!(indent.visual_cap(166.0), 2.0);
    assert_eq!(indent.level_at_x(16.0, 166.0, 0, 5), 5);
    assert_eq!(indent.level_at_x(8.0, 166.0, 0, 5), 2);
    // An unbounded width keeps the level cap and never traps.
    assert_eq!(indent.visual_cap(f64::MAX), 6.0);
    assert_eq!(indent.visual_cap(f64::INFINITY), 6.0);
    assert_eq!(indent.visual_cap(f64::NAN), 1.0);
    assert_eq!(indent.visual_cap(10.0), 1.0);
}

#[test]
fn a_cycle_in_the_group_tree_never_hangs() {
    let slots = vec![
        slot("p", Some("q"), rect(0.0), Kind::Group),
        slot("q", Some("p"), rect(20.0), Kind::Group),
    ];
    let geometry = Geometry::new(slots, HashMap::new()).with_outline(outline());
    assert!(geometry.hit(10.0, 38.0).is_some());
    assert!(geometry.slots().iter().all(|slot| geometry.level(slot) < 4));
}

#[test]
fn the_wire_shapes_round_trip() {
    let slot: Slot = serde_json::from_value(serde_json::json!({
        "key": "g", "item": "g", "section": "s",
        "frame": {"x": 0.0, "y": 20.0, "width": 200.0, "height": 20.0},
        "kind": "empty_group",
    }))
    .unwrap_or_else(|error| panic!("{error}"));
    assert_eq!(slot.kind, Kind::EmptyGroup);
    assert!(!slot.collapsed && slot.parent.is_none());
    let acceptance: Acceptance = serde_json::from_value(serde_json::json!({"into": true}))
        .unwrap_or_else(|error| panic!("{error}"));
    assert_eq!(acceptance, accept(false, true, false, None));
    assert_eq!(
        serde_json::to_value(first_in_section()).unwrap_or_else(|error| panic!("{error}")),
        serde_json::json!({"section": "s", "index": 0})
    );
    let indent: Indent = serde_json::from_value(serde_json::json!({"step": 8.0}))
        .unwrap_or_else(|error| panic!("{error}"));
    assert_eq!(indent, Indent::new(8.0));
}

// MARK: the line between two sections is one place (`under_the_row_over`)

/// The Pinned band ends with the folded group `f` 0..20; the list's `w1` 20..40 and `w2` 40..60 follow, as drawn
/// for a dragged pinned workspace: the band takes it beside the group and in it, the list refuses it. The
/// verifier's drive of 2026-12-08: under that group no gap stayed open, and drops went into it, out of sight.
#[test]
fn the_upper_half_of_the_lists_first_row_is_after_the_folded_group_that_ends_the_band() {
    let folded = Slot {
        section: "pinned".into(),
        collapsed: true,
        ..slot("f", None, rect(0.0), Kind::Group)
    };
    let slots = vec![
        folded,
        slot("w1", None, rect(20.0), Kind::Row),
        slot("w2", None, rect(40.0), Kind::Row),
    ];
    let table = HashMap::from([
        ("f".into(), accept(true, true, true, None)),
        ("w1".into(), accept(false, false, false, Some("pinned"))),
        ("w2".into(), accept(false, false, false, Some("pinned"))),
    ]);
    let geometry = Geometry::new(slots, table).with_outline(flat_outline());
    let at = |y: f64| geometry.hit(100.0, y).and_then(|hit| hit.target);
    let end = Target { section: "pinned".into(), ..after("f") };
    // The header as before: its middle drops into the group, its lower quarter after it.
    assert_eq!(at(10.0), Some(Target { section: "pinned".into(), ..into("f") }));
    assert_eq!(at(17.0), Some(end.clone()));
    // The same line, read on the row under it.
    assert_eq!(at(20.0), Some(end.clone()));
    assert_eq!(at(29.0), Some(end));
    // The row's lower half is a place in the list, and the next row has a list row over it: refused as before.
    assert_eq!(at(30.0), None);
    assert_eq!(at(45.0), None);
    let refused = geometry.hit(100.0, 30.0).and_then(|hit| hit.refusal);
    assert_eq!(refused.as_deref(), Some("pinned"));
}

#[test]
fn a_refused_place_is_read_on_the_row_over_it_only_across_two_sections() {
    // The list begins with its own header (more machines than one): its upper half is the band's end too.
    let band = |key: &str, y: f64| Slot {
        section: "pinned".into(),
        ..slot(key, None, rect(y), Kind::Row)
    };
    let slots = vec![
        band("p", 0.0),
        slot("s", None, rect(20.0), Kind::Section),
        slot("w1", None, rect(40.0), Kind::Row),
    ];
    let table = HashMap::from([
        ("p".into(), accept(true, false, true, None)),
        ("s".into(), accept(false, false, false, Some("pinned"))),
        ("w1".into(), accept(false, false, false, Some("pinned"))),
    ]);
    let geometry = Geometry::new(slots, table).with_outline(flat_outline());
    let at = |y: f64| geometry.hit(100.0, y).and_then(|hit| hit.target);
    assert_eq!(at(29.0), Some(Target { section: "pinned".into(), ..after("p") }));
    assert_eq!(at(30.0), None);
    assert_eq!(at(45.0), None);
    // Inside one section the two rows at a line mean one place, and the table has refused it (this one takes
    // "after `m`" and refuses "before `p`" on purpose).
    let slots = vec![
        slot("g", None, rect(0.0), Kind::Group),
        slot("m", Some("g"), rect(20.0), Kind::Row),
        slot("p", None, rect(40.0), Kind::Row),
    ];
    let table = HashMap::from([
        ("g".into(), accept(false, true, false, None)),
        ("m".into(), accept(true, false, true, None)),
        ("p".into(), accept(false, false, false, Some("pinned"))),
    ]);
    let geometry = Geometry::new(slots, table).with_outline(flat_outline());
    let at = |y: f64| geometry.hit(100.0, y).and_then(|hit| hit.target);
    assert_eq!(at(35.0), Some(t(None, Some("m"), Some("g"))));
    assert_eq!(at(45.0), None);
}
