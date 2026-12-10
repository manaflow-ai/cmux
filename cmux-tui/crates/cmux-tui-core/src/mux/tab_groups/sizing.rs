//! Tab group close operations with optional atomic [`crate::CloseSizingPolicy`].

use std::sync::Arc;

use anyhow::Context;
use serde_json::{Map, Value};

use super::super::tab_drag::{TabDragDestination, TabDragIds, apply_tab_drag};
use super::super::tab_strip::{StripRequest, StripResult};
use super::super::{
    Mux, ResourcePatchCommit, State, SurfaceKind, fence_layout_undo_for_tab_membership,
    remove_surface,
};
use super::{group_members, move_members_into, tab_public_id};
use crate::{Actor, CloseSizingPolicy, PaneId, SplitSizingPolicy, SurfaceId, TabDropEdge};

/// Moves all `members` of a tab group into a new split beside `pane` and, when
/// `sizing` is `Even` without an explicit `ratio`, re-equalizes both a
/// collapsed emptied source pane (including multi-tab groups) and the target
/// split chain atomically in the same state commit.
#[allow(clippy::too_many_arguments)]
pub(super) fn apply_tab_group_split_move(
    mux: &Mux,
    state: &mut State,
    members: &[SurfaceId],
    pane: PaneId,
    edge: TabDropEdge,
    ratio: Option<f32>,
    sizing: Option<SplitSizingPolicy>,
    ids: &TabDragIds,
) -> anyhow::Result<PaneId> {
    let first = *members.first().context("empty tab group")?;
    let source_emptied = state.pane_of(first).and_then(|source_pane| {
        let pane_tabs = &state.panes.get(&source_pane)?.tabs;
        let empties = !pane_tabs.is_empty() && pane_tabs.iter().all(|tab| members.contains(tab));
        empties.then_some(source_pane)
    });
    let before_source_screen = source_emptied
        .and_then(|source_pane| state.screen_of(source_pane))
        .and_then(|(wi, si)| state.workspaces.get(wi)?.screens.get(si))
        .cloned();
    let target_screen = state
        .screen_of(pane)
        .and_then(|(wi, si)| state.workspaces.get(wi)?.screens.get(si))
        .map(|screen| screen.id);
    apply_tab_drag(
        mux,
        state,
        first,
        TabDragDestination::Split { pane, edge, ratio, keep_focus: false, around: None, sizing },
        ids,
        false,
        None,
    )?;
    move_members_into(mux, state, members, ids.pane, 0)?;
    if ratio.is_none()
        && sizing == Some(SplitSizingPolicy::Even)
        && let Some(target_screen) = target_screen
    {
        crate::state::layout_sizing::re_equalize_after_tab_drag_collapse(
            state,
            before_source_screen.as_ref(),
            target_screen,
            ids.pane,
            edge.split().0,
        );
    }
    Ok(ids.pane)
}

impl Mux {
    /// Close a group: close every member placement in one commit. Terminal
    /// processes keep running (closing a view never ends a terminal);
    /// browsers close with their only tab. A linked saved group remains.
    pub fn close_tab_group_as(
        self: &Arc<Self>,
        actor: &Actor,
        group: &str,
    ) -> anyhow::Result<Vec<SurfaceId>> {
        self.close_tab_group_with_sizing_as(actor, group, None)
    }

    pub fn close_tab_group_with_sizing_as(
        self: &Arc<Self>,
        actor: &Actor,
        group: &str,
        close_sizing: Option<CloseSizingPolicy>,
    ) -> anyhow::Result<Vec<SurfaceId>> {
        let (closed, _) = self.tab_group_close_with_sizing(
            StripRequest::local(actor, "tab.group.close"),
            group,
            close_sizing,
        )?;
        closed.context("tab group close committed no result")
    }

    pub(crate) fn tab_group_close_from_fields(
        self: &Arc<Self>,
        request: StripRequest,
        fields: &Map<String, Value>,
    ) -> anyhow::Result<(Option<Vec<SurfaceId>>, ResourcePatchCommit)> {
        let group = fields.get("tab_group").and_then(Value::as_str).unwrap_or_default();
        self.tab_group_close_with_sizing(
            request,
            group,
            CloseSizingPolicy::from_fields(Some(fields)),
        )
    }

    pub(crate) fn tab_group_close_with_sizing(
        self: &Arc<Self>,
        request: StripRequest,
        group: &str,
        close_sizing: Option<CloseSizingPolicy>,
    ) -> anyhow::Result<(Option<Vec<SurfaceId>>, ResourcePatchCommit)> {
        let group_id = group.to_string();
        let actor = request.mutation.actor.clone();
        let mut removed_surfaces = Vec::new();
        let (closed, commit) =
            self.commit_tab_strip_change(request, None, |mux, state, edit| {
                let members = group_members(state, &edit.groups, &group_id);
                if members.is_empty() {
                    return Err(crate::state::commit::state_not_found("tab_group", &group_id));
                }
                let surfaces = members
                    .iter()
                    .filter_map(|surface| state.surfaces.get(surface).cloned())
                    .collect::<Vec<_>>();
                mux.ensure_live_chat_tabs_not_closed_by(&actor, &surfaces)?;
                let tabs = members
                    .iter()
                    .map(|s| tab_public_id(state, *s))
                    .collect::<anyhow::Result<Vec<_>>>()?;
                let panes = members.iter().filter_map(|s| state.pane_of(*s)).collect::<Vec<_>>();
                let before_screens = crate::state::layout_sizing::capture_screens_for_panes(
                    state,
                    &panes,
                    close_sizing,
                );
                fence_layout_undo_for_tab_membership(state, &panes);
                for surface in &members {
                    if let (Some(runtime), _) = remove_surface(mux, state, *surface) {
                        removed_surfaces.push(runtime);
                    }
                }
                crate::state::layout_sizing::apply_close_sizing_for_screens(
                    state,
                    &before_screens,
                    close_sizing,
                );
                edit.groups.groups.remove(&group_id);
                edit.groups.members.retain(|_, member| member != &group_id);
                edit.result = StripResult::Release { group: group_id.clone(), tabs };
                Ok(members)
            })?;
        for runtime in removed_surfaces {
            self.purge_surface_side_tables(runtime.id);
            if runtime.kind() == SurfaceKind::Browser {
                runtime.kill();
            }
        }
        Ok((closed, commit))
    }
}
