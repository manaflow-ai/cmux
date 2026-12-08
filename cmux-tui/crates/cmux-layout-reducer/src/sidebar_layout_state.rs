//! The sidebar layout as a handle the app keeps between calls: Rust holds the rows, and a loose row's insert or
//! removal, a group's fold and a row's new height each cross with the changed rows only and answer the change, not
//! the rows.
//!
//! Before this every splice (`sidebar_layout_fold`'s `insert_loose`, `remove_loose`) crossed as JSON with every node
//! and every row of the row's section, and every row came back: one row added to a 1,484-workspace list encoded and
//! decoded all of them on the app's main thread (13% of 20.3 s of main-thread stalls in one session's hang journal,
//! the longest 184 ms). The rules are the same functions; only what crosses changed.
//!
//! - [`LayoutState::configure`]: the metrics and options the list lays out with (JSON, once per options change).
//! - [`LayoutState::seed`]: the rows, in `sidebar_layout_bytes`' form, once after the app laid the whole list out.
//! - [`LayoutState::apply`]: one [`Op`] (JSON of the changed rows) answering a delta in bytes (below).
//! - [`LayoutState::resize`]: one row's new height, numbers only.
//!
//! The token: a seed and every applied change answer a new token, and every call names the token of the rows the
//! caller holds. A call with another token answers [`Outcome::Stale`] and changes nothing: the caller's rows are not
//! the ones held here (it laid the list out again, folded a copy, or dropped a change), so it seeds again rather
//! than get an answer about other rows. A refused rule ([`Outcome::Refused`]) leaves the rows and the token as they
//! were, and the caller lays the list out in full, as before.
//!
//! A delta (little endian, unaligned; a row as in `sidebar_layout_bytes`): `u32` at, `u32` removed, `u32` inserted,
//! `f64` dy, `f64` total height after, `u32` row count after, `i32` header position (-1: none), `u32` the header's
//! child count, `u8` the header's fold flag, `u32` renumbered, then per renumbered row `u32` sibling index and `i32`
//! parent index (-1: none), then the inserted rows as one run. The caller replaces `removed` rows at `at` with the
//! inserted ones, moves every row after them by dy, gives the `renumbered` rows right after the inserted ones their
//! indices, and sets the header row's count and fold flag.
//!
//! An insert or a removal that says whether the session tree's keycaps are shown (`keycaps`) is answered a delta
//! with one more part after the inserted rows: `u32` earlier, then per row `u32` its position (after the change),
//! `u32` sibling index and `i32` parent index. Those are the rows above the change whose node indices moved with it:
//! under the session tree a sub-session draws right under its parent, so a later node's row can stand above. A
//! caller that does not say gets the delta without that part, and under a session tree a refusal: it could not
//! follow those rows.

use crate::sidebar_layout_bytes::{self as bytes, Reader};
use crate::sidebar_layout_engine::{
    Group, Metrics, Node, Options, Section, SectionKind, Workspace,
};
use crate::sidebar_layout_fold::{
    IndexedLayout, Shell, Spliced, fold_spliced, insert_loose_between, later_node,
    remove_loose_from,
};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// What the list lays out with.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub metrics: Metrics,
    #[serde(default)]
    pub options: Options,
}

/// A section as a loose-row splice reads it: its kind and how many nodes it lists (as the set left it).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SectionShell {
    pub kind: SectionKind,
    pub node_count: usize,
}

impl SectionShell {
    fn shell(&self) -> Shell {
        let section = Section {
            kind: self.kind.clone(),
            is_collapsed: false,
            is_host_group: false,
            draws_as_group: false,
            nodes: Vec::new(),
        };
        Shell { nodes: self.node_count, ..Shell::of(&section) }
    }
}

/// One node of a section, by its index.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Neighbour {
    pub index: usize,
    pub node: Node,
}

/// A loose workspace row added at `node` of `section`. `nodes`: the nodes the rule reads, which are the node before
/// it and the first later node not in `pending` (the later nodes a batch adds after this one); a node the rule needs
/// and that is not here refuses the insert.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsertOp {
    pub section: SectionShell,
    pub node: usize,
    pub workspace: Workspace,
    #[serde(default)]
    pub nodes: Vec<Neighbour>,
    #[serde(default)]
    pub pending: Vec<usize>,
    #[serde(default)]
    pub active: Option<String>,
    /// Whether the session tree's keycaps are shown. Not said: no splice under a session tree, and no earlier part.
    #[serde(default)]
    pub keycaps: Option<bool>,
}

/// The loose workspace row of `node` taken out; `section` as the removal left it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoveOp {
    pub section: SectionShell,
    pub node: usize,
    pub workspace: Workspace,
    #[serde(default)]
    pub active: Option<String>,
    /// As [`InsertOp::keycaps`].
    #[serde(default)]
    pub keycaps: Option<bool>,
}

/// `group` folded or opened; `section` lists the group and the groups under it (what `fold` reads of it).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FoldOp {
    pub group: Group,
    pub collapsed: bool,
    pub section: Section,
    #[serde(default)]
    pub active: Option<String>,
}

/// One change. `active` is the options' active workspace at this change (the selection moves with a create and a
/// close, and no other option does without the list being laid out again).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    Insert(Box<InsertOp>),
    Remove(Box<RemoveOp>),
    Fold(Box<FoldOp>),
}

/// How a call ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// The rows changed; the reply is the delta and the token is new.
    Applied,
    /// The rule cannot splice this change: nothing changed, lay the list out in full.
    Refused,
    /// The token is not the held rows' (or nothing is seeded or configured): nothing changed, seed again.
    Stale,
    /// The request is not an [`Op`].
    Invalid,
}

/// The rows the app's sidebar shows, held between calls.
#[derive(Debug, Default)]
pub struct LayoutState {
    layout: Option<IndexedLayout>,
    config: Option<Config>,
    /// The held rows' token; 0 before the first seed.
    token: u64,
    reply: Vec<u8>,
}

impl LayoutState {
    pub fn new() -> LayoutState {
        LayoutState::default()
    }

    /// The held rows' token; 0 when none are held.
    pub fn token(&self) -> u64 {
        if self.layout.is_some() { self.token } else { 0 }
    }

    /// The held rows.
    pub fn layout(&self) -> Option<&IndexedLayout> {
        self.layout.as_ref()
    }

    /// The last applied change's delta.
    pub fn reply(&self) -> &[u8] {
        &self.reply
    }

    /// Forgets the rows: every call answers [`Outcome::Stale`] until the next seed.
    pub fn clear(&mut self) {
        self.layout = None;
        self.reply.clear();
    }

    /// The metrics and options (the JSON of a [`Config`]) every later change is laid out with. False for JSON that
    /// is not one; the config is then none and every change is stale.
    pub fn configure(&mut self, json: &[u8]) -> bool {
        self.config = serde_json::from_slice(json).ok();
        self.config.is_some()
    }

    /// Takes the app's rows (`sidebar_layout_bytes`' layout) and answers their token; 0, holding no rows, for bytes
    /// that are not a layout.
    pub fn seed(&mut self, rows: &[u8]) -> u64 {
        self.reply.clear();
        let mut reader = Reader::new(rows);
        self.layout = reader.layout().filter(|_| reader.is_empty()).map(IndexedLayout::new);
        self.advance()
    }

    fn advance(&mut self) -> u64 {
        self.token = self.token.wrapping_add(1).max(1);
        self.token()
    }

    /// One change (the JSON of an [`Op`]) to the rows `token` names. [`Outcome::Applied`]: [`Self::reply`] is the
    /// delta and [`Self::token`] the rows' new token.
    pub fn apply(&mut self, token: u64, request: &[u8]) -> Outcome {
        self.reply.clear();
        if token == 0 || token != self.token() {
            return Outcome::Stale;
        }
        let (Some(layout), Some(config)) = (self.layout.as_mut(), self.config.as_mut()) else {
            return Outcome::Stale;
        };
        let Ok(op) = serde_json::from_slice::<Op>(request) else { return Outcome::Invalid };
        // Whether the caller reads the earlier rows' part (it said what the rule needs to move them).
        let mut follows_earlier = false;
        let spliced = match op {
            Op::Insert(op) => {
                config.options.active_workspace_id = op.active.clone();
                follows_earlier = op.keycaps.is_some();
                insert(layout, &op, config)
            }
            Op::Remove(op) => {
                config.options.active_workspace_id = op.active.clone();
                follows_earlier = op.keycaps.is_some();
                let (shell, o) = (op.section.shell(), &config.options);
                remove_loose_from(
                    layout,
                    &shell,
                    op.node,
                    &op.workspace,
                    &config.metrics,
                    o,
                    op.keycaps,
                )
            }
            Op::Fold(op) => {
                config.options.active_workspace_id = op.active.clone();
                fold_spliced(
                    layout,
                    &op.group,
                    op.collapsed,
                    &op.section,
                    &config.metrics,
                    &config.options,
                )
            }
        };
        let Some(spliced) = spliced else { return Outcome::Refused };
        write_delta(&mut self.reply, layout, &spliced);
        if follows_earlier {
            write_earlier(&mut self.reply, layout, &spliced);
        }
        self.advance();
        Outcome::Applied
    }

    /// The row at `position` of the rows `token` names takes `height`, the rows after it moving by the difference
    /// (`resizeRow`). [`Outcome::Refused`]: no row is there.
    pub fn resize(&mut self, token: u64, position: usize, height: f64) -> Outcome {
        if token == 0 || token != self.token() {
            return Outcome::Stale;
        }
        let Some(layout) = self.layout.as_mut() else { return Outcome::Stale };
        if !layout.resize_row(position, height) {
            return Outcome::Refused;
        }
        self.advance();
        Outcome::Applied
    }
}

/// `insert_loose` with the two nodes it reads looked up among the ones sent.
fn insert(layout: &mut IndexedLayout, op: &InsertOp, config: &Config) -> Option<Spliced> {
    let shell = op.section.shell();
    let sent = |index: usize| op.nodes.iter().find(|n| n.index == index).map(|n| &n.node);
    let pending: HashSet<usize> = op.pending.iter().copied().collect();
    // A node the section lists and the caller did not send: the rule cannot read it, so it does not guess.
    let after = later_node(op.node, &pending);
    let next = if after < shell.nodes { Some(sent(after)?) } else { None };
    let previous = match op.node.checked_sub(1) {
        Some(before) if before < shell.nodes => Some(sent(before)?),
        _ => None,
    };
    let (m, o) = (&config.metrics, &config.options);
    insert_loose_between(layout, &shell, op.node, &op.workspace, next, previous, m, o, op.keycaps)
}

fn position(at: Option<usize>) -> i32 {
    at.and_then(|p| i32::try_from(p).ok()).unwrap_or(-1)
}

/// The delta of `spliced`, read from the rows after it.
fn write_delta(out: &mut Vec<u8>, layout: &IndexedLayout, spliced: &Spliced) {
    let l = layout.layout();
    bytes::put_u32(out, bytes::count(spliced.at));
    bytes::put_u32(out, bytes::count(spliced.removed));
    bytes::put_u32(out, bytes::count(spliced.inserted));
    bytes::put_f64(out, spliced.dy);
    bytes::put_f64(out, l.total_height);
    bytes::put_u32(out, bytes::count(l.rows.len()));
    let header = spliced.header.and_then(|h| l.rows.get(h).map(|row| (h, row)));
    bytes::put_i32(out, position(header.map(|(h, _)| h)));
    bytes::put_u32(out, bytes::count(header.map_or(0, |(_, row)| row.child_count)));
    bytes::put_u8(out, u8::from(header.is_some_and(|(_, row)| row.is_collapsed)));
    let later = spliced.at.saturating_add(spliced.inserted);
    let renumbered = l.rows.iter().skip(later).take(spliced.renumbered);
    bytes::put_u32(out, bytes::count(renumbered.clone().count()));
    for row in renumbered {
        bytes::put_u32(out, bytes::count(row.sibling_index));
        bytes::put_i32(out, position(row.parent_index));
    }
    bytes::put_rows(out, l.rows.iter().skip(spliced.at).take(spliced.inserted));
}

/// The delta's last part: the rows above the change whose node indices it moved.
fn write_earlier(out: &mut Vec<u8>, layout: &IndexedLayout, spliced: &Spliced) {
    let rows = &layout.layout().rows;
    let earlier = spliced.earlier.iter().filter_map(|&at| rows.get(at).map(|row| (at, row)));
    bytes::put_u32(out, bytes::count(earlier.clone().count()));
    for (at, row) in earlier {
        bytes::put_u32(out, bytes::count(at));
        bytes::put_u32(out, bytes::count(row.sibling_index));
        bytes::put_i32(out, position(row.parent_index));
    }
}

#[cfg(test)]
#[path = "sidebar_layout_state_tests.rs"]
mod tests;
#[cfg(test)]
#[path = "sidebar_layout_state_tree_tests.rs"]
mod tree_tests;
