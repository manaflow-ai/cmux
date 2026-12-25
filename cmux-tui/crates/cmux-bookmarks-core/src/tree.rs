//! One browser profile's bookmark tree in memory and the op reducer of
//! `bookmarks-v1`. Each op is the daemon's (`personal_bookmarks/ops.rs`)
//! step for step: the same checks in the same order with the same
//! messages, the same index clamping, the same result JSON. Every check
//! runs before the first change, so a refused op leaves the tree as it was
//! (the daemon's transaction).
//!
//! What only the daemon can check: that a profile exists in
//! `browser_profiles` (the tree holds one profile and refuses another as
//! unknown), that an id is free in every profile (the tree sees its own),
//! a folder icon's syntax and that its stored asset exists (the tree takes
//! any icon on a folder). A daemon refusal of these comes back as the
//! command's error.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::{
    BOOKMARKS_BAR, Bookmark, BookmarkError, BookmarkInput, BookmarkOp, BookmarkUpdate,
    MAX_BOOKMARK_DEPTH, MAX_BOOKMARKS_PER_PROFILE, OTHER_BOOKMARKS, ensure_valid, is_root,
    stored_ms, validate_bookmark_id, validate_key, validate_kind_url, validate_profile_shape,
    validate_title, validate_url,
};

/// Levels the daemon's recursive subtree query reaches (`level <= 66`, then
/// one more).
pub(crate) const SUBTREE_LEVELS: usize = 67;
/// Longest parent chain walked before the chain counts as broken.
const MAX_PARENT_CHAIN: usize = MAX_BOOKMARK_DEPTH + 1;

/// Where a parent's ordered children live inside [`Tree`].
#[derive(Clone, Copy)]
pub(crate) enum ParentKey {
    Bar,
    Other,
    Slot(usize),
}

/// One browser profile's nodes and each parent's ordered children. Every
/// node's `index` is its position among its siblings.
#[derive(Debug, Clone, Default)]
pub struct Tree {
    pub(crate) profile: String,
    /// Slot-indexed storage for live nodes (`None` means freed and listed in `free`).
    pub(crate) slots: Vec<Option<Bookmark>>,
    /// Ordered child slots for each live node slot (empty `Vec` for leaves).
    pub(crate) slot_children: Vec<Vec<usize>>,
    /// Recycled slot indices from deleted nodes.
    pub(crate) free: Vec<usize>,
    /// Number of live nodes (`slots` containing `Some`).
    pub(crate) live_count: usize,
    /// Bookmark id -> slot index.
    pub(crate) by_id: HashMap<String, usize>,
    /// Ordered child slots of [`BOOKMARKS_BAR`].
    bar: Vec<usize>,
    /// Ordered child slots of [`OTHER_BOOKMARKS`].
    other: Vec<usize>,
    /// Ordered child slots of orphan parents not present in `by_id` (only from `from_listing`).
    pub(crate) orphan_children: HashMap<String, Vec<usize>>,
}

/// Two trees are equal when they list the same nodes in the same order.
impl PartialEq for Tree {
    fn eq(&self, other: &Self) -> bool {
        self.profile == other.profile
            && self.live_count == other.live_count
            && self.listing_refs() == other.listing_refs()
    }
}

impl Eq for Tree {}

/// One applied op: the daemon's wire result (without `replayed`) and
/// whether the tree changed (the daemon then bumps `bookmarks_revision`).
#[derive(Debug, Clone, PartialEq)]
pub struct Applied {
    pub result: Value,
    pub changed: bool,
}

impl Tree {
    /// An empty tree of `profile`.
    pub fn new(profile: impl Into<String>) -> Self {
        Self { profile: profile.into(), ..Self::default() }
    }

    /// A tree from a `list-bookmarks` listing. Siblings keep their `index`
    /// order (listing order breaks ties), every node takes this profile, and
    /// a repeated id keeps its first node.
    pub fn from_listing(
        profile: impl Into<String>,
        listing: impl IntoIterator<Item = Bookmark>,
    ) -> Self {
        let iter = listing.into_iter();
        let hint = iter.size_hint().0;
        let mut tree = Self {
            profile: profile.into(),
            slots: Vec::with_capacity(hint),
            slot_children: Vec::new(),
            free: Vec::new(),
            live_count: 0,
            by_id: HashMap::with_capacity(hint),
            bar: Vec::new(),
            other: Vec::new(),
            orphan_children: HashMap::new(),
        };
        for mut node in iter {
            if tree.by_id.contains_key(&node.id) {
                continue;
            }
            node.browser_profile_id.clone_from(&tree.profile);
            let slot = tree.slots.len();
            tree.by_id.insert(node.id.clone(), slot);
            tree.slots.push(Some(node));
        }
        tree.live_count = tree.slots.len();
        tree.slot_children.resize_with(tree.slots.len(), Vec::new);

        for (slot, entry) in tree.slots.iter().enumerate() {
            let Some(node) = entry else { continue };
            let parent = node.parent.as_str();
            if parent == BOOKMARKS_BAR {
                tree.bar.push(slot);
            } else if parent == OTHER_BOOKMARKS {
                tree.other.push(slot);
            } else if let Some(&parent_slot) = tree.by_id.get(parent) {
                if let Some(kids) = tree.slot_children.get_mut(parent_slot) {
                    kids.push(slot);
                }
            } else if let Some(kids) = tree.orphan_children.get_mut(parent) {
                kids.push(slot);
            } else {
                tree.orphan_children.insert(node.parent.clone(), vec![slot]);
            }
        }

        normalize_group(&mut tree.slots, &mut tree.bar);
        normalize_group(&mut tree.slots, &mut tree.other);
        for kids in &mut tree.slot_children {
            if !kids.is_empty() {
                normalize_group(&mut tree.slots, kids);
            }
        }
        for kids in tree.orphan_children.values_mut() {
            if !kids.is_empty() {
                normalize_group(&mut tree.slots, kids);
            }
        }
        tree
    }

    pub fn profile(&self) -> &str {
        &self.profile
    }

    pub fn len(&self) -> usize {
        self.live_count
    }

    pub fn is_empty(&self) -> bool {
        self.live_count == 0
    }

    pub fn get(&self, id: &str) -> Option<&Bookmark> {
        let &slot = self.by_id.get(id)?;
        self.slots.get(slot).and_then(Option::as_ref)
    }

    /// The children of a root or folder, in order.
    pub fn children(&self, parent: &str) -> Vec<&Bookmark> {
        self.children_slice(parent)
            .map(|slots| {
                slots
                    .iter()
                    .filter_map(|&slot| self.slots.get(slot).and_then(Option::as_ref))
                    .collect()
            })
            .unwrap_or_default()
    }

    /// The tree as `list-bookmarks` lists it: depth-first pre-order, the
    /// `bar` tree, then the `other` tree; nodes no root reaches follow,
    /// grouped by parent.
    pub fn listing(&self) -> Vec<Bookmark> {
        self.listing_refs().into_iter().cloned().collect()
    }

    fn listing_refs(&self) -> Vec<&Bookmark> {
        let mut ordered = Vec::with_capacity(self.live_count);
        let mut visited = vec![false; self.slots.len()];
        let mut stack = Vec::<usize>::new();
        stack.extend(self.other.iter().rev().copied());
        stack.extend(self.bar.iter().rev().copied());
        while let Some(slot) = stack.pop() {
            if let Some(seen) = visited.get_mut(slot)
                && !*seen
            {
                *seen = true;
                if let Some(kids) = self.slot_children.get(slot)
                    && !kids.is_empty()
                {
                    stack.extend(kids.iter().rev().copied());
                }
            }
            if let Some(Some(node)) = self.slots.get(slot) {
                ordered.push(node);
            }
        }
        if ordered.len() < self.live_count {
            let mut orphans = Vec::<(&str, &[usize])>::new();
            for (parent, kids) in &self.orphan_children {
                if !kids.is_empty() {
                    orphans.push((parent.as_str(), kids.as_slice()));
                }
            }
            for (slot, kids) in self.slot_children.iter().enumerate() {
                if !kids.is_empty()
                    && !visited.get(slot).copied().unwrap_or(false)
                    && let Some(Some(node)) = self.slots.get(slot)
                {
                    orphans.push((node.id.as_str(), kids.as_slice()));
                }
            }
            orphans.sort_unstable_by_key(|(parent, _)| *parent);
            for (_, kids) in orphans {
                ordered.extend(
                    kids.iter().filter_map(|&slot| self.slots.get(slot).and_then(Option::as_ref)),
                );
            }
        }
        ordered
    }

    /// Consumes the tree and returns its listing without cloning each [`Bookmark`].
    pub(crate) fn into_listing(mut self) -> Vec<Bookmark> {
        let mut ordered = Vec::with_capacity(self.live_count);
        let mut stack = Vec::<usize>::new();
        let other = std::mem::take(&mut self.other);
        let bar = std::mem::take(&mut self.bar);
        stack.extend(other.into_iter().rev());
        stack.extend(bar.into_iter().rev());
        while let Some(slot) = stack.pop() {
            if let Some(kids) = self.slot_children.get_mut(slot)
                && !kids.is_empty()
            {
                let taken = std::mem::take(kids);
                stack.extend(taken.into_iter().rev());
            }
            if let Some(node) = self.slots.get_mut(slot).and_then(Option::take) {
                ordered.push(node);
            }
        }
        if ordered.len() < self.live_count {
            let mut orphans = Vec::<(String, Vec<usize>)>::new();
            for (parent, kids) in std::mem::take(&mut self.orphan_children) {
                if !kids.is_empty() {
                    orphans.push((parent, kids));
                }
            }
            for (slot, kids) in self.slot_children.iter_mut().enumerate() {
                if !kids.is_empty()
                    && let Some(Some(node)) = self.slots.get(slot)
                {
                    orphans.push((node.id.clone(), std::mem::take(kids)));
                }
            }
            orphans.sort_unstable_by(|(a, _), (b, _)| a.cmp(b));
            for (_, kids) in orphans {
                for slot in kids {
                    if let Some(node) = self.slots.get_mut(slot).and_then(Option::take) {
                        ordered.push(node);
                    }
                }
            }
        }
        ordered
    }

    /// Applies one op, or refuses it and changes nothing. `now_ms` is the
    /// creation time of nodes that name none; `mint` makes the ids of
    /// created nodes that name none (it may repeat; a used id is skipped).
    pub fn apply(
        &mut self,
        op: BookmarkOp,
        now_ms: u64,
        mint: &mut dyn FnMut() -> String,
    ) -> Result<Applied, BookmarkError> {
        Ok(match op {
            BookmarkOp::Create(input) => {
                let (bookmark, changed) = self.create(input, now_ms, mint)?;
                Applied { result: json!({"bookmark": bookmark, "changed": changed}), changed }
            }
            BookmarkOp::Update { bookmark, update } => {
                let (bookmark, changed) = self.update(&bookmark, update)?;
                Applied { result: json!({"bookmark": bookmark, "changed": changed}), changed }
            }
            BookmarkOp::Move { bookmark, parent, index } => {
                let (bookmark, changed) = self.move_to(&bookmark, &parent, index)?;
                Applied { result: json!({"bookmark": bookmark, "changed": changed}), changed }
            }
            BookmarkOp::Delete { bookmark } => {
                let deleted = self.delete(&bookmark)?;
                Applied { result: json!({"deleted": deleted}), changed: true }
            }
            BookmarkOp::Import(import) => {
                let (root_ids, count) = self.import(import, now_ms, mint)?;
                Applied { result: json!({"root_ids": root_ids, "count": count}), changed: true }
            }
        })
    }

    // MARK: Ops

    fn create(
        &mut self,
        input: BookmarkInput,
        now_ms: u64,
        mint: &mut dyn FnMut() -> String,
    ) -> Result<(Bookmark, bool), BookmarkError> {
        let id = match input.id {
            Some(id) => {
                validate_bookmark_id(&id)?;
                id
            }
            None => self.mint_one(mint)?,
        };
        validate_profile_shape(&input.browser_profile_id)?;
        validate_kind_url(&input.kind, input.url.as_deref())?;
        validate_title(&input.title)?;
        validate_key("favicon_key", input.favicon_key.as_deref())?;
        validate_key("source_key", input.source_key.as_deref())?;
        ensure_valid!(InvalidKind;
            input.source_key.is_none() || input.kind == "folder",
            "source_key marks an imported folder; a url has none"
        );
        let created_ms = match input.created_ms {
            Some(value) => {
                stored_ms("created_ms", value)?;
                value
            }
            None => now_ms,
        };
        if let Some(existing) = self.get(&id) {
            return Ok((existing.clone(), false));
        }
        self.ensure_profile(&input.browser_profile_id)?;
        let (parent_key, parent_depth) = self.resolve_parent(&input.parent)?;
        ensure_valid!(TooDeep;
            parent_depth < MAX_BOOKMARK_DEPTH,
            "bookmarks nest at most {MAX_BOOKMARK_DEPTH} deep"
        );
        self.ensure_capacity(0, 1)?;
        let count = self.sibling_count_key(parent_key);
        let index = input.index.unwrap_or(count).min(count);
        let bookmark = Bookmark {
            id,
            browser_profile_id: self.profile.clone(),
            parent: input.parent,
            kind: input.kind,
            index,
            title: input.title,
            url: input.url,
            favicon_key: input.favicon_key,
            source_key: input.source_key,
            created_ms,
            last_used_ms: None,
            icon: None,
        };
        let created = bookmark.clone();
        let slot = self.alloc_node(bookmark);
        self.insert_slot_into_parent(parent_key, slot, index);
        self.reindex_parent_range(parent_key, index.saturating_add(1), usize::MAX);
        Ok((created, true))
    }

    fn update(
        &mut self,
        id: &str,
        update: BookmarkUpdate,
    ) -> Result<(Bookmark, bool), BookmarkError> {
        validate_bookmark_id(id)?;
        if let Some(title) = &update.title {
            validate_title(title)?;
        }
        if let Some(url) = &update.url {
            validate_url(url)?;
        }
        validate_key("favicon_key", update.favicon_key.as_ref().and_then(Option::as_deref))?;
        if let Some(Some(last_used_ms)) = update.last_used_ms {
            stored_ms("last_used_ms", last_used_ms)?;
        }
        let slot = self.existing_slot(id)?;
        let existing = self.slot_ref(slot, id)?;
        ensure_valid!(InvalidKind;
            update.url.is_none() || existing.kind == "url",
            "a folder has no url"
        );
        ensure_valid!(InvalidKind;
            update.icon.is_none() || existing.kind == "folder",
            "only a folder has an icon"
        );
        let changed = update.title.as_deref().is_some_and(|t| t != existing.title)
            || update.url.as_deref().is_some_and(|u| existing.url.as_deref() != Some(u))
            || update.favicon_key.as_ref().is_some_and(|f| *f != existing.favicon_key)
            || update.last_used_ms.is_some_and(|m| m != existing.last_used_ms)
            || update.icon.as_ref().is_some_and(|i| *i != existing.icon);
        if !changed {
            return Ok((existing.clone(), false));
        }
        let node = self
            .slots
            .get_mut(slot)
            .and_then(Option::as_mut)
            .ok_or_else(|| BookmarkError::not_found(format!("unknown bookmark {id}")))?;
        if let Some(title) = update.title {
            node.title = title;
        }
        if let Some(url) = update.url {
            node.url = Some(url);
        }
        if let Some(favicon_key) = update.favicon_key {
            node.favicon_key = favicon_key;
        }
        if let Some(last_used_ms) = update.last_used_ms {
            node.last_used_ms = last_used_ms;
        }
        if let Some(icon) = update.icon {
            node.icon = icon;
        }
        Ok((node.clone(), true))
    }

    fn move_to(
        &mut self,
        id: &str,
        parent: &str,
        index: usize,
    ) -> Result<(Bookmark, bool), BookmarkError> {
        validate_bookmark_id(id)?;
        let slot = self.existing_slot(id)?;
        let (same_parent, old_index, old_parent_key) = {
            let existing = self.slot_ref(slot, id)?;
            (existing.parent == parent, existing.index, self.parent_key_of(&existing.parent))
        };
        let (dest_key, parent_depth) = self.resolve_parent(parent)?;
        if !is_root(parent) {
            ensure_valid!(Cycle;
                !self.has_ancestor(parent, id)?,
                "a folder cannot move into itself or a descendant"
            );
        }
        if same_parent {
            let order = self.parent_vec_mut(dest_key);
            let last = order.len().saturating_sub(1);
            let old = old_index.min(last);
            let new = index.min(last);
            let changed = if new != old && old < order.len() {
                let moved_slot = order.remove(old);
                let insert_at = new.min(order.len());
                order.insert(insert_at, moved_slot);
                true
            } else {
                false
            };
            if changed {
                self.reindex_parent_range(dest_key, old.min(new), old.max(new).saturating_add(1));
            }
            Ok((self.slot_ref(slot, id)?.clone(), changed))
        } else {
            ensure_valid!(TooDeep;
                parent_depth.saturating_add(self.subtree_height(slot)) <= MAX_BOOKMARK_DEPTH,
                "bookmarks nest at most {MAX_BOOKMARK_DEPTH} deep"
            );
            self.detach_slot(slot, old_parent_key, old_index);
            let dest_index = index.min(self.sibling_count_key(dest_key));
            if let Some(Some(node)) = self.slots.get_mut(slot) {
                node.parent.clear();
                node.parent.push_str(parent);
                node.index = dest_index;
            }
            self.insert_slot_into_parent(dest_key, slot, dest_index);
            self.reindex_parent_range(dest_key, dest_index.saturating_add(1), usize::MAX);
            Ok((self.slot_ref(slot, id)?.clone(), true))
        }
    }

    fn delete(&mut self, id: &str) -> Result<Vec<String>, BookmarkError> {
        validate_bookmark_id(id)?;
        let root_slot = self.existing_slot(id)?;
        let (parent_key, hint_index) = {
            let existing = self.slot_ref(root_slot, id)?;
            (self.parent_key_of(&existing.parent), existing.index)
        };
        let deleted_slots = self.subtree_slots_ordered(root_slot);
        let mut deleted = Vec::with_capacity(deleted_slots.len());
        self.detach_slot(root_slot, parent_key, hint_index);
        for slot in deleted_slots {
            if let Some(kids) = self.slot_children.get_mut(slot) {
                kids.clear();
            }
            if let Some(removed) = self.slots.get_mut(slot).and_then(Option::take) {
                self.by_id.remove(&removed.id);
                deleted.push(removed.id);
                self.live_count = self.live_count.saturating_sub(1);
                self.free.push(slot);
            }
        }
        Ok(deleted)
    }

    // MARK: Reads

    fn existing_slot(&self, id: &str) -> Result<usize, BookmarkError> {
        self.by_id
            .get(id)
            .copied()
            .ok_or_else(|| BookmarkError::not_found(format!("unknown bookmark {id}")))
    }

    fn slot_ref(&self, slot: usize, id: &str) -> Result<&Bookmark, BookmarkError> {
        self.slots
            .get(slot)
            .and_then(Option::as_ref)
            .ok_or_else(|| BookmarkError::not_found(format!("unknown bookmark {id}")))
    }

    fn slot_id(&self, slot: usize) -> &str {
        self.slots.get(slot).and_then(Option::as_ref).map_or("", |node| node.id.as_str())
    }

    pub(crate) fn parent_key_of(&self, parent: &str) -> Option<ParentKey> {
        if parent == BOOKMARKS_BAR {
            Some(ParentKey::Bar)
        } else if parent == OTHER_BOOKMARKS {
            Some(ParentKey::Other)
        } else {
            self.by_id.get(parent).copied().map(ParentKey::Slot)
        }
    }

    fn children_slice(&self, parent: &str) -> Option<&[usize]> {
        if parent == BOOKMARKS_BAR {
            Some(&self.bar)
        } else if parent == OTHER_BOOKMARKS {
            Some(&self.other)
        } else if let Some(&slot) = self.by_id.get(parent) {
            self.slot_children.get(slot).map(Vec::as_slice)
        } else {
            self.orphan_children.get(parent).map(Vec::as_slice)
        }
    }

    pub(crate) fn parent_vec_mut(&mut self, key: ParentKey) -> &mut Vec<usize> {
        match key {
            ParentKey::Bar => &mut self.bar,
            ParentKey::Other => &mut self.other,
            ParentKey::Slot(slot) => {
                if slot >= self.slot_children.len() {
                    self.slot_children.resize_with(slot.saturating_add(1), Vec::new);
                }
                self.slot_children.get_mut(slot).unwrap_or(&mut self.bar)
            }
        }
    }

    /// The op's profile must be this tree's.
    pub(crate) fn ensure_profile(&self, profile: &str) -> Result<(), BookmarkError> {
        validate_profile_shape(profile)?;
        if profile != self.profile {
            return Err(BookmarkError::not_found(format!("unknown browser profile {profile}")));
        }
        Ok(())
    }

    /// Depth of a node: a child of a root is 1.
    pub(crate) fn node_depth(&self, id: &str) -> Result<usize, BookmarkError> {
        let mut depth = 0usize;
        let mut current = id;
        while !is_root(current) {
            depth = depth.saturating_add(1);
            ensure_valid!(depth <= MAX_PARENT_CHAIN, "bookmark {id} has a broken parent chain");
            current = self.get(current).map(|node| node.parent.as_str()).ok_or_else(|| {
                BookmarkError::invalid(format!("bookmark {id} has a missing ancestor"))
            })?;
        }
        Ok(depth)
    }

    /// Whether `target` is `id` or an ancestor of `id` (roots excluded),
    /// still validating the full parent chain to a root.
    fn has_ancestor(&self, id: &str, target: &str) -> Result<bool, BookmarkError> {
        let mut len = 0usize;
        let mut current = id;
        let mut found = false;
        while !is_root(current) {
            ensure_valid!(len <= MAX_PARENT_CHAIN, "bookmark {id} has a broken parent chain");
            if current == target {
                found = true;
            }
            len = len.saturating_add(1);
            current = self.get(current).map(|node| node.parent.as_str()).ok_or_else(|| {
                BookmarkError::invalid(format!("bookmark {id} has a missing ancestor"))
            })?;
        }
        Ok(found)
    }

    /// A valid parent: a root, or a folder of this tree. Returns the
    /// parent's storage key and depth (0 for a root).
    pub(crate) fn resolve_parent(&self, parent: &str) -> Result<(ParentKey, usize), BookmarkError> {
        if parent == BOOKMARKS_BAR {
            return Ok((ParentKey::Bar, 0));
        }
        if parent == OTHER_BOOKMARKS {
            return Ok((ParentKey::Other, 0));
        }
        ensure_valid!(InvalidParent;
            validate_bookmark_id(parent).is_ok(),
            "parent must be \"bar\", \"other\" or a folder id"
        );
        let profile = &self.profile;
        let Some(&slot) = self.by_id.get(parent) else {
            return Err(BookmarkError::invalid(format!(
                "parent {parent} is not a folder of browser profile {profile}"
            ))
            .because(crate::Reason::InvalidParent));
        };
        ensure_valid!(InvalidParent;
            self.slots.get(slot).and_then(Option::as_ref).is_some_and(|folder| folder.kind == "folder"),
            "parent {parent} is not a folder of browser profile {profile}"
        );
        Ok((ParentKey::Slot(slot), self.node_depth(parent)?))
    }

    /// A node and its descendants by level, each level sorted by id (the
    /// daemon's `ORDER BY level, id`).
    fn subtree_slots_ordered(&self, root: usize) -> Vec<usize> {
        let mut frontier = vec![root];
        let mut next = Vec::<usize>::new();
        let mut ordered = vec![root];
        let mut levels = 1usize;
        while levels < SUBTREE_LEVELS {
            next.clear();
            for &slot in &frontier {
                if let Some(kids) = self.slot_children.get(slot) {
                    next.extend(kids.iter().copied());
                }
            }
            if next.is_empty() {
                break;
            }
            next.sort_unstable_by(|&a, &b| self.slot_id(a).cmp(self.slot_id(b)));
            ordered.extend(next.iter().copied());
            std::mem::swap(&mut frontier, &mut next);
            levels = levels.saturating_add(1);
        }
        ordered
    }

    /// Levels of a subtree: 1 for a node without children.
    fn subtree_height(&self, root: usize) -> usize {
        let mut frontier = vec![root];
        let mut next = Vec::<usize>::new();
        let mut height = 1usize;
        while height < SUBTREE_LEVELS {
            next.clear();
            let mut saw_any = false;
            for &slot in &frontier {
                if let Some(kids) = self.slot_children.get(slot)
                    && !kids.is_empty()
                {
                    saw_any = true;
                    for &kid in kids {
                        if self.slot_children.get(kid).is_some_and(|c| !c.is_empty()) {
                            next.push(kid);
                        }
                    }
                }
            }
            if !saw_any {
                break;
            }
            height = height.saturating_add(1);
            if next.is_empty() {
                break;
            }
            std::mem::swap(&mut frontier, &mut next);
        }
        height
    }

    pub(crate) fn sibling_count_key(&self, key: ParentKey) -> usize {
        match key {
            ParentKey::Bar => self.bar.len(),
            ParentKey::Other => self.other.len(),
            ParentKey::Slot(slot) => self.slot_children.get(slot).map_or(0, Vec::len),
        }
    }

    pub(crate) fn ensure_capacity(
        &self,
        removed: usize,
        added: usize,
    ) -> Result<(), BookmarkError> {
        let total = self.live_count.saturating_sub(removed).saturating_add(added);
        ensure_valid!(TooLarge;
            total <= MAX_BOOKMARKS_PER_PROFILE,
            "a profile holds at most {MAX_BOOKMARKS_PER_PROFILE} bookmarks"
        );
        Ok(())
    }

    // MARK: Writes

    pub(crate) fn alloc_node(&mut self, node: Bookmark) -> usize {
        let id = node.id.clone();
        let slot = if let Some(reused) = self.free.pop() {
            if let Some(entry) = self.slots.get_mut(reused) {
                *entry = Some(node);
            }
            if let Some(kids) = self.slot_children.get_mut(reused) {
                kids.clear();
            }
            reused
        } else {
            let next = self.slots.len();
            self.slots.push(Some(node));
            self.slot_children.push(Vec::new());
            next
        };
        if !self.orphan_children.is_empty()
            && let Some(orphans) = self.orphan_children.remove(&id)
            && let Some(kids) = self.slot_children.get_mut(slot)
        {
            *kids = orphans;
        }
        self.by_id.insert(id, slot);
        self.live_count = self.live_count.saturating_add(1);
        slot
    }

    fn insert_slot_into_parent(&mut self, parent: ParentKey, slot: usize, index: usize) {
        let siblings = self.parent_vec_mut(parent);
        let at = index.min(siblings.len());
        siblings.insert(at, slot);
    }

    /// Takes `slot` out of its parent's children; its later siblings close the gap.
    fn detach_slot(&mut self, slot: usize, parent: Option<ParentKey>, hint_index: usize) {
        if let Some(parent_key) = parent {
            let siblings = self.parent_vec_mut(parent_key);
            let pos = if siblings.get(hint_index).is_some_and(|&value| value == slot) {
                Some(hint_index)
            } else {
                siblings.iter().position(|&value| value == slot)
            };
            if let Some(pos) = pos {
                siblings.remove(pos);
                self.reindex_parent_range(parent_key, pos, usize::MAX);
            }
            return;
        }
        let orphan_parent =
            self.slots.get(slot).and_then(Option::as_ref).map(|node| node.parent.clone());
        if let Some(parent_id) = orphan_parent
            && let Some(siblings) = self.orphan_children.get_mut(&parent_id)
        {
            let pos = if siblings.get(hint_index).is_some_and(|&value| value == slot) {
                Some(hint_index)
            } else {
                siblings.iter().position(|&value| value == slot)
            };
            if let Some(pos) = pos {
                siblings.remove(pos);
                for (offset, &child_slot) in siblings.iter().enumerate().skip(pos) {
                    if let Some(Some(node)) = self.slots.get_mut(child_slot) {
                        node.index = offset;
                    }
                }
            }
        }
    }

    /// Updates `index` for children of `parent` in `start..end_exclusive`.
    pub(crate) fn reindex_parent_range(
        &mut self,
        parent: ParentKey,
        start: usize,
        end_exclusive: usize,
    ) {
        let ids: &[usize] = match parent {
            ParentKey::Bar => &self.bar,
            ParentKey::Other => &self.other,
            ParentKey::Slot(slot) => match self.slot_children.get(slot) {
                Some(v) => v,
                None => return,
            },
        };
        let end = end_exclusive.min(ids.len());
        let Some(slice) = ids.get(start..end) else { return };
        for (offset, &child_slot) in slice.iter().enumerate() {
            if let Some(Some(node)) = self.slots.get_mut(child_slot) {
                node.index = start.saturating_add(offset);
            }
        }
    }
}

/// Ensures one parent's child slots are sorted by `(index, listing_order)` and
/// carry contiguous `0..len` indices; skips sorting and writes when already so.
fn normalize_group(slots: &mut [Option<Bookmark>], group: &mut [usize]) {
    let mut sorted = true;
    let mut exact = true;
    let mut prev_index = 0usize;
    for (pos, &slot) in group.iter().enumerate() {
        let idx = slots.get(slot).and_then(Option::as_ref).map_or(0, |node| node.index);
        if pos > 0 && idx < prev_index {
            sorted = false;
        }
        if idx != pos {
            exact = false;
        }
        prev_index = idx;
    }
    if exact {
        return;
    }
    if !sorted {
        group.sort_unstable_by_key(|&slot| {
            (slots.get(slot).and_then(Option::as_ref).map_or(0, |node| node.index), slot)
        });
    }
    for (pos, &slot) in group.iter().enumerate() {
        if let Some(Some(node)) = slots.get_mut(slot)
            && node.index != pos
        {
            node.index = pos;
        }
    }
}
