//! The terminals that a plain close of a workspace leaves running with no view.
//!
//! A `close-workspace` that ends no terminal goes through the registry's workspace commit
//! (`tree_close.rs`, `workspace_registry/workspace_commit_intent.rs`). That commit runs no
//! projection: its record is built from the stored topology, and it stated a delete for the
//! terminal of each tab of the closed workspace. But such a close ends no terminal. Each one
//! stays in the terminal catalog, running and with no view, until it is shown again or the
//! reaper ends it, and every projection states it so. So the journal said that a running
//! terminal was gone, until the next full projection stated it again. A scoped commit states
//! only the terminals of its scope: the more changes take a scoped walk, the longer that lasted.
//!
//! The close hands the commit the public value of each such terminal, and the commit's record
//! states it in place of the delete (`WorkspaceCommitIntent::leaving_terminals`). No
//! projection, and no stored row of another workspace is read: one pass in memory over the
//! tabs of the live tree, and only when the closed workspace showed a terminal.

use super::*;

impl Mux {
    /// The public value, with no tab, of each terminal that a plain close of the workspace at
    /// `index` leaves running with no view, as a projection states it: a terminal that a tab of
    /// that workspace shows, that the terminal catalog holds, and that no tab of another
    /// workspace shows. `state` is the live state before the close.
    ///
    /// A terminal that another workspace still shows is not in the list: the record keeps what
    /// it stated for it.
    pub(in crate::mux) fn terminals_left_running_by_workspace_close_locked(
        &self,
        registry: &WorkspaceRegistry,
        state: &State,
        index: usize,
    ) -> anyhow::Result<Vec<Value>> {
        let Some(workspace) = state.workspaces.get(index) else { return Ok(Vec::new()) };
        let mut panes = Vec::new();
        for screen in &workspace.screens {
            screen.root.pane_ids(&mut panes);
        }
        let closing = panes
            .iter()
            .filter_map(|pane| state.panes.get(pane))
            .flat_map(|pane| pane.tabs.iter().copied())
            .collect::<Vec<_>>();
        let mut left = Vec::new();
        for slot in &closing {
            let Some(id) = state.surfaces.get(slot).and_then(|view| view.terminal_public_id())
            else {
                continue;
            };
            if state.terminal_catalog.get(id).is_some() && !left.contains(id) {
                left.push(id.clone());
            }
        }
        if left.is_empty() {
            return Ok(Vec::new());
        }
        let closing = closing.into_iter().collect::<HashSet<_>>();
        for slot in state.panes.values().flat_map(|pane| pane.tabs.iter()) {
            if closing.contains(slot) {
                continue;
            }
            if let Some(id) = state.surfaces.get(slot).and_then(|view| view.terminal_public_id()) {
                left.retain(|kept| kept != id);
            }
        }
        let mut values = Vec::with_capacity(left.len());
        for id in left {
            let Some(runtime) = state.terminal_catalog.get(&id) else { continue };
            // An app terminal with no durable record is published by its first view.
            if self.is_unregistered_app_terminal(runtime.id) {
                continue;
            }
            let Some(host) = self.resource_terminal_host_identity(runtime) else { continue };
            let Some(terminal) = registry.live_terminal_record(&host.terminal_id)? else {
                continue;
            };
            values.push(public_terminal_snapshot(&id, &terminal, Some(&**runtime), Vec::new())?);
        }
        Ok(values)
    }
}
