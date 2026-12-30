//! `make_packed`: `sidebar_layout_engine`'s `make` with a reply Swift reads without a decoder. The app calls `make` on
//! every list pass (a 250 ms flush budget at 1,104 rows, and 10,000 workspaces must stay cheap); a reply of keyed rows
//! (`{"key":{"workspace":"ws_…"},"section":{"machine":"…"}}` per row) costs Swift a `JSONDecoder` walk and a string
//! per id, the most of a pass at that size. The packed reply names every row's key, section and group by its place
//! in the request, so Swift reads one flat array of numbers and looks each one up in arrays it already holds.
//!
//! Places, in the request's order (Swift numbers them the same way):
//! - a section: its index in `sections`; `-1` is Pinned when no section of the request is (`SidebarDoneFoldID.projects`);
//! - a workspace: its index among every section's workspaces, a loose one or a group's, in order (the first of a
//!   workspace listed twice: the one `listingEachWorkspaceOnce` keeps);
//! - a group: its index among every section's groups; an item: among every listed item, a loose one or a group's;
//! - a string (a folder, a group color): its index in `strings`.
//!
//! Each row is [`ROW_FIELDS`] numbers (see [`Field`]), then the roll-up's five when its flags have [`HAS_ROLL_UP`].

use crate::sidebar_layout_engine::{
    FoldId, FoldKind, Key, Layout, ListHeader, MakeRequest, Node, Row, SectionId, StatusSection,
    TreeFold, make,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// One number of a packed row: an integer, or a coordinate.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Number {
    Int(i64),
    Float(f64),
}

/// The packed layout.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Packed {
    /// `totalHeight`, `gapHeight`, `gapShift`, `rowSpacing`.
    pub total_height: f64,
    pub gap_height: f64,
    pub gap_shift: f64,
    pub row_spacing: f64,
    pub gap_y: Option<f64>,
    pub pinned_chats_y: Option<f64>,
    pub earlier_chats_y: Option<f64>,
    pub row_count: usize,
    pub strings: Vec<String>,
    pub rows: Vec<Number>,
}

/// A packed row's fields, in order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub enum Field {
    /// [`KeyKind`].
    Kind,
    /// The key's place: a section (section, empty section, block, folder, fold), group (group, empty group), workspace,
    /// item, status section (`SidebarStatusSection` order), list header (0 Projects, 1 Recents).
    A,
    /// A folder's string; a fold's group (`-1`: none).
    B,
    /// A fold's [`FoldKind`] (0 done, 1 settled, 2 automatic, 3 archived, 4 projects).
    C,
    /// A fold's folder string (`-1`: none).
    D,
    Y,
    Height,
    Section,
    /// `-1`: none.
    Group,
    SiblingIndex,
    /// `-1`: none.
    ParentIndex,
    /// [`IS_LAST_IN_GROUP`] and the others.
    Flags,
    ChildCount,
    /// The group color's string, `-1`: none.
    GroupColor,
    Depth,
    TreeDepth,
    /// 0 none, 1 expanded, 2 collapsed.
    TreeFold,
}

/// Numbers per row before the roll-up.
pub const ROW_FIELDS: usize = Field::TreeFold as usize + 1;

pub const IS_LAST_IN_GROUP: i64 = 1;
pub const IS_COLLAPSED: i64 = 2;
pub const TITLES_PROJECTS: i64 = 4;
pub const STANDS_FOR_GROUP: i64 = 8;
/// The row has content (`SidebarRow.content`): a workspace row's, or an item's or fold's empty one.
pub const HAS_CONTENT: i64 = 16;
/// Five more numbers follow: blocked, failed, running, unread, total.
pub const HAS_ROLL_UP: i64 = 32;

/// `SidebarRowKey`'s case.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i64)]
pub enum KeyKind {
    Section,
    Group,
    Workspace,
    EmptySection,
    EmptyGroup,
    Folder,
    Status,
    Item,
    Block,
    DoneFold,
    ShowMore,
    ListHeader,
}

/// Where each id sits in the request.
struct Places<'a> {
    sections: HashMap<&'a SectionId, usize>,
    workspaces: HashMap<&'a str, usize>,
    groups: HashMap<&'a str, usize>,
    items: HashMap<&'a str, usize>,
    strings: Vec<String>,
    string_places: HashMap<String, usize>,
}

impl<'a> Places<'a> {
    fn new(request: &'a MakeRequest, ids: &'a [SectionId]) -> Places<'a> {
        let mut p = Places {
            sections: HashMap::new(),
            workspaces: HashMap::new(),
            groups: HashMap::new(),
            items: HashMap::new(),
            strings: Vec::new(),
            string_places: HashMap::new(),
        };
        for (index, id) in ids.iter().enumerate() {
            p.sections.entry(id).or_insert(index);
        }
        let (mut workspace, mut group, mut item) = (0usize, 0usize, 0usize);
        let mut add_ws = |p: &mut Places<'a>, id: &'a str| {
            p.workspaces.entry(id).or_insert(workspace);
            workspace = workspace.saturating_add(1);
        };
        for section in &request.sections {
            for node in &section.nodes {
                match node {
                    Node::Workspace(ws) => add_ws(&mut p, &ws.id),
                    Node::Group(g) => {
                        p.groups.entry(&g.id).or_insert(group);
                        group = group.saturating_add(1);
                        for ws in &g.workspaces {
                            add_ws(&mut p, &ws.id);
                        }
                        for entry in &g.items {
                            p.items.entry(&entry.item.id).or_insert(item);
                            item = item.saturating_add(1);
                        }
                    }
                    Node::Item(it) => {
                        p.items.entry(&it.id).or_insert(item);
                        item = item.saturating_add(1);
                    }
                }
            }
        }
        p
    }

    fn section(&self, id: &SectionId) -> Option<i64> {
        match self.sections.get(id) {
            Some(&index) => Some(i64::try_from(index).unwrap_or(i64::MAX)),
            None if *id == SectionId::Pinned => Some(-1),
            None => None,
        }
    }

    fn group(&self, id: Option<&str>) -> Option<i64> {
        match id {
            None => Some(-1),
            Some(id) => self.groups.get(id).map(|&i| i64::try_from(i).unwrap_or(i64::MAX)),
        }
    }

    fn string(&mut self, s: Option<&str>) -> i64 {
        let Some(s) = s else { return -1 };
        if let Some(&i) = self.string_places.get(s) {
            return i64::try_from(i).unwrap_or(i64::MAX);
        }
        let i = self.strings.len();
        self.strings.push(s.to_owned());
        self.string_places.insert(s.to_owned(), i);
        i64::try_from(i).unwrap_or(i64::MAX)
    }

    /// The key's kind and its A, B, C, D places; None for an id the request does not hold.
    fn key(&mut self, key: &Key) -> Option<(KeyKind, [i64; 4])> {
        Some(match key {
            Key::Section(s) => (KeyKind::Section, [self.section(s)?, -1, -1, -1]),
            Key::EmptySection(s) => (KeyKind::EmptySection, [self.section(s)?, -1, -1, -1]),
            Key::Group(g) => (KeyKind::Group, [self.group(Some(g))?, -1, -1, -1]),
            Key::EmptyGroup(g) => (KeyKind::EmptyGroup, [self.group(Some(g))?, -1, -1, -1]),
            Key::Workspace(w) => (
                KeyKind::Workspace,
                [i64::try_from(*self.workspaces.get(w.as_str())?).unwrap_or(i64::MAX), -1, -1, -1],
            ),
            Key::Item(i) => (
                KeyKind::Item,
                [i64::try_from(*self.items.get(i.as_str())?).unwrap_or(i64::MAX), -1, -1, -1],
            ),
            Key::Block(doc) => {
                (KeyKind::Block, [self.section(&SectionId::Custom(doc.clone()))?, -1, -1, -1])
            }
            Key::Folder(s, folder) => {
                let section = self.section(s)?;
                (KeyKind::Folder, [section, self.string(Some(folder)), -1, -1])
            }
            Key::Status(status) => (KeyKind::Status, [status_place(*status), -1, -1, -1]),
            Key::DoneFold(fold) => (KeyKind::DoneFold, self.fold(fold)?),
            Key::ShowMore(fold) => (KeyKind::ShowMore, self.fold(fold)?),
            Key::ListHeader(header) => {
                (KeyKind::ListHeader, [i64::from(*header == ListHeader::Recents), -1, -1, -1])
            }
        })
    }

    fn fold(&mut self, fold: &FoldId) -> Option<[i64; 4]> {
        let kind = match fold.kind {
            FoldKind::Done => 0,
            FoldKind::Settled => 1,
            FoldKind::Automatic => 2,
            FoldKind::Archived => 3,
            FoldKind::Projects => 4,
        };
        Some([
            self.section(&fold.section)?,
            self.group(fold.group.as_deref())?,
            kind,
            self.string(fold.folder.as_deref()),
        ])
    }
}

fn status_place(status: StatusSection) -> i64 {
    match status {
        StatusSection::NeedsYou => 0,
        StatusSection::Done => 1,
        StatusSection::Failed => 2,
        StatusSection::CiFailing => 3,
        StatusSection::Working => 4,
        StatusSection::Idle => 5,
    }
}

fn int(n: usize) -> Number {
    Number::Int(i64::try_from(n).unwrap_or(i64::MAX))
}

fn push_row(out: &mut Vec<Number>, places: &mut Places<'_>, row: &Row) -> Option<()> {
    let (kind, [a, b, c, d]) = places.key(&row.key)?;
    let section = places.section(&row.section)?;
    let group = places.group(row.group.as_deref())?;
    let color = places.string(row.group_color.as_deref());
    let content = row.content.as_ref();
    let roll_up = content.and_then(|c| c.roll_up);
    let flags = [
        (row.is_last_in_group, IS_LAST_IN_GROUP),
        (row.is_collapsed, IS_COLLAPSED),
        (row.titles_projects, TITLES_PROJECTS),
        (row.stands_for_group, STANDS_FOR_GROUP),
        (content.is_some(), HAS_CONTENT),
        (roll_up.is_some(), HAS_ROLL_UP),
    ]
    .iter()
    .filter(|(on, _)| *on)
    .fold(0, |all, (_, flag)| all | flag);
    let tree_fold = match content.and_then(|c| c.tree_fold) {
        None => 0,
        Some(TreeFold::Expanded) => 1,
        Some(TreeFold::Collapsed) => 2,
    };
    out.extend_from_slice(&[
        Number::Int(kind as i64),
        Number::Int(a),
        Number::Int(b),
        Number::Int(c),
        Number::Int(d),
        Number::Float(row.y),
        Number::Float(row.height),
        Number::Int(section),
        Number::Int(group),
        int(row.sibling_index),
        Number::Int(row.parent_index.map_or(-1, |p| i64::try_from(p).unwrap_or(i64::MAX))),
        Number::Int(flags),
        int(row.child_count),
        Number::Int(color),
        int(row.depth),
        int(content.map_or(0, |c| c.tree_depth)),
        Number::Int(tree_fold),
    ]);
    if let Some(r) = roll_up {
        out.extend_from_slice(&[
            int(r.blocked),
            int(r.failed),
            int(r.running),
            int(r.unread),
            int(r.total),
        ]);
    }
    Some(())
}

/// `layout` packed against the request it answers; None when a row names an id the request does not hold.
pub fn pack(request: &MakeRequest, layout: &Layout) -> Option<Packed> {
    let ids: Vec<SectionId> = request.sections.iter().map(|s| s.id()).collect();
    let mut places = Places::new(request, &ids);
    let mut rows = Vec::with_capacity(layout.rows.len().saturating_mul(ROW_FIELDS));
    for row in &layout.rows {
        push_row(&mut rows, &mut places, row)?;
    }
    Some(Packed {
        total_height: layout.total_height,
        gap_height: layout.gap_height,
        gap_shift: layout.gap_shift,
        row_spacing: layout.row_spacing,
        gap_y: layout.gap_y,
        pinned_chats_y: layout.pinned_chats_y,
        earlier_chats_y: layout.earlier_chats_y,
        row_count: layout.rows.len(),
        strings: places.strings,
        rows,
    })
}

/// `make`, packed.
pub fn make_packed(request: &MakeRequest) -> Option<Packed> {
    pack(request, &make(&request.sections, &request.metrics, &request.options))
}

#[cfg(test)]
#[path = "sidebar_layout_pack_tests.rs"]
mod tests;
