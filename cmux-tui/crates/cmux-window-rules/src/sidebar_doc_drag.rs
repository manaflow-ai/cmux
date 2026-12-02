//! The sidebar document drag's drop-target rules, ported from the app's
//! `SidebarDragGeometry` (step A of the Swift-to-Rust move in RFD why-swift;
//! the Swift stays until the app-ffi re-pin, then goes). Pure geometry: no I/O.
//!
//! The app hands over the slots it drew (a list row, a group header, a tile,
//! a section, an open empty group) and the acceptance table the reducer gave
//! at the drag's begin; this module answers which slot a point is over, the
//! zone of it, and the move a drop there makes.
//!
//! - [`Geometry::hit`]: the slot under a point, its zone and target; a drop a
//!   group's rows refuse goes before or after the whole group instead.
//! - [`Geometry::beside`]: a drop right before or after one named slot.
//! - [`Geometry::edge_y`] and [`base_y`]: the y a dragged card is hit-tested at
//!   (the midpoint rule, with hysteresis when the drag turns back).
//!
//! The outliner rule (the pointer's x picking an ancestor level) reads the
//! app's indent table and stays in Swift for now.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

/// The middle band of a group header (as a share of its height) that drops into the group.
pub const INTO_BAND: (f64, f64) = (0.25, 0.75);
/// The share of a row's height a turning-back row drag must pass its middle by.
pub const HYSTERESIS_FRACTION: f64 = 0.2;
/// The most a turning-back row drag must pass a row's middle by, in points.
pub const MAX_HYSTERESIS: f64 = 8.0;

/// A slot's frame.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Frame {
    fn max_y(&self) -> f64 {
        self.y + self.height
    }
    fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }
    fn mid_x(&self) -> f64 {
        self.x + self.width / 2.0
    }
}

/// What a slot is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SlotKind {
    /// A list row (top half before, bottom half after).
    #[default]
    Row,
    /// A group header: the middle band drops into the group.
    Group,
    /// A tile or chip on a flowed line (left half before, right half after).
    Tile,
    /// A section's header or its empty drop zone: the drop goes first in it.
    Section,
    /// An open empty group's row: the drop goes into the group.
    EmptyGroup,
}

/// One place the pointer can be over.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Slot {
    /// The acceptance table's key (the view row key).
    pub key: String,
    /// The document item this slot draws; none for a section slot.
    pub item: Option<String>,
    pub section: String,
    /// The group the slot's item sits in.
    pub parent: Option<String>,
    pub frame: Frame,
    pub kind: SlotKind,
    /// A group header's slot whose group is collapsed.
    pub collapsed: bool,
}

/// Where in a slot the pointer is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Zone {
    Before,
    Into,
    After,
}

/// What a drop next to (or into) one row may do, from `drag_begin`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Acceptance {
    pub before: bool,
    pub into: bool,
    pub after: bool,
    /// Why nothing is accepted (`cross_machine`, `provider_owned`...).
    pub refusal: Option<String>,
}

/// Where a move puts its items: a section, optionally a group in it, and an anchor item or an index.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Target {
    pub section: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub after: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub index: Option<i64>,
}

/// What the pointer is over and what a drop there does.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hit {
    pub slot: Slot,
    pub zone: Zone,
    /// The move a drop makes; none when the reducer refuses it.
    pub target: Option<Target>,
    /// The reducer's refusal (`cross_machine`, ...), for the refused lift.
    pub refusal: Option<String>,
}

fn accepted_hit(slot: &Slot, zone: Zone) -> Hit {
    Hit { slot: slot.clone(), zone, target: Some(target_of(slot, zone)), refusal: None }
}

/// The move a drop at `zone` of `slot` makes.
pub fn target_of(slot: &Slot, zone: Zone) -> Target {
    let Some(item) = slot.item.as_ref().filter(|_| slot.kind != SlotKind::Section) else {
        return Target { section: slot.section.clone(), index: Some(0), ..Target::default() };
    };
    let base = Target { section: slot.section.clone(), ..Target::default() };
    match zone {
        Zone::Before => Target { parent: slot.parent.clone(), before: Some(item.clone()), ..base },
        Zone::After => Target { parent: slot.parent.clone(), after: Some(item.clone()), ..base },
        Zone::Into => Target { parent: Some(item.clone()), ..base },
    }
}

/// The zone of `slot` a point at (`x`, `y`) is in.
pub fn zone_of(slot: &Slot, x: f64, y: f64) -> Zone {
    let frame = &slot.frame;
    match slot.kind {
        SlotKind::Section | SlotKind::EmptyGroup => Zone::Into,
        SlotKind::Tile => {
            if x < frame.mid_x() {
                Zone::Before
            } else {
                Zone::After
            }
        }
        SlotKind::Group => {
            let fraction = if frame.height > 0.0 { (y - frame.y) / frame.height } else { 0.5 };
            if (INTO_BAND.0..=INTO_BAND.1).contains(&fraction) {
                Zone::Into
            } else if fraction < INTO_BAND.0 {
                Zone::Before
            } else {
                Zone::After
            }
        }
        SlotKind::Row => {
            if y < frame.mid_y() {
                Zone::Before
            } else {
                Zone::After
            }
        }
    }
}

/// The margin past a row's middle that turns a row drag back, for a row `height` tall.
pub fn hysteresis(height: f64) -> f64 {
    MAX_HYSTERESIS.min(height.max(0.0) * HYSTERESIS_FRACTION)
}

/// The base y of `y` in a layout drawn without the open gap (`gap_y`, `gap_height`):
/// rows below the gap were pushed down by it.
pub fn base_y(display_y: f64, gap_y: Option<f64>, gap_height: f64) -> f64 {
    match gap_y {
        Some(gap) if display_y >= gap => gap.max(display_y - gap_height),
        _ => display_y,
    }
}

/// The drag geometry over the slots the sidebar drew.
#[derive(Clone, Debug)]
pub struct Geometry {
    lines: Vec<Vec<Slot>>,
    acceptance: HashMap<String, Acceptance>,
    group_headers: HashMap<String, Slot>,
    /// Each group's block (its header and the rows under it), by the group's key: (lower, upper).
    group_blocks: HashMap<String, (f64, f64)>,
    /// Each open group's first member slot, by the group's key.
    first_member: HashMap<String, Slot>,
}

impl Geometry {
    /// `slots` in any order; `acceptance` from the drag's begin (empty: every place is accepted).
    pub fn new(slots: &[Slot], acceptance: HashMap<String, Acceptance>) -> Self {
        let mut sorted: Vec<&Slot> = slots.iter().collect();
        sorted
            .sort_by(|a, b| a.frame.y.total_cmp(&b.frame.y).then(a.frame.x.total_cmp(&b.frame.x)));
        let mut lines: Vec<Vec<Slot>> = Vec::new();
        for slot in &sorted {
            let same_line = lines.last().and_then(|line| line.last()).is_some_and(|last| {
                slot.kind == SlotKind::Tile
                    && last.kind == SlotKind::Tile
                    && (last.frame.y - slot.frame.y).abs() < 0.5
            });
            match lines.last_mut() {
                Some(line) if same_line => line.push((*slot).clone()),
                _ => lines.push(vec![(*slot).clone()]),
            }
        }
        let mut group_headers: HashMap<String, Slot> = HashMap::new();
        for slot in slots.iter().filter(|s| s.kind == SlotKind::Group) {
            group_headers.insert(slot.key.clone(), slot.clone());
        }
        let mut group_blocks: HashMap<String, (f64, f64)> = HashMap::new();
        for slot in slots {
            // A slot widens its own group's block and every enclosing group's.
            let mut group = if slot.kind == SlotKind::Group {
                Some(slot.key.clone())
            } else {
                slot.parent.clone()
            };
            let mut seen: HashSet<String> = HashSet::new();
            let range = (slot.frame.y, slot.frame.max_y());
            while let Some(id) = group {
                if !seen.insert(id.clone()) {
                    break;
                }
                let Some(header) = group_headers.get(&id) else { break };
                let widened = match group_blocks.get(&id) {
                    Some(old) => (old.0.min(range.0), old.1.max(range.1)),
                    None => range,
                };
                group_blocks.insert(id, widened);
                group = header.parent.clone();
            }
        }
        let mut first_member: HashMap<String, Slot> = HashMap::new();
        for slot in sorted.iter().filter(|s| matches!(s.kind, SlotKind::Row | SlotKind::Group)) {
            let Some(parent) = &slot.parent else { continue };
            let open = group_headers.get(parent).is_some_and(|h| !h.collapsed);
            if open && !first_member.contains_key(parent) {
                first_member.insert(parent.clone(), (*slot).clone());
            }
        }
        Self { lines, acceptance, group_headers, group_blocks, first_member }
    }

    /// The slot under (`x`, `y`) (or the nearest one above or below the slots),
    /// its zone and the move a drop there makes.
    ///
    /// A drop a group's rows refuse goes before or after the whole group
    /// instead, by which half of the group's block holds the point, climbing to
    /// the nearest enclosing group that takes it.
    pub fn hit(&self, x: f64, y: f64) -> Option<Hit> {
        let line = self.line_at(y)?;
        let slot = slot_in(line, x)?;
        if slot.kind == SlotKind::Group && !self.allows(slot, Zone::Into) {
            if let Some(around) = self.around(&slot.key, y) {
                return Some(around);
            }
        }
        let zone = zone_of(slot, x, y);
        // An open header's bottom quarter sits right over its first member: a drop
        // there goes before that member, first in the group.
        if slot.kind == SlotKind::Group && zone == Zone::After {
            if let Some(first) = self.first_member.get(&slot.key) {
                if self.allows(first, Zone::Before) {
                    return Some(accepted_hit(first, Zone::Before));
                }
            }
        }
        if self.allows(slot, zone) {
            return Some(accepted_hit(slot, zone));
        }
        if let Some(parent) = &slot.parent {
            if let Some(around) = self.around(parent, y) {
                return Some(around);
            }
        }
        let accepted = self
            .acceptance
            .get(&slot.key)
            .or_else(|| slot.item.as_ref().and_then(|item| self.acceptance.get(item)));
        let refusal = accepted.and_then(|a| a.refusal.clone()).unwrap_or_else(|| "refused".into());
        Some(Hit { slot: slot.clone(), zone, target: None, refusal: Some(refusal) })
    }

    /// A drop right before or after the slot keyed `key` (a section's slot: first in it), if accepted there.
    pub fn beside(&self, key: &str, after: bool) -> Option<Hit> {
        let slot = self.lines.iter().flatten().find(|s| s.key == key)?;
        let zone = match (slot.kind, after) {
            (SlotKind::Section, _) => Zone::Into,
            (_, true) => Zone::After,
            (_, false) => Zone::Before,
        };
        self.allows(slot, zone).then(|| accepted_hit(slot, zone))
    }

    /// The base y a dragged list card's drop is hit-tested at, from the card's
    /// `top` and `bottom` (display coordinates, the gap open at `gap_y`); none
    /// keeps the current drop.
    ///
    /// The midpoint rule: moving up the card's top decides, moving down its
    /// bottom. A drag that turns back (`reversing`) must pass the middle by
    /// [`hysteresis`] of the row it crosses before the drop changes.
    #[allow(clippy::too_many_arguments)]
    pub fn edge_y(
        &self,
        top: f64,
        bottom: f64,
        x: f64,
        moving_up: bool,
        gap_y: Option<f64>,
        gap_height: f64,
        current: Option<&Target>,
        reversing: bool,
    ) -> Option<f64> {
        let y = base_y(if moving_up { top } else { bottom }, gap_y, gap_height);
        let (true, Some(current)) = (reversing, current) else { return Some(y) };
        let Some(candidate) = self.hit(x, y).filter(|c| c.target.as_ref() != Some(current)) else {
            return Some(y);
        };
        let margin = hysteresis(candidate.slot.frame.height);
        let probe = if moving_up { y + margin } else { y - margin };
        let probed = self.hit(x, probe).and_then(|h| h.target);
        (probed == candidate.target).then_some(y)
    }

    /// Whether a drop at `zone` of `slot` is accepted.
    fn allows(&self, slot: &Slot, zone: Zone) -> bool {
        let table = self
            .acceptance
            .get(&slot.key)
            .or_else(|| slot.item.as_ref().and_then(|item| self.acceptance.get(item)));
        match table {
            // A header the table lacks (one machine draws none) takes the drop.
            None => self.acceptance.is_empty() || slot.kind == SlotKind::Section,
            Some(t) => match zone {
                Zone::Before => t.before,
                Zone::Into => t.into,
                Zone::After => t.after,
            },
        }
    }

    /// A drop before (upper half of the block) or after (lower half) the whole
    /// group `group`, if accepted there, else around the group that holds it.
    fn around(&self, group: &str, y: f64) -> Option<Hit> {
        let mut current = Some(group.to_string());
        let mut seen: HashSet<String> = HashSet::new();
        while let Some(id) = current {
            if !seen.insert(id.clone()) {
                break;
            }
            let (Some(header), Some(block)) =
                (self.group_headers.get(&id), self.group_blocks.get(&id))
            else {
                break;
            };
            let zone = if y < (block.0 + block.1) / 2.0 { Zone::Before } else { Zone::After };
            if self.allows(header, zone) {
                return Some(accepted_hit(header, zone));
            }
            current = header.parent.clone();
        }
        None
    }

    /// The line whose y range holds `y` (binary search), else the nearest.
    fn line_at(&self, y: f64) -> Option<&Vec<Slot>> {
        let (mut low, mut high) = (0_usize, self.lines.len().checked_sub(1)?);
        while low < high {
            let mid = (low + high).div_ceil(2);
            let top = self.lines.get(mid).and_then(|l| l.first()).map_or(0.0, |s| s.frame.y);
            if top <= y {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        self.lines.get(low)
    }
}

/// The tile under `x` on a flowed line (binary search), else the line's only slot.
fn slot_in(line: &[Slot], x: f64) -> Option<&Slot> {
    let (mut low, mut high) = (0_usize, line.len().checked_sub(1)?);
    while low < high {
        let mid = (low + high).div_ceil(2);
        if line.get(mid).is_some_and(|s| s.frame.x <= x) {
            low = mid;
        } else {
            high = mid - 1;
        }
    }
    line.get(low)
}

#[cfg(test)]
#[path = "sidebar_doc_drag_tests.rs"]
mod tests;
