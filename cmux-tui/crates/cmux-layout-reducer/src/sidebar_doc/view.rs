//! The flat rows one window draws: the document reconciled with the live
//! workspace set, the window's filter (room, machines), the text filter and
//! the collapsed groups and sections.
//!
//! - A live workspace with no item shows at the end of its machine
//!   section (a machine section with no stored section is drawn after the
//!   last machine section). Its row key is its item id to be
//!   ([`workspace_item_id`]), so a client can adopt and move it in one
//!   `sidebar.apply`.
//! - A closed workspace (placed, not live) draws dimmed in a section that
//!   keeps closed items (Pinned, custom) and is hidden in the others.
//! - An archived item (and everything under an archived group) draws
//!   dimmed with `archived`; it lists after its unarchived siblings, and
//!   the live workspaces with no item yet show above a section's archived
//!   tail (plans/cmux-next/archiving-DESIGN.md).
//! - A machine section shows its header only when more than one machine
//!   section shows (one machine is the main list, no header, as today).
//! - A text filter shows the items whose title matches, a group whose name
//!   matches with all its children, and a group with a matching child; it
//!   ignores collapse, and a section shows its header only when a row of
//!   it shows.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use super::doc::Doc;
use super::model::*;

/// A live workspace of one machine, with the title the filter matches.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveWorkspace {
    pub session_id: String,
    pub workspace_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

/// Which sections one window shows.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct WindowFilter {
    /// The window's room: sections of another room are hidden.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
    /// The machines the window shows; absent shows every machine.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sessions: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ViewRequest {
    #[serde(default)]
    pub live: Vec<LiveWorkspace>,
    #[serde(default)]
    pub window: WindowFilter,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub filter: Option<String>,
    /// The collapsed group and section ids of this window. Absent: each
    /// group's stored `collapsed`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collapsed: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Row {
    pub key: String,
    /// `section` for a header, `app_section` for a titleless provider-owned section,
    /// else the body kind (`workspace`, `group`, ...).
    pub kind: String,
    pub section: SectionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<ItemId>,
    pub depth: u8,
    /// The document item; absent for a header and an unplaced workspace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item: Option<ItemId>,
    pub dimmed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "ref")]
    pub reference: Option<WorkspaceRef>,
    /// A group or section header drawn collapsed.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub collapsed: bool,
    /// An archived item, or one under an archived group: drawn dimmed.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub archived: bool,
}

thread_local! {
    static ROWS_BUILT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// Rows built on this thread since the last call (it resets the count): the
/// work count the scale tests hold to the rows a change touches.
pub fn take_rows_built() -> usize {
    ROWS_BUILT.with(|built| built.replace(0))
}

fn count_row() {
    ROWS_BUILT.with(|built| built.set(built.get().saturating_add(1)));
}

fn hash_pair(session: &str, workspace: &str) -> usize {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in session.as_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h ^= 0xff;
    h = h.wrapping_mul(0x0000_0100_0000_01b3);
    for &b in workspace.as_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    #[allow(
        clippy::cast_possible_truncation,
        reason = "hash bits are masked to a power-of-two table index"
    )]
    {
        (h ^ (h >> 32)) as usize
    }
}

/// The live workspaces of one view, indexed by `(session, workspace id)`
/// with their place in live order. Uses a flat open-addressed linear-probing
/// table referencing `list` directly (zero `String` clones, zero nested maps).
#[derive(Debug, Clone, Default)]
pub struct LiveIndex {
    list: Vec<LiveWorkspace>,
    /// Open-addressed linear-probing table storing `index + 1` (`0` = empty).
    slots: Vec<u32>,
    count: usize,
}

impl LiveIndex {
    pub fn new(list: Vec<LiveWorkspace>) -> Self {
        let cap = list.len().saturating_mul(2).next_power_of_two().max(16);
        let mut index = LiveIndex { list, slots: vec![0_u32; cap], count: 0 };
        for i in 0..index.list.len() {
            index.insert_if_absent(i);
        }
        index
    }

    fn grow(&mut self) {
        let new_cap = self.slots.len().saturating_mul(2).max(16);
        let mut new_slots = vec![0_u32; new_cap];
        let mask = new_cap.saturating_sub(1);
        for &entry in &self.slots {
            if entry == 0 {
                continue;
            }
            let idx = entry.saturating_sub(1) as usize;
            let Some(live) = self.list.get(idx) else { continue };
            let mut pos = hash_pair(&live.session_id, &live.workspace_id) & mask;
            while new_slots.get(pos).copied().unwrap_or(1) != 0 {
                pos = pos.wrapping_add(1) & mask;
            }
            if let Some(slot) = new_slots.get_mut(pos) {
                *slot = entry;
            }
        }
        self.slots = new_slots;
    }

    fn insert_if_absent(&mut self, index: usize) {
        if self.slots.is_empty() || self.count.saturating_mul(2) >= self.slots.len() {
            self.grow();
        }
        let Some(live) = self.list.get(index) else { return };
        let mask = self.slots.len().saturating_sub(1);
        let mut pos = hash_pair(&live.session_id, &live.workspace_id) & mask;
        loop {
            let entry = self.slots.get(pos).copied().unwrap_or(0);
            if entry == 0 {
                if let Some(slot) = self.slots.get_mut(pos) {
                    *slot = u32::try_from(index).unwrap_or(u32::MAX).saturating_add(1);
                    self.count = self.count.saturating_add(1);
                }
                return;
            }
            let existing = entry.saturating_sub(1) as usize;
            if let Some(cur) = self.list.get(existing)
                && cur.session_id == live.session_id
                && cur.workspace_id == live.workspace_id
            {
                return;
            }
            pos = pos.wrapping_add(1) & mask;
        }
    }

    /// Appends one workspace whose `(session_id, workspace_id)` is not yet indexed, returning its index.
    pub(super) fn push_unique(&mut self, live: LiveWorkspace) -> usize {
        let index = self.list.len();
        self.list.push(live);
        if self.slots.is_empty() || self.count.saturating_mul(2) >= self.slots.len() {
            self.grow();
        }
        if let Some(entry_live) = self.list.get(index) {
            let mask = self.slots.len().saturating_sub(1);
            let mut pos = hash_pair(&entry_live.session_id, &entry_live.workspace_id) & mask;
            let encoded = u32::try_from(index).unwrap_or(u32::MAX).saturating_add(1);
            loop {
                let entry = self.slots.get(pos).copied().unwrap_or(0);
                if entry == 0 {
                    if let Some(slot) = self.slots.get_mut(pos) {
                        *slot = encoded;
                        self.count = self.count.saturating_add(1);
                    }
                    break;
                }
                let existing = entry.saturating_sub(1) as usize;
                if let Some(cur) = self.list.get(existing)
                    && cur.session_id == entry_live.session_id
                    && cur.workspace_id == entry_live.workspace_id
                {
                    if let Some(slot) = self.slots.get_mut(pos) {
                        *slot = encoded;
                    }
                    break;
                }
                pos = pos.wrapping_add(1) & mask;
            }
        }
        index
    }

    /// Pops the last workspace when its recorded index is the tail (unique key), returning `(index, live)`.
    pub(super) fn pop_unique(&mut self) -> Option<(usize, LiveWorkspace)> {
        let index = self.list.len().checked_sub(1)?;
        let live = self.list.pop()?;
        if !self.slots.is_empty() {
            let mask = self.slots.len().saturating_sub(1);
            let target = u32::try_from(index).unwrap_or(u32::MAX).saturating_add(1);
            let mut pos = hash_pair(&live.session_id, &live.workspace_id) & mask;
            loop {
                let entry = self.slots.get(pos).copied().unwrap_or(0);
                if entry == 0 {
                    break;
                }
                if entry == target {
                    // Backward-shift deletion preserves open-addressed linear-probing invariants
                    // with zero tombstones.
                    let mut hole = pos;
                    let mut scan = pos.wrapping_add(1) & mask;
                    loop {
                        let next_entry = self.slots.get(scan).copied().unwrap_or(0);
                        if next_entry == 0 {
                            if let Some(slot) = self.slots.get_mut(hole) {
                                *slot = 0;
                            }
                            break;
                        }
                        let next_idx = next_entry.saturating_sub(1) as usize;
                        let home = self
                            .list
                            .get(next_idx)
                            .map_or(scan, |l| hash_pair(&l.session_id, &l.workspace_id) & mask);
                        let dist_scan = scan.wrapping_sub(home) & mask;
                        let dist_hole = hole.wrapping_sub(home) & mask;
                        if dist_hole < dist_scan {
                            if let Some(slot) = self.slots.get_mut(hole) {
                                *slot = next_entry;
                            }
                            hole = scan;
                        }
                        scan = scan.wrapping_add(1) & mask;
                    }
                    self.count = self.count.saturating_sub(1);
                    break;
                }
                pos = pos.wrapping_add(1) & mask;
            }
        }
        Some((index, live))
    }

    pub fn list(&self) -> &[LiveWorkspace] {
        &self.list
    }

    /// The place of `(session, workspace)` in live order (its first entry).
    pub fn position(&self, session: &str, workspace: &str) -> Option<usize> {
        if self.slots.is_empty() {
            return None;
        }
        let mask = self.slots.len().saturating_sub(1);
        let mut pos = hash_pair(session, workspace) & mask;
        loop {
            let entry = self.slots.get(pos).copied().unwrap_or(0);
            if entry == 0 {
                return None;
            }
            let idx = entry.saturating_sub(1) as usize;
            if let Some(live) = self.list.get(idx)
                && live.session_id == session
                && live.workspace_id == workspace
            {
                return Some(idx);
            }
            pos = pos.wrapping_add(1) & mask;
        }
    }

    fn get(&self, reference: &WorkspaceRef) -> Option<&LiveWorkspace> {
        self.position(&reference.session_id, &reference.workspace_id)
            .and_then(|at| self.list.get(at))
    }
}

/// The live set a view reads: borrowed from the request for one full view
/// (no copy), or the kept index of an incremental one.
pub(super) enum Live<'a> {
    Borrowed(HashMap<(&'a str, &'a str), &'a LiveWorkspace>),
    Kept(&'a LiveIndex),
}

impl<'a> Live<'a> {
    pub(super) fn borrowed(list: &'a [LiveWorkspace]) -> Self {
        let mut map = HashMap::with_capacity(list.len());
        for live in list {
            map.insert((live.session_id.as_str(), live.workspace_id.as_str()), live);
        }
        Live::Borrowed(map)
    }

    fn get(&self, reference: &WorkspaceRef) -> Option<&'a LiveWorkspace> {
        match self {
            Live::Borrowed(map) => {
                map.get(&(reference.session_id.as_str(), reference.workspace_id.as_str())).copied()
            }
            Live::Kept(index) => index.get(reference),
        }
    }
}

/// What every row of one view reads besides the document: the live set, the
/// text filter and the collapsed ids.
pub(super) struct Context<'a> {
    live: Live<'a>,
    pub(super) needle: Option<String>,
    collapsed: Option<HashSet<&'a str>>,
}

impl<'a> Context<'a> {
    pub(super) fn new(live: Live<'a>, request: &'a ViewRequest) -> Self {
        Context {
            live,
            needle: request
                .filter
                .as_ref()
                .map(|text| text.trim().to_lowercase())
                .filter(|text| !text.is_empty()),
            collapsed: request
                .collapsed
                .as_ref()
                .map(|ids| ids.iter().map(String::as_str).collect()),
        }
    }

    pub(super) fn is_live(&self, reference: &WorkspaceRef) -> bool {
        self.live.get(reference).is_some()
    }

    pub(super) fn matches(&self, text: &str) -> bool {
        self.needle.as_ref().is_none_or(|needle| {
            if needle.is_empty() {
                return true;
            }
            if text.is_ascii() && needle.is_ascii() {
                return text
                    .as_bytes()
                    .windows(needle.len())
                    .any(|w| w.eq_ignore_ascii_case(needle.as_bytes()));
            }
            text.to_lowercase().contains(needle)
        })
    }

    /// Whether `item` passes the text filter without allocating a title string on the
    /// hot path (for URLs, falls back to formatting `"{title} {url}"` only when the
    /// needle contains a space and neither side matched individually).
    fn shows(&self, item: &Item) -> bool {
        let Some(needle) = self.needle.as_deref() else { return true };
        match &item.body {
            Body::Workspace { reference } => {
                let text = self
                    .live
                    .get(reference)
                    .and_then(|live| live.title.as_deref())
                    .or_else(|| item.label())
                    .unwrap_or("");
                self.matches(text)
            }
            Body::Group { name, .. } => self.matches(name),
            Body::Url { url, title, .. } => {
                let title_str = title.as_deref().unwrap_or("");
                if self.matches(title_str) || self.matches(url) {
                    return true;
                }
                if needle.contains(' ') && !title_str.is_empty() {
                    return self.matches(&format!("{title_str} {url}"));
                }
                false
            }
            Body::Builtin { id }
            | Body::App { id }
            | Body::Room { id }
            | Body::SavedGroup { id } => self.matches(item.label().unwrap_or(id)),
            Body::Tab { reference } => self.matches(item.label().unwrap_or(reference)),
            Body::Ref { value, .. } => self.matches(item.label().unwrap_or(value)),
        }
    }

    pub(super) fn is_collapsed(&self, id: &str, stored: bool) -> bool {
        if self.needle.is_some() {
            return false;
        }
        match &self.collapsed {
            Some(set) => set.contains(id),
            None => stored,
        }
    }
}

fn item_row(item: &Item, depth: u8, dimmed: bool, collapsed: bool, archived: bool) -> Row {
    count_row();
    Row {
        key: item.id.clone(),
        kind: item.body.kind_name().into(),
        section: item.section.clone(),
        parent: item.parent.clone(),
        depth,
        item: Some(item.id.clone()),
        dimmed,
        reference: item.body.workspace().cloned(),
        collapsed,
        archived: archived || item.archived(),
    }
}

/// The rows of a group and its subtree at `depth`: the group's row, then
/// (unless it is collapsed) its children, a subgroup with its own rows.
/// With a text filter, a group whose name matches shows its whole subtree
/// (`shown`), and a group with a matching row anywhere under it shows as the
/// path to that row; otherwise the group shows nothing.
struct GroupEnv<'a> {
    doc: &'a Doc,
    context: &'a Context<'a>,
    section: &'a Section,
}

fn push_group_rows(
    env: &GroupEnv<'_>,
    group: &Item,
    depth: u8,
    shown: bool,
    archived: bool,
    out: &mut Vec<Row>,
) {
    let (doc, context, section) = (env.doc, env.context, env.section);
    let Body::Group { collapsed, .. } = &group.body else { return };
    let archived = archived || group.archived();
    let name_matches = shown || context.shows(group);
    let folded = context.is_collapsed(&group.id, *collapsed);
    let next_depth = depth.saturating_add(1);
    if name_matches {
        out.push(item_row(group, depth, false, folded, archived));
        if folded || usize::from(depth) >= MAX_GROUP_DEPTH {
            return;
        }
        for child in doc.list(&section.id, Some(group.id.as_str())) {
            if child.body.is_group() {
                push_group_rows(env, child, next_depth, true, archived, out);
                continue;
            }
            let live = child.body.workspace().is_none_or(|r| context.is_live(r));
            if !live && !section.keeps_closed {
                continue;
            }
            out.push(item_row(child, next_depth, !live, false, archived));
        }
        return;
    }
    let mut inner = Vec::new();
    // A valid document has at most MAX_GROUP_DEPTH levels; the bound keeps a
    // corrupt one finite.
    if usize::from(depth) < MAX_GROUP_DEPTH {
        for child in doc.list(&section.id, Some(group.id.as_str())) {
            if child.body.is_group() {
                push_group_rows(env, child, next_depth, false, archived, &mut inner);
                continue;
            }
            let live = child.body.workspace().is_none_or(|r| context.is_live(r));
            if !live && !section.keeps_closed {
                continue;
            }
            if context.shows(child) {
                inner.push(item_row(child, next_depth, !live, false, archived));
            }
        }
    }
    if inner.is_empty() {
        return;
    }
    out.push(item_row(group, depth, false, folded, archived));
    if !folded {
        out.extend(inner);
    }
}

/// The rows of one top-level item of `section` (a group with its subtree):
/// a block, which depends only on that item's tree, the section and the
/// context, so a change rebuilds only the blocks it touches.
pub(super) fn block_rows(
    doc: &Doc,
    context: &Context<'_>,
    section: &Section,
    item: &Item,
) -> Vec<Row> {
    let cap = if item.body.is_group() {
        doc.list_len(&section.id, Some(item.id.as_str())).saturating_add(1)
    } else {
        1
    };
    let mut out = Vec::with_capacity(cap);
    push_block(doc, context, section, item, &mut out);
    out
}

/// [`block_rows`] appended to `out`.
fn push_block(
    doc: &Doc,
    context: &Context<'_>,
    section: &Section,
    item: &Item,
    out: &mut Vec<Row>,
) {
    match &item.body {
        Body::Workspace { reference } => {
            let live = context.is_live(reference);
            if (live || section.keeps_closed) && context.shows(item) {
                out.push(item_row(item, 0, !live, false, false));
            }
        }
        Body::Group { .. } => {
            let env = GroupEnv { doc, context, section };
            push_group_rows(&env, item, 0, false, false, out);
        }
        _ => {
            if context.shows(item) {
                out.push(item_row(item, 0, false, false, false));
            }
        }
    }
}

/// The row of a live workspace the document does not place yet, in
/// `section` (its machine's).
pub(super) fn unplaced_row(section: &Section, live: &LiveWorkspace) -> Row {
    count_row();
    let reference = WorkspaceRef::new(&live.session_id, &live.workspace_id);
    Row {
        key: workspace_item_id(&reference),
        kind: "workspace".into(),
        section: section.id.clone(),
        parent: None,
        depth: 0,
        item: None,
        dimmed: false,
        reference: Some(reference),
        collapsed: false,
        archived: false,
    }
}

/// A section's header or provider-owned band anchor. A machine header shows
/// only when more than one machine shows; a text filter needs a matching row.
/// Titleless app sections still need their band anchor when unfiltered.
pub(super) fn header_row(
    section: &Section,
    context: &Context<'_>,
    machine_count: usize,
    body_empty: bool,
) -> Option<Row> {
    let header = section.shows_title
        && (section.kind.machine().is_none() || machine_count > 1)
        && (context.needle.is_none() || !body_empty);
    let app_section = matches!(section.kind, SectionKind::App { .. }) && context.needle.is_none();
    (header || app_section).then(|| {
        count_row();
        Row {
            key: section.id.clone(),
            kind: if header { "section" } else { "app_section" }.into(),
            section: section.id.clone(),
            parent: None,
            depth: 0,
            item: None,
            dimmed: false,
            reference: None,
            collapsed: header && context.is_collapsed(&section.id, false),
            archived: false,
        }
    })
}

/// Unplaced live workspaces, by machine, in live order.
pub(super) fn unplaced_by_session<'a>(
    doc: &Doc,
    live: &'a [LiveWorkspace],
) -> Vec<(String, Vec<&'a LiveWorkspace>)> {
    let mut unplaced: Vec<(String, Vec<&LiveWorkspace>)> = Vec::new();
    let mut by_session: HashMap<&'a str, usize> = HashMap::new();
    for live in live {
        if doc.workspace_item_by_str(&live.session_id, &live.workspace_id).is_some() {
            continue;
        }
        if let Some(&idx) = by_session.get(live.session_id.as_str()) {
            if let Some((_, list)) = unplaced.get_mut(idx) {
                list.push(live);
            }
        } else {
            let idx = unplaced.len();
            by_session.insert(live.session_id.as_str(), idx);
            unplaced.push((live.session_id.clone(), vec![live]));
        }
    }
    unplaced
}

/// The sections `window` shows, with a stand-in for each machine in
/// `unplaced_sessions` that has no section.
pub(super) fn shown_sections<'s>(
    doc: &Doc,
    window: &WindowFilter,
    unplaced_sessions: impl Iterator<Item = &'s str>,
) -> Vec<Section> {
    let shown_session = |session: &str| {
        window.sessions.as_ref().is_none_or(|sessions| sessions.iter().any(|s| s == session))
    };
    let mut sections: Vec<Section> = doc
        .sections()
        .iter()
        .filter(|section| {
            section.room.as_ref().is_none_or(|room| window.room.as_ref() == Some(room))
        })
        .filter(|section| section.kind.machine().is_none_or(shown_session))
        .cloned()
        .collect();
    for session in unplaced_sessions {
        if doc.machine_section(session).is_some() || !shown_session(session) {
            continue;
        }
        let at = sections
            .iter()
            .rposition(|section| section.kind.machine().is_some())
            .map_or(sections.len(), |i| i.saturating_add(1));
        sections.insert(at, Section::machine(session));
    }
    sections
}

/// Where a section's unplaced rows go among its blocks: above the trailing
/// run of blocks whose top row is archived (where adopting them puts them).
/// `heads` yields each block's top row (`None` for a block with no rows).
pub(super) fn unplaced_at<'r>(
    heads: impl DoubleEndedIterator<Item = Option<&'r Row>> + ExactSizeIterator,
) -> usize {
    let mut at = heads.len();
    for (index, head) in heads.enumerate().rev() {
        let Some(head) = head else { continue };
        if !head.archived {
            break;
        }
        at = index;
    }
    at
}

/// The rows of `doc` for one window.
pub fn view(doc: &Doc, request: &ViewRequest) -> Vec<Row> {
    let context = Context::new(Live::borrowed(&request.live), request);
    let unplaced = unplaced_by_session(doc, &request.live);
    let sections =
        shown_sections(doc, &request.window, unplaced.iter().map(|(session, _)| session.as_str()));
    let machine_count = sections.iter().filter(|s| s.kind.machine().is_some()).count();
    let est: usize = sections.iter().map(|s| doc.section_item_count(&s.id).saturating_add(1)).sum();
    let mut rows = Vec::with_capacity(est.saturating_add(request.live.len()));
    for section in &sections {
        let mut body: Vec<Row> = Vec::with_capacity(doc.section_item_count(&section.id));
        for item in doc.list(&section.id, None) {
            push_block(doc, &context, section, item, &mut body);
        }
        if let Some(session) = section.kind.machine()
            && let Some((_, list)) = unplaced.iter().find(|(s, _)| s == session)
        {
            // Above the archived tail (each block's top row is its depth-0 row).
            let at = unplaced_at(body.iter().map(|row| (row.depth == 0).then_some(row)));
            let extra: Vec<Row> = list
                .iter()
                .filter(|live| context.matches(live.title.as_deref().unwrap_or_default()))
                .map(|live| unplaced_row(section, live))
                .collect();
            body.splice(at..at, extra);
        }
        let header = header_row(section, &context, machine_count, body.is_empty());
        let folded = header.as_ref().is_some_and(|header| header.collapsed);
        rows.extend(header);
        if !folded {
            rows.append(&mut body);
        }
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    fn live(session: &str, workspace: &str, title: Option<&str>) -> LiveWorkspace {
        LiveWorkspace {
            session_id: session.into(),
            workspace_id: workspace.into(),
            title: title.map(str::to_owned),
        }
    }

    #[test]
    fn live_index_deduplicates_pushes_and_pops_with_backward_shift() {
        let mut initial = Vec::new();
        for i in 0..80_usize {
            initial.push(live(&format!("sess-{}", i % 7), &format!("ws-{i}"), Some("t")));
        }
        // Duplicate entry must retain the first index.
        initial.push(live("sess-0", "ws-0", Some("dup")));
        let mut index = LiveIndex::new(initial);
        assert_eq!(index.position("sess-0", "ws-0"), Some(0));
        assert_eq!(index.position("sess-3", "ws-73"), Some(73));
        assert_eq!(index.position("sess-0", "missing"), None);

        // Pop the duplicate tail: original index 0 must still be present.
        let popped = index.pop_unique();
        assert_eq!(popped.map(|(i, _)| i), Some(80));
        assert_eq!(index.position("sess-0", "ws-0"), Some(0));

        // Push and pop unique entries across table growth and backward-shift deletion.
        for i in 80..140_usize {
            let at = index.push_unique(live("extra", &format!("w-{i}"), None));
            assert_eq!(at, i);
            assert_eq!(index.position("extra", &format!("w-{i}")), Some(i));
        }
        for i in (80..140_usize).rev() {
            let popped = index.pop_unique();
            assert_eq!(popped.map(|(idx, _)| idx), Some(i));
            assert_eq!(index.position("extra", &format!("w-{i}")), None);
        }
        // Every original entry must still resolve cleanly after 60 backward-shift deletions.
        for i in 0..80_usize {
            assert_eq!(index.position(&format!("sess-{}", i % 7), &format!("ws-{i}")), Some(i));
        }
    }

    #[test]
    fn context_shows_matches_urls_and_workspaces_without_allocating_titles() {
        let lives = vec![live("s1", "w1", Some("Build Pipeline"))];
        let mut req = ViewRequest {
            window: WindowFilter::default(),
            live: lives.clone(),
            filter: Some("  docs https://example.com  ".into()),
            collapsed: None,
        };
        let ctx = Context::new(Live::borrowed(&lives), &req);
        let url_item = Item::new(
            "u1",
            "pinned",
            Body::Url {
                url: "https://example.com/guide".into(),
                title: Some("cmux Docs".into()),
                icon_url: None,
            },
        );
        assert!(ctx.shows(&url_item));

        req.filter = Some("pipeline".into());
        let ctx2 = Context::new(Live::borrowed(&lives), &req);
        let ws_item =
            Item::new("i1", "pinned", Body::Workspace { reference: WorkspaceRef::new("s1", "w1") });
        assert!(ctx2.shows(&ws_item));
        assert!(!ctx2.shows(&url_item));
    }
}
