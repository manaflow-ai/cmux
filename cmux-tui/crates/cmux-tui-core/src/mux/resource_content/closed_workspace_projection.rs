//! The projection of a change that closed one workspace and that is not a `close-workspace`: a
//! process end that detached the last view of a workspace, or a tab, pane or screen close, or a
//! close of several tabs at once, that emptied its workspace (LAST-TAB-CLOSES-WORKSPACE,
//! `resource_topology/emptied_workspace.rs`).
//!
//! It is the walk of a `close-workspace` (`resource_topology/batch_close.rs`). The closed
//! workspace is in the scope, so its stored rows are read and go, and outside the scope only
//! the workspaces after it are stated again (their position moved). The scope also holds each
//! other workspace that the change changed: one that had another view of the same terminal, and
//! the one that got the focus. Such a change took the full projection before: one read of the
//! whole stored topology and a walk of each workspace's tree, under the registry and the state
//! locks, for each `exit` typed in the only terminal of a workspace, for each Close Tab on a
//! workspace's only tab, and for each `close-tabs` that left a workspace no tab.
//!
//! What it costs is what that close costs, and no less: one stored row and one public value for
//! each workspace after the closed one (`mux/tests/workspace_close_cost.rs`, the stored format).
//!
//! The full projection stays where this walk cannot say the change:
//! - the change closed 2 or more workspaces (one terminal with its only views in each of them):
//!   the walk states the workspaces after one position;
//! - the store does not hold exactly the workspaces of the live list (a workspace whose first
//!   view has not committed): the walk states no row of a workspace before the closed one, so
//!   that row would stay absent while the order it writes names it;
//! - the change differs in more than [`CHANGED_WORKSPACES_MAX`](super::CHANGED_WORKSPACES_MAX)
//!   other workspaces;
//! - the walk met a resource that crossed its scope: it then falls back by itself.

use super::scoped_projection::changed_workspaces_closing;
use super::*;
use crate::resource::WorkspacePublicId;

impl Mux {
    /// The projection of `after`, a copy of the live state `before` on which the caller made a
    /// change that closed one workspace. `None` when this walk cannot say the change (the module
    /// text): the caller then takes the full projection (an exit and a batch close through
    /// [`Self::changed_state_projection_locked`]).
    ///
    /// The change must leave the resource indexes of `after` current
    /// (`close_emptied_workspaces_locked` rebuilds them when it closes a workspace). An index
    /// that still holds a screen or a pane of the closed workspace reads as a resource that
    /// moved out of the scope, and the walk falls back to the full projection.
    pub(crate) fn closed_workspace_projection_locked(
        &self,
        registry: &WorkspaceRegistry,
        before: &State,
        after: &mut State,
        result: Value,
    ) -> anyhow::Result<Option<ResourceEffectProjection>> {
        let Some((closed, position)) = closed_workspace(before, after) else { return Ok(None) };
        let Some(mut scope) = changed_workspaces_closing(before, after, Some(position)) else {
            return Ok(None);
        };
        if registry.live_workspace_row_count()? != before.workspaces.len() {
            return Ok(None);
        }
        scope.push(closed);
        self.resource_effect_projection_scoped_rows_locked(
            registry,
            after,
            &scope,
            WorkspaceRows::From(position),
            result,
        )
        .map(Some)
    }
}

/// The one workspace of `before` that `after` does not list, with its position in `before`.
/// `None` when `after` is not shorter by exactly one workspace. That the other workspaces are
/// the same ones in the same order is checked by [`changed_workspaces_closing`].
fn closed_workspace(before: &State, after: &State) -> Option<(WorkspacePublicId, usize)> {
    if after.workspaces.len() + 1 != before.workspaces.len() {
        return None;
    }
    let position = before
        .workspaces
        .iter()
        .zip(&after.workspaces)
        .position(|(old, new)| old.id != new.id)
        .unwrap_or(after.workspaces.len());
    before.workspaces.get(position).map(|workspace| (workspace.public_id.clone(), position))
}
