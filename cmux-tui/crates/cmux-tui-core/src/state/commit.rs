//! The mux side of a state mutation (state-ownership.md steps A and B):
//! one registry transaction under the registry lock, with the session lock
//! only for its apply step (the session read), then the
//! in-memory revision, the presentation cache, and the notifications every
//! client follows (`session.events` wakeups, `personal-changed`,
//! `tree-changed`).

use rusqlite::Transaction;

use crate::mux::*;
use crate::state::prelude::*;
use crate::state::store::{StateChanges, StateCommit};

/// What a committed state mutation must refresh besides the event feed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct StateEffects {
    /// Reload the presentation cache (workspace identity, pins, tab groups,
    /// saved groups) that the raw tree serializer reads.
    pub(crate) presentation: bool,
    /// Emit `tree-changed` for raw frontends.
    pub(crate) tree: bool,
}

impl StateEffects {
    pub(crate) const PRESENTATION: Self = Self { presentation: true, tree: true };
    pub(crate) const EVENTS_ONLY: Self = Self { presentation: false, tree: false };
    /// A presentation field the raw tree does not carry (a workspace's
    /// description or task status): the cache reloads, no `tree-changed`.
    pub(crate) const NOTES: Self = Self { presentation: true, tree: false };
}

impl Mux {
    /// Commit one state mutation. Selector resolution belongs inside `apply`
    /// (it receives the locked state), so an idempotent replay returns its
    /// stored result before any selector is resolved.
    #[track_caller]
    pub(crate) fn commit_state(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
        effects: StateEffects,
        apply: impl FnOnce(&Transaction<'_>, &State) -> anyhow::Result<StateChanges>,
    ) -> anyhow::Result<StateCommit> {
        let mut apply = Some(apply);
        self.commit_state_refreshing_dyn(
            mutation,
            operation,
            fingerprint,
            expected_revision,
            effects.tree,
            &mut |transaction, state| {
                let Some(apply) = apply.take() else {
                    anyhow::bail!("commit_state apply ran twice");
                };
                apply(transaction, state)
            },
            &mut |registry| {
                if effects.presentation {
                    self.reload_presentation(registry)?;
                }
                Ok(())
            },
        )
    }

    /// [`Self::commit_state`] for a mutation that knows which rows of the
    /// presentation cache it changed. `refresh` runs once after a commit that
    /// was applied (not a replay, not unchanged), under the same hold of the
    /// registry lock, so no other commit comes between the commit and the
    /// cache. It brings the cache up to date by its own rows instead of
    /// reading the whole presentation again; `tree` emits `tree-changed`.
    #[allow(clippy::too_many_arguments)]
    #[track_caller]
    pub(crate) fn commit_state_refreshing(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
        tree: bool,
        apply: impl FnOnce(&Transaction<'_>, &State) -> anyhow::Result<StateChanges>,
        refresh: impl FnOnce(&crate::workspace_registry::WorkspaceRegistry) -> anyhow::Result<()>,
    ) -> anyhow::Result<StateCommit> {
        let mut apply = Some(apply);
        let mut refresh = Some(refresh);
        self.commit_state_refreshing_dyn(
            mutation,
            operation,
            fingerprint,
            expected_revision,
            tree,
            &mut |transaction, state| {
                let Some(apply) = apply.take() else {
                    anyhow::bail!("commit_state_refreshing apply ran twice");
                };
                apply(transaction, state)
            },
            &mut |registry| {
                let Some(refresh) = refresh.take() else {
                    anyhow::bail!("commit_state_refreshing refresh ran twice");
                };
                refresh(registry)
            },
        )
    }

    #[allow(clippy::too_many_arguments)]
    #[inline(never)]
    #[track_caller]
    fn commit_state_refreshing_dyn(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
        tree: bool,
        apply: &mut dyn FnMut(&Transaction<'_>, &State) -> anyhow::Result<StateChanges>,
        refresh: &mut dyn FnMut(
            &crate::workspace_registry::WorkspaceRegistry,
        ) -> anyhow::Result<()>,
    ) -> anyhow::Result<StateCommit> {
        let mut registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let unchanged = std::cell::Cell::new(false);
        let commit = {
            // The session lock covers only `apply`, which reads the session
            // to resolve its targets; the registry transaction's own writes,
            // its journal record and its commit run with the registry alone
            // (TUL-F7: one status commit held the session lock 452 ms and
            // a person's key lookup waited for it). A state mutation changes
            // no session state but the revision below, and the registry lock
            // keeps every other registry -> state writer out meanwhile.
            let mut state = Some(
                self.lock_state_pinned(&registry)
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            );
            let unchanged = &unchanged;
            let commit = registry.commit_state_mutation_dyn(
                mutation,
                operation,
                fingerprint,
                expected_revision,
                &mut |transaction| {
                    let Some(state) = state.take() else {
                        anyhow::bail!("commit_state_refreshing state lock consumed twice");
                    };
                    let changes = apply(transaction, &state);
                    drop(state);
                    unchanged.set(changes.as_ref().is_ok_and(|changes| changes.unchanged));
                    self.run_state_commit_after_apply_hook();
                    changes
                },
            )?;
            drop(state);
            if unchanged.get() {
                // Nothing was committed (`StateChanges::unchanged`): no
                // revision moved, so there is no event and no reload.
                return Ok(commit);
            }
            if !commit.replayed {
                self.state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .resource_revision = commit.revision;
            }
            commit
        };
        if !commit.replayed {
            refresh(&registry)?;
        }
        drop(registry);
        if !commit.replayed {
            self.publish_resource_event();
            if let Some(personal_revision) = commit.personal_revision {
                self.emit(MuxEvent::PersonalChanged { personal_revision });
            }
            if tree {
                self.emit(MuxEvent::TreeChanged);
            }
        }
        Ok(commit)
    }

    /// Resolve public selectors against a state the caller already locked.
    pub(crate) fn resolve_in_state(
        &self,
        state: &State,
        target: crate::ResourceTarget,
        selectors: &crate::ResourceSelectors,
    ) -> Result<ResolvedResourceSlots, ResourceError> {
        resolve_resource_selectors(
            state,
            ResourceSelectorContext {
                machine_id: &self.machine_public_id,
                machine_name: None,
                session_id: &self.session_public_id,
                session_name: &self.session,
                in_process_host: Some(&|host: &str| self.in_process_terminal_by_host(host)),
            },
            target,
            selectors,
        )
    }

    /// [`Self::commit_state`]'s replay or refusal before anything is
    /// applied (`WorkspaceRegistry::state_mutation_replay`).
    #[track_caller]
    pub(crate) fn state_commit_replay(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
    ) -> anyhow::Result<Option<StateCommit>> {
        self.workspace_registry.lock().unwrap_or_else(|e| e.into_inner()).state_mutation_replay(
            mutation,
            operation,
            fingerprint,
            expected_revision,
        )
    }

    /// Write registry metadata under its lock ([`WorkspaceRegistry::write_meta`]).
    #[track_caller]
    pub(crate) fn write_registry_meta<T>(
        &self,
        write: impl FnOnce(&Transaction<'_>) -> anyhow::Result<T>,
    ) -> anyhow::Result<T> {
        self.workspace_registry.lock().unwrap().write_meta(write)
    }

    /// Read the registry under its lock.
    #[track_caller]
    pub(crate) fn read_registry_state<T>(
        &self,
        read: impl FnOnce(&rusqlite::Connection) -> anyhow::Result<T>,
    ) -> anyhow::Result<T> {
        self.workspace_registry.lock().unwrap().read_state(read)
    }

    /// Run one icon asset operation on the workspace registry. A poisoned
    /// lock is a refused request, not a panic.
    #[track_caller]
    pub(crate) fn with_icon_registry<T>(
        &self,
        operation: impl FnOnce(&mut crate::workspace_registry::WorkspaceRegistry) -> anyhow::Result<T>,
    ) -> anyhow::Result<T> {
        let mut registry = self
            .workspace_registry
            .lock()
            .map_err(|_| anyhow::anyhow!("the workspace registry lock is poisoned"))?;
        operation(&mut registry)
    }
}

/// A typed `resource.not_found` for a state resource, carried through
/// `anyhow` so the router keeps its code.
pub(crate) fn state_not_found(scope: &str, id: &str) -> anyhow::Error {
    anyhow::Error::new(ResourceError::new(
        "resource.not_found",
        format!("no {scope} {id:?}"),
        serde_json::json!({"scope": scope, "id": id}),
        false,
    ))
}

/// The workspace key and public id of a live workspace slot.
pub(crate) fn workspace_identity(
    state: &State,
    workspace: Option<WorkspaceId>,
) -> anyhow::Result<(String, WorkspacePublicId)> {
    let index = workspace
        .and_then(|workspace| state.workspace_index(workspace))
        .context("workspace has no live slot")?;
    let workspace = &state.workspaces[index];
    Ok((workspace.key.clone(), workspace.public_id.clone()))
}
