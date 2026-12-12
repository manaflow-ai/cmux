//! The sidebar layout's rows as bytes, for the layout handle (`sidebar_layout_state`): the app hands its rows over
//! once (a seed) and gets back only the rows a splice made, so neither side runs a JSON coder over a row. A seed of
//! 15,000 rows as JSON was the cost this replaces (one `JSONEncoder` pass per row on the app's main thread).
//!
//! Everything is little endian and unaligned. A string is a `u32` byte count and its UTF-8.
//!
//! A layout: `u32` [`VERSION`], `u32` row count, `f64` total height, `f64` row spacing, `u8` flags ([`HAS_GAP`],
//! [`HAS_PINNED_CHATS`], [`HAS_EARLIER_CHATS`]), `f64` gap y, `f64` gap height, `f64` gap shift, `f64` pinned chats
//! y, `f64` earlier chats y (a value its flag leaves out is 0), then the rows.
//!
//! A row, in a run of rows: `u8` flags ([`SECTION_SAME`] ... [`STANDS_FOR_GROUP`]), `u8` more flags ([`HAS_COLOR`]
//! ... [`HAS_ROLL_UP`]), the key, `f64` y, `f64` height, the section id unless [`SECTION_SAME`], the group's id when
//! [`HAS_GROUP`] without [`GROUP_SAME`], `u32` sibling index, `u32` parent index when [`HAS_PARENT`], `u32` child
//! count, `u32` depth, the group color when [`HAS_COLOR`], `u32` tree depth when [`HAS_CONTENT`], and the roll-up's
//! five `u32` (blocked, failed, running, unread, total) when [`HAS_ROLL_UP`]. "Same" is the row before it in the run:
//! a list's rows come section by section and group by group, so most rows carry neither id.
//!
//! A key: `u8` tag (0 section, 1 group, 2 workspace, 3 empty section, 4 empty group, 5 folder, 6 status, 7 item,
//! 8 block, 9 done fold, 10 show more, 11 list header) and its value: a string, a section id, a section id and a
//! string (folder), a `u8` (status in `SidebarStatusSection`'s order; list header 0 projects, 1 recents), or a fold id.
//! A section id: `u8` 0 pinned, 1 machine, 2 custom, the last two with a string. A fold id: a section id, `u8` has
//! group and the string, `u8` kind (0 done, 1 settled, 2 automatic, 3 archived, 4 projects), `u8` has folder and the
//! string.

use crate::sidebar_layout_engine::{
    Content, FoldId, FoldKind, Key, Layout, ListHeader, RollUp, Row, SectionId, StatusSection,
    TreeFold,
};

/// The byte form's version, first in a layout.
pub const VERSION: u32 = 1;

pub const HAS_GAP: u8 = 1;
pub const HAS_PINNED_CHATS: u8 = 1 << 1;
pub const HAS_EARLIER_CHATS: u8 = 1 << 2;

pub const SECTION_SAME: u8 = 1;
pub const HAS_GROUP: u8 = 1 << 1;
pub const GROUP_SAME: u8 = 1 << 2;
pub const HAS_PARENT: u8 = 1 << 3;
pub const LAST_IN_GROUP: u8 = 1 << 4;
pub const COLLAPSED: u8 = 1 << 5;
pub const TITLES_PROJECTS: u8 = 1 << 6;
pub const STANDS_FOR_GROUP: u8 = 1 << 7;

pub const HAS_COLOR: u8 = 1;
pub const HAS_CONTENT: u8 = 1 << 1;
pub const HAS_TREE_FOLD: u8 = 1 << 2;
pub const TREE_FOLD_COLLAPSED: u8 = 1 << 3;
pub const HAS_ROLL_UP: u8 = 1 << 4;

const STATUS: [StatusSection; 6] = [
    StatusSection::NeedsYou,
    StatusSection::Done,
    StatusSection::Failed,
    StatusSection::CiFailing,
    StatusSection::Working,
    StatusSection::Idle,
];

const FOLD_KINDS: [FoldKind; 5] = [
    FoldKind::Done,
    FoldKind::Settled,
    FoldKind::Automatic,
    FoldKind::Archived,
    FoldKind::Projects,
];

fn tag_of<T: PartialEq + Copy>(all: &[T], value: T) -> u8 {
    all.iter().position(|v| *v == value).and_then(|i| u8::try_from(i).ok()).unwrap_or(0)
}

/// A count as the byte form holds it: a list never has `u32::MAX` rows.
pub fn count(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

// MARK: - Writing

pub fn put_u8(out: &mut Vec<u8>, value: u8) {
    out.push(value);
}

pub fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

pub fn put_i32(out: &mut Vec<u8>, value: i32) {
    out.extend_from_slice(&value.to_le_bytes());
}

pub fn put_f64(out: &mut Vec<u8>, value: f64) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    put_u32(out, count(value.len()));
    out.extend_from_slice(value.as_bytes());
}

fn put_section(out: &mut Vec<u8>, id: &SectionId) {
    match id {
        SectionId::Pinned => put_u8(out, 0),
        SectionId::Machine(machine) => {
            put_u8(out, 1);
            put_str(out, machine);
        }
        SectionId::Custom(custom) => {
            put_u8(out, 2);
            put_str(out, custom);
        }
    }
}

fn put_optional_str(out: &mut Vec<u8>, value: Option<&str>) {
    match value {
        Some(value) => {
            put_u8(out, 1);
            put_str(out, value);
        }
        None => put_u8(out, 0),
    }
}

fn put_fold(out: &mut Vec<u8>, fold: &FoldId) {
    put_section(out, &fold.section);
    put_optional_str(out, fold.group.as_deref());
    put_u8(out, tag_of(&FOLD_KINDS, fold.kind));
    put_optional_str(out, fold.folder.as_deref());
}

fn put_key(out: &mut Vec<u8>, key: &Key) {
    match key {
        Key::Section(id) => {
            put_u8(out, 0);
            put_section(out, id);
        }
        Key::Group(id) => {
            put_u8(out, 1);
            put_str(out, id);
        }
        Key::Workspace(id) => {
            put_u8(out, 2);
            put_str(out, id);
        }
        Key::EmptySection(id) => {
            put_u8(out, 3);
            put_section(out, id);
        }
        Key::EmptyGroup(id) => {
            put_u8(out, 4);
            put_str(out, id);
        }
        Key::Folder(id, folder) => {
            put_u8(out, 5);
            put_section(out, id);
            put_str(out, folder);
        }
        Key::Status(status) => {
            put_u8(out, 6);
            put_u8(out, tag_of(&STATUS, *status));
        }
        Key::Item(id) => {
            put_u8(out, 7);
            put_str(out, id);
        }
        Key::Block(id) => {
            put_u8(out, 8);
            put_str(out, id);
        }
        Key::DoneFold(fold) => {
            put_u8(out, 9);
            put_fold(out, fold);
        }
        Key::ShowMore(fold) => {
            put_u8(out, 10);
            put_fold(out, fold);
        }
        Key::ListHeader(header) => {
            put_u8(out, 11);
            put_u8(out, u8::from(*header == ListHeader::Recents));
        }
    }
}

/// One row of a run; `previous` is the row before it in the run.
fn put_row(out: &mut Vec<u8>, row: &Row, previous: Option<&Row>) {
    let section_same = previous.is_some_and(|p| p.section == row.section);
    let group_same = row.group.is_some() && previous.is_some_and(|p| p.group == row.group);
    let mut flags = 0u8;
    for (bit, on) in [
        (SECTION_SAME, section_same),
        (HAS_GROUP, row.group.is_some()),
        (GROUP_SAME, group_same),
        (HAS_PARENT, row.parent_index.is_some()),
        (LAST_IN_GROUP, row.is_last_in_group),
        (COLLAPSED, row.is_collapsed),
        (TITLES_PROJECTS, row.titles_projects),
        (STANDS_FOR_GROUP, row.stands_for_group),
    ] {
        if on {
            flags |= bit;
        }
    }
    let content = row.content.as_ref();
    let fold = content.and_then(|c| c.tree_fold);
    let roll_up = content.and_then(|c| c.roll_up);
    let mut more = 0u8;
    for (bit, on) in [
        (HAS_COLOR, row.group_color.is_some()),
        (HAS_CONTENT, content.is_some()),
        (HAS_TREE_FOLD, fold.is_some()),
        (TREE_FOLD_COLLAPSED, fold == Some(TreeFold::Collapsed)),
        (HAS_ROLL_UP, roll_up.is_some()),
    ] {
        if on {
            more |= bit;
        }
    }
    put_u8(out, flags);
    put_u8(out, more);
    put_key(out, &row.key);
    put_f64(out, row.y);
    put_f64(out, row.height);
    if !section_same {
        put_section(out, &row.section);
    }
    if let Some(group) = row.group.as_deref().filter(|_| !group_same) {
        put_str(out, group);
    }
    put_u32(out, count(row.sibling_index));
    if let Some(parent) = row.parent_index {
        put_u32(out, count(parent));
    }
    put_u32(out, count(row.child_count));
    put_u32(out, count(row.depth));
    if let Some(color) = &row.group_color {
        put_str(out, color);
    }
    if let Some(content) = content {
        put_u32(out, count(content.tree_depth));
    }
    if let Some(r) = roll_up {
        for n in [r.blocked, r.failed, r.running, r.unread, r.total] {
            put_u32(out, count(n));
        }
    }
}

/// A run of rows.
pub fn put_rows<'a>(out: &mut Vec<u8>, rows: impl IntoIterator<Item = &'a Row>) {
    let mut previous = None;
    for row in rows {
        put_row(out, row, previous);
        previous = Some(row);
    }
}

/// A layout (a seed).
pub fn put_layout(out: &mut Vec<u8>, layout: &Layout) {
    put_u32(out, VERSION);
    put_u32(out, count(layout.rows.len()));
    put_f64(out, layout.total_height);
    put_f64(out, layout.row_spacing);
    let mut flags = 0u8;
    for (bit, on) in [
        (HAS_GAP, layout.gap_y.is_some()),
        (HAS_PINNED_CHATS, layout.pinned_chats_y.is_some()),
        (HAS_EARLIER_CHATS, layout.earlier_chats_y.is_some()),
    ] {
        if on {
            flags |= bit;
        }
    }
    put_u8(out, flags);
    put_f64(out, layout.gap_y.unwrap_or(0.0));
    put_f64(out, layout.gap_height);
    put_f64(out, layout.gap_shift);
    put_f64(out, layout.pinned_chats_y.unwrap_or(0.0));
    put_f64(out, layout.earlier_chats_y.unwrap_or(0.0));
    put_rows(out, &layout.rows);
}

// MARK: - Reading

/// Bytes read from the front; every read answers nil past the end.
pub struct Reader<'a> {
    bytes: &'a [u8],
}

impl<'a> Reader<'a> {
    pub fn new(bytes: &'a [u8]) -> Reader<'a> {
        Reader { bytes }
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (head, rest) = self.bytes.split_at_checked(n)?;
        self.bytes = rest;
        Some(head)
    }

    pub fn u8(&mut self) -> Option<u8> {
        self.take(1)?.first().copied()
    }

    pub fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    pub fn i32(&mut self) -> Option<i32> {
        Some(i32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    pub fn f64(&mut self) -> Option<f64> {
        Some(f64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }

    fn index(&mut self) -> Option<usize> {
        usize::try_from(self.u32()?).ok()
    }

    fn string(&mut self) -> Option<String> {
        let n = self.index()?;
        String::from_utf8(self.take(n)?.to_vec()).ok()
    }

    fn optional_string(&mut self) -> Option<Option<String>> {
        match self.u8()? {
            0 => Some(None),
            1 => Some(Some(self.string()?)),
            _ => None,
        }
    }

    fn section(&mut self) -> Option<SectionId> {
        match self.u8()? {
            0 => Some(SectionId::Pinned),
            1 => Some(SectionId::Machine(self.string()?)),
            2 => Some(SectionId::Custom(self.string()?)),
            _ => None,
        }
    }

    fn fold(&mut self) -> Option<FoldId> {
        let section = self.section()?;
        let group = self.optional_string()?;
        let kind = *FOLD_KINDS.get(usize::from(self.u8()?))?;
        let folder = self.optional_string()?;
        Some(FoldId { section, group, kind, folder })
    }

    fn key(&mut self) -> Option<Key> {
        Some(match self.u8()? {
            0 => Key::Section(self.section()?),
            1 => Key::Group(self.string()?),
            2 => Key::Workspace(self.string()?),
            3 => Key::EmptySection(self.section()?),
            4 => Key::EmptyGroup(self.string()?),
            5 => {
                let section = self.section()?;
                Key::Folder(section, self.string()?)
            }
            6 => Key::Status(*STATUS.get(usize::from(self.u8()?))?),
            7 => Key::Item(self.string()?),
            8 => Key::Block(self.string()?),
            9 => Key::DoneFold(self.fold()?),
            10 => Key::ShowMore(self.fold()?),
            11 => Key::ListHeader(match self.u8()? {
                0 => ListHeader::Projects,
                1 => ListHeader::Recents,
                _ => return None,
            }),
            _ => return None,
        })
    }

    /// One row of a run; `previous` is the row before it in the run.
    fn row(&mut self, previous: Option<&Row>) -> Option<Row> {
        let flags = self.u8()?;
        let more = self.u8()?;
        let on = |bit: u8| flags & bit != 0;
        let also = |bit: u8| more & bit != 0;
        let key = self.key()?;
        let y = self.f64()?;
        let height = self.f64()?;
        let section = if on(SECTION_SAME) { previous?.section.clone() } else { self.section()? };
        let group = match (on(HAS_GROUP), on(GROUP_SAME)) {
            (false, _) => None,
            (true, true) => Some(previous?.group.clone()?),
            (true, false) => Some(self.string()?),
        };
        let mut row = Row::new(key, y, height, section);
        row.group = group;
        row.sibling_index = self.index()?;
        row.parent_index = if on(HAS_PARENT) { Some(self.index()?) } else { None };
        row.child_count = self.index()?;
        row.depth = self.index()?;
        row.is_last_in_group = on(LAST_IN_GROUP);
        row.is_collapsed = on(COLLAPSED);
        row.titles_projects = on(TITLES_PROJECTS);
        row.stands_for_group = on(STANDS_FOR_GROUP);
        row.group_color = if also(HAS_COLOR) { Some(self.string()?) } else { None };
        if also(HAS_CONTENT) {
            let tree_depth = self.index()?;
            let tree_fold = also(HAS_TREE_FOLD).then_some(if also(TREE_FOLD_COLLAPSED) {
                TreeFold::Collapsed
            } else {
                TreeFold::Expanded
            });
            let roll_up = if also(HAS_ROLL_UP) {
                Some(RollUp {
                    blocked: self.index()?,
                    failed: self.index()?,
                    running: self.index()?,
                    unread: self.index()?,
                    total: self.index()?,
                })
            } else {
                None
            };
            row.content = Some(Content { tree_depth, tree_fold, roll_up });
        }
        Some(row)
    }

    /// A run of `n` rows.
    pub fn rows(&mut self, n: usize) -> Option<Vec<Row>> {
        // A row is more than one byte: a count past the bytes left is refused before any row is read.
        if n > self.bytes.len() {
            return None;
        }
        let mut rows: Vec<Row> = Vec::with_capacity(n);
        for _ in 0..n {
            let row = self.row(rows.last())?;
            rows.push(row);
        }
        Some(rows)
    }

    /// A layout (a seed); nil for another version or bytes that are not one.
    pub fn layout(&mut self) -> Option<Layout> {
        if self.u32()? != VERSION {
            return None;
        }
        let n = self.index()?;
        let total_height = self.f64()?;
        let row_spacing = self.f64()?;
        let flags = self.u8()?;
        let gap_y = self.f64()?;
        let gap_height = self.f64()?;
        let gap_shift = self.f64()?;
        let pinned_chats_y = self.f64()?;
        let earlier_chats_y = self.f64()?;
        let rows = self.rows(n)?;
        Some(Layout {
            rows,
            total_height,
            gap_y: (flags & HAS_GAP != 0).then_some(gap_y),
            gap_height,
            gap_shift,
            row_spacing,
            pinned_chats_y: (flags & HAS_PINNED_CHATS != 0).then_some(pinned_chats_y),
            earlier_chats_y: (flags & HAS_EARLIER_CHATS != 0).then_some(earlier_chats_y),
        })
    }
}
