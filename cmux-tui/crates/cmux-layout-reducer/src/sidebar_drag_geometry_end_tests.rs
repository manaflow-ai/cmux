//! A pinned group's end beside an unpinned one's, for a row with no pin: such a row is taken in a pinned group
//! and never beside it among the pinned rows, so no drop "after the group" names the place under it.
//!
//! Filmed 2026-12-08: the last member of an open pinned group that ended the pinned rows, carried past the
//! group's end and brought back to the point it was pressed at, left its group at the release. With another
//! pinned group under it, it went into that group. The same travel at an unpinned group's end moved nothing.

use super::*;

const BAND: &str = "pinned";
const LIST: &str = "list";
const X: f64 = 100.0;

/// `target` in `section`.
fn at(section: &str, target: Target) -> Target {
    Target { section: section.to_owned(), ..target }
}

/// What the open group `g` (members `m1` and `m2`) is, and what follows it.
#[derive(Clone, Copy, Debug, PartialEq)]
enum End {
    /// A pinned group that ends the pinned rows: under it the list's first row `w`, then the list's group `n`.
    PinnedLast,
    /// A pinned group with the open pinned group `k` right under it.
    PinnedOverPinned,
    /// A group of the list with the list's row `w` under it: the control.
    Unpinned,
}

const ENDS: [End; 3] = [End::PinnedLast, End::PinnedOverPinned, End::Unpinned];

impl End {
    fn section(self) -> &'static str {
        if self == End::Unpinned { LIST } else { BAND }
    }

    /// The drop that makes a row `g`'s last member: the own place of the member lifted from under `m2`.
    fn last(self) -> Target {
        at(self.section(), after("m2", Some("g")))
    }

    /// The list as drawn for a dragged row with no pin, that row out, as the base of a drag whose rows the app
    /// named `home` for: `m2` is the fourth row and what follows the group the fifth.
    fn geometry(self, rows: (f64, f64), home: &Target) -> Geometry {
        let own = self.section();
        let mut listed: Vec<(&str, &str, SlotKind, Option<&str>)> = vec![
            ("p", own, SlotKind::Row, None),
            ("g", own, SlotKind::Group, None),
            ("m1", own, SlotKind::Row, Some("g")),
            ("m2", own, SlotKind::Row, Some("g")),
        ];
        if self == End::PinnedOverPinned {
            listed.extend([
                ("k", BAND, SlotKind::Group, None),
                ("k1", BAND, SlotKind::Row, Some("k")),
            ]);
            listed.push(("w", LIST, SlotKind::Row, None));
        } else {
            listed.push(("w", LIST, SlotKind::Row, None));
            listed.extend([
                ("n", LIST, SlotKind::Group, None),
                ("n1", LIST, SlotKind::Row, Some("n")),
            ]);
        }
        let pinned = self != End::Unpinned;
        let mut table = HashMap::new();
        let mut slots = Vec::new();
        for (index, (key, section, kind, parent)) in listed.into_iter().enumerate() {
            let mut row = slot(key, kind, parent, index as f64 * (rows.0 + rows.1), rows.0);
            row.section = section.to_owned();
            slots.push(row);
            let takes = match key {
                "p" if pinned => acc(false, false, false, Some("pinned")),
                "g" | "k" if pinned => acc(false, true, false, None),
                "g" | "n" => acc(true, true, true, None),
                _ => acc(true, false, true, None),
            };
            table.insert(key.to_owned(), takes);
        }
        let mut geometry = Geometry::new(&slots, table);
        geometry.outline = Some(flat_outline());
        geometry.home = Some(home.clone());
        geometry
    }

    /// A drop by the place it means: `last` in the group, `under` it (first in the list; after an unpinned
    /// group), into the `next` pinned group, or another place.
    fn place(self, drop: Option<&Target>) -> &'static str {
        let under = [at(LIST, before("w", None)), at(LIST, after("g", None))];
        match drop {
            Some(drop) if *drop == self.last() => "last",
            Some(drop) if self != End::PinnedOverPinned && under.contains(drop) => "under",
            Some(drop) if *drop == at(BAND, into("k")) => "next",
            _ => "else",
        }
    }

    fn places(self, drops: &[Option<Target>]) -> Vec<&'static str> {
        drops.iter().map(|drop| self.place(drop.as_ref())).collect()
    }
}

/// Own place kept. The last member, carried past its group's end and brought back, is the last member again
/// once the card is back in the gap it left (96 to 120: its top at 100 and above), whatever follows the group,
/// and a card that lands there in one move reads the same.
///
/// Before, under a pinned group that ended the pinned rows the card at the point it was pressed at read "first
/// in the list"; over the header of a pinned group right under its own it read "into that group".
#[test]
fn a_groups_last_member_carried_past_the_end_and_back_is_the_last_member_again() {
    for end in ENDS {
        let home = end.last();
        let geometry = end.geometry((H, S), &home);
        for turn in [112.0, 150.0] {
            let mut drag = Drag::held(&geometry, home.clone());
            assert_eq!(drag.top, 96.0);
            let out = end.places(&drag.walk(turn, X));
            assert_ne!(out.last(), Some(&"last"), "{end:?}, turn at {turn}: {:?}", runs(&out));
            let back = runs(&end.places(&drag.walk(96.0, X)));
            assert_eq!(back.last(), Some(&("last", 5)), "{end:?}, turn at {turn}: {back:?}");
            assert_eq!(drag.moved(96.0, X), Some(&home), "{end:?}, turn at {turn}");
        }
        for from in [40.0, 150.0] {
            for top in [93.0, 96.0, 99.0] {
                let mut drag = Drag::held(&geometry, home.clone());
                drag.walk(from, X);
                assert_eq!(drag.moved(top, X), Some(&home), "{end:?}: from {from} to {top}");
            }
        }
    }
}

/// Out past the end. Under a pinned group that ends the pinned rows the place is "first in the list", read by
/// the same two lines as the place after an unpinned group: last in the group while the card's centre is over
/// the gap (13 points), then under it until the centre is past the middle of the row that follows (10 points).
/// Right over another pinned group no place lies between the two, and past the gap that group takes the row.
///
/// Before, the pinned group's member went from "last in its group" to "second in the list": first in the list
/// was read only coming up.
#[test]
fn past_a_pinned_groups_end_the_place_under_it_is_read_as_under_any_group() {
    let path = |end: End| {
        let home = end.last();
        let geometry = end.geometry((H, S), &home);
        let mut drag = Drag::held(&geometry, home);
        runs(&end.places(&drag.walk(119.0, X)))
    };
    assert_eq!(path(End::Unpinned), [("last", 13), ("under", 10)]);
    assert_eq!(path(End::PinnedLast), [("last", 13), ("under", 10)]);
    let over_pinned = path(End::PinnedOverPinned);
    assert_eq!(over_pinned.first(), Some(&("last", 13)), "{over_pinned:?}");
    assert_eq!(over_pinned.get(1).map(|run| run.0), Some("next"), "{over_pinned:?}");
}

/// Six points past the end line, on the app's Default rows, as filmed: the last member is pressed at its middle,
/// carried slowly to 4 points above its group's end line (a point under the member's bottom edge), rested, then
/// to 6 points past that line and let go. At the first rest the card has come down 12 and is in its own place.
/// At the second it has come down 22 and its centre is past the gap: the place is the one under the group, and
/// its gap is the gap the card left, so no row moves under the still pointer.
///
/// Before, at a pinned group that ended the pinned rows the second rest read "after the list's first row": that
/// row slid up into the member's slot and the pointer stood on what followed it.
#[test]
fn six_points_past_its_groups_end_line_no_row_moves_under_the_card() {
    let rest = 4.0 * (DEFAULT_ROWS.0 + DEFAULT_ROWS.1);
    for end in ENDS {
        let home = end.last();
        let geometry = end.geometry(DEFAULT_ROWS, &home);
        let mut drag = Drag::held_sized(&geometry, home.clone(), DEFAULT_ROWS);
        assert_eq!(drag.top, rest);
        let near = end.places(&drag.walk(rest + 12.0, X));
        assert!(near.iter().all(|place| *place == "last"), "{end:?}: {:?}", runs(&near));
        if end == End::PinnedOverPinned {
            continue;
        }
        drag.walk(rest + 22.0, X);
        assert_eq!(end.place(drag.current.as_ref()), "under", "{end:?}");
        assert_eq!(drag.current.as_ref().and_then(|drop| drag.gap(drop)), Some(rest), "{end:?}");
    }
}

/// The mirror: the list's first row, right under a pinned group, is pressed and moved up. It keeps its own place
/// for a press's travel (7 points), is the group's last after that, and is first in the list again once brought
/// back clear of the last member (92), as the row under an unpinned group.
///
/// Before, it read "last in the pinned group" at the first point of its travel.
#[test]
fn the_lists_first_row_under_a_pinned_group_joins_it_as_under_any_group() {
    for end in [End::PinnedLast, End::Unpinned] {
        let home = at(LIST, before("w", None));
        let geometry = end.geometry((H, S), &home);
        let mut drag = Drag::held(&geometry, home);
        let up = runs(&end.places(&drag.walk(89.0, X)));
        assert_eq!(up, [("under", 7)], "{end:?}");
        assert_eq!(end.place(drag.moved(88.0, X)), "last", "{end:?}");
        let back = runs(&end.places(&drag.walk(96.0, X)));
        assert_eq!(back.last(), Some(&("under", 5)), "{end:?}: {back:?}");
        assert_eq!(end.place(drag.moved(96.0, X)), "under", "{end:?}");
    }
}

/// The pinned side of the mirror: the last pinned row, right under the pinned group that ends the pinned rows
/// with it, is pressed, carried up into the group and brought back. The row under its slot is the list's first,
/// which takes no pinned row, so the place under the group has one name, "after the group", and the point the
/// rule looks for it at is on a row that refuses the drop.
///
/// It keeps its own place for a press's travel (7 points), is the group's last after that, and is after the
/// group again once brought back clear of the last member (92), as the list's first row is first in the list.
#[test]
fn the_last_pinned_row_under_a_pinned_group_carried_in_and_back_is_after_the_group_again() {
    let listed = [
        ("p", BAND, SlotKind::Row, None),
        ("g", BAND, SlotKind::Group, None),
        ("m1", BAND, SlotKind::Row, Some("g")),
        ("m2", BAND, SlotKind::Row, Some("g")),
        ("w", LIST, SlotKind::Row, None),
        ("n", LIST, SlotKind::Group, None),
        ("n1", LIST, SlotKind::Row, Some("n")),
    ];
    let mut table = HashMap::new();
    let mut slots = Vec::new();
    for (index, (key, section, kind, parent)) in listed.into_iter().enumerate() {
        // A pinned row: any place among the pinned rows and in their groups, none in the list.
        let takes = if section == BAND {
            acc(true, kind == SlotKind::Group, true, None)
        } else {
            acc(false, false, false, Some("pinned"))
        };
        table.insert(key.to_owned(), takes);
        let mut row = slot(key, kind, parent, index as f64 * (H + S), H);
        row.section = section.to_owned();
        slots.push(row);
    }
    let home = at(BAND, after("g", None));
    let last = at(BAND, after("m2", Some("g")));
    let mut geometry = Geometry::new(&slots, table);
    geometry.outline = Some(flat_outline());
    geometry.home = Some(home.clone());
    let place = |drop: Option<&Target>| match drop {
        Some(drop) if *drop == home => "under",
        Some(drop) if *drop == last => "last",
        Some(_) => "else",
        None => "none",
    };
    let places = |drops: &[Option<Target>]| -> Vec<&'static str> {
        drops.iter().map(|drop| place(drop.as_ref())).collect()
    };
    let mut drag = Drag::held(&geometry, home.clone());
    assert_eq!(drag.top, 96.0);
    let up = runs(&places(&drag.walk(89.0, X)));
    assert_eq!(up, [("under", 7)]);
    assert_eq!(place(drag.moved(88.0, X)), "last");
    let back = runs(&places(&drag.walk(96.0, X)));
    assert_eq!(back.last(), Some(&("under", 5)), "{back:?}");
    assert_eq!(drag.moved(96.0, X), Some(&home));
}
