//! A dragged sidebar group's drop rules, ported from the app's
//! `SidebarGroupDragPlan` (step A of the Swift-to-Rust move in RFD why-swift;
//! the Swift stays until the app-ffi re-pin, then goes). Pure geometry: no I/O.
//!
//! At lift the list without the dragged group is laid out once: the base. Its
//! top-level blocks (a group with its members, subgroups and rows; a loose
//! workspace; a listed item; a section header) are y ranges in that base.
//!
//! - [`blocks_of`]: the base's blocks from its laid-out rows.
//! - [`Plan`]: the slot a card whose centre is at some y takes (a step
//!   function of the centre alone: no direction, no hysteresis), which slots
//!   take a drop (the origin always does; a refused slot gives the nearest
//!   accepted one, the upper on a tie), the top a card lands at and the gap
//!   the card opens.
//! - [`external_drop`]: where a whole group entering this list from another
//!   window lands, between top-level blocks.
//! - [`card_height`]: the lifted card's height (a group's header and three rows).

use serde::{Deserialize, Serialize};

/// Rows shown under a lifted group's header before the card is cut.
pub const MAX_CARD_ROWS: usize = 3;

/// What a sidebar row is, as far as block building and drops read it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RowKind {
    Section,
    EmptySection,
    Workspace,
    Item,
    Group,
    DoneFold,
    ShowMore,
    /// Any other row (a chat divider, a spacer...): it always opens a block.
    #[default]
    #[serde(other)]
    Other,
}

/// The facts of one laid-out sidebar row the drag rules read.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Row {
    pub kind: RowKind,
    /// The group id when `kind` is [`RowKind::Group`].
    pub key_group: Option<String>,
    pub y: f64,
    pub height: f64,
    /// The section the row sits in.
    pub section: String,
    /// The group the row belongs to.
    pub group: Option<String>,
    pub sibling_index: i64,
    /// Rows deeper than the top level (a subgroup's) have a depth above 0.
    pub depth: u32,
    /// A group's one row starts its group's block, as its header did.
    pub standing_header: Option<Box<Row>>,
}

impl Row {
    fn max_y(&self) -> f64 {
        self.y + self.height
    }
}

/// A closed y range.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Range {
    pub lower: f64,
    pub upper: f64,
}

impl Range {
    fn mid(&self) -> f64 {
        (self.lower + self.upper) / 2.0
    }
}

/// One top-level block of the base.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Block {
    /// The block's rows, top to bottom, in base coordinates.
    pub range: Range,
    /// The block's first row.
    pub head: Row,
    /// The node index right after the block: past a group's subgroups.
    pub next_index: i64,
}

/// Where a drop lands: a new workspace in a section, at an index.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Drop {
    NewWorkspace { section: String, group: Option<String>, index: i64 },
}

/// The top-level blocks of `rows` (a laid-out list), top to bottom.
///
/// A block opens at a top-level row and takes the rows that belong to it: a
/// group's block holds its header, members, "Done" and "Show more" rows and
/// every subgroup under it, so a parent and its subgroups are one block.
pub fn blocks_of(rows: &[Row]) -> Vec<Block> {
    let mut blocks: Vec<Block> = Vec::new();
    let mut open_group: Option<String> = None;
    for source in rows.iter().filter(|r| r.height > 0.0) {
        let row = source.standing_header.as_deref().unwrap_or(source);
        let in_open_group =
            open_group.is_some() && (row.group.as_ref() == open_group.as_ref() || row.depth > 0);
        let joins = match row.kind {
            RowKind::Workspace
            | RowKind::Item
            | RowKind::Group
            | RowKind::DoneFold
            | RowKind::ShowMore => in_open_group,
            _ => false,
        };
        if joins && let Some(last) = blocks.last_mut() {
            last.range.upper = last.range.upper.max(row.max_y());
            if row.kind == RowKind::Group {
                last.next_index = last.next_index.max(row.sibling_index + 1);
            }
            continue;
        }
        blocks.push(Block {
            range: Range { lower: row.y, upper: row.max_y() },
            head: row.clone(),
            next_index: row.sibling_index + 1,
        });
        open_group = if row.kind == RowKind::Group { row.key_group.clone() } else { None };
    }
    blocks
}

/// The number of blocks whose midpoint is above `y` (binary search: the
/// midpoints rise top to bottom).
fn raw_slot(y: f64, blocks: &[Block]) -> usize {
    let (mut low, mut high) = (0, blocks.len());
    while low < high {
        let mid = (low + high) / 2;
        let Some(block) = blocks.get(mid) else { break };
        if block.range.mid() < y {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    low
}

/// A whole group entering this list goes between top-level blocks. The
/// section header is its first slot. None for an empty list.
pub fn external_drop(y: f64, blocks: &[Block]) -> Option<Drop> {
    if blocks.is_empty() {
        return None;
    }
    let slot = raw_slot(y, blocks);
    let block = blocks.get(slot.saturating_sub(1))?;
    let index = match block.head.kind {
        RowKind::Section | RowKind::EmptySection => 0,
        _ if slot == 0 => block.head.sibling_index,
        _ => block.next_index,
    };
    Some(Drop::NewWorkspace { section: block.head.section.clone(), group: None, index })
}

/// The lifted card's height: the whole block when it has at most `max_rows`
/// rows under its header, else cut at the bottom of the `max_rows`-th row
/// under the header. `rows` are the lifted rows' y ranges, header first;
/// empty rows do not count.
pub fn card_height(rows: &[Range], top: f64, full: f64, max_rows: usize) -> f64 {
    let shown: Vec<&Range> = rows.iter().filter(|r| r.upper > r.lower).collect();
    match shown.get(max_rows) {
        Some(cut) if shown.len() > max_rows + 1 => full.min(cut.upper - top),
        _ => full,
    }
}

/// A dragged group's whole drag as pure geometry.
#[derive(Clone, Debug, PartialEq)]
pub struct Plan {
    pub blocks: Vec<Block>,
    /// The lifted card's height (capped).
    pub card: f64,
    /// The spacing between the card and the block after it.
    pub trail: f64,
    /// The spacing between the block before the card and the card (the slot
    /// past the last block).
    pub lead: f64,
    /// Where the group's top was at lift.
    pub group_top: f64,
    /// The slot the group came from: a drop there moves nothing.
    pub origin: usize,
    /// Which slots (0 through `blocks.len()`) take the drop; the origin always does.
    pub allowed: Vec<bool>,
}

impl Plan {
    /// A plan over `blocks` for a card `card` tall whose top was at
    /// `group_top`. `allowed` is per slot; none: every slot is accepted; a
    /// list of the wrong length accepts nothing but the origin.
    pub fn new(
        blocks: Vec<Block>,
        group_top: f64,
        card: f64,
        lead: f64,
        trail: f64,
        allowed: Option<Vec<bool>>,
    ) -> Self {
        let origin = raw_slot(group_top, &blocks);
        let n = blocks.len() + 1;
        let mut accepts = allowed.unwrap_or_else(|| vec![true; n]);
        if accepts.len() != n {
            accepts = vec![false; n];
        }
        if let Some(origin_slot) = accepts.get_mut(origin) {
            *origin_slot = true;
        }
        Self { blocks, card, trail, lead, group_top, origin, allowed: accepts }
    }

    /// How far the open gap pushes the blocks at and below the slot.
    pub fn gap(&self) -> f64 {
        self.card + self.trail
    }

    fn accepts(&self, slot: usize) -> bool {
        self.allowed.get(slot).copied().unwrap_or(false)
    }

    /// The slot a card whose centre is at `centre` takes. A slot the drop
    /// cannot take gives the nearest one that can (the upper on a tie).
    pub fn slot(&self, centre: f64) -> usize {
        let raw = raw_slot(centre - self.card / 2.0, &self.blocks);
        if self.accepts(raw) {
            return raw;
        }
        let count = self.blocks.len();
        for distance in 1..=count.max(1) {
            if raw >= distance && self.accepts(raw - distance) {
                return raw - distance;
            }
            if raw + distance <= count && self.accepts(raw + distance) {
                return raw + distance;
            }
        }
        self.origin
    }

    /// The top of the card standing in `slot`: the slot's block top, or past
    /// the last block by the spacing above the card.
    pub fn top_of(&self, slot: usize) -> f64 {
        if let Some(block) = self.blocks.get(slot) {
            return block.range.lower;
        }
        self.blocks.last().map_or(self.group_top, |b| b.range.upper + self.lead)
    }
}

#[cfg(test)]
#[path = "sidebar_group_drag_tests.rs"]
mod tests;
