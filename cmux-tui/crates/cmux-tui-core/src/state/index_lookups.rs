//! Lookups by id that read the state's indexes instead of walking its lists. Each one checks the
//! index answer against the list and walks only when the two disagree, so it answers exactly what
//! the walk it replaces answered.

use crate::model::State;
use crate::resource::{TabPublicId, WorkspacePublicId};
use crate::{SurfaceId, WorkspaceId};

impl State {
    /// The slot whose tab identity (`resource_indexes.tab_ids`) is the text `tab`: the reverse
    /// index when it agrees with that slot's identity, else the walk of every slot it saves (a
    /// stale reverse entry, or a text that names no tab).
    pub(crate) fn tab_slot_by_public_text(&self, tab: &str) -> Option<SurfaceId> {
        let indexes = &self.resource_indexes;
        TabPublicId::parse(tab)
            .ok()
            .and_then(|id| indexes.tabs.get(&id).copied())
            .filter(|slot| indexes.tab_ids.get(slot).is_some_and(|id| id.as_str() == tab))
            .or_else(|| {
                indexes.tab_ids.iter().find_map(|(slot, id)| (id.as_str() == tab).then_some(*slot))
            })
    }

    /// The position of workspace `id` in the list, the answer of a walk of it: the index map's
    /// position when the list holds `id` there, else the walk (a staged state's list can be ahead
    /// of its map, and a missing workspace is found missing by it).
    pub(crate) fn workspace_position(&self, id: WorkspaceId) -> Option<usize> {
        self.workspace_index(id)
            .filter(|index| self.workspaces.get(*index).is_some_and(|workspace| workspace.id == id))
            .or_else(|| self.workspaces.iter().position(|workspace| workspace.id == id))
    }

    /// [`Self::workspace_position`] of the workspace whose public id is `id`.
    pub(crate) fn workspace_position_by_public_id(&self, id: &WorkspacePublicId) -> Option<usize> {
        self.resource_indexes
            .workspaces
            .get(id)
            .and_then(|slot| self.workspace_index(*slot))
            .filter(|index| {
                self.workspaces.get(*index).is_some_and(|workspace| workspace.public_id == *id)
            })
            .or_else(|| self.workspaces.iter().position(|workspace| workspace.public_id == *id))
    }
}
