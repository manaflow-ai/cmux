//! The line between two sections as one place ([`Geometry::hit`]): the place after the Pinned band's last row,
//! asked on the list's first row, which refuses a pinned row.

use super::super::*;

/// A row's height and the spacing between rows, as the app draws them (a gap moves what is under it by a row
/// and the spacing).
const H: f64 = 20.0;
const S: f64 = 4.0;
const X: f64 = 100.0;
const BAND: &str = "pinned";
const LIST: &str = "list";

/// The `index`-th row from the top: rows `H` tall and `S` apart.
fn row(key: &str, section: &str, kind: SlotKind, parent: Option<&str>, index: usize) -> Slot {
    Slot {
        key: key.to_owned(),
        item: Some(key.to_owned()),
        section: section.to_owned(),
        parent: parent.map(str::to_owned),
        frame: Rect { x: 0.0, y: index as f64 * (H + S), width: 200.0, height: H },
        kind,
        collapsed: false,
    }
}

fn top(index: usize) -> f64 {
    index as f64 * (H + S)
}

/// What a row takes; a row that takes nothing refuses with the pin words' code.
fn takes(before: bool, into: bool, after: bool) -> Acceptance {
    let refusal = (!(before || into || after)).then(|| "pinned".to_owned());
    Acceptance { before, into, after, refusal }
}

fn after(item: &str, section: &str, parent: Option<&str>) -> Target {
    Target {
        section: section.to_owned(),
        parent: parent.map(str::to_owned),
        before: None,
        after: Some(item.to_owned()),
        index: None,
    }
}

fn into(group: &str, section: &str) -> Target {
    Target {
        section: section.to_owned(),
        parent: Some(group.to_owned()),
        before: None,
        after: None,
        index: None,
    }
}

fn geometry(slots: &[Slot], table: &[(&str, Acceptance)]) -> Geometry {
    let table = table.iter().map(|(key, takes)| ((*key).to_owned(), takes.clone())).collect();
    let mut geometry = Geometry::new(slots, table);
    let indent = Indent {
        step: 16.0,
        minimum_label_width: 150.0,
        max_visual_levels: 6,
        indents_top_level: false,
    };
    geometry.outline = Some(Outline { indent, leading: 0.0, width: 300.0 });
    geometry
}

fn target_at(geometry: &Geometry, y: f64) -> Option<Target> {
    geometry.hit(X, y).and_then(|hit| hit.target)
}

/// Where the list opens the gap for `target`: over the row the drop is before, or `S` under the row (a group:
/// its last member) the drop is after. A drop into a group lights its header and opens none.
fn gap_of(geometry: &Geometry, target: &Target) -> Option<f64> {
    let slots: Vec<&Slot> = geometry.lines.iter().flatten().collect();
    if let Some(key) = &target.before {
        return slots.iter().find(|slot| slot.key == *key).map(|slot| slot.frame.min_y());
    }
    let key = target.after.as_ref()?;
    let own = slots.iter().find(|slot| slot.key == *key)?;
    let bottom = slots
        .iter()
        .filter(|slot| slot.parent.as_deref() == Some(key.as_str()))
        .map(|slot| slot.frame.max_y())
        .fold(own.frame.max_y(), f64::max);
    Some(bottom + S)
}

/// The place a card `H` tall holds with its bottom edge at each point from `from` to `to`, going down a point
/// at a time as the app runs a drag: every move asks `edge_y` with the gap the list shows for the drop it
/// holds, then `hit`.
fn going_down(geometry: &Geometry, from: usize, to: usize) -> Vec<(usize, Option<Target>)> {
    let mut current: Option<Target> = None;
    let mut places = Vec::new();
    for bottom in from..=to {
        let bottom_y = bottom as f64;
        let gap = current.as_ref().and_then(|target| gap_of(geometry, target));
        let asked =
            geometry.edge_y(bottom_y - H, bottom_y, X, false, gap, H + S, current.as_ref(), false);
        if let Some(y) = asked {
            current = geometry.hit(X, y).and_then(|hit| hit.target);
        }
        places.push((bottom, current.clone()));
    }
    places
}

/// The bottom edges, first and last, at which the card held `place` (one unbroken run), and for how many points.
fn held(places: &[(usize, Option<Target>)], place: &Target) -> (usize, usize, usize) {
    let at: Vec<usize> = places
        .iter()
        .filter(|(_, target)| target.as_ref() == Some(place))
        .map(|(bottom, _)| *bottom)
        .collect();
    (at.first().copied().unwrap_or(0), at.last().copied().unwrap_or(0), at.len())
}

/// The Pinned band `p`, folded group `f` (24 to 44), then the list `w1` (48 to 68) and `w2`, as drawn for a
/// dragged pinned workspace: the band takes it beside its rows and in the group, the list refuses it.
fn folded_end() -> Geometry {
    let mut folded = row("f", BAND, SlotKind::Group, None, 1);
    folded.collapsed = true;
    let slots = [
        row("p", BAND, SlotKind::Row, None, 0),
        folded,
        row("w1", LIST, SlotKind::Row, None, 2),
        row("w2", LIST, SlotKind::Row, None, 3),
    ];
    let table = [
        ("p", takes(true, false, true)),
        ("f", takes(true, true, true)),
        ("w1", takes(false, false, false)),
        ("w2", takes(false, false, false)),
    ];
    geometry(&slots, &table)
}

/// The verifier's drive of 2026-12-08: a pinned workspace dragged under a folded pinned group that was the
/// band's last row got no gap there, and two of three drops went into the folded group, out of sight.
#[test]
fn the_upper_half_of_the_lists_first_row_is_after_the_folded_group_that_ends_the_band() {
    let geometry = folded_end();
    let end = after("f", BAND, None);
    // The header as before: its middle drops into the group, its lower quarter and the spacing under it after it.
    assert_eq!(target_at(&geometry, top(1) + 10.0), Some(into("f", BAND)));
    assert_eq!(target_at(&geometry, top(1) + 17.0), Some(end.clone()));
    assert_eq!(target_at(&geometry, top(1) + H + 2.0), Some(end.clone()));
    // The same line, read on the row under it: the list's first row refuses a pinned row before it.
    assert_eq!(target_at(&geometry, top(2)), Some(end.clone()));
    assert_eq!(target_at(&geometry, top(2) + 9.0), Some(end));
    // Its lower half is a place in the list: refused as before, with the list's words.
    let lower = geometry.hit(X, top(2) + 10.0).expect("a row is under the point");
    assert_eq!((lower.target, lower.refusal.as_deref()), (None, Some("pinned")));
    assert_eq!(target_at(&geometry, top(3) + 5.0), None);
}

#[test]
fn a_card_under_the_folded_group_that_ends_the_band_keeps_the_bands_end_for_a_row_and_a_half() {
    let geometry = folded_end();
    let end = after("f", BAND, None);
    let places = going_down(&geometry, 30, 100);
    let at = |bottom: usize| {
        places.iter().find(|(point, _)| *point == bottom).and_then(|(_, target)| target.clone())
    };
    // On the header's middle the header is lit: into the group, on purpose. It stays lit while the card's bottom
    // is anywhere the band is drawn with a gap open over the header (to 63: the header's own file), so the header
    // that slides up from under a card keeps it.
    assert_eq!(at(34), Some(into("f", BAND)));
    assert_eq!(at(63), Some(into("f", BAND)));
    // From there, the card clear of the header (its top at 44), the gap is open under the group (48 to 72). The
    // card keeps the place while its bottom edge crosses the gap and the upper half of the row under it, to a
    // row and a half under the band's last row (81), where it was lost at the gap's top edge (48).
    assert_eq!(held(&places, &end), (64, 81, 18));
    assert_eq!(at(82), None);
    assert_eq!(at(100), None);
}

/// The band ends with the open group `g` and its member `m` (24 to 44); a dragged pinned workspace is refused
/// inside the group and taken beside it.
#[test]
fn under_the_last_member_of_the_open_group_that_ends_the_band_the_drop_is_after_the_group() {
    let slots = [
        row("g", BAND, SlotKind::Group, None, 0),
        row("m", BAND, SlotKind::Row, Some("g"), 1),
        row("w1", LIST, SlotKind::Row, None, 2),
        row("w2", LIST, SlotKind::Row, None, 3),
    ];
    let table = [
        ("g", takes(true, false, true)),
        ("m", takes(false, false, false)),
        ("w1", takes(false, false, false)),
        ("w2", takes(false, false, false)),
    ];
    let geometry = geometry(&slots, &table);
    let end = after("g", BAND, None);
    assert_eq!(target_at(&geometry, top(2)), Some(end.clone()));
    assert_eq!(target_at(&geometry, top(2) + 9.0), Some(end.clone()));
    assert_eq!(target_at(&geometry, top(2) + 10.0), None);
    // The card resting in the gap that place opens (48 to 72) keeps it, and for half a row more.
    let places = going_down(&geometry, 40, 100);
    let (_, last, _) = held(&places, &end);
    assert_eq!(last, 91, "held until the middle of the row under the gap");
    let at = |bottom: usize| {
        places.iter().find(|(point, _)| *point == bottom).and_then(|(_, target)| target.clone())
    };
    assert_eq!(at(72), Some(end));
}

/// The band ends with the open empty group `e`: drawn as its header alone, and with the quiet row under it.
#[test]
fn under_the_open_empty_group_that_ends_the_band_the_drop_is_after_the_group() {
    let table = [("e", takes(true, true, true)), ("w1", takes(false, false, false))];
    let alone = [row("e", BAND, SlotKind::Group, None, 0), row("w1", LIST, SlotKind::Row, None, 1)];
    let end = after("e", BAND, None);
    assert_eq!(target_at(&geometry(&alone, &table), top(1) + 5.0), Some(end.clone()));
    let quiet = Slot {
        item: Some("e".to_owned()),
        ..row("empty:e", BAND, SlotKind::EmptyGroup, Some("e"), 1)
    };
    let with_row =
        [row("e", BAND, SlotKind::Group, None, 0), quiet, row("w1", LIST, SlotKind::Row, None, 2)];
    let geometry = geometry(&with_row, &table);
    assert_eq!(target_at(&geometry, top(1) + 10.0), Some(into("e", BAND)));
    assert_eq!(target_at(&geometry, top(2) + 5.0), Some(end));
}

/// The list's first row is a group's header, or the list's own header (more machines than one): the upper half
/// of either is the band's end for a pinned row, as a row's is.
#[test]
fn the_upper_half_of_a_header_that_begins_the_list_is_the_bands_end_too() {
    let table = [
        ("p", takes(true, false, true)),
        ("g", takes(false, false, false)),
        ("m", takes(false, false, false)),
        ("list", takes(false, false, false)),
    ];
    let end = after("p", BAND, None);
    let group_first = [
        row("p", BAND, SlotKind::Row, None, 0),
        row("g", LIST, SlotKind::Group, None, 1),
        row("m", LIST, SlotKind::Row, Some("g"), 2),
    ];
    let drawn = geometry(&group_first, &table);
    assert_eq!(target_at(&drawn, top(1)), Some(end.clone()));
    assert_eq!(target_at(&drawn, top(1) + 9.0), Some(end.clone()));
    assert_eq!(target_at(&drawn, top(1) + 10.0), None);
    assert_eq!(target_at(&drawn, top(2) + 5.0), None);
    let header = Slot { item: None, ..row("list", LIST, SlotKind::Section, None, 1) };
    let header_first =
        [row("p", BAND, SlotKind::Row, None, 0), header, row("m", LIST, SlotKind::Row, None, 2)];
    let drawn = geometry(&header_first, &table);
    assert_eq!(target_at(&drawn, top(1) + 9.0), Some(end));
    assert_eq!(target_at(&drawn, top(1) + 10.0), None);
}

/// Inside one section the two rows at a line mean one place, and the table has refused it: a refusal is not read
/// on the row over it. (The table of this test takes "after `m`" and refuses "before `p`" on purpose.)
#[test]
fn inside_one_section_a_refused_place_is_not_read_on_the_row_over_it() {
    let slots = [
        row("g", BAND, SlotKind::Group, None, 0),
        row("m", BAND, SlotKind::Row, Some("g"), 1),
        row("p", BAND, SlotKind::Row, None, 2),
    ];
    let table = [
        ("g", takes(false, true, false)),
        ("m", takes(true, false, true)),
        ("p", takes(false, false, false)),
    ];
    let geometry = geometry(&slots, &table);
    assert_eq!(target_at(&geometry, top(1) + 15.0), Some(after("m", BAND, Some("g"))));
    let refused = geometry.hit(X, top(2) + 5.0).expect("a row is under the point");
    assert_eq!((refused.target, refused.refusal.as_deref()), (None, Some("pinned")));
}

/// Only the upper half of a row is read on the row over it: a place refused after the band's last row is not
/// read on the list's first row, and the first row of all has no row over it.
#[test]
fn a_refused_lower_half_and_a_first_row_stay_refused() {
    let slots = [row("p", BAND, SlotKind::Row, None, 0), row("w1", LIST, SlotKind::Row, None, 1)];
    let unpinned = [("p", takes(false, false, false)), ("w1", takes(true, false, true))];
    let geometry = geometry(&slots, &unpinned);
    assert_eq!(target_at(&geometry, top(0) + 5.0), None);
    assert_eq!(target_at(&geometry, top(0) + 15.0), None);
    let refused = geometry.hit(X, top(0) + 15.0).and_then(|hit| hit.refusal);
    assert_eq!(refused.as_deref(), Some("pinned"));
}
