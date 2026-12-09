use std::collections::HashSet;

use serde_json::json;

use super::super::resource_content::{self, ResourceEffectProjection, WorkspaceRows};
use super::super::{Mux, State};
use super::EffectSlots;
use crate::WorkspaceId;
use crate::resource::{ResourceOperation, WorkspacePublicId};
use crate::workspace_registry::WorkspaceRegistry;

impl Mux {
    /// Computes the scoped resource projection for a topology or surface close without walking
    /// unaffected workspaces:
    /// - When no workspace closed, `changed_workspaces_projection_locked` reads/writes only the
    ///   affected workspace(s) (O(1) at 1,286+ workspaces).
    /// - When workspace(s) closed (explicit or cascaded), `WorkspaceRows::From(first_removed)`
    ///   walks only the affected workspace(s) and shifts only rows after the first removed one.
    /// - Falls back to the full projection when scope exceeds `CHANGED_WORKSPACES_MAX` or order
    ///   changed.
    pub(super) fn close_projection_locked(
        &self,
        registry: &WorkspaceRegistry,
        before: &State,
        after: &mut State,
        affected: &[WorkspacePublicId],
        workspace_closed: bool,
    ) -> anyhow::Result<ResourceEffectProjection> {
        if !workspace_closed
            && !affected.is_empty()
            && affected.len() <= resource_content::CHANGED_WORKSPACES_MAX
        {
            self.changed_workspaces_projection_locked(registry, after, affected, json!({}))
        } else if let Some((scope, first_removed)) =
            removed_workspace_scope(before, after, affected)
        {
            self.resource_effect_projection_scoped_rows_locked(
                registry,
                after,
                &scope,
                WorkspaceRows::From(first_removed),
                json!({}),
            )
        } else {
            self.resource_effect_projection_locked(registry, after, json!({}))
        }
    }
}

/// Computes the scoped workspace set and first removed index when a close removed one or more
/// workspaces while preserving the exact relative order of all surviving workspaces.
/// Returns `None` if no workspace was removed, order changed, or more than
/// [`resource_content::CHANGED_WORKSPACES_MAX`] workspaces are in scope.
pub(super) fn removed_workspace_scope(
    before: &State,
    after: &State,
    affected: &[WorkspacePublicId],
) -> Option<(Vec<WorkspacePublicId>, usize)> {
    if after.workspaces.len() >= before.workspaces.len() {
        return None;
    }
    let removed_count = before.workspaces.len() - after.workspaces.len();
    if removed_count > resource_content::CHANGED_WORKSPACES_MAX
        || affected.len() > resource_content::CHANGED_WORKSPACES_MAX
    {
        return None;
    }
    let mut scope: Vec<WorkspacePublicId> = Vec::with_capacity(affected.len());
    let mut scope_set: HashSet<WorkspacePublicId> = HashSet::with_capacity(affected.len());
    for ws in affected {
        if scope_set.insert(ws.clone()) {
            scope.push(ws.clone());
        }
    }
    let mut after_idx = 0;
    let mut first_removed = None;
    for (before_idx, ws) in before.workspaces.iter().enumerate() {
        if let Some(surviving) = after.workspaces.get(after_idx)
            && surviving.id == ws.id
            && surviving.public_id == ws.public_id
        {
            after_idx += 1;
        } else {
            first_removed.get_or_insert(before_idx);
            if scope_set.insert(ws.public_id.clone()) {
                scope.push(ws.public_id.clone());
                if scope.len() > resource_content::CHANGED_WORKSPACES_MAX {
                    return None;
                }
            }
        }
    }
    if after_idx != after.workspaces.len() || scope.is_empty() {
        return None;
    }
    Some((scope, first_removed?))
}

/// The workspace the target of a tab, pane, screen or workspace close lives in,
/// from the live tree; `None` for another close or a target that is gone.
pub(super) fn live_close_workspace(
    state: &State,
    operation: ResourceOperation,
    slots: &EffectSlots,
) -> Option<WorkspaceId> {
    let (workspace_index, _) = match operation {
        ResourceOperation::TabClose => state.screen_of(state.pane_of(slots.tab?)?)?,
        ResourceOperation::PaneClose => state.screen_of(slots.pane?)?,
        ResourceOperation::ScreenClose => {
            let screen = slots.screen?;
            let index = state
                .workspaces
                .iter()
                .position(|workspace| workspace.screens.iter().any(|item| item.id == screen))?;
            (index, 0)
        }
        ResourceOperation::WorkspaceClose => (state.workspace_index(slots.workspace?)?, 0),
        _ => return None,
    };
    state.workspaces.get(workspace_index).map(|workspace| workspace.id)
}
