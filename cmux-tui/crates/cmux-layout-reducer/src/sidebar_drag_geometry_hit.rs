//! The drag geometry's hit test: the slot a point is over, and the line
//! between two sections as one place.
//!
//! A row answers for its own two halves ([`Geometry::hit_slot`]). The line
//! between two rows is drawn once and a gap opens there once, but it is the
//! lower edge of the row over it and the upper edge of the row under it.
//! Inside one section the two rows mean the same place there. Where one
//! section ends and the next begins they do not: the list's first row refuses
//! a pinned workspace before it, while the Pinned band's last row takes it
//! after it. The card of a drag is read on the row under the gap it opened, so
//! the place after the band's last row was lost the moment its gap opened, and
//! a folded group there left only its header's lower quarter for it (the
//! middle of the header drops into the group). A point on the upper half of a
//! section's first row that refuses the drop is therefore read as a point
//! under the last row of the section over it.

use super::{Geometry, Hit, Slot, SlotKind, Zone};

impl Geometry {
    /// The slot under `(x, y)` (or the nearest one above or below the slots),
    /// its zone and the move a drop there makes. A place a section's first
    /// row refuses on its upper half is the place after the last row of the
    /// section over it when that row takes the drop
    /// ([`Self::under_the_row_over`]).
    pub fn hit(&self, x: f64, y: f64) -> Option<Hit> {
        let slot = slot_in(self.line_at(y)?, x)?;
        let hit = self.hit_slot(slot, x, y);
        Some(self.under_the_row_over(&hit, x, y).unwrap_or(hit))
    }

    /// A drop refused on the upper half of a section's first row (a row, a
    /// group's header or the section's own header), read as a point under the
    /// row right over it, which is another section's last: after that row,
    /// or after the groups that end at it, as a point there reads. None when
    /// the drop is taken, when the point is on the row's lower half, when the
    /// row over it is of the same section (the two rows mean one place there,
    /// and the table has refused it) or when that row names no place either.
    fn under_the_row_over(&self, hit: &Hit, x: f64, y: f64) -> Option<Hit> {
        let slot = &hit.slot;
        if hit.target.is_some()
            || y >= slot.frame.mid_y()
            || !matches!(slot.kind, SlotKind::Row | SlotKind::Group | SlotKind::Section)
        {
            return None;
        }
        let over = self.row_over(slot).filter(|over| {
            over.section != slot.section
                && matches!(over.kind, SlotKind::Row | SlotKind::Group | SlotKind::EmptyGroup)
        })?;
        // A place before a block (a group around `over` that takes the drop on its upper half) is not at this line.
        Some(self.hit_slot(over, x, over.frame.max_y()))
            .filter(|above| above.target.is_some() && above.zone != Zone::Before)
    }
}

/// The tile under `x` on a flowed line (binary search), else the line's only slot.
pub(super) fn slot_in(line: &[Slot], x: f64) -> Option<&Slot> {
    if line.len() <= 1 {
        return line.first();
    }
    let (mut low, mut high) = (0usize, line.len() - 1);
    while low < high {
        let mid = (low + high).div_ceil(2);
        if line.get(mid).is_some_and(|s| s.frame.min_x() <= x) {
            low = mid;
        } else {
            high = mid - 1;
        }
    }
    line.get(low)
}

#[cfg(test)]
#[path = "sidebar_drag_geometry_hit_tests.rs"]
mod tests;
