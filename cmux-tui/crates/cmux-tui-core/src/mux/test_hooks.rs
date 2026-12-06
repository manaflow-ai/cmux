//! Test-only hooks and seeding: resize/rollback/move interception points, mutation metrics, and seeded launching or running terminals.

use super::*;

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    static COMMITTED_BEFORE_ROUTE_PUBLISH_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        std::cell::RefCell::new(None);
}

/// Test hook: `hook` runs once on this thread, in the next terminal respawn
/// (`install_respawned_runtime`) or terminal adoption
/// (`finish_terminal_adoption`) this thread makes, after its COMMIT and
/// before the drop of the state guard that publishes its routes.
#[cfg(any(test, feature = "test-support"))]
#[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
pub(super) fn set_committed_before_route_publish_hook(hook: impl FnOnce() + 'static) {
    COMMITTED_BEFORE_ROUTE_PUBLISH_HOOK.with(|slot| *slot.borrow_mut() = Some(Box::new(hook)));
}

/// Where a mutator has committed a change of a route table and still holds
/// the state guard that publishes it. Nothing outside tests.
#[cfg(any(test, feature = "test-support"))]
#[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
pub(super) fn run_committed_before_route_publish_hook() {
    let hook = COMMITTED_BEFORE_ROUTE_PUBLISH_HOOK.with(|slot| slot.borrow_mut().take());
    if let Some(hook) = hook {
        hook();
    }
}

#[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
impl Mux {
    #[cfg(any(test, feature = "test-support"))]
    pub(super) fn set_client_resize_before_apply(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        *self.client_resize_before_apply.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_client_rollback_before_wait(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.client_rollback_before_wait.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub(super) fn set_terminal_move_before_projection(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.terminal_move_before_projection.lock().unwrap() = hook;
    }

    /// Runs in `emit_tab_changed` after the tree decorations are read (their
    /// git lookups are the slow part), before the delta is built.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_tab_changed_after_decorations(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.tab_changed_after_decorations.lock().unwrap_or_else(|e| e.into_inner()) = hook;
    }

    /// The next `count` hosted readers' frame demultiplexers fail to start,
    /// as a failed socket clone or thread spawn does.
    #[cfg(any(test, feature = "test-support"))]
    pub fn fail_host_frames_spawns_for_test(&self, count: u64) {
        self.host_frames_spawn_failures.store(count, Ordering::Release);
    }

    /// Whether this frame demultiplexer start fails
    /// ([`Self::fail_host_frames_spawns_for_test`]).
    #[cfg(any(test, feature = "test-support"))]
    pub fn take_host_frames_spawn_failure_for_test(&self) -> bool {
        self.host_frames_spawn_failures
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |left| left.checked_sub(1))
            .is_ok()
    }

    #[cfg(any(test, feature = "test-support"))]
    pub(super) fn last_resource_mutation_metrics(&self) -> ResourceMutationMetrics {
        self.resource_mutation_metrics
            .lock()
            .unwrap()
            .expect("resource mutation did not record metrics")
    }

    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn seed_launching_terminal_for_test(
        &self,
        terminal_id: &str,
        workspace_key: &str,
    ) -> anyhow::Result<()> {
        let mut registry = self.workspace_registry.lock().unwrap();
        commit_terminal_transition(
            &mut registry,
            "terminal-reserved",
            "seed-launching-terminal",
            &RegistryTerminal {
                terminal_id: terminal_id.to_string(),
                workspace_key: workspace_key.to_string(),
                incarnation: None,
                lifecycle: TerminalLifecycle::Launching,
                launch_spec: serde_json::json!({}),
                exit: None,
                on_exit: TerminalOnExit::Close,
            },
        )?;
        Ok(())
    }

    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn seed_running_terminal_for_test(
        self: &Arc<Self>,
        terminal_id: &str,
        incarnation: &str,
        workspace_key: &str,
    ) -> anyhow::Result<SurfaceId> {
        self.seed_running_terminal_with_on_exit_for_test(
            terminal_id,
            incarnation,
            workspace_key,
            TerminalOnExit::Close,
        )
    }

    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn seed_running_terminal_with_on_exit_for_test(
        self: &Arc<Self>,
        terminal_id: &str,
        incarnation: &str,
        workspace_key: &str,
        on_exit: TerminalOnExit,
    ) -> anyhow::Result<SurfaceId> {
        let surface =
            self.place_running_terminal_for_test(terminal_id, incarnation, workspace_key, on_exit)?;
        self.commit_ordinary_full_resource_projection(
            &Actor::Daemon,
            "test.terminal.seed",
            serde_json::json!({}),
        )?;
        Ok(surface)
    }

    /// [`Self::seed_running_terminal_for_test`] for many terminals
    /// (`(terminal_id, incarnation, workspace_key)`) with one projection at
    /// the end, so a test can make a session of hundreds of terminals.
    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn seed_running_terminals_for_test(
        self: &Arc<Self>,
        terminals: &[(String, String, String)],
    ) -> anyhow::Result<Vec<SurfaceId>> {
        let mut surfaces = Vec::with_capacity(terminals.len());
        for (terminal_id, incarnation, workspace_key) in terminals {
            surfaces.push(self.place_running_terminal_for_test(
                terminal_id,
                incarnation,
                workspace_key,
                TerminalOnExit::Close,
            )?);
        }
        self.commit_ordinary_full_resource_projection(
            &Actor::Daemon,
            "test.terminal.seed",
            serde_json::json!({}),
        )?;
        Ok(surfaces)
    }

    /// The durable receipt, the placeholder runtime and the placement of one
    /// seeded terminal; the caller commits the projection.
    #[cfg(all(any(test, feature = "test-support"), unix))]
    fn place_running_terminal_for_test(
        self: &Arc<Self>,
        terminal_id: &str,
        incarnation: &str,
        workspace_key: &str,
        on_exit: TerminalOnExit,
    ) -> anyhow::Result<SurfaceId> {
        let mut registry = self.workspace_registry.lock().unwrap();
        commit_terminal_transition(
            &mut registry,
            "terminal-reserved",
            "seed-terminal-reservation",
            &RegistryTerminal {
                terminal_id: terminal_id.to_string(),
                workspace_key: workspace_key.to_string(),
                incarnation: None,
                lifecycle: TerminalLifecycle::Launching,
                launch_spec: serde_json::json!({}),
                exit: None,
                on_exit,
            },
        )?;
        commit_terminal_lifecycle(
            &mut registry,
            "terminal-ready",
            "seed-running-terminal",
            terminal_id,
            TerminalLifecycle::Running,
            Some(incarnation),
            None,
        )?;
        let surface = Surface::exited_terminal_placeholder(
            self.next_id(),
            self.surface_options.lock().unwrap().clone(),
            Arc::downgrade(self),
            TerminalHostIdentity {
                terminal_id: terminal_id.to_string(),
                incarnation: incarnation.to_string(),
            },
        )?;
        let mut state = self.state.lock().unwrap();
        insert_surface_checked(&mut state, surface.clone())?;
        let (placement, changed) =
            self.project_terminal_to_workspace_in_state(&mut state, terminal_id, workspace_key)?;
        anyhow::ensure!(changed, "seeded terminal did not change topology");
        anyhow::ensure!(
            placement.is_some_and(|placement| placement.surface == surface.id),
            "seeded terminal projection returned the wrong surface"
        );
        drop(state);
        drop(registry);
        Ok(surface.id)
    }

    /// Makes `surface`, a live hosted runtime a test built for seeded terminal
    /// `terminal` (`seed_running_terminal_for_test`, same host identity), the
    /// terminal's catalog runtime in place of its placeholder, and a session
    /// surface, so its publications and host-link callbacks find it. A fresh
    /// surface id: one the mux has not handed out.
    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn install_live_terminal_runtime_for_test(
        &self,
        terminal: &TerminalPublicId,
        surface: Arc<Surface>,
    ) -> anyhow::Result<()> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.remove_catalog_terminal(terminal);
        state.insert_catalog_terminal(terminal, &surface)?;
        insert_surface_checked(&mut state, surface)
    }

    /// A surface id the mux has not handed out.
    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn next_surface_id_for_test(&self) -> SurfaceId {
        self.next_id()
    }

    /// Commits host terminal `terminal_id` to `lifecycle` with `incarnation`,
    /// as adoption does (Adopting, then Running once its runtime is live).
    #[cfg(all(any(test, feature = "test-support"), unix))]
    pub fn commit_terminal_lifecycle_for_test(
        &self,
        terminal_id: &str,
        lifecycle: TerminalLifecycle,
        incarnation: &str,
    ) -> anyhow::Result<()> {
        let event_kind = match lifecycle {
            TerminalLifecycle::Adopting => "terminal-adopting",
            _ => "terminal-ready",
        };
        self.transition_terminal_lifecycle(
            event_kind,
            "test-terminal-lifecycle",
            terminal_id,
            lifecycle,
            Some(incarnation),
        )
        .map(drop)
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_terminal_close_failure_for_test(&self, enabled: bool) -> anyhow::Result<()> {
        self.workspace_registry.lock().unwrap().set_terminal_close_failure(enabled)
    }
}
