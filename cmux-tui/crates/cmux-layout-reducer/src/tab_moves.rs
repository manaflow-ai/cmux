//! The tab moves the ops share: take a tab out of a pane (removing an
//! emptied pane, column and screen), place it, and move it between panes.

use crate::{
    LayoutEvent, LayoutIndex, LayoutState, PaneId, Reject, Screen, Slot, TabId, WorkspaceId,
};

impl LayoutState {
    /// Remove `tab` from `pane`, removing the pane (and an emptied column
    /// and screen) when it was the pane's last tab. Callers checked that
    /// `pane` exists; a missing one rejects the op (`apply` works on a copy).
    pub(crate) fn take_tab(
        &mut self,
        tab: TabId,
        pane: PaneId,
        events: &mut Vec<LayoutEvent>,
    ) -> Result<(), Reject> {
        let tabs = self.panes.get_mut(&pane).ok_or(Reject::UnknownPane(pane))?;
        tabs.retain(|candidate| *candidate != tab);
        if tabs.is_empty() {
            self.remove_pane(pane, events);
        }
        Ok(())
    }

    pub(crate) fn remove_pane(&mut self, pane: PaneId, events: &mut Vec<LayoutEvent>) {
        self.panes.remove(&pane);
        events.push(LayoutEvent::PaneRemoved { pane });
        let Some(slot) = self.slot(pane) else { return };
        let Some(workspace) = self.workspaces.get_mut(slot.workspace) else { return };
        let Some(screen) = workspace.screens.get_mut(slot.screen) else { return };
        let Some(column) = screen.columns.get_mut(slot.column) else { return };
        column.note_removed(slot.pane, events);
        column.panes.remove(slot.pane);
        if column.panes.is_empty() {
            let column = screen.columns.remove(slot.column);
            if screen.columns_active {
                events.push(LayoutEvent::ColumnRemoved { column: column.id });
            }
        }
        if screen.columns.is_empty() {
            let screen = workspace.screens.remove(slot.screen);
            events.push(LayoutEvent::ScreenRemoved { screen: screen.id });
        }
    }

    /// Put `tab` at insertion `index` of `pane`.
    pub(crate) fn place_tab(
        &mut self,
        tab: TabId,
        pane: PaneId,
        index: usize,
    ) -> Result<usize, Reject> {
        let tabs = self.panes.get_mut(&pane).ok_or(Reject::UnknownPane(pane))?;
        let index = index.min(tabs.len());
        tabs.insert(index, tab);
        Ok(index)
    }

    /// The `MoveTab` step, shared by the ops that end in an existing pane.
    pub(crate) fn move_tab(
        &mut self,
        tab: TabId,
        source: PaneId,
        target: PaneId,
        index: usize,
        events: &mut Vec<LayoutEvent>,
    ) -> Result<(), Reject> {
        if source == target {
            let tabs = self.panes.get_mut(&source).ok_or(Reject::UnknownPane(source))?;
            let old = tabs
                .iter()
                .position(|candidate| *candidate == tab)
                .ok_or(Reject::UnknownTab(tab))?;
            let new = if index > old { index.saturating_sub(1) } else { index }
                .min(tabs.len().saturating_sub(1));
            if new != old {
                let moved = tabs.remove(old);
                tabs.insert(new, moved);
                events.push(LayoutEvent::TabMoved { tab, from: source, to: target, index: new });
            }
            return Ok(());
        }
        self.take_tab(tab, source, events)?;
        let index = self.place_tab(tab, target, index)?;
        events.push(LayoutEvent::TabMoved { tab, from: source, to: target, index });
        Ok(())
    }

    /// Index every tab's pane and every placed pane's workspace, in one walk
    /// of the layout. [`apply_mut`] keeps the index for what it touches.
    pub fn reindex(&mut self) {
        let mut index = LayoutIndex { built: true, ..LayoutIndex::default() };
        for workspace in &self.workspaces {
            for pane in workspace.pane_ids() {
                index.pane_workspace.insert(pane, workspace.id);
                for tab in self.panes.get(&pane).into_iter().flatten() {
                    index.tab_pane.insert(*tab, pane);
                }
            }
        }
        self.index = index;
    }

    /// The pane that holds `tab`.
    pub fn pane_of(&self, tab: TabId) -> Option<PaneId> {
        if let Some(pane) = self.index.tab_pane.get(&tab)
            && self.panes.get(pane).is_some_and(|tabs| tabs.contains(&tab))
        {
            return Some(*pane);
        }
        self.panes.iter().find(|(_, tabs)| tabs.contains(&tab)).map(|(pane, _)| *pane)
    }

    /// The position of workspace `id` in the workspace list.
    pub(crate) fn workspace_position(&self, id: WorkspaceId) -> Option<usize> {
        self.workspaces.iter().position(|workspace| workspace.id == id)
    }

    /// The workspace whose layout places `pane`.
    pub(crate) fn workspace_of_pane(&self, pane: PaneId) -> Option<WorkspaceId> {
        let slot = self.slot(pane)?;
        self.workspaces.get(slot.workspace).map(|workspace| workspace.id)
    }

    pub(crate) fn slot(&self, pane: PaneId) -> Option<Slot> {
        if let Some(workspace) = self.index.pane_workspace.get(&pane)
            && let Some(wi) = self.workspace_position(*workspace)
            && let Some(slot) = self.slot_in(wi, pane)
        {
            return Some(slot);
        }
        (0..self.workspaces.len()).find_map(|wi| self.slot_in(wi, pane))
    }

    /// `pane`'s slot when workspace `wi` places it.
    pub(crate) fn slot_in(&self, wi: usize, pane: PaneId) -> Option<Slot> {
        for (si, screen) in self.workspaces.get(wi)?.screens.iter().enumerate() {
            for (ci, column) in screen.columns.iter().enumerate() {
                if let Some(pi) = column.panes.iter().position(|id| *id == pane) {
                    return Some(Slot { workspace: wi, screen: si, column: ci, pane: pi });
                }
            }
        }
        None
    }

    pub(crate) fn screen_mut(&mut self, slot: Slot) -> Option<&mut Screen> {
        self.workspaces.get_mut(slot.workspace)?.screens.get_mut(slot.screen)
    }

    /// Whether `id` names any pane, real column, screen, workspace or tab.
    /// The daemon allocates all of them from one counter.
    pub(crate) fn id_in_use(&self, id: u64) -> bool {
        self.panes.contains_key(&id)
            || self.tabs.contains_key(&id)
            || self.workspaces.iter().any(|workspace| {
                workspace.id == id
                    || workspace.screens.iter().any(|screen| {
                        screen.id == id
                            || (screen.columns_active
                                && screen.columns.iter().any(|column| column.id == id))
                            || screen.columns.iter().any(|c| c.rows.iter().any(|row| row.id == id))
                    })
            })
    }

    pub(crate) fn ensure_fresh(&self, ids: &[u64]) -> Result<(), Reject> {
        for (index, id) in ids.iter().enumerate() {
            if self.id_in_use(*id) || ids.get(..index).is_some_and(|before| before.contains(id)) {
                return Err(Reject::IdInUse(*id));
            }
        }
        Ok(())
    }

    pub(crate) fn require_pane(&self, pane: PaneId) -> Result<Slot, Reject> {
        if !self.panes.contains_key(&pane) {
            return Err(Reject::UnknownPane(pane));
        }
        self.slot(pane).ok_or(Reject::UnknownPane(pane))
    }

    pub(crate) fn insert_pane(&mut self, pane: PaneId) {
        self.panes.insert(pane, Vec::new());
    }
}
