//! One window's view kept between changes, so a change rebuilds the rows it
//! touches, not the sidebar (Leo: "never ... acceptable ... linear time
//! growth degradation").
//!
//! The rows of [`view::view`] split into blocks: each section's header,
//! one block per top-level item (a workspace row, or a group with its whole
//! subtree) and the section's unplaced live workspaces. A block depends only
//! on its own tree, its section and the view's context (live set, filter,
//! collapsed ids), so after a change the cache rebuilds only the blocks
//! whose tree holds a touched item, where it left and where it landed
//! ([`Doc::take_touched`]), and re-places those blocks among their
//! siblings in `O(log B)` via an order-keyed `BTreeMap<(String, ItemId), Block>`
//! plus `O(1)` section and machine lookup maps (zero `O(B)` scans or shifts).
//! Each block also keeps its share of the projection ([`project::project_rows`]
//! over its rows), so [`ViewCache::projection`] re-projects only rebuilt blocks.
//!
//! The rule stays [`view::view`]'s: the cache calls the same block, header
//! and unplaced functions, and rebuilds everything when what it cannot
//! follow piece by piece changes (a section, the window, the filter, the
//! collapsed ids, a text filter at all, a machine gaining or losing its
//! stand-in section). `view_cache_tests` holds it equal to a full view
//! after every op of the fixtures.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use super::doc::{Doc, Touched};
use super::model::*;
use serde::Serialize;

use super::project::{self, BandItem, Group, Member, Node, ProjectedSection, Projection};
use super::view::{self, Context, Live, LiveIndex, Row, ViewRequest, WindowFilter};

/// One block's share of the projection.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Part {
    pub nodes: Vec<Node>,
    pub band_items: Vec<BandItem>,
    /// Its band section's top-level items and groups, in document order
    /// ([`ProjectedSection::Band`]'s `order`).
    pub band_order: Vec<ItemId>,
    pub band_groups: Vec<Group>,
    pub items: Vec<Member>,
    pub archived: Vec<ItemId>,
}

impl Part {
    fn of(doc: &Doc, rows: &[Row]) -> Part {
        if rows.is_empty() {
            return Part::default();
        }
        let out = project::project_rows(doc, rows);
        let mut band_items = Vec::new();
        let mut band_order = Vec::new();
        for section in out.sections {
            if let ProjectedSection::Band { items, order, .. } = section {
                band_items.extend(items);
                band_order.extend(order);
            }
        }
        Part {
            nodes: out.machines.into_values().flatten().collect(),
            band_items,
            band_order,
            band_groups: out.band_groups,
            items: out.items,
            archived: out.archived,
        }
    }
}

/// One top-level item's rows.
#[derive(Debug, Clone)]
pub struct Block {
    pub key: ItemId,
    pub rows: Vec<Row>,
    /// Every item of its tree (the cache's index).
    members: Vec<ItemId>,
    pub part: Part,
}

/// One shown section.
#[derive(Debug, Clone)]
pub struct SectionView {
    pub section: Section,
    pub header: Option<Row>,
    /// Top-level blocks ordered by `(item.order, item.id)` matching [`Doc::list_entries`].
    blocks: BTreeMap<(String, ItemId), Block>,
    /// Each block's current `order` key in `blocks`, for `O(log B)` point lookups and removals.
    block_orders: HashMap<ItemId, String>,
    /// Count of blocks with `!block.rows.is_empty()`, for `O(1)` [`Self::draws`].
    non_empty_blocks: usize,
    /// A machine section's unplaced live workspaces: (place in live order, row).
    pub unplaced: Vec<(usize, Row)>,
}

impl SectionView {
    /// Top-level blocks in document order.
    pub fn blocks(&self) -> impl DoubleEndedIterator<Item = &Block> + ExactSizeIterator {
        self.blocks.values()
    }

    fn block(&self, key: &str) -> Option<&Block> {
        let order = self.block_orders.get(key)?;
        self.blocks.get(&(order.clone(), key.to_owned()))
    }

    fn remove_block(&mut self, key: &str) -> Option<Block> {
        let order = self.block_orders.remove(key)?;
        let old = self.blocks.remove(&(order, key.to_owned()))?;
        if !old.rows.is_empty() {
            self.non_empty_blocks = self.non_empty_blocks.saturating_sub(1);
        }
        Some(old)
    }

    fn put_block(&mut self, order: String, block: Block) {
        let key = block.key.clone();
        if let Some(prev_order) = self.block_orders.insert(key.clone(), order.clone())
            && let Some(old) = self.blocks.remove(&(prev_order, key.clone()))
            && !old.rows.is_empty()
        {
            self.non_empty_blocks = self.non_empty_blocks.saturating_sub(1);
        }
        if !block.rows.is_empty() {
            self.non_empty_blocks = self.non_empty_blocks.saturating_add(1);
        }
        self.blocks.insert((order, key), block);
    }

    /// The header is drawn collapsed: no body rows.
    pub fn folded(&self) -> bool {
        self.header.as_ref().is_some_and(|header| header.collapsed)
    }

    /// Where the unplaced rows go among the blocks: zero-alloc reverse scan stopping at the
    /// last non-archived top-level row.
    pub fn unplaced_at(&self) -> usize {
        let len = self.blocks.len();
        let mut at = len;
        for (offset, block) in self.blocks.values().rev().enumerate() {
            let Some(head) = block.rows.first() else { continue };
            if !head.archived {
                break;
            }
            at = (len.saturating_sub(1)).saturating_sub(offset);
        }
        at
    }

    /// Whether the section draws any row (`O(1)`).
    pub fn draws(&self) -> bool {
        self.header.is_some() || !self.unplaced.is_empty() || self.non_empty_blocks > 0
    }

    fn rows_into(&self, out: &mut Vec<Row>) {
        out.extend(self.header.iter().cloned());
        if self.folded() {
            return;
        }
        let at = self.unplaced_at();
        for (index, block) in self.blocks.values().enumerate() {
            if index == at {
                out.extend(self.unplaced.iter().map(|(_, row)| row.clone()));
            }
            out.extend(block.rows.iter().cloned());
        }
        if at >= self.blocks.len() {
            out.extend(self.unplaced.iter().map(|(_, row)| row.clone()));
        }
    }
}

/// The group settings of every item (the projection's document-wide fields).
#[derive(Debug, Clone, Default)]
struct Settings {
    sorts: BTreeMap<ItemId, String>,
    row_limits: BTreeMap<ItemId, u32>,
    revealed: BTreeMap<ItemId, u32>,
    pinned_in_group: BTreeSet<ItemId>,
}

impl Settings {
    fn forget(&mut self, id: &str) {
        self.sorts.remove(id);
        self.row_limits.remove(id);
        self.revealed.remove(id);
        self.pinned_in_group.remove(id);
    }

    fn learn(&mut self, item: &Item) {
        let mut out = Projection::default();
        project::group_settings(item, &mut out);
        self.sorts.extend(out.group_sorts);
        self.row_limits.extend(out.group_row_limits);
        self.revealed.extend(out.group_revealed);
        self.pinned_in_group.extend(out.pinned_in_group);
    }
}

/// One window's view, kept and patched per change.
#[derive(Debug, Clone, Default)]
pub struct ViewCache {
    built: bool,
    /// The request it was built for, without its live set (in `live`).
    request: ViewRequest,
    live: LiveIndex,
    sections: Vec<SectionView>,
    /// `section.id -> index` in `sections` (`O(1)` lookup).
    section_by_id: HashMap<SectionId, usize>,
    /// `machine session_id -> index` in `sections` (`O(1)` lookup).
    section_by_machine: HashMap<String, usize>,
    /// Each item of a block's tree -> (section, block key).
    index: HashMap<ItemId, (SectionId, ItemId)>,
    settings: Settings,
    host_groups: Vec<SectionId>,
}

fn has_needle(request: &ViewRequest) -> bool {
    request.filter.as_ref().is_some_and(|text| !text.trim().is_empty())
}

fn shows_session(window: &WindowFilter, session: &str) -> bool {
    window.sessions.as_ref().is_none_or(|sessions| sessions.iter().any(|s| s == session))
}

fn make_block(doc: &Doc, context: &Context<'_>, section: &Section, item: &Item) -> Block {
    let rows = view::block_rows(doc, context, section, item);
    let mut members = vec![item.id.clone()];
    if item.body.is_group() {
        members.extend(doc.descendants(item).into_iter().map(|child| child.id.clone()));
    }
    let part = Part::of(doc, &rows);
    Block { key: item.id.clone(), rows, members, part }
}

impl ViewCache {
    /// Forget everything: the next refresh rebuilds (a new document).
    pub fn invalidate(&mut self) {
        self.built = false;
    }

    pub fn sections(&self) -> &[SectionView] {
        &self.sections
    }

    /// Bring the view up to `doc` for `request`; `touched` is what changed
    /// in `doc` since the last refresh.
    pub fn refresh(&mut self, doc: &Doc, mut request: ViewRequest, touched: Touched) {
        let same_shape = self.built
            && request.window == self.request.window
            && request.filter == self.request.filter
            && request.collapsed == self.request.collapsed;
        if !same_shape || touched.sections || has_needle(&request) {
            return self.rebuild(doc, request);
        }
        let Touched { mut items, mut refs, .. } = touched;
        let mut every_unplaced = false;
        let mut popped_unplaced: Vec<(String, usize)> = Vec::new();
        let old_len = self.live.list().len();
        let new_len = request.live.len();
        let prefix =
            self.live.list().iter().zip(request.live.iter()).take_while(|(a, b)| a == b).count();
        if prefix != old_len || prefix != new_len {
            let mut handled_tail = false;
            if prefix == old_len && new_len > old_len {
                // Pure tail append: O(added) if every appended key is distinct from prior entries.
                let mut seen_tail: HashSet<(&str, &str)> = HashSet::new();
                let all_fresh = request.live.get(old_len..).is_some_and(|tail| {
                    tail.iter().all(|live| {
                        self.live.position(&live.session_id, &live.workspace_id).is_none()
                            && seen_tail
                                .insert((live.session_id.as_str(), live.workspace_id.as_str()))
                    })
                });
                if all_fresh {
                    for live in request.live.drain(old_len..) {
                        if let Some(item) =
                            doc.workspace_item_by_str(&live.session_id, &live.workspace_id)
                        {
                            self.live.push_unique(live);
                            items.insert(item.id.clone());
                        } else {
                            let session = live.session_id.clone();
                            let workspace = live.workspace_id.clone();
                            self.live.push_unique(live);
                            refs.insert((session, workspace));
                        }
                    }
                    handled_tail = true;
                }
            } else if prefix == new_len && new_len < old_len {
                // Pure tail pop: O(removed) if every popped key was unique at its tail position.
                let all_unique = self.live.list().get(new_len..).is_some_and(|tail| {
                    tail.iter().enumerate().all(|(off, live)| {
                        self.live.position(&live.session_id, &live.workspace_id)
                            == Some(new_len.saturating_add(off))
                    })
                });
                if all_unique {
                    while self.live.list().len() > new_len {
                        if let Some((idx, live)) = self.live.pop_unique() {
                            if let Some(item) =
                                doc.workspace_item_by_str(&live.session_id, &live.workspace_id)
                            {
                                items.insert(item.id.clone());
                            } else {
                                popped_unplaced.push((live.session_id, idx));
                            }
                        }
                    }
                    handled_tail = true;
                }
            }
            if !handled_tail {
                fn live_key(live: &view::LiveWorkspace) -> (&str, &str) {
                    (live.session_id.as_str(), live.workspace_id.as_str())
                }
                let old: HashSet<(&str, &str)> = self.live.list().iter().map(live_key).collect();
                let new: HashSet<(&str, &str)> = request.live.iter().map(live_key).collect();
                for &(session, workspace) in old.symmetric_difference(&new) {
                    if let Some(item) = doc.workspace_item_by_str(session, workspace) {
                        items.insert(item.id.clone());
                    }
                    refs.insert((session.to_owned(), workspace.to_owned()));
                }
                self.live = LiveIndex::new(std::mem::take(&mut request.live));
                every_unplaced = true;
            }
        }
        // The blocks to rebuild, by section; `true`: re-place them (a
        // top-level item itself changed).
        let mut dirty: HashMap<SectionId, (bool, HashSet<ItemId>)> = HashMap::new();
        for id in &items {
            if let Some((section, key)) = self.index.get(id) {
                let entry = dirty.entry(section.clone()).or_default();
                entry.0 |= key == id;
                entry.1.insert(key.clone());
            }
            if let Some(item) = doc.item(id) {
                let root = doc.root(item);
                if root.parent.is_none() {
                    let entry = dirty.entry(root.section.clone()).or_default();
                    entry.0 |= root.id == *id;
                    entry.1.insert(root.id.clone());
                }
            }
        }
        if !self.remove_popped_unplaced(doc, &popped_unplaced)
            || !self.patch_unplaced(doc, &refs, every_unplaced)
        {
            let live = std::mem::take(&mut self.live);
            request.live = live.list().to_vec();
            return self.rebuild(doc, request);
        }
        let context = Context::new(Live::Kept(&self.live), &self.request);
        // Unindex every block that goes or is rebuilt, then build: a member
        // that moved between two rebuilt blocks ends in the new one.
        let mut rebuild: Vec<(usize, ItemId)> = Vec::new();
        for (section_id, (replace, keys)) in &dirty {
            let Some(&at) = self.section_by_id.get(section_id) else {
                continue;
            };
            let Some(section) = self.sections.get_mut(at) else {
                continue;
            };
            if *replace {
                for key in keys {
                    if let Some(old) = section.remove_block(key) {
                        for member in old.members {
                            if self
                                .index
                                .get(&member)
                                .is_some_and(|(s, k)| s == section_id && k == key)
                            {
                                self.index.remove(&member);
                            }
                        }
                    }
                    if let Some(item) = doc.item(key)
                        && item.parent.is_none()
                        && item.section == *section_id
                    {
                        rebuild.push((at, key.clone()));
                    }
                }
            } else {
                for key in keys {
                    if let Some(block) = section.block(key) {
                        for member in &block.members {
                            if self
                                .index
                                .get(member)
                                .is_some_and(|(s, k)| s == section_id && k == key)
                            {
                                self.index.remove(member);
                            }
                        }
                        rebuild.push((at, key.clone()));
                    }
                }
            }
        }
        for (at, key) in rebuild {
            let Some(section) = self.sections.get_mut(at) else { continue };
            let Some(item) = doc.item(&key) else { continue };
            let block = make_block(doc, &context, &section.section, item);
            for member in &block.members {
                self.index.insert(member.clone(), (section.section.id.clone(), key.clone()));
            }
            section.put_block(item.order.clone(), block);
        }
        for id in &items {
            self.settings.forget(id);
            if let Some(item) = doc.item(id) {
                self.settings.learn(item);
            }
        }
    }

    /// Removes unplaced rows whose live entries were popped from the tail in `O(log U)`.
    /// Returns `false` when a stand-in machine section becomes empty and requires a rebuild.
    fn remove_popped_unplaced(&mut self, doc: &Doc, popped: &[(String, usize)]) -> bool {
        for (session, idx) in popped {
            let Some(section) = self
                .section_by_machine
                .get(session.as_str())
                .copied()
                .and_then(|s| self.sections.get_mut(s))
            else {
                continue;
            };
            if let Ok(place) = section.unplaced.binary_search_by_key(idx, |(at, _)| *at) {
                section.unplaced.remove(place);
                if section.unplaced.is_empty() && doc.section(&section.section.id).is_none() {
                    return false;
                }
            }
        }
        true
    }

    /// Follow the unplaced live workspaces: `refs` changed placement or
    /// liveness (`every`: the live list changed, so every list again).
    /// False when a machine gains or loses its stand-in section: rebuild.
    fn patch_unplaced(&mut self, doc: &Doc, refs: &HashSet<(String, String)>, every: bool) -> bool {
        if every {
            let unplaced = view::unplaced_by_session(doc, self.live.list());
            let by_session: HashMap<&str, &[&view::LiveWorkspace]> =
                unplaced.iter().map(|(s, list)| (s.as_str(), list.as_slice())).collect();
            for section in &mut self.sections {
                let Some(session) = section.section.kind.machine() else { continue };
                let list = by_session.get(session).copied();
                let mut now_iter = list.into_iter().flat_map(|l| l.iter()).filter_map(|live| {
                    let at = self.live.position(&live.session_id, &live.workspace_id)?;
                    Some((at, live.workspace_id.as_str()))
                });
                let was_iter = section.unplaced.iter().map(|(at, row)| {
                    (*at, row.reference.as_ref().map_or("", |r| r.workspace_id.as_str()))
                });
                if now_iter.by_ref().eq(was_iter) {
                    continue;
                }
                let next_unplaced: Vec<(usize, Row)> = list
                    .map(|l| {
                        l.iter()
                            .filter_map(|live| {
                                let at =
                                    self.live.position(&live.session_id, &live.workspace_id)?;
                                Some((at, view::unplaced_row(&section.section, live)))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                if doc.section(&section.section.id).is_none() && next_unplaced.is_empty() {
                    return false;
                }
                section.unplaced = next_unplaced;
            }
            // A machine with unplaced workspaces and no section yet.
            return unplaced.iter().all(|(session, _)| {
                !shows_session(&self.request.window, session)
                    || self.section_by_machine.contains_key(session.as_str())
            });
        }
        for (session, workspace) in refs {
            let Some(at) = self.live.position(session, workspace) else { continue };
            let unplaced = doc.workspace_item_by_str(session, workspace).is_none();
            let Some(section) = self
                .section_by_machine
                .get(session.as_str())
                .copied()
                .and_then(|idx| self.sections.get_mut(idx))
            else {
                if unplaced && shows_session(&self.request.window, session) {
                    return false;
                }
                continue;
            };
            match (section.unplaced.binary_search_by_key(&at, |(place, _)| *place), unplaced) {
                (Err(place), true) => {
                    if let Some(live) = self.live.list().get(at) {
                        section
                            .unplaced
                            .insert(place, (at, view::unplaced_row(&section.section, live)));
                    }
                }
                (Ok(place), false) => {
                    section.unplaced.remove(place);
                    if section.unplaced.is_empty() && doc.section(&section.section.id).is_none() {
                        return false;
                    }
                }
                _ => {}
            }
        }
        true
    }

    fn rebuild(&mut self, doc: &Doc, mut request: ViewRequest) {
        self.live = LiveIndex::new(std::mem::take(&mut request.live));
        self.request = request;
        self.index.clear();
        self.section_by_id.clear();
        self.section_by_machine.clear();
        let context = Context::new(Live::Kept(&self.live), &self.request);
        let unplaced = view::unplaced_by_session(doc, self.live.list());
        let unplaced_by_session: HashMap<&str, &[&view::LiveWorkspace]> =
            unplaced.iter().map(|(s, list)| (s.as_str(), list.as_slice())).collect();
        let sections = view::shown_sections(
            doc,
            &self.request.window,
            unplaced.iter().map(|(session, _)| session.as_str()),
        );
        let machine_count = sections.iter().filter(|s| s.kind.machine().is_some()).count();
        let mut views = Vec::with_capacity(sections.len());
        for section in sections {
            let section_idx = views.len();
            self.section_by_id.insert(section.id.clone(), section_idx);
            if let Some(session) = section.kind.machine() {
                self.section_by_machine.insert(session.to_owned(), section_idx);
            }
            let mut blocks = BTreeMap::new();
            let mut block_orders = HashMap::new();
            let mut non_empty_blocks = 0usize;
            for item in doc.list(&section.id, None) {
                let block = make_block(doc, &context, &section, item);
                for member in &block.members {
                    self.index.insert(member.clone(), (section.id.clone(), block.key.clone()));
                }
                if !block.rows.is_empty() {
                    non_empty_blocks = non_empty_blocks.saturating_add(1);
                }
                block_orders.insert(item.id.clone(), item.order.clone());
                blocks.insert((item.order.clone(), item.id.clone()), block);
            }
            let mut rows = Vec::new();
            if let Some(session) = section.kind.machine()
                && let Some(list) = unplaced_by_session.get(session)
            {
                for live in *list {
                    if context.matches(live.title.as_deref().unwrap_or_default())
                        && let Some(at) = self.live.position(&live.session_id, &live.workspace_id)
                    {
                        rows.push((at, view::unplaced_row(&section, live)));
                    }
                }
            }
            let body_empty = rows.is_empty() && non_empty_blocks == 0;
            let header = view::header_row(&section, &context, machine_count, body_empty);
            views.push(SectionView {
                section,
                header,
                blocks,
                block_orders,
                non_empty_blocks,
                unplaced: rows,
            });
        }
        self.sections = views;
        self.settings = Settings::default();
        for item in doc.items_unordered() {
            self.settings.learn(item);
        }
        let mut out = Projection::default();
        project::host_groups(doc, &mut out);
        self.host_groups = out.host_groups;
        self.built = true;
    }

    /// The rows, as [`view::view`] draws them.
    pub fn rows(&self) -> Vec<Row> {
        let mut out = Vec::new();
        for section in &self.sections {
            section.rows_into(&mut out);
        }
        out
    }

    /// The projection, as [`project::project`] answers for [`Self::rows`]
    /// (read back from [`Self::projection_json`], so both are one path).
    pub fn projection(&self, doc: &Doc) -> Projection {
        serde_json::from_str(&self.projection_json(doc)).unwrap_or_default()
    }

    /// The projection's JSON, byte for byte what `serde_json::to_string` of
    /// [`project::project`] writes, serialized from the kept blocks' parts
    /// with no copy of them and no JSON value tree.
    pub fn projection_json(&self, doc: &Doc) -> String {
        serde_json::to_string(&self.projection_ref(doc)).unwrap_or_else(|_| "{}".into())
    }

    fn projection_ref<'a>(&'a self, doc: &'a Doc) -> ProjectionRef<'a> {
        let mut out = ProjectionRef {
            sections: Vec::new(),
            machines: BTreeMap::new(),
            items: Chain::default(),
            machine_sections: BTreeMap::new(),
            machine_order: Vec::new(),
            unplaced: Vec::new(),
            band_groups: Chain::default(),
            host_groups: &self.host_groups,
            archived: Chain::default(),
            group_sorts: &self.settings.sorts,
            pinned_in_group: &self.settings.pinned_in_group,
            group_row_limits: &self.settings.row_limits,
            group_revealed: &self.settings.revealed,
        };
        let mut placed_list = false;
        for view in &self.sections {
            if !view.draws() {
                continue;
            }
            let body = !view.folded();
            let section = doc.section(&view.section.id).unwrap_or(&view.section);
            if body {
                for block in view.blocks.values() {
                    out.items.push(&block.part.items);
                    out.archived.push(&block.part.archived);
                }
            }
            if let Some(session) = section.kind.machine() {
                if !out.machine_sections.contains_key(session) {
                    out.machine_order.push(&section.id);
                }
                out.machine_sections.insert(session, &section.id);
                if !placed_list {
                    placed_list = true;
                    out.sections.push(SectionRef::Workspaces { like: Some(section) });
                }
                if body {
                    for block in view.blocks.values() {
                        if !block.part.nodes.is_empty() {
                            out.machines.entry(session).or_default().push(&block.part.nodes);
                        }
                    }
                    out.unplaced
                        .extend(view.unplaced.iter().filter_map(|(_, row)| row.reference.as_ref()));
                }
                continue;
            }
            let mut items = Chain::default();
            let mut order = Chain::default();
            if body {
                for block in view.blocks.values() {
                    items.push(&block.part.band_items);
                    order.push(&block.part.band_order);
                    out.band_groups.push(&block.part.band_groups);
                }
            }
            out.sections.push(SectionRef::Band { section, items, order });
        }
        if !placed_list {
            out.sections.push(SectionRef::Workspaces { like: None });
        }
        out
    }
}

/// Slices serialized as one flat sequence.
struct Chain<'a, T>(Vec<&'a [T]>);

impl<T> Default for Chain<'_, T> {
    fn default() -> Self {
        Chain(Vec::new())
    }
}

impl<'a, T> Chain<'a, T> {
    fn push(&mut self, slice: &'a [T]) {
        if !slice.is_empty() {
            self.0.push(slice);
        }
    }

    /// No element (`push` keeps no empty slice).
    fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl<T: Serialize> Serialize for Chain<'_, T> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.0.iter().flat_map(|slice| slice.iter()))
    }
}

/// [`ProjectedSection`] by reference (the same wire form).
#[derive(Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum SectionRef<'a> {
    Workspaces {
        #[serde(skip_serializing_if = "Option::is_none")]
        like: Option<&'a Section>,
    },
    Band {
        section: &'a Section,
        items: Chain<'a, BandItem>,
        #[serde(skip_serializing_if = "Chain::is_empty")]
        order: Chain<'a, ItemId>,
    },
}

/// [`Projection`] by reference: the same fields in the same order with the
/// same skips, so the bytes match.
#[derive(Serialize)]
struct ProjectionRef<'a> {
    sections: Vec<SectionRef<'a>>,
    machines: BTreeMap<&'a str, Chain<'a, Node>>,
    items: Chain<'a, Member>,
    machine_sections: BTreeMap<&'a str, &'a SectionId>,
    machine_order: Vec<&'a SectionId>,
    unplaced: Vec<&'a WorkspaceRef>,
    band_groups: Chain<'a, Group>,
    host_groups: &'a [SectionId],
    archived: Chain<'a, ItemId>,
    group_sorts: &'a BTreeMap<ItemId, String>,
    pinned_in_group: &'a BTreeSet<ItemId>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    group_row_limits: &'a BTreeMap<ItemId, u32>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    group_revealed: &'a BTreeMap<ItemId, u32>,
}
