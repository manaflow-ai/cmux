//! A group's header as a dragged card's centre reads it ([`Geometry::edge_y`], the header's own file), walked a
//! point at a time on the app's Default rows (30 tall, 2 apart: a row is 32 points from the next).
//!
//! Seen 2026-12-09: a workspace carried down in a steady drag onto a folded group's header read "after the
//! group" at the release. From below, read from the rule and not seen in an app: a card with its centre on
//! the middle of a header had its top on the header's top edge, which the row rule reads "before the group".

use super::*;

const X: f64 = 100.0;
const ROW: SlotKind = SlotKind::Row;
const GROUP: SlotKind = SlotKind::Group;

type Places<'a> = &'a [(&'static str, Vec<Target>)];

/// `drop` by the place it means in `places` (each name with the drops that mean it); "else" for any other.
fn named(places: Places<'_>, drop: Option<&Target>) -> &'static str {
    let found = drop.and_then(|drop| places.iter().find(|(_, same)| same.contains(drop)));
    found.map_or("else", |(name, _)| *name)
}

/// Drags to `top` a point at a time: each place and for how many points it was held.
fn travel(drag: &mut Drag<'_>, places: Places<'_>, top: f64) -> Vec<(&'static str, usize)> {
    let held: Vec<&'static str> =
        drag.walk(top, X).iter().map(|drop| named(places, drop.as_ref())).collect();
    runs(&held)
}

/// `rows` on the app's Default rows, the groups named in `folded` drawn folded, every drop taken.
fn list(rows: &[Listed<'_>], folded: &[&str]) -> Geometry {
    let mut slots = sized(rows, DEFAULT_ROWS);
    for slot in &mut slots {
        slot.collapsed = folded.contains(&slot.key.as_str());
    }
    listed(&slots)
}

/// `a`, `b` and the group `g` (64 to 94), then: folded, the rows `w`, `z`, `y`; open, its members `m1`, `m2`
/// and the row `w`.
fn around_a_group(open: bool) -> Geometry {
    if open {
        let rows = [
            ("a", ROW, None),
            ("b", ROW, None),
            ("g", GROUP, None),
            ("m1", ROW, Some("g")),
            ("m2", ROW, Some("g")),
            ("w", ROW, None),
        ];
        return list(&rows, &[]);
    }
    let rows = [
        ("a", ROW, None),
        ("b", ROW, None),
        ("g", GROUP, None),
        ("w", ROW, None),
        ("z", ROW, None),
        ("y", ROW, None),
    ];
    list(&rows, &["g"])
}

/// The places around `g`: `into` it, `before` it, and `under` its header (after a folded group, first in an
/// open one).
fn places_around(open: bool) -> Vec<(&'static str, Vec<Target>)> {
    let under = if open {
        vec![before("m1", Some("g"))]
    } else {
        vec![after("g", None), before("w", None)]
    };
    vec![
        ("into", vec![into("g")]),
        ("before", vec![before("g", None), after("b", None)]),
        ("under", under),
    ]
}

/// From below onto the middle. The card comes up from two rows under the header. Its top lights the header a
/// quarter in, as before, and the header stays lit while the card's centre is on its middle half: with the
/// centre on the header's middle (the card's top at 64) the drop is into the group. Past the band the place
/// before the group keeps ten points before the row above gives way.
///
/// Before, the header was lit for the 15 points the card's top was on its middle half, and with the centre on
/// the header's middle the card's top was on the header's top edge: "before the group".
#[test]
fn a_card_brought_up_onto_the_middle_of_a_header_is_into_the_group() {
    for open in [false, true] {
        let geometry = around_a_group(open);
        let places = places_around(open);
        let start = if open { before("m2", Some("g")) } else { before("z", None) };
        let mut drag = Drag::held_sized(&geometry, start, DEFAULT_ROWS);
        assert_eq!(drag.top, 128.0);
        let up = travel(&mut drag, &places, 64.0);
        assert_eq!(up, [("else", 17), ("under", 24), ("into", 23)], "open {open}");
        assert_eq!(drag.current, Some(into("g")), "open {open}: the centre on the header's middle");
        let on = travel(&mut drag, &places, 40.0);
        assert_eq!(on, [("into", 7), ("before", 10), ("else", 7)], "open {open}");
    }
}

/// From above, a steady drag. The card comes down from over the row above the header, with its gap over the
/// header: the header is drawn a row lower (96 to 126). The card's bottom lights it a quarter in, the gap
/// closes, and the header slides up a row from under the still card. The card stays into the group: a point
/// either way flips nothing, and so on down while its bottom is on the band as it was drawn when the card came
/// (to 118.5: the card's top at 88, six points short of clear of the header). Then the place right under the
/// header (after a folded group, first in an open one) for 24 points, a card resting in the gap there among
/// them (its top at 96), then the row after.
///
/// Before, the move after the header lit read the row that had slid under the card: under a folded group
/// "after the group" (38 points of it, and one of "into the group").
#[test]
fn a_header_that_slides_up_from_under_a_card_keeps_it() {
    for open in [false, true] {
        let geometry = around_a_group(open);
        let places = places_around(open);
        let mut drag = Drag::held_sized(&geometry, before("b", None), DEFAULT_ROWS);
        assert_eq!(drag.top, 32.0);
        let down = travel(&mut drag, &places, 74.0);
        assert_eq!(down, [("else", 16), ("before", 25), ("into", 1)], "open {open}");
        for top in [73.0, 74.0, 75.0, 74.0] {
            assert_eq!(drag.moved(top, X), Some(&into("g")), "open {open}: a point, to {top}");
        }
        let on = travel(&mut drag, &places, 88.0);
        assert_eq!(on, [("into", 14)], "open {open}");
        let past = travel(&mut drag, &places, 120.0);
        assert_eq!(past, [("under", 24), ("else", 8)], "open {open}");
        // Three points a move, as a hand carries it, to the band's far end as it was drawn.
        let mut drag = Drag::held_sized(&geometry, before("b", None), DEFAULT_ROWS);
        let mut top = 32.0;
        while top < 86.0 {
            top = (top + 3.0_f64).min(86.0);
            drag.moved(top, X);
        }
        assert_eq!(drag.current, Some(into("g")), "open {open}: three points a move");
    }
}

/// Two folded groups, one right under the other (`u` 32 to 62, `l` 64 to 94). Coming up each is lit from its
/// band's far end to the card's centre leaving the band, and the place between them holds while the centre is
/// between the two bands; the card's top lights the upper header from nowhere in there. Coming down each is lit
/// while the card's bottom is on its band as drawn when the card came, and the place between them is the
/// points from the upper band's end to the lower band's start. 17 points either way.
///
/// Before, coming down the upper header was lit for one move and the lower one at once after it.
#[test]
fn between_two_headers_the_place_between_them_keeps_its_room() {
    let rows = [
        ("a", ROW, None),
        ("u", GROUP, None),
        ("l", GROUP, None),
        ("w", ROW, None),
        ("z", ROW, None),
    ];
    let geometry = list(&rows, &["u", "l"]);
    let places = vec![
        ("into u", vec![into("u")]),
        ("into l", vec![into("l")]),
        ("between", vec![before("l", None), after("u", None)]),
        ("above", vec![before("u", None), after("a", None)]),
        ("under", vec![after("l", None), before("w", None)]),
    ];
    let mut drag = Drag::held_sized(&geometry, before("z", None), DEFAULT_ROWS);
    let up = travel(&mut drag, &places, 10.0);
    let wanted = [
        ("else", 17),
        ("under", 24),
        ("into l", 30),
        ("between", 17),
        ("into u", 15),
        ("above", 10),
        ("else", 5),
    ];
    assert_eq!(up, wanted, "coming up");
    let mut drag = Drag::held_sized(&geometry, before("a", None), DEFAULT_ROWS);
    let down = travel(&mut drag, &places, 120.0);
    let wanted = [
        ("else", 16),
        ("above", 25),
        ("into u", 15),
        ("between", 17),
        ("into l", 15),
        ("under", 24),
        ("else", 8),
    ];
    assert_eq!(down, wanted, "coming down");
}

/// A folded group's header right under another group's end (`m2`, the last member of `g1`, 96 to 126; `g2`
/// 128 to 158). Coming up off the header the card has passed the lines that part the two places of that end,
/// so the points left before `m2` gives way are shared: the place between the groups first, then last in the
/// upper group. Neither is skipped. A card that turns back down from the place between keeps it until the
/// end's own line has it, and on to the header.
///
/// Before the header rule the two places had 8 and 17 points on the way up.
#[test]
fn up_off_a_header_under_a_groups_end_both_places_of_the_end_are_reached() {
    let rows = [
        ("a", ROW, None),
        ("g1", GROUP, None),
        ("m1", ROW, Some("g1")),
        ("m2", ROW, Some("g1")),
        ("g2", GROUP, None),
        ("w", ROW, None),
        ("z", ROW, None),
    ];
    let geometry = list(&rows, &["g2"]);
    let places = vec![
        ("into", vec![into("g2")]),
        ("between", vec![after("g1", None), before("g2", None)]),
        ("last", vec![after("m2", Some("g1"))]),
        ("under", vec![after("g2", None), before("w", None)]),
    ];
    let mut drag = Drag::held_sized(&geometry, before("z", None), DEFAULT_ROWS);
    assert_eq!(drag.top, 192.0);
    let up = travel(&mut drag, &places, 100.0);
    let wanted =
        [("else", 17), ("under", 24), ("into", 30), ("between", 5), ("last", 5), ("else", 11)];
    assert_eq!(up, wanted, "coming up");
    let mut drag = Drag::held_sized(&geometry, before("z", None), DEFAULT_ROWS);
    travel(&mut drag, &places, 118.0);
    assert_eq!(drag.current, Some(before("g2", None)));
    assert_eq!(travel(&mut drag, &places, 150.0), [("between", 32)], "turned back down");
}

/// A folded group that is the last member of an open group (`g` in `p`, 96 to 126, then the row `w`). Coming
/// down off where the header's band was drawn, the card is last in the outer group while the end's own line
/// has it there, then after that group, as at every group's end.
///
/// Before the header rule the header was lit for one move, and the two places had 29 and 24 points.
#[test]
fn down_off_a_folded_group_that_ends_its_group_both_places_of_the_end_are_reached() {
    let rows = [
        ("a", ROW, None),
        ("p", GROUP, None),
        ("m1", ROW, Some("p")),
        ("g", GROUP, Some("p")),
        ("w", ROW, None),
        ("z", ROW, None),
    ];
    let geometry = list(&rows, &["g"]);
    let places = vec![
        ("into", vec![into("g")]),
        ("above", vec![after("m1", Some("p")), before("g", Some("p"))]),
        ("last", vec![after("g", Some("p"))]),
        ("after", vec![after("p", None), before("w", None)]),
    ];
    let mut drag = Drag::held_sized(&geometry, before("m1", Some("p")), DEFAULT_ROWS);
    assert_eq!(drag.top, 64.0);
    let down = travel(&mut drag, &places, 170.0);
    let wanted =
        [("else", 16), ("above", 25), ("into", 15), ("last", 15), ("after", 24), ("else", 11)];
    assert_eq!(down, wanted);
}

/// A pinned group's header for a row with no pin: its sides refuse the row and its group takes it, so the
/// card's edge lights the whole header, as before. The centre keeps it lit over the header's middle half as on
/// any header: with the centre ten points into the header from above (the card's top at 27) the drop is into
/// the group.
///
/// Before, the header went out when the card's top left it (at 32), with the centre on the header's middle.
#[test]
fn a_header_whose_sides_refuse_the_row_is_lit_by_the_centre_over_its_middle_half() {
    let rows = [("x", ROW, None), ("g", GROUP, None), ("w", ROW, None), ("z", ROW, None)];
    let mut slots = sized(&rows, DEFAULT_ROWS);
    for slot in &mut slots {
        slot.collapsed = slot.key == "g";
    }
    let mut table = HashMap::new();
    table.insert("x".to_owned(), acc(false, false, false, Some("pinned")));
    table.insert("g".to_owned(), acc(false, true, false, None));
    table.insert("w".to_owned(), acc(true, false, true, None));
    table.insert("z".to_owned(), acc(true, false, true, None));
    let mut geometry = Geometry::new(&slots, table);
    geometry.outline = Some(flat_outline());
    let places = vec![("into", vec![into("g")]), ("under", vec![before("w", None)])];
    let mut drag = Drag::held_sized(&geometry, before("z", None), DEFAULT_ROWS);
    assert_eq!(drag.top, 96.0);
    let up = travel(&mut drag, &places, 25.0);
    assert_eq!(up, [("else", 17), ("under", 15), ("into", 39)]);
    assert_eq!(drag.moved(27.0, X), Some(&into("g")));
}

/// Its own place first. A row pressed right over a header or right under it, carried onto the header until it
/// is lit and brought back to the point it was pressed at, holds its own place again there, as before the header
/// rule, though the header has slid up under the card (its centre is on the header's middle) or is lit beside
/// it. Beside a header under a plain row, and beside one under a group's end.
#[test]
fn a_row_brought_back_to_where_it_was_pressed_beside_a_header_holds_its_own_place() {
    let ends = [
        ("a", ROW, None),
        ("g1", GROUP, None),
        ("m1", ROW, Some("g1")),
        ("m2", ROW, Some("g1")),
        ("g", GROUP, None),
        ("w", ROW, None),
        ("z", ROW, None),
    ];
    // The list, the row's own place, and the card's top where it turns back.
    let cases = [
        (around_a_group(false), before("g", None), 80.0),
        (around_a_group(false), before("w", None), 80.0),
        (list(&ends, &["g"]), after("m2", Some("g1")), 156.0),
        (list(&ends, &["g"]), before("w", None), 144.0),
    ];
    for (mut geometry, home, turn) in cases {
        geometry.home = Some(home.clone());
        let mut drag = Drag::held_sized(&geometry, home.clone(), DEFAULT_ROWS);
        let pressed = drag.top;
        drag.walk(turn, X);
        assert_eq!(drag.current, Some(into("g")), "{home:?}: the header is lit at the turn");
        drag.walk(pressed, X);
        assert_eq!(drag.current, Some(home.clone()), "{home:?}: back where it was pressed");
    }
}

/// A card of two rows is held at one of them, and its centre is not where the hand is: the row rule alone
/// reads it, as before. Its bottom lights the header, and the next move reads the row under its bottom.
#[test]
fn a_card_of_more_than_one_row_is_read_by_its_edge_alone() {
    let geometry = around_a_group(false);
    let mut drag = Drag::held_sized(&geometry, before("b", None), (62.0, 2.0));
    drag.walk(74.0, X);
    assert_eq!(drag.current, Some(into("g")));
    assert_eq!(drag.moved(75.0, X), Some(&before("z", None)));
}
