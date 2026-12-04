//! Resource effects: the machine service, effect prepare/commit/projection,
//! input receipt HMACs, and resource selector lookups for surfaces.

use super::*;

mod created_views;
mod effect_commit;

pub(crate) use created_views::CreatedViewCommit;

impl Mux {
    /// The registry's id and generation. Both are fixed when the registry
    /// opens, so this never waits on its lock: about twenty request paths
    /// (every mutation's reply, `list-workspaces`, `identify`) read them, and
    /// waited seconds behind durable commits for two constants.
    pub fn registry_identity(&self) -> (String, String) {
        self.registry_identity.clone()
    }

    pub fn install_resource_machine_service(
        &self,
        service: Arc<dyn crate::ResourceMachineService>,
    ) -> anyhow::Result<()> {
        self.resource_machine_service
            .set(service)
            .map_err(|_| anyhow::anyhow!("resource machine service is already installed"))
    }

    pub(crate) fn resource_machine_service(
        self: &Arc<Self>,
    ) -> Arc<dyn crate::ResourceMachineService> {
        self.resource_machine_service
            .get_or_init(|| {
                Arc::new(crate::resource_api::LocalResourceMachineService::new(Arc::downgrade(
                    self,
                )))
            })
            .clone()
    }

    #[track_caller]
    pub(crate) fn local_resource_context(
        &self,
    ) -> anyhow::Result<crate::resource_api::LocalResourceContext> {
        let registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let topology = registry.resource_topology_snapshot()?;
        Ok(crate::resource_api::LocalResourceContext {
            machine_id: registry.machine_id().clone(),
            session_id: registry.session_id().clone(),
            session_name: self.session.clone(),
            generation: topology.generation,
            revision: topology.revision,
            journal_head: registry.session_journal_head()?,
        })
    }

    #[track_caller]
    pub(crate) fn with_resource_projection<R>(
        &self,
        project: impl FnOnce(&WorkspaceRegistry, &State) -> anyhow::Result<R>,
    ) -> anyhow::Result<R> {
        let registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let state = self.lock_state_pinned(&registry).unwrap();
        project(&registry, &state)
    }

    #[track_caller]
    pub(crate) fn lookup_resource_effect(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
    ) -> anyhow::Result<Option<ResourceEffectPreparation>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .lookup_resource_effect(idempotency_key, operation, fingerprint)
    }

    pub(crate) fn resource_input_receipt_hmac(
        &self,
        idempotency_key: &str,
        operation: &str,
        canonical_fields: &[u8],
    ) -> [u8; 32] {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .resource_input_receipt_hmac(idempotency_key, operation, canonical_fields)
    }

    /// Commit an agent report and its resource projection under the sequence
    /// fence used to preserve hook ordering across retries and restarts.
    #[allow(clippy::too_many_arguments)]
    #[track_caller]
    pub(crate) fn prepare_resource_effect(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        intent: &Value,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
    ) -> anyhow::Result<ResourceEffectPreparation> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .prepare_resource_effect_for(
                mutation,
                operation,
                fingerprint,
                intent,
                expected_generation,
                expected_revision,
            )
    }

    /// One durable commit that records a new effect intent as `executing`
    /// (`WorkspaceRegistry::prepare_resource_effect_executing_for`).
    #[track_caller]
    pub(crate) fn prepare_resource_effect_executing(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        intent: &Value,
        expected_revision: Option<u64>,
    ) -> anyhow::Result<(ResourceEffectPreparation, bool)> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .prepare_resource_effect_executing_for(
                mutation,
                operation,
                fingerprint,
                intent,
                expected_revision,
            )
    }

    #[track_caller]
    pub(crate) fn mark_resource_effect_executing(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
    ) -> anyhow::Result<Value> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .mark_resource_effect_executing(idempotency_key, operation, fingerprint)
    }

    #[track_caller]
    pub(crate) fn commit_resource_effect(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
        outcome: &ResourceEffectOutcome,
        deltas: Option<&Value>,
    ) -> anyhow::Result<u64> {
        let mut registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let (intent, finish) = registry.prepare_effect_outcome_intent(
            idempotency_key,
            operation,
            fingerprint,
            outcome,
            deltas,
        )?;
        // The registry stays held across the writer receipt (see
        // effect_commit.rs); the connection and state are not held.
        let revision = self.commit_effect_intent(&mut registry, intent, finish)?.revision();
        if deltas.is_some() {
            self.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .resource_revision = revision;
            drop(registry);
            self.publish_resource_event();
        } else {
            drop(registry);
            self.publish_journal_event();
        }
        Ok(revision)
    }

    /// Capture a post-effect live projection and commit its topology, public
    /// deltas, and effect receipt under one registry hold. The registry
    /// keeps every other topology writer out between the captured tree and
    /// its durable revision. State and the connection pin are released
    /// before the journal writer receipt wait (lock order: registry ->
    /// connection -> state; the writer needs the connection), and state is
    /// locked again to install the committed revision. Readers in between see
    /// the pre-commit state and revision, as before publication.
    #[track_caller]
    pub(crate) fn commit_resource_effect_projection(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
        project: impl FnOnce(&WorkspaceRegistry, &mut State) -> anyhow::Result<ResourceEffectProjection>,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let mut registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = self.lock_state_pinned(&registry).unwrap();
        crate::debug_spans::mark("projection.locked");
        let mut projection = project(&registry, &mut state)?;
        crate::debug_spans::mark("projection.built");
        persist_public_topology_result(operation, &mut projection.result, &projection.changes)?;
        #[cfg(test)]
        crate::walk_counters::projection_prepared(
            projection.patch.changes.len(),
            projection.changes.as_array().map_or(0, Vec::len),
        );
        #[cfg(test)]
        if let Some(hook) = self.resource_projection_before_commit.lock().unwrap().clone() {
            hook();
        }
        let (intent, finish) = registry.prepare_effect_patch_intent(
            idempotency_key,
            operation,
            fingerprint,
            &projection.patch,
            &projection.result,
            &projection.changes,
            projection.restates_all,
        )?;
        let restated = std::mem::take(&mut projection.restated);
        drop(projection);
        drop(state);
        crate::debug_spans::mark("projection.intent_prepared");
        let commit =
            self.commit_effect_intent(&mut registry, intent, finish)?.into_patch_commit()?;
        if !commit.replayed {
            registry.mark_workspaces_whole(commit.revision, &restated);
        }
        crate::debug_spans::mark("projection.writer_committed");
        self.state.lock().unwrap_or_else(PoisonError::into_inner).resource_revision =
            commit.revision;
        drop(registry);
        self.publish_resource_event();
        self.publish_pending_terminal_directories();
        crate::debug_spans::mark("projection.published");
        Ok(commit)
    }

    #[track_caller]
    pub(crate) fn commit_full_resource_effect_projection(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
        result: Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        self.commit_resource_effect_projection(
            idempotency_key,
            operation,
            fingerprint,
            |registry, state| self.created_view_projection_locked(registry, state, result),
        )
    }

    /// Reconcile an already-committed local mutation into one public topology
    /// revision. This is reserved for legacy/internal paths whose durable
    /// side effect predates the resource coordinator.
    #[track_caller]
    pub(super) fn commit_ordinary_full_resource_projection(
        &self,
        actor: &Actor,
        operation: &'static str,
        result: Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let mutation = WorkspaceMutation::local("cmux-tui", actor.clone());
        let fingerprint = serde_json::json!({"operation":operation,"result":result});
        self.commit_full_resource_projection_with_mutation(
            &mutation,
            operation,
            &fingerprint,
            result,
        )
    }

    /// [`Self::commit_ordinary_full_resource_projection`] for a change that is confined to the
    /// workspace that shows a surface (`surface` finds it in the state, under the locks): a
    /// tab that a browser opened, a terminal that an adoption placed. Only that workspace is
    /// projected, so the commit does not grow with the session. A surface that no workspace
    /// shows takes the full projection.
    #[track_caller]
    pub(super) fn commit_ordinary_surface_projection(
        &self,
        actor: &Actor,
        operation: &'static str,
        surface: impl FnOnce(&State) -> Option<SurfaceId>,
        result: Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let mutation = WorkspaceMutation::local("cmux-tui", actor.clone());
        let fingerprint = serde_json::json!({"operation":operation,"result":result});
        self.commit_resource_mutation_plan(
            &mutation,
            operation,
            &fingerprint,
            None,
            None,
            |state, registry| {
                let workspace = surface(state)
                    .and_then(|surface| state.pane_of(surface))
                    .and_then(|pane| state.screen_of(pane))
                    .and_then(|(workspace, _)| state.workspaces.get(workspace))
                    .map(|workspace| workspace.public_id.clone());
                let projection = match workspace {
                    Some(workspace) => self.changed_workspaces_projection_locked(
                        registry,
                        state,
                        &[workspace],
                        result,
                    )?,
                    None => self.resource_effect_projection_locked(registry, state, result)?,
                };
                Ok(projection_plan(projection))
            },
        )
    }

    /// The commit of the views of the terminal `terminal_id` of a host, which an adoption
    /// placed: the scoped projection of each workspace that shows the terminal, in the order of
    /// the workspace list. One terminal can have a view in 2 or more workspaces
    /// (`terminal.project`), and a scope of the first view alone left the other workspaces to a
    /// later commit. The full projection when no workspace shows the terminal and above
    /// [`resource_content::CHANGED_WORKSPACES_MAX`] workspaces.
    #[track_caller]
    pub(super) fn commit_placed_terminal_projection(
        &self,
        operation: &'static str,
        terminal_id: &str,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let mutation = WorkspaceMutation::local("cmux-tui", Actor::Daemon);
        let result = serde_json::json!({});
        let fingerprint = serde_json::json!({"operation":operation,"result":result});
        self.commit_resource_mutation_plan(
            &mutation,
            operation,
            &fingerprint,
            None,
            None,
            |state, registry| {
                let shown = state
                    .surfaces
                    .values()
                    .filter(|surface| {
                        let host = surface.terminal_host_identity();
                        host.is_some_and(|identity| identity.terminal_id == terminal_id)
                    })
                    .filter_map(|surface| state.pane_of(surface.id))
                    .filter_map(|pane| state.screen_of(pane))
                    .map(|(workspace, _)| workspace)
                    .collect::<BTreeSet<usize>>();
                let workspaces = shown
                    .into_iter()
                    .filter_map(|index| state.workspaces.get(index))
                    .map(|workspace| workspace.public_id.clone())
                    .collect::<Vec<_>>();
                let scoped = !workspaces.is_empty()
                    && workspaces.len() <= resource_content::CHANGED_WORKSPACES_MAX;
                let projection = if scoped {
                    self.changed_workspaces_projection_locked(registry, state, &workspaces, result)?
                } else {
                    self.resource_effect_projection_locked(registry, state, result)?
                };
                Ok(projection_plan(projection))
            },
        )
    }

    #[track_caller]
    pub(crate) fn commit_full_resource_projection_with_mutation(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        result: Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        self.commit_resource_mutation_plan(
            mutation,
            operation,
            fingerprint,
            None,
            None,
            |state, registry| {
                let projection = self.resource_effect_projection_locked(registry, state, result)?;
                Ok(projection_plan(projection))
            },
        )
    }

    /// [`Self::commit_full_resource_projection_with_mutation`] for a terminal
    /// just created as `surface` in the workspace whose key is
    /// `workspace_key`: only the workspace
    /// the surface is in now (a concurrent move can bind it elsewhere) and
    /// the requested one are projected, as
    /// [`Self::created_view_projection_locked`] does for an effect commit, so
    /// the commit and its journal record do not grow with the session. When
    /// the surface is in no workspace, the projection is full. Each keyed
    /// `create-terminal` restated every live resource, about 1500 upserts and
    /// 650 KB on the session stream per create at 290 workspaces in the
    /// classic import.
    #[track_caller]
    pub(crate) fn commit_created_terminal_projection_with_mutation(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        workspace_key: &str,
        surface: Option<SurfaceId>,
        result: Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        self.commit_resource_mutation_plan(
            mutation,
            operation,
            fingerprint,
            None,
            None,
            |state, registry| {
                let placed = surface
                    .and_then(|surface| state.pane_of(surface))
                    .and_then(|pane| state.screen_of(pane))
                    .and_then(|(workspace, _)| state.workspaces.get(workspace))
                    .map(|workspace| workspace.public_id.clone());
                let scope = placed.map(|placed| {
                    let requested = state
                        .workspace_by_key(workspace_key)
                        .map(|workspace| workspace.public_id.clone())
                        .filter(|requested| *requested != placed);
                    std::iter::once(placed).chain(requested).collect::<Vec<_>>()
                });
                let projection = match scope {
                    Some(scope) => self.resource_effect_projection_scoped_locked(
                        registry, state, &scope, result,
                    )?,
                    None => self.resource_effect_projection_locked(registry, state, result)?,
                };
                Ok(projection_plan(projection))
            },
        )
    }

    /// Records why a resource effect's outcome is unknown. A
    /// `mutation.indeterminate` response carries no cause, so this log line is
    /// the only evidence of it. `cause` must not hold raw transport text that
    /// can name private sockets or credentials.
    pub(crate) fn report_resource_effect_indeterminate(
        &self,
        idempotency_key: &str,
        operation: &str,
        cause: &str,
    ) {
        self.report_internal_diagnostic(format!(
            "resource effect {operation} (idempotency key {idempotency_key}) is indeterminate: {cause}"
        ));
    }

    #[track_caller]
    pub(crate) fn mark_resource_effect_indeterminate(
        &self,
        idempotency_key: &str,
    ) -> anyhow::Result<()> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .mark_resource_effect_indeterminate(idempotency_key)
    }

    #[track_caller]
    pub(crate) fn resource_surface_for_terminal(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<SurfaceId> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .terminal_catalog
            .get(terminal_id)
            .map(|surface| surface.id)
    }

    /// The surface a client's tab shows `terminal_id` in ([`State::terminal_view_surface`]):
    /// what an agent event names, not the runtime id a key or a renderer routes by.
    pub(crate) fn agent_view_surface_for_terminal(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<SurfaceId> {
        self.view_surface_for_terminal(terminal_id)
    }

    /// The surface a client's tab shows `terminal_id` in ([`State::terminal_view_surface`]): the
    /// view an identity-only `attach-surface` attaches to, so its stream names the surface the
    /// client's tab has. After a reopen or a projection that is not the runtime's catalog id.
    pub(crate) fn view_surface_for_terminal(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<SurfaceId> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner).terminal_view_surface(terminal_id)
    }

    pub(crate) fn resource_selectors_for_pane(
        &self,
        pane: Option<PaneId>,
    ) -> anyhow::Result<crate::ResourceSelectors> {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let pane = pane.or_else(|| state.active_pane()).context("session has no active pane")?;
        let (workspace_index, screen_index) =
            state.screen_of(pane).context("pane has no containing screen")?;
        let workspace = &state.workspaces[workspace_index];
        let screen = &workspace.screens[screen_index];
        let pane =
            state.resource_indexes.pane_ids.get(&pane).context("pane has no public identity")?;
        Ok(crate::ResourceSelectors {
            machine: Some("current".to_string()),
            session: Some("current".to_string()),
            workspace: Some(workspace.public_id.to_string()),
            screen: Some(screen.public_id.to_string()),
            pane: Some(pane.to_string()),
            ..crate::ResourceSelectors::default()
        })
    }

    pub(crate) fn resource_selectors_for_workspace(
        &self,
        workspace: Option<WorkspaceId>,
    ) -> anyhow::Result<crate::ResourceSelectors> {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let workspace = match workspace {
            Some(workspace) => state
                .workspaces
                .iter()
                .find(|candidate| candidate.id == workspace)
                .context("workspace does not exist")?,
            None => state
                .workspaces
                .get(state.active_workspace)
                .context("session has no active workspace")?,
        };
        Ok(crate::ResourceSelectors {
            machine: Some("current".to_string()),
            session: Some("current".to_string()),
            workspace: Some(workspace.public_id.to_string()),
            ..crate::ResourceSelectors::default()
        })
    }

    pub(crate) fn resource_surface_for_created_path(
        &self,
        result: &Value,
    ) -> anyhow::Result<SurfaceId> {
        let tab = TabPublicId::parse(
            result["tab_id"]
                .as_str()
                .context("creation receipt omitted its tab identity")?
                .to_string(),
        )
        .map_err(anyhow::Error::new)?;
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .resource_indexes
            .tabs
            .get(&tab)
            .copied()
            .context("created tab no longer has a live view")
    }

    pub(crate) fn has_durable_terminal_receipt(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> anyhow::Result<bool> {
        let registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(host_id) = registry.terminal_host_id(terminal_id)? else {
            return Ok(false);
        };
        Ok(registry
            .terminal_record(&host_id)?
            .is_some_and(|terminal| terminal.lifecycle != TerminalLifecycle::Tombstoned))
    }
}

/// The plan that commits `projection`: its commit drops the upserts the
/// journal already states (a scoped walk still restates every workspace's
/// row), a full projection's, unpruned, may seed the public fold, and the
/// workspaces that a scoped walk stated again are marked whole in it.
pub(super) fn projection_plan(projection: ResourceEffectProjection) -> ResourceMutationPlan {
    ResourceMutationPlan::new(projection.patch, projection.result, projection.changes, |_| {})
        .projected(projection.restates_all)
        .restating(projection.restated)
}

/// [`projection_plan`] for the projection of a copy of the state (`projected`): the commit puts
/// the copy in the place of the live state.
pub(super) fn replacing_projection_plan(
    projection: ResourceEffectProjection,
    projected: State,
) -> ResourceMutationPlan {
    ResourceMutationPlan::replacing(
        projection.patch,
        projection.result,
        projection.changes,
        projected,
    )
    .projected(projection.restates_all)
    .restating(projection.restated)
}
