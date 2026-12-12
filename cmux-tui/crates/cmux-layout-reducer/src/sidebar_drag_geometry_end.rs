//! A group's end, as a drag reads it: the one gap under the group's last row is two places, last in the group and
//! the place under the group ([`Geometry::edge_y`]).
//!
//! The place under the group has two names. Where the row that follows is a sibling of the group it is "after
//! the group" and "before that row" alike. Where no group that ends at the row takes the drop after it, only the
//! row under it can name the place. A pinned group is such an end for a row with no pin: the row may be in the
//! group and never rests beside it among the pinned rows. Under a pinned group that ends the pinned rows the
//! place is therefore "before the list's first row", in another section.
//!
//! That end was read as an end with one place. The group's last member, carried past the end and brought back
//! to the point it was pressed at, was then read on the row that had slid into its slot: first in the list, and
//! no longer in its group (seen 2026-12-08). Coming down, "first in the list" was skipped: the member was last
//! in its group and then second in the list. With the row under the groups as the second place, a pinned group
//! that ends its range is left and joined by the same two lines as every other group.
//!
//! Where the row under the groups takes nothing before it either (a pinned group right under a pinned group),
//! the gap does mean one place, and that place keeps the whole gap ([`BlockEnd::split`]).

use super::{END_SPLIT, Geometry, Slot, SlotKind, Target, Zone, target};

/// A row that ends one or more groups, as a drag at that end reads it: one gap under the row means "last in the
/// group" or the place under the groups.
pub(super) struct BlockEnd<'a> {
    pub(super) row: &'a Slot,
    /// The drops that stay inside a group ending here: after the row itself, and after each group ending here
    /// but the outermost.
    pub(super) inside: Vec<Target>,
    /// The drop under the groups: after the outermost group ending here that takes it, else before the row
    /// under them when that row takes it. One of `inside` when neither does.
    pub(super) outside: Target,
    /// The row under the block, when a drop before it is that same place.
    pub(super) next: Option<&'a Slot>,
}

impl BlockEnd<'_> {
    /// The y on the row's lower half, short of its bottom edge, where the row rule answers "after the row":
    /// inside the group.
    pub(super) fn hold(&self) -> f64 {
        (self.row.frame.max_y() - 1.0).max(self.row.frame.mid_y())
    }

    /// Whether `drop` is the place under the groups, in either of its forms.
    pub(super) fn is_outside(&self, drop: &Target) -> bool {
        *drop == self.outside || self.next.is_some_and(|next| target(next, Zone::Before) == *drop)
    }

    /// The share of the gap under the row that is "last in the group" for a card coming down: [`END_SPLIT`]
    /// where the gap means two places, all of it where nothing takes the drop under the groups.
    pub(super) fn split(&self) -> f64 {
        if self.inside.contains(&self.outside) { 1.0 } else { END_SPLIT }
    }

    /// A y where a point reads the place under the groups: the row's bottom edge, where the outline rule answers
    /// "after the outermost group" ([`Geometry::outlined`]), or the top of the row under it when only "before
    /// that row" names the place, or when that is the form the drag holds it in (`current`).
    pub(super) fn outside_y(&self, current: Option<&Target>) -> f64 {
        let named = |next: &&Slot| {
            let before = target(next, Zone::Before);
            before == self.outside || current == Some(&before)
        };
        self.next.filter(named).map_or(self.row.frame.max_y(), |next| next.frame.min_y())
    }
}

impl Geometry {
    /// Which of the two places at `end` the dragged rows were lifted from, when the app named their own place
    /// ([`Self::home`]) and it is one of them: true for a place in a group that ends there, false for the place
    /// under the groups.
    pub(super) fn home_side(&self, end: &BlockEnd<'_>) -> Option<bool> {
        let home = self.home.as_ref()?;
        if end.inside.contains(home) { Some(true) } else { end.is_outside(home).then_some(false) }
    }

    /// `row` as the end of the groups that end at it; none for a row that ends no group.
    pub(super) fn block_end<'a>(&'a self, row: &'a Slot) -> Option<BlockEnd<'a>> {
        if !matches!(row.kind, SlotKind::Row | SlotKind::Group) {
            return None;
        }
        let chain = self.ending_at(row);
        let (_, inner) = chain.split_last()?;
        if inner.is_empty() {
            return None;
        }
        let inside: Vec<Target> =
            inner.iter().map(|(place, _)| target(place, Zone::After)).collect();
        let outer = chain
            .iter()
            .rev()
            .map(|(place, _)| place)
            .find(|place| self.allows(place, Zone::After))?;
        let after = target(outer, Zone::After);
        let under =
            self.row_under(row).filter(|next| matches!(next.kind, SlotKind::Row | SlotKind::Group));
        // No group that ends here takes the drop after it: the row under them names the place, if it takes it.
        if inside.contains(&after)
            && let Some(next) = under.filter(|next| self.allows(next, Zone::Before))
        {
            let outside = target(next, Zone::Before);
            return Some(BlockEnd { row, inside, outside, next: Some(next) });
        }
        let next =
            under.filter(|next| next.parent == outer.parent && next.section == outer.section);
        Some(BlockEnd { row, inside, outside: after, next })
    }
}
