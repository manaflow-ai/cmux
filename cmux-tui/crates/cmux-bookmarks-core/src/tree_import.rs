//! Bulk bookmark import and id minting for [`Tree`].

use std::collections::HashSet;

use crate::tree::{ParentKey, SUBTREE_LEVELS, Tree};
use crate::{
    Bookmark, BookmarkError, BookmarkImport, BookmarkImportNode, MAX_BOOKMARK_DEPTH, ensure_valid,
    validate_bookmark_id, validate_import_nodes, validate_key, validate_profile_shape,
};

/// Ids tried per minted id before an import is refused.
const MINT_ATTEMPTS: usize = 64;

impl Tree {
    pub(crate) fn import(
        &mut self,
        import: BookmarkImport,
        now_ms: u64,
        mint: &mut dyn FnMut() -> String,
    ) -> Result<(Vec<String>, usize), BookmarkError> {
        let profile = import.browser_profile_id.as_str();
        validate_profile_shape(profile)?;
        validate_key("source_key", import.source_key.as_deref())?;
        let (count, height) = validate_import_nodes(&import.nodes)?;
        ensure_valid!(count > 0, "nodes cannot be empty");
        if import.replace {
            ensure_valid!(import.source_key.is_some(), "replace needs a source_key");
            ensure_valid!(
                import.nodes.first().is_some_and(|node| node.kind == "folder"),
                "replace needs a folder as the first node"
            );
        }
        self.ensure_profile(profile)?;
        let (parent_key, parent_depth) = self.resolve_parent(&import.parent)?;
        let existing_folder = if import.replace {
            self.slots
                .iter()
                .enumerate()
                .filter_map(|(slot, entry)| entry.as_ref().map(|node| (slot, node)))
                .filter(|(_, node)| node.kind == "folder" && node.source_key == import.source_key)
                .min_by(|(_, a), (_, b)| (a.created_ms, &a.id).cmp(&(b.created_ms, &b.id)))
                .map(|(slot, _)| slot)
        } else {
            None
        };
        if let Some(folder_slot) = existing_folder {
            let (folder_id, stored_parent, stored_index, stored_parent_key) = {
                let stored = self
                    .slots
                    .get(folder_slot)
                    .and_then(Option::as_ref)
                    .ok_or_else(|| BookmarkError::not_found("unknown bookmark"))?;
                (
                    stored.id.clone(),
                    stored.parent.clone(),
                    stored.index,
                    self.parent_key_of(&stored.parent),
                )
            };
            let folder_depth = self.node_depth(&folder_id)?;
            ensure_valid!(TooDeep;
                folder_depth.saturating_sub(1).saturating_add(height) <= MAX_BOOKMARK_DEPTH,
                "bookmarks nest at most {MAX_BOOKMARK_DEPTH} deep"
            );
            let old_slots = self.collect_subtree_slots_unsorted(folder_slot);
            self.ensure_capacity(old_slots.len(), count)?;
            let mut ids = self.mint_ids(count.saturating_sub(1), mint)?.into_iter();

            for slot in old_slots {
                if slot == folder_slot {
                    continue;
                }
                if let Some(kids) = self.slot_children.get_mut(slot) {
                    kids.clear();
                }
                if let Some(removed) = self.slots.get_mut(slot).and_then(Option::take) {
                    self.by_id.remove(&removed.id);
                    self.live_count = self.live_count.saturating_sub(1);
                    self.free.push(slot);
                }
            }
            if let Some(kids) = self.slot_children.get_mut(folder_slot) {
                kids.clear();
            }
            let extra = count.saturating_sub(1).saturating_sub(self.free.len());
            self.slots.reserve(extra);
            self.slot_children.reserve(extra);
            self.by_id.reserve(count.saturating_sub(1));

            let mut nodes_iter = import.nodes.into_iter();
            if let Some(first) = nodes_iter.next() {
                if let Some(Some(node)) = self.slots.get_mut(folder_slot) {
                    node.title = first.title;
                }
                if let Some(children) = first.children
                    && !children.is_empty()
                {
                    self.insert_import_nodes_inner(
                        Some(ParentKey::Slot(folder_slot)),
                        &folder_id,
                        0,
                        children,
                        None,
                        now_ms,
                        &mut ids,
                        None,
                    );
                }
            }
            let rest: Vec<BookmarkImportNode> = nodes_iter.collect();
            let mut root_ids = Vec::with_capacity(1 + rest.len());
            root_ids.push(folder_id);
            if !rest.is_empty() {
                let after = stored_index.saturating_add(1);
                self.insert_import_nodes_inner(
                    stored_parent_key,
                    &stored_parent,
                    after,
                    rest,
                    None,
                    now_ms,
                    &mut ids,
                    Some(&mut root_ids),
                );
            }
            return Ok((root_ids, count));
        }
        ensure_valid!(TooDeep;
            parent_depth.saturating_add(height) <= MAX_BOOKMARK_DEPTH,
            "bookmarks nest at most {MAX_BOOKMARK_DEPTH} deep"
        );
        self.ensure_capacity(0, count)?;
        let siblings = self.sibling_count_key(parent_key);
        let index = import.index.unwrap_or(siblings).min(siblings);
        let mut ids = self.mint_ids(count, mint)?.into_iter();
        let extra = count.saturating_sub(self.free.len());
        self.slots.reserve(extra);
        self.slot_children.reserve(extra);
        self.by_id.reserve(count);
        let mut root_ids = Vec::with_capacity(import.nodes.len());
        self.insert_import_nodes_inner(
            Some(parent_key),
            &import.parent,
            index,
            import.nodes,
            import.source_key.as_deref(),
            now_ms,
            &mut ids,
            Some(&mut root_ids),
        );
        Ok((root_ids, count))
    }

    /// One id that is well formed and unused, without allocating a `HashSet`.
    pub(crate) fn mint_one(
        &self,
        mint: &mut dyn FnMut() -> String,
    ) -> Result<String, BookmarkError> {
        (0..MINT_ATTEMPTS)
            .map(|_| mint())
            .find(|id| validate_bookmark_id(id).is_ok() && !self.by_id.contains_key(id))
            .ok_or_else(|| BookmarkError::invalid("no free bookmark id could be minted"))
    }

    /// `count` ids that are well formed, unused and distinct, minted before
    /// anything changes.
    fn mint_ids(
        &self,
        count: usize,
        mint: &mut dyn FnMut() -> String,
    ) -> Result<Vec<String>, BookmarkError> {
        let mut ids = Vec::with_capacity(count);
        let mut taken = HashSet::with_capacity(count);
        while ids.len() < count {
            let fresh = (0..MINT_ATTEMPTS).map(|_| mint()).find(|id| {
                validate_bookmark_id(id).is_ok()
                    && !self.by_id.contains_key(id)
                    && !taken.contains(id)
            });
            let Some(id) = fresh else {
                return Err(BookmarkError::invalid("no free bookmark id could be minted"));
            };
            taken.insert(id.clone());
            ids.push(id);
        }
        Ok(ids)
    }

    /// A node and its descendants up to [`SUBTREE_LEVELS`], without sorting.
    fn collect_subtree_slots_unsorted(&self, root: usize) -> Vec<usize> {
        let mut frontier = vec![root];
        let mut next = Vec::<usize>::new();
        let mut collected = vec![root];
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
            collected.extend(next.iter().copied());
            std::mem::swap(&mut frontier, &mut next);
            levels = levels.saturating_add(1);
        }
        collected
    }

    /// Inserts owned imported nodes under `parent` from `start`; `nodes[0]`
    /// carries `source_key` when it is a folder. Pushes top-level ids into
    /// `collect_ids` when requested.
    #[allow(clippy::too_many_arguments)]
    fn insert_import_nodes_inner(
        &mut self,
        parent_key: Option<ParentKey>,
        parent_id: &str,
        start: usize,
        nodes: Vec<BookmarkImportNode>,
        source_key: Option<&str>,
        now_ms: u64,
        ids: &mut std::vec::IntoIter<String>,
        mut collect_ids: Option<&mut Vec<String>>,
    ) {
        if nodes.is_empty() {
            return;
        }
        let existing_len = match parent_key {
            Some(key) => self.sibling_count_key(key),
            None => self.orphan_children.get(parent_id).map_or(0, Vec::len),
        };
        let insert_at = start.min(existing_len);
        let mut created_slots = Vec::with_capacity(nodes.len());
        for (offset, node) in nodes.into_iter().enumerate() {
            let Some(id) = ids.next() else { break };
            let BookmarkImportNode { kind, title, url, created_ms, children } = node;
            let keep_source_key =
                source_key.filter(|_| offset == 0 && kind == "folder").map(str::to_string);
            let has_children = children.as_ref().is_some_and(|c| !c.is_empty());
            let kept_id = (has_children || collect_ids.is_some()).then(|| id.clone());
            let bookmark = Bookmark {
                id,
                browser_profile_id: self.profile.clone(),
                parent: parent_id.to_string(),
                kind,
                index: insert_at.saturating_add(offset),
                title,
                url,
                favicon_key: None,
                source_key: keep_source_key,
                created_ms: created_ms.unwrap_or(now_ms),
                last_used_ms: None,
                icon: None,
            };
            let slot = self.alloc_node(bookmark);
            if let (Some(children), Some(parent_ref)) = (children, kept_id.as_deref())
                && !children.is_empty()
            {
                self.insert_import_nodes_inner(
                    Some(ParentKey::Slot(slot)),
                    parent_ref,
                    0,
                    children,
                    None,
                    now_ms,
                    ids,
                    None,
                );
            }
            created_slots.push(slot);
            if let (Some(out), Some(id_owned)) = (collect_ids.as_deref_mut(), kept_id) {
                out.push(id_owned);
            }
        }
        if created_slots.is_empty() {
            return;
        }
        if let Some(key) = parent_key {
            let shifted_start = {
                let siblings = self.parent_vec_mut(key);
                if siblings.is_empty() {
                    *siblings = created_slots;
                    None
                } else {
                    let at = insert_at.min(siblings.len());
                    if at == siblings.len() {
                        siblings.extend(created_slots);
                        None
                    } else {
                        let added = created_slots.len();
                        siblings.splice(at..at, created_slots);
                        Some(at.saturating_add(added))
                    }
                }
            };
            if let Some(from) = shifted_start {
                self.reindex_parent_range(key, from, usize::MAX);
            }
        } else {
            let siblings = self.orphan_children.entry(parent_id.to_string()).or_default();
            let at = insert_at.min(siblings.len());
            let added = created_slots.len();
            if at == siblings.len() {
                siblings.extend(created_slots);
            } else {
                siblings.splice(at..at, created_slots);
                for (offset, &child_slot) in
                    siblings.iter().enumerate().skip(at.saturating_add(added))
                {
                    if let Some(Some(node)) = self.slots.get_mut(child_slot) {
                        node.index = offset;
                    }
                }
            }
        }
    }
}
