//! A group's header, as a dragged card reads it by its centre ([`Geometry::edge_y`]).
//!
//! The row rule asks a card by its leading edge. On a header that put "into the group" on the card's edge and
//! not under the pointer. A card brought up onto the middle of a header had its top on the header's top edge
//! and read "before the group". A card brought down onto a folded group lit the header for one move: the list
//! draws no gap for a drop into a group, so the gap the card had open over the header closed, the header slid
//! up from under the still card, and the next move read the row that had come under it (seen 2026-12-09: "top
//! level, after the group" at the release).
//!
//! The card's centre stands for the pointer here. The app asks with the card's top and bottom, not with the
//! pointer; the two are one point for a row held at its middle. A taller card (a group with its members, several
//! rows) is held at one of its rows and its centre is far from the hand, so the row rule alone reads it
//! ([`ONE_ROW`]).
//!
//! - On a header that takes the drop into its group and is drawn where it rests, the centre on the header's
//!   into band is "into the group", whatever the leading edge reads. The band is the one a point reads
//!   ([`super::zone`]): the middle half. A header under the open gap slides up a gap when it is lit, so what lit
//!   it before still does there: the card's leading edge, and under a group's end the card's centre
//!   ([`Geometry::at_block_end`]).
//! - A card that is into a group stays so, with no gap drawn, from the top of that band down to where the band
//!   was drawn with a gap open over the header, one gap lower, read there by what lights a header there: the
//!   card's bottom edge, and under a group's end its centre. So the header that slides up from under a card
//!   keeps it, a point either way, and a card that has come clear of the header is under it.
//! - Past that the card is read as with the gap open under the header: the place right under the header comes
//!   first (after a folded group, first in an open one, last in the groups a folded group ends), not the row
//!   after it.
//! - Between two headers that stand one right under the other and both take the drop, the place between them
//!   holds while the card's centre is under the upper one's band and its bottom is over the lower one's band as
//!   drawn, and the card's top lights neither header from there.
//! - At a group's end ([`super::end`]) the gap means two places, and a card that comes up off the header right
//!   under the groups has passed the lines that part them. The points left before the groups' last row gives
//!   way are shared by the two places, the nearer one first, so neither is skipped.
//! - Its own place first ([`Geometry::home`]): a card back in the gap it left, right over the header or right
//!   under it, is read as without this rule, so a row let go where it was pressed moves nothing though the
//!   header has slid under it.
//!
//! Everything else is the row rule's. The leading edge still lights a header a quarter in, so a card comes into
//! a group as early as before, and a header's top quarter is still "before the group", its bottom quarter "after
//! it".

use super::end::BlockEnd;
use super::hit::slot_in;
use super::{Geometry, INTO_BAND, SAME_EDGE, Slot, SlotKind, Target, Zone, target};

/// The tallest card whose centre stands for the pointer, in headers: a card of one row.
const ONE_ROW: f64 = 1.5;

/// What a header asks of the card [`Geometry::edge_y`] is asked about.
pub(super) enum Reads {
    /// Hit-test this base y.
    At(f64),
    /// Keep the drop the card holds.
    Held,
}

/// The card as drawn, and the gap the list shows for the drop it holds.
#[derive(Clone, Copy)]
pub(super) struct Card {
    pub(super) top: f64,
    pub(super) bottom: f64,
    pub(super) x: f64,
    pub(super) moving_up: bool,
    pub(super) gap_y: Option<f64>,
    pub(super) gap_height: f64,
}

impl Card {
    fn centre(&self) -> f64 {
        (self.top + self.bottom) / 2.0
    }

    fn height(&self) -> f64 {
        (self.bottom - self.top).abs()
    }

    /// How far a gap for this card moves what is under it, where the rows are `spacing` apart.
    fn shift(&self, spacing: f64) -> f64 {
        if self.gap_height > 0.0 { self.gap_height } else { self.height() + spacing }
    }
}

/// A header that takes the drop into its group, and the band of it that reads so (base y, both ends in).
struct Lit<'a> {
    header: &'a Slot,
    low: f64,
    high: f64,
}

impl Geometry {
    /// `header` as a header that takes `card`'s drop into its group; none for any other slot, and for a card
    /// of more than one row.
    fn lit<'a>(&'a self, header: &'a Slot, card: &Card) -> Option<Lit<'a>> {
        if header.kind != SlotKind::Group || !self.allows(header, Zone::Into) {
            return None;
        }
        let (min, height) = (header.frame.min_y(), header.frame.abs_height());
        if card.height() > height * ONE_ROW {
            return None;
        }
        Some(Lit { header, low: min + height * INTO_BAND.0, high: min + height * INTO_BAND.1 })
    }

    /// The header of the group `drop` goes into, when `drop` is "into that group".
    fn lit_by(&self, drop: &Target, card: &Card) -> Option<Lit<'_>> {
        let header = self.group_slot.get(drop.parent.as_deref()?)?;
        if *drop != target(header, Zone::Into) {
            return None;
        }
        self.lit(header, card)
    }

    /// The drop a point at `(x, y)` makes, when it is not into a group.
    fn drop_beside(&self, x: f64, y: f64) -> Option<Target> {
        let hit = self.hit(x, y)?;
        if hit.zone == Zone::Into { None } else { hit.target }
    }

    /// Whether `end` means two places for a card that comes off a header: one in a group that ends there and
    /// one under the groups, and the card was not lifted from either ([`Self::home_side`] has rules of its own).
    /// Never without the list's outline, as the end's own rule ([`Self::at_block_end`]).
    fn parts(&self, end: &BlockEnd<'_>) -> bool {
        self.outline.is_some()
            && self.home_side(end).is_none()
            && !end.inside.contains(&end.outside)
    }

    /// Whether `card` is back in the gap it left right over `header`: the rows' own place is the place over the
    /// header (before it, after the row over it, or one of the two places of the groups that end there), and
    /// the card's bottom is no lower than that gap's.
    fn back_over(&self, header: &Slot, card: &Card) -> bool {
        let Some(home) = self.home.as_ref() else { return false };
        let over = self.row_over(header);
        let ends = |row: &Slot| {
            self.block_end(row).is_some_and(|end| end.inside.contains(home) || end.is_outside(home))
        };
        let named = *home == target(header, Zone::Before)
            || over.is_some_and(|over| *home == target(over, Zone::After) || ends(over));
        let spacing = over.map_or(0.0, |over| header.frame.min_y() - over.frame.max_y());
        named && card.bottom <= header.frame.min_y() + card.shift(spacing) + SAME_EDGE
    }

    /// Whether `card` is back in the gap it left right under `header`: the rows' own place is the place under
    /// the header (after a group that draws no member, before the row `under` it, or one of the two places of
    /// the groups the header ends), and the card's top is no higher than that gap's.
    fn back_under(&self, header: &Slot, under: Option<&Slot>, card: &Card) -> bool {
        let Some(home) = self.home.as_ref() else { return false };
        let member = under.is_some_and(|next| next.parent.is_some() && next.parent == header.item);
        let ends = self
            .block_end(header)
            .is_some_and(|end| end.inside.contains(home) || end.is_outside(home));
        let named = (!member && *home == target(header, Zone::After))
            || under.is_some_and(|next| *home == target(next, Zone::Before))
            || ends;
        let floor = under.map_or(header.frame.max_y(), |next| next.frame.min_y());
        named && card.top >= floor - SAME_EDGE
    }

    /// Whether a card that came up off the header right under a group's end keeps the place under the groups
    /// that it holds there. Asked before the end's own lines ([`Self::at_block_end`]): the card passed them
    /// while it was into the header's group.
    ///
    /// The place under the groups holds until the centre is half way from the header's band to where the
    /// groups' last row gives way; back down it holds until the end's own line has it.
    pub(super) fn off_a_header(&self, card: &Card, current: Option<&Target>) -> bool {
        let (Some(gap), Some(held)) = (card.gap_y, current) else { return false };
        if card.gap_height <= 0.0 {
            return false;
        }
        let Some([row]) = self.line_at(gap - 1.0).map(Vec::as_slice) else { return false };
        let max = row.frame.max_y();
        if max > gap + SAME_EDGE || gap - max > row.frame.abs_height() {
            return false;
        }
        let Some(end) = self.block_end(row).filter(|end| self.parts(end)) else { return false };
        if !end.is_outside(held) {
            return false;
        }
        let Some(lit) = end.next.and_then(|next| self.lit(next, card)) else { return false };
        let centre = card.centre();
        centre >= up_split(&lit, row, card)
            && card.top < gap
            && (centre < lit.low || !card.moving_up)
    }

    /// What a header asks of `card`, which holds `current`; none leaves the card to the row rule.
    pub(super) fn on_header(&self, card: &Card, current: Option<&Target>) -> Option<Reads> {
        if let Some(held) = current {
            match card.gap_y {
                None => {
                    if let Some(lit) = self.lit_by(held, card) {
                        if self.back_over(lit.header, card) {
                            return None;
                        }
                        if let Some(reads) = self.held_into(&lit, card) {
                            return Some(reads);
                        }
                    }
                }
                Some(gap) if self.between(gap, held, card) => return Some(Reads::Held),
                Some(_) => {}
            }
        }
        // The centre on the band of a header that is drawn where it rests. One under the open gap slides up
        // when it is lit: what lights it there is not the centre.
        let centre = card.centre();
        if card.gap_y.is_some_and(|gap| centre >= gap) {
            return None;
        }
        let lit = self.lit(slot_in(self.line_at(centre)?, card.x)?, card)?;
        let on = centre >= lit.low && centre <= lit.high && !self.back_over(lit.header, card);
        on.then_some(Reads::At(centre))
    }

    /// A card that is into `lit`'s group, with no gap drawn: where it is asked; none leaves it to the row rule.
    fn held_into(&self, lit: &Lit<'_>, card: &Card) -> Option<Reads> {
        let header = lit.header;
        let under = self.row_under(header);
        let spacing = under.map_or(0.0, |next| next.frame.min_y() - header.frame.max_y());
        let shift = card.shift(spacing);
        let centre = card.centre();
        if centre < lit.low {
            return self.up_off(lit, card);
        }
        if self.kept(lit, shift, card) && !self.back_under(header, under, card) {
            return Some(Reads::At((lit.low + lit.high) / 2.0));
        }
        // A row further down the header is behind the card (and out of the rows a windowed geometry holds
        // around it): the row rule.
        if centre > lit.high + 2.0 * shift {
            return None;
        }
        Some(Reads::At(self.down_off(header, under, shift, card)))
    }

    /// Whether a card that is into `lit`'s group is still where a card lights the header. Its top edge reads
    /// so; or what lights the header as drawn with a gap open over it, one gap (`shift`) lower, is not past the
    /// band there: the card's bottom edge (the row rule), and under a group's end its centre (the end's rule).
    fn kept(&self, lit: &Lit<'_>, shift: f64, card: &Card) -> bool {
        let header = lit.header;
        let by_centre = self.row_over(header).is_some_and(|over| self.block_end(over).is_some());
        let reach = if by_centre { card.centre() } else { card.bottom };
        reach <= lit.high + shift
            || self.hit(card.x, card.top).and_then(|hit| hit.target)
                == Some(target(header, Zone::Into))
    }

    /// Up off `lit`'s band. Under a header that takes the drop too, the place between the two; under a group's
    /// end, the place under the groups for its share of the points; else the row rule.
    fn up_off(&self, lit: &Lit<'_>, card: &Card) -> Option<Reads> {
        let over = self.row_over(lit.header)?;
        let y = lit.header.frame.min_y();
        let beside = self.drop_beside(card.x, y)?;
        let centre = card.centre();
        if let Some(end) = self.block_end(over) {
            let reads =
                self.parts(&end) && end.is_outside(&beside) && centre >= up_split(lit, over, card);
            return reads.then_some(Reads::At(y));
        }
        let above = self.lit(over, card)?;
        (centre > above.high).then_some(Reads::At(y))
    }

    /// Down off where `header`'s band was drawn: the base y the card is asked at, read as with the gap open
    /// under the header. Where the header is the last row of groups, last in them while the end's own line has
    /// the card there ([`Self::at_block_end`]: all of the gap for a row lifted from that place, none of it for
    /// one lifted from under the groups); else the card's bottom edge, no higher than the place right under
    /// the header.
    fn down_off(&self, header: &Slot, under: Option<&Slot>, shift: f64, card: &Card) -> f64 {
        let floor = under.map_or(header.frame.max_y(), |next| next.frame.min_y());
        if let Some(end) = self.block_end(header).filter(|_| self.outline.is_some()) {
            let share = match self.home_side(&end) {
                Some(true) => 1.0,
                Some(false) => 0.0,
                None => end.split(),
            };
            if card.centre() < floor + shift * share {
                return end.hold();
            }
        }
        floor.max(card.bottom - shift)
    }

    /// Whether `held` is the place between two headers that stand one right under the other and both take the
    /// drop, with its gap open at `gap`, and the card is between their bands: its centre under the upper one's,
    /// its bottom over the lower one's as drawn.
    fn between(&self, gap: f64, held: &Target, card: &Card) -> bool {
        let Some([lower]) = self.line_at(gap).map(Vec::as_slice) else { return false };
        if (lower.frame.min_y() - gap).abs() > SAME_EDGE || card.gap_height <= 0.0 {
            return false;
        }
        let Some(upper) = self.row_over(lower) else { return false };
        if self.block_end(upper).is_some() {
            return false;
        }
        let (Some(over), Some(under)) = (self.lit(upper, card), self.lit(lower, card)) else {
            return false;
        };
        let place = *held == target(lower, Zone::Before) || *held == target(upper, Zone::After);
        place && card.centre() > over.high && card.bottom < under.low + card.gap_height
    }
}

/// Coming up off `lit`'s band under the groups that end at `last`: the centre y that parts the place under the
/// groups (at and under it) from "last in the group" (over it), half way from the band to where `last` gives
/// way (the card's top over its middle).
fn up_split(lit: &Lit<'_>, last: &Slot, card: &Card) -> f64 {
    let gives_way = last.frame.mid_y() + card.height() / 2.0;
    (lit.low + gives_way) / 2.0
}
