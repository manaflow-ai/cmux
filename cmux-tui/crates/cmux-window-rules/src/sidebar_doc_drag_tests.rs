//! Mirrors the app's `SidebarDragGeometryGroupDropTests` and `SidebarDragGeometryEdgeReorderTests`.
use super::*;

fn rect(y: f64, height: f64) -> Frame {
    Frame { x: 0.0, y, width: 200.0, height }
}

fn slot(key: &str, parent: Option<&str>, y: f64, height: f64, kind: SlotKind) -> Slot {
    Slot {
        key: key.into(),
        item: (kind != SlotKind::Section).then(|| key.into()),
        section: "s".into(),
        parent: parent.map(String::from),
        frame: rect(y, height),
        kind,
        collapsed: false,
    }
}

fn accept(before: bool, into: bool, after: bool, refusal: Option<&str>) -> Acceptance {
    Acceptance { before, into, after, refusal: refusal.map(String::from), ..Default::default() }
}

fn t(before: Option<&str>, after: Option<&str>, parent: Option<&str>) -> Target {
    Target {
        section: "s".into(),
        parent: parent.map(String::from),
        before: before.map(String::from),
        after: after.map(String::from),
        index: None,
    }
}

fn first_in_section() -> Target {
    Target { section: "s".into(), index: Some(0), ..Target::default() }
}

/// Home's section header 0..20; loose `w1` 20..40; group `g1` 40..60 with `m1`
/// 60..80 and `m2` 80..100; group `g2` 100..120 with `m3` 120..140.
fn group_slots() -> Vec<Slot> {
    vec![
        slot("s", None, 0.0, 20.0, SlotKind::Section),
        slot("w1", None, 20.0, 20.0, SlotKind::Row),
        slot("g1", None, 40.0, 20.0, SlotKind::Group),
        slot("m1", Some("g1"), 60.0, 20.0, SlotKind::Row),
        slot("m2", Some("g1"), 80.0, 20.0, SlotKind::Row),
        slot("g2", None, 100.0, 20.0, SlotKind::Group),
        slot("m3", Some("g2"), 120.0, 20.0, SlotKind::Row),
    ]
}

/// What `drag_begin` gives for a dragged group: no member row and no header's middle takes it.
fn group_drag() -> HashMap<String, Acceptance> {
    let nesting = || accept(false, false, false, Some("nesting"));
    HashMap::from([
        ("s".into(), accept(false, true, false, None)),
        ("w1".into(), accept(true, false, true, None)),
        ("g1".into(), accept(true, false, true, None)),
        ("m1".into(), nesting()),
        ("m2".into(), nesting()),
        ("g2".into(), accept(true, false, true, None)),
        ("m3".into(), nesting()),
    ])
}

fn probe(y: f64, table: HashMap<String, Acceptance>) -> Option<Hit> {
    Geometry::new(&group_slots(), table).hit(100.0, y)
}

#[test]
fn dragged_group_drops_between_groups() {
    let cases = [
        // A member row in the upper half of g1's block (40..100): before g1.
        (65.0, t(Some("g1"), None, None)),
        // The lower half: after g1, between g1 and g2.
        (85.0, t(None, Some("g1"), None)),
        // g1's header middle and its bottom band: before g1.
        (50.0, t(Some("g1"), None, None)),
        (58.0, t(Some("g1"), None, None)),
        (42.0, t(Some("g1"), None, None)),
        // The last group's last member: after g2, the list's end.
        (135.0, t(None, Some("g2"), None)),
        (110.0, t(Some("g2"), None, None)),
        // A loose row keeps its halves.
        (25.0, t(Some("w1"), None, None)),
        (35.0, t(None, Some("w1"), None)),
        // The section header: first in the section.
        (5.0, first_in_section()),
    ];
    for (y, expected) in cases {
        let hit = probe(y, group_drag()).expect("a hit");
        assert_eq!(hit.target, Some(expected), "y = {y}");
        assert_eq!(hit.refusal, None, "y = {y}");
    }
}

#[test]
fn every_gap_between_groups_is_reachable() {
    let geometry = Geometry::new(&group_slots(), group_drag());
    let targets: Vec<Target> =
        (0..140).filter_map(|y| geometry.hit(100.0, f64::from(y)).and_then(|h| h.target)).collect();
    assert_eq!(targets.len(), 140);
    for expected in [
        first_in_section(),
        t(None, Some("w1"), None),
        t(None, Some("g1"), None),
        t(Some("g2"), None, None),
        t(None, Some("g2"), None),
    ] {
        assert!(targets.contains(&expected), "{expected:?}");
    }
    assert!(targets.iter().all(|target| target.parent.is_none()));
}

#[test]
fn dragged_workspace_still_drops_into_and_inside_groups() {
    // An empty table: every place takes it.
    let into = probe(50.0, HashMap::new()).expect("a hit");
    assert_eq!(into.target, Some(t(None, None, Some("g1"))));
    let inside = probe(65.0, HashMap::new()).expect("a hit");
    assert_eq!(inside.target, Some(t(Some("m1"), None, Some("g1"))));
    let out = probe(25.0, HashMap::new()).expect("a hit");
    assert_eq!(out.target, Some(t(Some("w1"), None, None)));
}

#[test]
fn group_that_takes_nothing_stays_refused() {
    let mut table = group_drag();
    table.insert("g1".into(), accept(false, false, false, Some("cross_machine")));
    let refused = probe(65.0, table).expect("a hit");
    assert_eq!(refused.target, None);
    assert_eq!(refused.refusal.as_deref(), Some("nesting"));
}

#[test]
fn no_slots_no_hit() {
    assert_eq!(Geometry::new(&[], HashMap::new()).hit(0.0, 0.0), None);
}

#[test]
fn open_header_bottom_quarter_goes_before_its_first_member() {
    let hit = probe(58.0, HashMap::new()).expect("a hit");
    assert_eq!((hit.slot.key.as_str(), hit.zone), ("m1", Zone::Before));
    assert_eq!(hit.target, Some(t(Some("m1"), None, Some("g1"))));
}

#[test]
fn tiles_split_left_and_right_and_pick_by_x() {
    let tile = |key: &str, x: f64| Slot {
        frame: Frame { x, y: 0.0, width: 50.0, height: 20.0 },
        ..slot(key, None, 0.0, 20.0, SlotKind::Tile)
    };
    let geometry = Geometry::new(&[tile("a", 0.0), tile("b", 50.0)], HashMap::new());
    let left = geometry.hit(10.0, 5.0).expect("a hit");
    assert_eq!((left.slot.key.as_str(), left.zone), ("a", Zone::Before));
    let right = geometry.hit(90.0, 5.0).expect("a hit");
    assert_eq!((right.slot.key.as_str(), right.zone), ("b", Zone::After));
}

#[test]
fn beside_takes_the_slot_and_section_goes_first() {
    let geometry = Geometry::new(&group_slots(), group_drag());
    let before = geometry.beside("g1", false).expect("accepted");
    assert_eq!(before.target, Some(t(Some("g1"), None, None)));
    assert_eq!(geometry.beside("s", true).expect("accepted").target, Some(first_in_section()));
    // A member row refuses; an unknown key has no slot.
    assert_eq!(geometry.beside("m1", false), None);
    assert_eq!(geometry.beside("nope", false), None);
}

/// The list without the dragged card: section header 0..20; `a` 20..40; tall
/// `b` 40..80; `c` 80..100; group `g` 100..120 with `m1` 120..140, `m2` 140..160.
fn edge_geometry() -> Geometry {
    Geometry::new(
        &[
            slot("s", None, 0.0, 20.0, SlotKind::Section),
            slot("a", None, 20.0, 20.0, SlotKind::Row),
            slot("b", None, 40.0, 40.0, SlotKind::Row),
            slot("c", None, 80.0, 20.0, SlotKind::Row),
            slot("g", None, 100.0, 20.0, SlotKind::Group),
            slot("m1", Some("g"), 120.0, 20.0, SlotKind::Row),
            slot("m2", Some("g"), 140.0, 20.0, SlotKind::Row),
        ],
        HashMap::new(),
    )
}

/// `Some(Some(target))`: a drop; `None`: the drop stays as it was.
fn edge(
    top: f64,
    height: f64,
    up: bool,
    gap_y: f64,
    current: Option<&Target>,
    reversing: bool,
) -> Option<Option<Target>> {
    let geometry = edge_geometry();
    let y =
        geometry.edge_y(top, top + height, 100.0, up, Some(gap_y), height, current, reversing)?;
    Some(geometry.hit(100.0, y).and_then(|h| h.target))
}

fn some(target: Target) -> Option<Option<Target>> {
    Some(Some(target))
}

#[test]
fn a_card_at_rest_stays() {
    assert_eq!(edge(80.0, 20.0, true, 80.0, None, false), some(t(Some("c"), None, None)));
    assert_eq!(edge(80.0, 20.0, false, 80.0, None, false), some(t(Some("c"), None, None)));
}

#[test]
fn up_swaps_when_the_top_edge_passes_the_middle_above() {
    assert_eq!(edge(61.0, 20.0, true, 80.0, None, false), some(t(None, Some("b"), None)));
    assert_eq!(edge(59.0, 20.0, true, 80.0, None, false), some(t(Some("b"), None, None)));
}

#[test]
fn down_swaps_when_the_bottom_edge_passes_the_middle_below() {
    assert_eq!(edge(59.0, 20.0, false, 40.0, None, false), some(t(Some("b"), None, None)));
    assert_eq!(edge(61.0, 20.0, false, 40.0, None, false), some(t(None, Some("b"), None)));
}

#[test]
fn a_tall_card_moves_by_its_leading_edge() {
    assert_eq!(edge(89.0, 60.0, false, 80.0, None, false), some(t(Some("c"), None, None)));
    assert_eq!(edge(91.0, 60.0, false, 80.0, None, false), some(t(None, Some("c"), None)));
    assert_eq!(edge(31.0, 60.0, true, 40.0, None, false), some(t(None, Some("a"), None)));
    assert_eq!(edge(29.0, 60.0, true, 40.0, None, false), some(t(Some("a"), None, None)));
}

#[test]
fn a_member_moves_up_inside_its_group() {
    assert_eq!(edge(131.0, 20.0, true, 140.0, None, false), some(t(None, Some("m1"), Some("g"))));
    assert_eq!(edge(129.0, 20.0, true, 140.0, None, false), some(t(Some("m1"), None, Some("g"))));
}

#[test]
fn turning_back_needs_the_margin() {
    let swapped = t(Some("b"), None, None);
    let margin = hysteresis(40.0);
    // Just past the middle: held.
    assert_eq!(edge(61.0, 20.0, false, 40.0, Some(&swapped), true), None);
    // Past the middle by the margin: back after b.
    assert_eq!(
        edge(61.0 + margin, 20.0, false, 40.0, Some(&swapped), true),
        some(t(None, Some("b"), None))
    );
    // Still moving the way it swapped: no margin.
    assert_eq!(
        edge(61.0, 20.0, false, 40.0, Some(&swapped), false),
        some(t(None, Some("b"), None))
    );
}

#[test]
fn hysteresis_and_base_y_bounds() {
    assert_eq!(hysteresis(20.0), 4.0);
    assert_eq!(hysteresis(100.0), MAX_HYSTERESIS);
    assert_eq!(hysteresis(-5.0), 0.0);
    assert_eq!(base_y(50.0, None, 20.0), 50.0);
    assert_eq!(base_y(30.0, Some(40.0), 20.0), 30.0);
    assert_eq!(base_y(70.0, Some(40.0), 20.0), 50.0);
    assert_eq!(base_y(45.0, Some(40.0), 20.0), 40.0);
}
