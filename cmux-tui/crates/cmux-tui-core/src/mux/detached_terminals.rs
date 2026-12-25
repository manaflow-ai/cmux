//! Detached terminals (`detached-terminals-v1`): kept terminals with no
//! workspace, pane, screen or tab. The cmux-next app shows one as a
//! remote-terminal tab in another session's layout.

use std::sync::PoisonError;

use super::*;
use crate::workspace_registry::DETACHED_TERMINAL_WORKSPACE_KEY;
use cmux_json::JsonSet as _;

/// Whether a durable `workspace_key` is a detached terminal's sentinel.
pub(super) fn is_detached_key(workspace_key: &str) -> bool {
    workspace_key == DETACHED_TERMINAL_WORKSPACE_KEY
}

/// Whether a terminal host record's `workspace_key` can name a workspace.
#[cfg(any(unix, windows))]
pub(super) fn names_a_workspace(workspace_key: &str) -> bool {
    !workspace_key.is_empty() && !is_detached_key(workspace_key)
}

/// A detached terminal whose daemon died before its resource row committed
/// has no restored binding. It never had a tab, so it is adopted as a
/// catalog-only runtime under a new public id, which the next resource
/// projection persists, instead of being given a placement in a workspace its
/// sentinel key cannot name.
#[cfg(any(unix, windows))]
pub(super) fn detached_adoption_binding(
    registry: &WorkspaceRegistry,
    terminal_id: &str,
) -> anyhow::Result<Option<RestoredTerminalBinding>> {
    let detached = registry
        .terminal_record(terminal_id)?
        .is_some_and(|terminal| is_detached_key(&terminal.workspace_key));
    if !detached {
        return Ok(None);
    }
    Ok(Some(RestoredTerminalBinding {
        public_id: TerminalPublicId::random()?,
        placements: Vec::new(),
    }))
}

/// What a detached terminal runs: the spawn part of `create-terminal`.
pub(crate) struct DetachedTerminalSpawn {
    pub(crate) argv: Option<Vec<String>>,
    pub(crate) cwd: Option<String>,
    pub(crate) name: Option<String>,
    pub(crate) size: Option<(u16, u16)>,
    pub(crate) env: Vec<(String, String)>,
}

impl Mux {
    /// Create a kept terminal with no workspace, pane, screen or tab. Its
    /// durable row names no workspace ([`DETACHED_TERMINAL_WORKSPACE_KEY`])
    /// and is kept from the commit that reserves it, its runtime enters only
    /// the terminal catalog, and the creation receipt replays like any
    /// other. The caller commits the resource projection, which gives it the
    /// resource-terminal row that a later attach or `terminal.project`
    /// selects by its public id.
    pub(crate) fn create_detached_terminal_with_mutation(
        self: &Arc<Self>,
        spawn: DetachedTerminalSpawn,
        requested_terminal_id: Option<&str>,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<TerminalPlacementResult> {
        let DetachedTerminalSpawn { argv, cwd, name, size, env } = spawn;
        let _creation_handoff =
            self.resource_creation_handoff.write().unwrap_or_else(PoisonError::into_inner);
        let _creation_execution =
            self.resource_creation_execution.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(terminal_id) = requested_terminal_id {
            validate_terminal_hex(terminal_id, "invalid_terminal_id")?;
        }
        let mut fingerprint = terminal_create_fingerprint(
            DETACHED_TERMINAL_WORKSPACE_KEY,
            requested_terminal_id,
            argv.as_deref(),
            cwd.as_deref(),
            name.as_deref(),
            size,
            None,
        )?;
        // Marks a detached receipt explicitly, beyond its sentinel key.
        fingerprint.set("detached", Value::Bool(true));
        let replay = {
            self.workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .replay_terminal(mutation, &fingerprint)?
        };
        if let Some(replay) = replay {
            let terminal_id = replay.result["terminal_id"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("stored terminal create result is missing id"))?;
            return self.detached_terminal_result(terminal_id, true);
        }
        let terminal_id = match requested_terminal_id {
            Some(value) => TerminalId::from_hex(value).context("invalid_terminal_id")?,
            None => TerminalId::random()?,
        };
        let reservation = TerminalReservationRequest {
            terminal_id,
            mutation: mutation.clone(),
            fingerprint,
            expected_generation: expected_generation.map(str::to_string),
            expected_revision,
            on_exit: TerminalOnExit::default(),
            tab_id: None,
            env,
        };
        let surface = self.spawn_surface_with(
            cwd,
            argv,
            size,
            Some(DETACHED_TERMINAL_WORKSPACE_KEY),
            Some(reservation),
        )?;
        if let Some(name) = name {
            surface.set_name(Some(name));
        }
        let identity = self
            .resource_terminal_host_identity(&surface)
            .ok_or_else(|| anyhow::anyhow!("created terminal has no host identity"))?;
        self.detached_terminal_result(&identity.terminal_id, false)
    }

    /// End a detached terminal whose creation failed before its resource
    /// projection committed. Nothing else would end it (it is kept and has no
    /// tab), and the caller was told the creation failed. It has no resource
    /// row yet, so its exit commits to the terminal registry alone.
    pub(crate) fn end_unpublished_detached_terminal(
        &self,
        terminal_id: &str,
        incarnation: Option<&str>,
    ) -> anyhow::Result<()> {
        self.persist_terminal_exit(
            terminal_id,
            incarnation,
            &TerminalEnd::launch_failed("detached-create-failed"),
        )?;
        let runtime = {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            let public_id = self
                .catalog_terminal_by_host(&state, terminal_id)?
                .and_then(|runtime| runtime.terminal_public_id().cloned());
            public_id.and_then(|public_id| {
                remove_terminal_content_from_state(self, &mut state, &public_id).0
            })
        };
        if let Some(runtime) = runtime {
            runtime.kill();
        }
        Ok(())
    }

    fn detached_terminal_result(
        &self,
        terminal_id: &str,
        replayed: bool,
    ) -> anyhow::Result<TerminalPlacementResult> {
        let resolved = self
            .resolve_terminal(terminal_id)?
            .context("created terminal result has no durable terminal row")?;
        // No placement: the created surface is the catalog runtime, which the
        // caller activates and reaps like a placed terminal's surface.
        let runtime = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            self.catalog_terminal_by_host(&state, &resolved.terminal.terminal_id)?
                .map(|runtime| runtime.id)
        };
        Ok(TerminalPlacementResult {
            placement: None,
            terminal_id: resolved.terminal.terminal_id,
            terminal_incarnation: resolved.terminal.incarnation,
            terminal_revision: resolved.terminal_revision,
            replayed,
            created_path: None,
            created_surface: runtime,
        })
    }

    /// Publish a newly spawned terminal: an ordinary one as a surface that
    /// its creator then places in a pane; a detached one only in the terminal
    /// catalog, like a kept terminal whose last tab closed.
    pub(super) fn insert_created_terminal(
        &self,
        surface: Arc<Surface>,
        workspace_key: &str,
    ) -> anyhow::Result<()> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if !is_detached_key(workspace_key) {
            return insert_surface_checked(&mut state, surface);
        }
        anyhow::ensure!(surface.kind() == SurfaceKind::Pty, "terminal catalog requires a PTY");
        anyhow::ensure!(!state.surfaces.contains_key(&surface.id), "duplicate_surface_id");
        terminal_runtime_index::register_terminal_runtime_checked(&mut state, &surface)
    }

    /// Saves the public id of a detached terminal whose daemon died before the
    /// creating projection committed, while its lifecycle still says adopting:
    /// an app that reads it as running asks for that id at once, and took
    /// "none" for a terminal the machine does not have. Its runtime enters the
    /// catalog first, which the projection reads. Nothing to do for any other
    /// terminal. An error leaves the terminal adopting, for the next try.
    #[cfg(any(unix, windows))]
    pub(super) fn save_detached_terminal_id<'a>(
        &'a self,
        terminal_id: &str,
        incarnation: &str,
        surface: &Arc<Surface>,
    ) -> anyhow::Result<SavedDetachedTerminal<'a>> {
        let mut saved = SavedDetachedTerminal { mux: self, public_id: None };
        {
            let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            let unsaved = registry.terminal_record(terminal_id)?.is_some_and(|terminal| {
                is_detached_key(&terminal.workspace_key)
                    && terminal.lifecycle == TerminalLifecycle::Adopting
                    && terminal.incarnation.as_deref() == Some(incarnation)
            }) && registry.terminal_resource_id(terminal_id)?.is_none();
            if !unsaved {
                return Ok(saved);
            }
            let mut state =
                self.lock_state_pinned(&registry).unwrap_or_else(PoisonError::into_inner);
            insert_restored_terminal_runtime_checked(&mut state, surface.clone())?;
            saved.public_id = surface.terminal_public_id().cloned();
        }
        let detail = serde_json::json!({"terminal_id": terminal_id, "detached": true});
        self.commit_full_resource_projection_with_mutation(
            &WorkspaceMutation::daemon_local("cmux-tui-detached-adoption"),
            "raw.terminal.adopt_detached",
            &detail,
            detail.clone(),
        )
        .with_context(|| format!("save the public id of detached terminal {terminal_id}"))?;
        Ok(saved)
    }
}

/// A terminal [`Mux::save_detached_terminal_id`] put in the catalog before its
/// adoption committed. Dropped without [`Self::keep`] (the adoption failed), it
/// takes the runtime out again: the next try brings a new one under the same
/// saved id.
#[cfg(any(unix, windows))]
#[must_use = "dropping it takes the terminal out of the catalog"]
pub(super) struct SavedDetachedTerminal<'a> {
    mux: &'a Mux,
    public_id: Option<TerminalPublicId>,
}

#[cfg(any(unix, windows))]
impl SavedDetachedTerminal<'_> {
    /// The adoption committed: the terminal stays.
    pub(super) fn keep(mut self) {
        self.public_id = None;
    }
}

#[cfg(any(unix, windows))]
impl Drop for SavedDetachedTerminal<'_> {
    fn drop(&mut self) {
        if let Some(public_id) = self.public_id.take() {
            let mut state = self.mux.state.lock().unwrap_or_else(PoisonError::into_inner);
            let removed = remove_terminal_content_from_state(self.mux, &mut state, &public_id);
            drop(state);
            drop(removed);
        }
    }
}

#[cfg(all(test, unix))]
#[path = "detached_adoption_tests.rs"]
mod adoption_tests;
