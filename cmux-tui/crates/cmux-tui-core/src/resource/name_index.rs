//! Name resolution and the public slot indexes (moved out of resource.rs,
//! behavior unchanged).

use std::collections::{HashMap, HashSet};

use super::{
    ContentPublicId, PanePublicId, ResourceError, ScreenPublicId, SplitPublicId, TabPublicId,
    TerminalPublicId, WorkspacePublicId,
};
use crate::{PaneId, ScreenId, SplitId, SurfaceId, WorkspaceId};

pub fn resolve_name<T: Clone>(
    kind: &str,
    selector: &str,
    candidates: impl IntoIterator<Item = (String, Option<String>, T)>,
) -> Result<T, ResourceError> {
    let mut matches = candidates
        .into_iter()
        .filter(|(_, name, _)| name.as_deref() == Some(selector))
        .collect::<Vec<_>>();
    match matches.len() {
        0 => Err(ResourceError::not_found(kind, selector)),
        1 => Ok(matches.pop().expect("one match").2),
        _ => {
            let mut ids = matches.into_iter().map(|(id, _, _)| id).collect::<Vec<_>>();
            ids.sort();
            Err(ResourceError::ambiguous(kind, selector, ids))
        }
    }
}

#[derive(Debug, Default, Clone)]
pub struct PublicSlotIndexes {
    pub workspaces: HashMap<WorkspacePublicId, WorkspaceId>,
    pub screens: HashMap<ScreenPublicId, ScreenId>,
    pub panes: HashMap<PanePublicId, PaneId>,
    pub tabs: HashMap<TabPublicId, SurfaceId>,
    /// Every view placement of a content resource. Terminal content may have
    /// any number of placements; browser content currently has one.
    pub content_placements: HashMap<ContentPublicId, Vec<SurfaceId>>,
    pub workspace_ids: HashMap<WorkspaceId, WorkspacePublicId>,
    pub screen_ids: HashMap<ScreenId, ScreenPublicId>,
    pub pane_ids: HashMap<PaneId, PanePublicId>,
    pub tab_ids: HashMap<SurfaceId, TabPublicId>,
    pub content_ids: HashMap<SurfaceId, ContentPublicId>,
    pub splits: HashMap<SplitPublicId, SplitId>,
    pub split_ids: HashMap<SplitId, SplitPublicId>,
    pub screen_workspace: HashMap<ScreenId, WorkspaceId>,
    pub pane_screen: HashMap<PaneId, ScreenId>,
    pub tab_pane: HashMap<SurfaceId, PaneId>,
    /// Live `terminal_catalog` owners that currently have zero placements in
    /// `content_placements`. Maintained incrementally so scoped projections can
    /// check for unplaced terminals in O(1) without scanning `terminal_catalog`.
    pub unplaced_catalog_terminals: HashSet<TerminalPublicId>,
}

impl PublicSlotIndexes {
    /// Record one placement `slot` for `content_id` and mark any terminal
    /// owner as placed.
    pub fn record_content_placement(&mut self, content_id: ContentPublicId, slot: SurfaceId) {
        if let ContentPublicId::Terminal(ref terminal_id) = content_id {
            self.unplaced_catalog_terminals.remove(terminal_id);
        }
        let placements = self.content_placements.entry(content_id).or_default();
        if !placements.contains(&slot) {
            placements.push(slot);
        }
    }

    /// Remove placement `slot` for `content_id`. When no placement remains and
    /// `in_catalog` is true for a terminal, mark that terminal unplaced.
    pub fn remove_content_placement(
        &mut self,
        content_id: &ContentPublicId,
        slot: SurfaceId,
        in_catalog: bool,
    ) {
        let remove_content = if let Some(placements) = self.content_placements.get_mut(content_id) {
            placements.retain(|placement| *placement != slot);
            placements.is_empty()
        } else {
            false
        };
        if remove_content {
            self.content_placements.remove(content_id);
            if in_catalog && let ContentPublicId::Terminal(terminal_id) = content_id {
                self.unplaced_catalog_terminals.insert(terminal_id.clone());
            }
        }
    }

    /// Recompute `unplaced_catalog_terminals` from `content_placements` and the
    /// live `terminal_catalog` keys with zero clones for placed terminals.
    pub fn sync_unplaced_catalog_terminals<'a>(
        &mut self,
        catalog_ids: impl IntoIterator<Item = &'a TerminalPublicId>,
    ) {
        let placed = self
            .content_placements
            .iter()
            .filter_map(|(content, slots)| match content {
                ContentPublicId::Terminal(id) if !slots.is_empty() => Some(id),
                _ => None,
            })
            .collect::<HashSet<_>>();
        self.unplaced_catalog_terminals.clear();
        for id in catalog_ids {
            if !placed.contains(id) {
                self.unplaced_catalog_terminals.insert(id.clone());
            }
        }
    }
}
