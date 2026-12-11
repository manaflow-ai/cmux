//! A dragged sidebar group's whole drag as pure geometry (moved from Swift
//! `SidebarGroupDragPlan`; plans/cmux-next/sidebar-owner.md, "Group drag: design for the rewrite").
//!
//! At lift the list without the dragged group is laid out once: the *base*. Its top-level
//! blocks (a group with its members, subgroups and their rows; a loose workspace; a listed
//! item; a section header) are y ranges in that base. Nothing during the drag reads a drawn
//! or animating frame.
//!
//! - The slot is a step function of the card's centre alone ([`Plan::slot`]): no current gap,
//!   no direction, no hysteresis, so the same pointer always shows the same rows.
//! - The landing frame is the slot's top ([`Plan::top_of`]) at the card's height.
//! - The card is the group cut to its header and three rows ([`card_height`]).
//!
//! Swift keeps the drawn list (`layout(_:slot:)`, which moves its own rows by the gap) and
//! sends the rows' plain facts here; Rust decides blocks, slots and tops.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// What a laid-out row is, as far as block grouping reads it.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum RowKind {
    Workspace,
    Item,
    Group,
    DoneFold,
    ShowMore,
    Section,
    EmptySection,
    /// A block of a section's items (the Pinned band's pinned workspaces, one block per run between its
    /// groups): opens its own block. Its `sibling_index` is the node it stands before, so a group dropped
    /// under it takes that same index.
    Block,
    /// Any other row (a banner, chat rows): opens its own block.
    #[serde(other)]
    Other,
}

/// One laid-out row's facts (Swift has already put a sole member's standing header in its place).
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Row {
    pub kind: RowKind,
    /// The row's own group id when `kind` is `group`; else the group it sits in, if any.
    #[serde(default)]
    pub group: Option<String>,
    /// For a `group` row: its own id (the block it opens).
    #[serde(default)]
    pub group_id: Option<String>,
    #[serde(default)]
    pub depth: i64,
    pub y: f64,
    pub height: f64,
    #[serde(default)]
    pub sibling_index: i64,
}

impl Row {
    fn max_y(&self) -> f64 {
        self.y + self.height
    }
}

/// One top-level block of the base: its y range, its first row (by index into the rows sent)
/// and the node index right after it.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Block {
    pub low: f64,
    pub high: f64,
    /// Index of the block's first row in the request's `rows`.
    pub head: usize,
    pub head_kind: RowKind,
    pub head_sibling_index: i64,
    pub next_index: i64,
}

/// The top-level blocks of `rows` (a laid-out list), top to bottom.
///
/// A block opens at a top-level row and takes the rows that belong to it. A group's block holds
/// its header, its members, its "Done" and "Show more" rows and every subgroup under it (rows
/// deeper than the top level), so a parent and its subgroups are one block. Rows of no height
/// are skipped.
pub fn blocks(rows: &[Row]) -> Vec<Block> {
    let mut blocks: Vec<Block> = Vec::new();
    let mut open_group: Option<&str> = None;
    for (index, row) in rows.iter().enumerate() {
        if row.height <= 0.0 {
            continue;
        }
        let in_open_group =
            open_group.is_some_and(|open| row.group.as_deref() == Some(open) || row.depth > 0);
        let joins = in_open_group
            && matches!(
                row.kind,
                RowKind::Workspace
                    | RowKind::Item
                    | RowKind::Group
                    | RowKind::DoneFold
                    | RowKind::ShowMore
            );
        if joins && let Some(last) = blocks.last_mut() {
            last.high = last.high.max(row.max_y());
            if row.kind == RowKind::Group {
                last.next_index = last.next_index.max(row.sibling_index.saturating_add(1));
            }
            continue;
        }
        blocks.push(Block {
            low: row.y,
            high: row.max_y(),
            head: index,
            head_kind: row.kind,
            head_sibling_index: row.sibling_index,
            // Under a block of items the next node is the one the block stands before; under any other
            // head, the one after it.
            next_index: if row.kind == RowKind::Block {
                row.sibling_index
            } else {
                row.sibling_index.saturating_add(1)
            },
        });
        open_group = if row.kind == RowKind::Group { row.group_id.as_deref() } else { None };
    }
    blocks
}

/// The number of blocks whose midpoint is above `y` (binary search: the midpoints rise).
pub fn raw_slot(y: f64, blocks: &[Block]) -> usize {
    blocks.partition_point(|block| (block.low + block.high) / 2.0 < y)
}

/// A group drag's plan over the base's blocks.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Plan {
    pub blocks: Vec<Block>,
    pub group_top: f64,
    pub card: f64,
    pub lead: f64,
    pub trail: f64,
    /// Which slots (0 through `blocks.len()`) take the drop; the origin always does.
    pub allowed: Vec<bool>,
    /// The slot the group came from: a drop there moves nothing.
    pub origin: usize,
}

impl Plan {
    /// A plan for a card `card` tall whose top was at `group_top`. `allowed` of the wrong
    /// length allows nothing but the origin; `None` allows every slot.
    pub fn new(
        blocks: Vec<Block>,
        group_top: f64,
        card: f64,
        lead: f64,
        trail: f64,
        allowed: Option<Vec<bool>>,
    ) -> Self {
        let slots = blocks.len().saturating_add(1);
        let origin = raw_slot(group_top, &blocks);
        let mut accepts = allowed.unwrap_or_else(|| vec![true; slots]);
        if accepts.len() != slots {
            accepts = vec![false; slots];
        }
        if let Some(slot) = accepts.get_mut(origin) {
            *slot = true;
        }
        Self { blocks, group_top, card, lead, trail, allowed: accepts, origin }
    }

    /// How far the open gap pushes the blocks at and below the slot.
    pub fn gap(&self) -> f64 {
        self.card + self.trail
    }

    fn allows(&self, slot: usize) -> bool {
        self.allowed.get(slot).copied().unwrap_or(false)
    }

    /// The slot a card whose centre is at `centre` takes; a slot the drop cannot take gives the
    /// nearest one that can (the upper on a tie), else the origin.
    pub fn slot(&self, centre: f64) -> usize {
        let raw = raw_slot(centre - self.card / 2.0, &self.blocks);
        if self.allows(raw) {
            return raw;
        }
        for distance in 1..=self.blocks.len().max(1) {
            if let Some(up) = raw.checked_sub(distance)
                && self.allows(up)
            {
                return up;
            }
            if let Some(down) = raw.checked_add(distance)
                && down <= self.blocks.len()
                && self.allows(down)
            {
                return down;
            }
        }
        self.origin
    }

    /// The top of the card standing in `slot` (nothing above it moves).
    pub fn top_of(&self, slot: usize) -> f64 {
        if let Some(block) = self.blocks.get(slot) {
            return block.low;
        }
        self.blocks.last().map_or(self.group_top, |last| last.high + self.lead)
    }
}

/// The lifted card's height: the whole block when it has at most `max_rows` rows under its
/// header, else cut at the bottom of the `max_rows`-th row under the header. Empty rows
/// (`high <= low`) do not count.
pub fn card_height(rows: &[(f64, f64)], top: f64, full: f64, max_rows: usize) -> f64 {
    let shown: Vec<&(f64, f64)> = rows.iter().filter(|(low, high)| high > low).collect();
    if shown.len() <= max_rows.saturating_add(1) {
        return full;
    }
    shown.get(max_rows).map_or(full, |(_, high)| full.min(high - top))
}

/// Where a whole group entering this list at `y` goes: `(block head row index, sibling index)`,
/// or `None` for an empty list. A section header is its section's first slot (index 0).
pub fn external_drop(y: f64, blocks: &[Block]) -> Option<(usize, i64)> {
    if blocks.is_empty() {
        return None;
    }
    let slot = raw_slot(y, blocks);
    let block = blocks.get(slot.saturating_sub(1))?;
    let index = match block.head_kind {
        RowKind::Section | RowKind::EmptySection => 0,
        _ if slot == 0 => block.head_sibling_index,
        _ => block.next_index,
    };
    Some((block.head, index))
}

fn default_max_rows() -> usize {
    3
}

/// A request to the `sidebar_group_drag` FFI op.
#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Request {
    /// `{blocks}`.
    Blocks { rows: Vec<Row> },
    /// `{plan}`: the plan at lift (blocks of `rows`, origin, allowed).
    Plan {
        rows: Vec<Row>,
        group_top: f64,
        card: f64,
        lead: f64,
        trail: f64,
        #[serde(default)]
        allowed: Option<Vec<bool>>,
    },
    /// `{plan}` over blocks the caller already holds (its own block list, sent back as is).
    Make {
        blocks: Vec<Block>,
        group_top: f64,
        card: f64,
        lead: f64,
        trail: f64,
        #[serde(default)]
        allowed: Option<Vec<bool>>,
    },
    /// `{slot, top}` for a card centred at `centre`.
    Slot { plan: Plan, centre: f64 },
    /// `{top}` of `slot`.
    Top { plan: Plan, slot: usize },
    /// `{height}`.
    CardHeight {
        rows: Vec<(f64, f64)>,
        top: f64,
        full: f64,
        #[serde(default = "default_max_rows")]
        max_rows: usize,
    },
    /// `{drop}`: null or `{head, index}`.
    ExternalDrop { rows: Vec<Row>, y: f64 },
    /// `{drop}` over blocks the caller already holds: `head` is the drop's block's `head`.
    ExternalDropBlocks { blocks: Vec<Block>, y: f64 },
}

/// The answer to `request`.
pub fn respond(request: Request) -> Value {
    match request {
        Request::Blocks { rows } => json!({ "blocks": blocks(&rows) }),
        Request::Plan { rows, group_top, card, lead, trail, allowed } => {
            json!({ "plan": Plan::new(blocks(&rows), group_top, card, lead, trail, allowed) })
        }
        Request::Make { blocks, group_top, card, lead, trail, allowed } => {
            json!({ "plan": Plan::new(blocks, group_top, card, lead, trail, allowed) })
        }
        Request::Slot { plan, centre } => {
            let slot = plan.slot(centre);
            json!({ "slot": slot, "top": plan.top_of(slot) })
        }
        Request::Top { plan, slot } => json!({ "top": plan.top_of(slot) }),
        Request::CardHeight { rows, top, full, max_rows } => {
            json!({ "height": card_height(&rows, top, full, max_rows) })
        }
        Request::ExternalDrop { rows, y } => {
            let drop = external_drop(y, &blocks(&rows))
                .map(|(head, index)| json!({ "head": head, "index": index }));
            json!({ "drop": drop })
        }
        Request::ExternalDropBlocks { blocks, y } => {
            let drop = external_drop(y, &blocks)
                .map(|(head, index)| json!({ "head": head, "index": index }));
            json!({ "drop": drop })
        }
    }
}

#[cfg(test)]
#[path = "sidebar_group_drag_tests.rs"]
mod tests;
