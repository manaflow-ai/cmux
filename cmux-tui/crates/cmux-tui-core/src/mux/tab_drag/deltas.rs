//! Incremental delta construction and emission for `move-tab-to-split` / `move-tab-to-column`
//! so delta-subscribed clients apply structural tab drags without a `list-workspaces` resync.

use super::super::Mux;
use super::super::State;
use super::super::events::{MuxEvent, TreeDelta, TreeDeltaKind};
use super::super::tree_edit::close_pane_delta;
use super::{TabDragOutcome, screen_location};
use crate::{PaneId, ScreenId, SurfaceId, WorkspaceId};
use std::sync::Arc;

pub(super) struct DragSourceContext {
    pub(super) pane: Option<PaneId>,
    pub(super) location: Option<(WorkspaceId, ScreenId)>,
    pub(super) moved_between_workspaces: bool,
}

pub(super) struct IncrementalDragDeltas {
    pane_added: TreeDelta,
    source_closed: Option<TreeDelta>,
    extra_layout_screen: Option<ScreenId>,
    extra_selection_workspace: Option<WorkspaceId>,
}

pub(super) fn build_incremental_drag_deltas(
    mux: &Mux,
    state: &State,
    projected: &State,
    surface: SurfaceId,
    source: &DragSourceContext,
    outcome: &TabDragOutcome,
) -> Option<IncrementalDragDeltas> {
    let source_workspace_alive =
        source.location.is_none_or(|(ws, _)| projected.workspace_by_id(ws).is_some());
    if !source_workspace_alive {
        return None;
    }
    let (target_wi, target_si) = projected.screen_of(outcome.pane)?;
    let target_screen = &projected.workspaces[target_wi].screens[target_si];
    let pane_index = target_screen
        .root
        .pane_ids_vec()
        .iter()
        .position(|candidate| *candidate == outcome.pane)?;
    let after_decorations = mux.tab_tree_decorations_in_state(projected, &[surface]);
    let pane_entity = crate::tree_wire::tree_entity_json(
        projected,
        &after_decorations,
        TreeDeltaKind::PaneAdded,
        outcome.pane,
    )?;
    let source_pane_removed = source.pane.is_some_and(|pane| !projected.panes.contains_key(&pane));
    let mut src_same_screen_index = None;
    let source_closed = if source_pane_removed {
        let pane = source.pane?;
        let before_decorations = mux.tab_tree_decorations_in_state(state, &[surface]);
        let source_screen_survived = source
            .location
            .is_some_and(|(_, src_screen)| screen_location(projected, src_screen).is_some());
        if source_screen_survived {
            // Source screen is still alive in `projected` (e.g. single-pane pinned-dock-alone-v1
            // moving to a new column on the same screen): emit `PaneClosed`, NEVER `ScreenClosed`.
            let (src_wi, src_si) = state.screen_of(pane)?;
            let src_workspace = &state.workspaces[src_wi];
            let src_screen = &src_workspace.screens[src_si];
            let src_pane_index =
                src_screen.root.pane_ids_vec().iter().position(|candidate| *candidate == pane)?;
            if src_screen.id == outcome.screen {
                src_same_screen_index = Some(src_pane_index);
            }
            let closed_entity = crate::tree_wire::tree_entity_json(
                state,
                &before_decorations,
                TreeDeltaKind::PaneClosed,
                pane,
            )?;
            Some(TreeDelta {
                kind: TreeDeltaKind::PaneClosed,
                workspace: src_workspace.id,
                screen: Some(src_screen.id),
                pane: Some(pane),
                surface: None,
                index: Some(src_pane_index),
                entity: closed_entity,
                workspace_revision: None,
                transaction: None,
                mutation: None,
            })
        } else {
            Some(close_pane_delta(state, &before_decorations, pane)?)
        }
    } else {
        None
    };
    // `pane-added` is applied BEFORE `pane-closed`. When an emptying source pane on the same
    // screen sits at or before `pane_index` in `projected`, shift the insertion index by +1 so
    // removing `source_pane` leaves `outcome.pane` at `pane_index`.
    let pre_close_pane_index =
        if src_same_screen_index.is_some_and(|src_idx| src_idx <= pane_index) {
            pane_index + 1
        } else {
            pane_index
        };
    let pane_added = TreeDelta {
        kind: TreeDeltaKind::PaneAdded,
        workspace: outcome.workspace,
        screen: Some(outcome.screen),
        pane: Some(outcome.pane),
        surface: None,
        index: Some(pre_close_pane_index),
        entity: pane_entity,
        workspace_revision: None,
        transaction: None,
        mutation: None,
    };
    let source_screen_closed =
        source_closed.as_ref().is_some_and(|delta| delta.kind == TreeDeltaKind::ScreenClosed);
    let extra_layout_screen = source.location.and_then(|(_, src_screen)| {
        (source_pane_removed && !source_screen_closed && src_screen != outcome.screen)
            .then_some(src_screen)
    });
    let extra_selection_workspace = source.location.and_then(|(src_ws, _)| {
        (source.moved_between_workspaces && src_ws != outcome.workspace).then_some(src_ws)
    });
    Some(IncrementalDragDeltas {
        pane_added,
        source_closed,
        extra_layout_screen,
        extra_selection_workspace,
    })
}

pub(super) fn emit_incremental_drag_deltas(
    mux: &Arc<Mux>,
    surface: SurfaceId,
    outcome: &TabDragOutcome,
    transaction: Option<String>,
    incremental: Option<IncrementalDragDeltas>,
) {
    if let Some(deltas) = incremental {
        mux.emit(MuxEvent::TreeDelta(deltas.pane_added));
        if let Some(close_delta) = deltas.source_closed {
            mux.emit(MuxEvent::TreeDelta(close_delta));
        }
        mux.emit_layout_changed(outcome.screen, None);
        if let Some(extra_screen) = deltas.extra_layout_screen {
            mux.emit_layout_changed(extra_screen, None);
        }
        mux.emit(MuxEvent::TreeSelectionChanged(Some(outcome.workspace)));
        if let Some(extra_ws) = deltas.extra_selection_workspace {
            mux.emit(MuxEvent::TreeSelectionChanged(Some(extra_ws)));
        }
        // Emit `TabChanged(tx)` LAST so confirming `tx` on the client guarantees the new pane,
        // any emptied pane/screen removal, and updated layout are all already applied.
        mux.emit_tab_changed_for_transaction(surface, transaction.map(Arc::from));
    } else {
        mux.emit(MuxEvent::TreeChanged);
        mux.emit_layout_changed(outcome.screen, None);
        mux.emit_tab_changed_for_transaction(surface, transaction.map(Arc::from));
    }
}
