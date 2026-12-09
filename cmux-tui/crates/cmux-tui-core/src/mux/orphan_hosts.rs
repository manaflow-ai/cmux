//! A starting owner never ends a live terminal host it cannot place
//! (cx-0tgl LC). Ending one would end its shell, and with it whatever the
//! user ran there.
//!
//! A live, placed host whose registry row is gone (the registry was lost or
//! reset) is recovered: the owner creates one workspace for every such host
//! of this start and imports each as a terminal there, placed on adoption
//! like a Cloud snapshot's template terminal ([`recoverable`] says which). A host proven dead, or one whose
//! terminal the user closed (tombstoned) or that already exited, is cleaned
//! up as before. Not covered: a live host whose incarnation the registry no
//! longer names (a crash-window case); the registry forbids a live
//! incarnation change, so it still ends as `incarnation_mismatch`.

use super::*;

/// Launch spec of a live host recovered into a new workspace because its
/// registry row was gone.
fn recovered_terminal_launch_spec() -> Value {
    serde_json::json!({"recovered_terminal": true})
}

/// A terminal whose first adoption gives it a new placement: a Cloud
/// snapshot's template terminal or a recovered one.
pub(super) fn placed_on_adoption(terminal: &RegistryTerminal) -> bool {
    is_template_terminal(terminal) || terminal.launch_spec == recovered_terminal_launch_spec()
}

/// A host without a registry row that the owner recovers instead of ending:
/// it is proven live, it was placed (its record names a workspace; a
/// prelaunched host that was never activated has none and runs no shell),
/// it left no exit sidecar, and this is not a Cloud template start (whose
/// fresh registry claims its warm host first and ends the others).
#[cfg(any(unix, windows))]
pub(super) fn recoverable(
    options: &SurfaceOptions,
    record_path: &Path,
    record: &crate::terminal_host_runtime::TerminalHostRecord,
) -> bool {
    !options.adopt_template_terminal
        && !record.workspace_key.is_empty()
        && !record_path.with_extension("exit").exists()
        && terminal_host_record_liveness(record_path, record) == TerminalHostLiveness::Live
}

impl Mux {
    /// An adopted terminal is live now, and clients read a tab's liveness from the tree. Each
    /// tab that shows the terminal says so in its own `tab-changed`. A start adopts every host
    /// the last daemon left, one after another, and a `tree-changed` for each made a delta
    /// client read the whole tree again each time (1 to 7 more reads of 6.9 MB after each
    /// update of a session of 1,488 workspaces). A terminal no tab shows changes no tree field
    /// and sends no tree event; its `terminal-registry-changed` went out before this. An
    /// adoption that placed the terminal in a new screen (`placed_in_new_screen`), or a
    /// terminal without a public id, changed what no keyed delta carries: `tree-changed`.
    #[cfg(any(unix, windows))]
    pub(super) fn emit_adoption_live(
        &self,
        terminal_id: &str,
        public_id: Option<&TerminalPublicId>,
        placed_in_new_screen: bool,
    ) {
        match public_id {
            Some(public_id) if !placed_in_new_screen => {
                self.emit_terminal_tabs_changed(public_id);
                self.emit_recovered_workspaces_changed(terminal_id, public_id);
            }
            _ => self.emit(MuxEvent::TreeChanged),
        }
    }

    /// Each tab that shows the adopted terminal `public_id` takes the name it had before the
    /// restart, once (`restored_tab_names`).
    #[cfg(any(unix, windows))]
    pub(super) fn name_restored_tabs(&self, state: &State, public_id: &TerminalPublicId) {
        let mut names = self.restored_tab_names.lock().unwrap_or_else(PoisonError::into_inner);
        for placement in state.placements_of_content(&ContentPublicId::Terminal(public_id.clone()))
        {
            if let (Some(name), Some(surface)) =
                (names.remove(placement), state.surfaces.get(placement))
            {
                surface.set_name(Some(name));
            }
        }
    }

    /// After a recovered terminal re-attached with no `tree-changed`: `Workspace.recovered`
    /// reads the runtime of every tab of a workspace (`workspace-recovered-v1`), so each
    /// workspace that shows the terminal may be a recovery workspace again, which no tab
    /// delta says. Each sends its own entity. Nothing for a terminal that is not a
    /// recovered one (the common case).
    #[cfg(any(unix, windows))]
    fn emit_recovered_workspaces_changed(&self, terminal_id: &str, public_id: &TerminalPublicId) {
        if !self.presentation_snapshot().recovered_terminals.contains(terminal_id) {
            return;
        }
        let workspaces = self.with_state(|state| {
            let mut workspaces = Vec::new();
            for placement in
                state.placements_of_content(&ContentPublicId::Terminal(public_id.clone()))
            {
                let workspace = state
                    .pane_of(*placement)
                    .and_then(|pane| state.screen_of(pane))
                    .and_then(|(workspace, _)| state.workspaces.get(workspace))
                    .map(|workspace| workspace.id);
                if let Some(workspace) = workspace
                    && !workspaces.contains(&workspace)
                {
                    workspaces.push(workspace);
                }
            }
            workspaces
        });
        for workspace in workspaces {
            self.emit(MuxEvent::WorkspacePresentationChanged(workspace));
        }
    }

    /// Import the live host `record`, which no registry row names, as a
    /// terminal of the recovery workspace (`workspace`, created on first
    /// use). The ordinary adoption handshake follows.
    #[cfg(any(unix, windows))]
    pub(super) fn recover_orphan_terminal(
        &self,
        record: &crate::terminal_host_runtime::TerminalHostRecord,
        workspace: &mut Option<String>,
    ) -> anyhow::Result<RegistryTerminal> {
        let key = match workspace {
            Some(key) => key.clone(),
            None => {
                let name = crate::terminal_respawn_text::text().recovered_workspace.to_string();
                let key = self.create_empty_workspace(Some(name), None, None)?.key;
                workspace.insert(key).clone()
            }
        };
        let recovered = RegistryTerminal {
            terminal_id: record.terminal_id.clone(),
            workspace_key: key,
            incarnation: None,
            lifecycle: TerminalLifecycle::Launching,
            launch_spec: recovered_terminal_launch_spec(),
            exit: None,
            on_exit: TerminalOnExit::Close,
        };
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let revision = commit_terminal_transition(
            &mut registry,
            "terminal-recovered",
            "recover-orphan-terminal",
            &recovered,
        )?;
        self.emit_terminal_registry_changed(&registry, revision);
        // The presentation snapshot lists recovered terminals (`workspace-recovered-v1`), so the
        // recovery workspace is marked from the first tree read on. The terminal is recovered
        // either way; a failed reload only delays the mark to the next reload.
        if let Err(error) = self.reload_presentation(&registry) {
            eprintln!(
                "cmux-tui: presentation reload after recovering {}: {error:#}",
                recovered.terminal_id
            );
        }
        drop(registry);
        eprintln!(
            "cmux-tui: terminal {} had a live host but no registry row; recovered it into \
             workspace {}",
            recovered.terminal_id, recovered.workspace_key
        );
        Ok(recovered)
    }
}
