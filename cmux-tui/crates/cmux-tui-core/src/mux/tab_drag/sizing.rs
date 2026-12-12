//! Atomic split-sizing wrappers for tab drag operations (`split-sizing-policy-v1`).

use std::sync::Arc;

use anyhow::Context;
use cmux_layout_reducer::{LayoutOpKind, NewTab, TabContent};

use super::{
    ColumnMove, SplitRespawn, TabDragDestination, TabDragOutcome, validate_split_ratio,
    validated_column_width,
};
use crate::mux::{Mux, layout_invariants};
use crate::resource::PanePublicId;
use crate::{Actor, PaneId, SplitId, SplitSizingPolicy, SurfaceId, TabDropEdge};

impl Mux {
    /// Move a tab into a new split beside `pane`: one atomic, undoable (on
    /// the same screen) command for a drop on a pane edge. `keep_focus`
    /// leaves the focused pane focused (`tab-split-keep-focus-v1`).
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        keep_focus: bool,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        self.move_tab_to_split_with_sizing_as(
            actor,
            surface,
            pane,
            edge,
            ratio,
            None,
            keep_focus,
            transaction,
        )
    }

    /// [`Self::move_tab_to_split_as`] around the whole split `around` whose
    /// edge leaf beside the new pane is `pane` (a closed pane reopened beside
    /// the sibling split it left); off `pane` alone when `around` is None or
    /// no longer such a split.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn move_tab_to_split_around_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        around: Option<SplitId>,
        reopen_chain: Option<crate::state::closed_pane_chain::ReopenChainPlan>,
    ) -> anyhow::Result<TabDragOutcome> {
        validate_split_ratio(ratio)?;
        self.commit_tab_drag_keyed(
            actor,
            surface,
            TabDragDestination::Split {
                pane,
                edge,
                ratio,
                keep_focus: false,
                around,
                sizing: None,
            },
            None,
            None,
            None,
            reopen_chain,
        )
    }

    /// `move-tab-to-split` with `respawn`: split the tab's own pane, which
    /// holds only that tab, and leave a fresh tab of the given kind in it.
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_respawning_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        respawn: SplitRespawn,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        self.move_tab_to_split_respawning_with_sizing_as(
            actor,
            surface,
            pane,
            edge,
            ratio,
            None,
            respawn,
            transaction,
        )
    }

    /// `move-tab-to-column` with `respawn` (`tab-column-respawn-v1`).
    pub fn move_tab_to_column_respawning_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        destination: ColumnMove,
        respawn: SplitRespawn,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        self.move_tab_to_column_respawning_keyed_as(
            actor,
            surface,
            destination,
            respawn,
            None,
            transaction,
        )
    }

    /// [`Self::move_tab_to_column_respawning_as`] with caller-minted `pane_id`.
    pub fn move_tab_to_column_respawning_keyed_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        destination: ColumnMove,
        respawn: SplitRespawn,
        pane_id: Option<PanePublicId>,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        let ColumnMove { pane, after_column, width, dock } = destination;
        let width = validated_column_width(width)?;
        let source = self.with_state(|state| state.pane_of(surface));
        let source = source.context("tab has no pane")?;
        self.with_state(|state| {
            anyhow::ensure!(
                state.panes.get(&source).is_some_and(|candidate| candidate.tabs == [surface]),
                "bad request: respawn applies only to a pane's only tab"
            );
            Ok(())
        })?;
        let destination =
            TabDragDestination::Column { pane, after_column, width, dock, keep_focus: false };
        self.commit_tab_drag_respawning(
            actor,
            surface,
            source,
            destination,
            respawn,
            pane_id,
            transaction,
        )
    }

    /// [`Self::move_tab_to_split_as`] with an optional atomic [`SplitSizingPolicy`].
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_with_sizing_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        sizing: Option<SplitSizingPolicy>,
        keep_focus: bool,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        self.move_tab_to_split_keyed_as(
            actor,
            surface,
            pane,
            edge,
            ratio,
            sizing,
            keep_focus,
            None,
            transaction,
        )
    }

    /// [`Self::move_tab_to_split_with_sizing_as`] whose new pane takes the caller-minted public
    /// id `pane_id` (`tab-split-client-pane-v1`), refused with `pane_id_exists` when a live or
    /// deleted resource has it.
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_keyed_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        sizing: Option<SplitSizingPolicy>,
        keep_focus: bool,
        pane_id: Option<PanePublicId>,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        validate_split_ratio(ratio)?;
        self.commit_tab_drag_keyed(
            actor,
            surface,
            TabDragDestination::Split { pane, edge, ratio, keep_focus, around: None, sizing },
            transaction,
            None,
            pane_id,
            None,
        )
    }

    /// [`Self::move_tab_to_split_respawning_as`] with an optional atomic [`SplitSizingPolicy`].
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_respawning_with_sizing_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        sizing: Option<SplitSizingPolicy>,
        respawn: SplitRespawn,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        self.move_tab_to_split_respawning_keyed_as(
            actor,
            surface,
            pane,
            edge,
            ratio,
            sizing,
            respawn,
            None,
            transaction,
        )
    }

    /// [`Self::move_tab_to_split_respawning_with_sizing_as`] with caller-minted `pane_id`
    /// (`tab-split-client-pane-v1`).
    #[allow(clippy::too_many_arguments)]
    pub fn move_tab_to_split_respawning_keyed_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pane: PaneId,
        edge: TabDropEdge,
        ratio: Option<f32>,
        sizing: Option<SplitSizingPolicy>,
        respawn: SplitRespawn,
        pane_id: Option<PanePublicId>,
        transaction: Option<String>,
    ) -> anyhow::Result<TabDragOutcome> {
        validate_split_ratio(ratio)?;
        // Ids the model has never used stand in for the pane and tab the
        // live commits create.
        let kind = LayoutOpKind::MoveTabToSplit {
            tab: surface,
            pane,
            edge: edge.into(),
            new_pane: u64::MAX,
            respawn: Some(NewTab {
                tab: u64::MAX - 1,
                content: TabContent { runtime: u64::MAX, terminal: None, dead: false },
            }),
        };
        let model = {
            let state = self.state.lock().unwrap();
            anyhow::ensure!(
                state.panes.get(&pane).is_some_and(|candidate| candidate.tabs == [surface]),
                "bad request: respawn applies only to a split of the pane's only tab"
            );
            layout_invariants::project_for(&state, &kind)
        };
        layout_invariants::model_result("tab.drag", &model, &kind)?;
        let destination = TabDragDestination::Split {
            pane,
            edge,
            ratio,
            keep_focus: false,
            around: None,
            sizing,
        };
        self.commit_tab_drag_respawning(
            actor,
            surface,
            pane,
            destination,
            respawn,
            pane_id,
            transaction,
        )
    }
}
