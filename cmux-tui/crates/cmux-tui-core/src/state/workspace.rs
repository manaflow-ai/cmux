//! Workspace identity (title, color, icon) and workspace status (entries,
//! progress, log) as v2 state mutations.

use cmux_json::JsonSet as _;
use serde::Serialize;

use crate::Actor;
use crate::mux::*;
use crate::state::commit::{StateEffects, workspace_identity};
use crate::state::prelude::*;
use crate::state::status_meta::OwnerProcess;
use crate::state::store::{StateChanges, StateCommit, state_upsert, write_workspace_identity};
use crate::state::values::{fresh_upserts, upserted_value};
use crate::state::workspace_status_store as status;
use crate::workspace_registry::WorkspacePresentationUpdate;

/// One workspace status mutation.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "change", rename_all = "snake_case")]
pub(crate) enum WorkspaceStatusChange {
    Set {
        key: String,
        text: String,
        icon: Option<String>,
        color: Option<String>,
        /// Loading-indicator fields; skipped when plain, so a plain set
        /// keeps the fingerprint it had before they existed.
        #[serde(skip_serializing_if = "crate::state::status_meta::StatusMeta::is_plain_boxed")]
        meta: Box<crate::state::status_meta::StatusMeta>,
    },
    Clear {
        key: Option<String>,
    },
    Progress {
        value: Option<f64>,
        label: Option<String>,
    },
    ProgressClear,
    Log {
        level: String,
        source: Option<String>,
        text: String,
    },
    LogClear,
}

impl Mux {
    /// `workspace.update`: set or clear the shared title, color, icon, and sidebar pin.
    pub(crate) fn state_update_workspace(
        &self,
        mutation: &WorkspaceMutation,
        expected_revision: Option<u64>,
        selectors: &crate::ResourceSelectors,
        update: WorkspacePresentationUpdate,
    ) -> anyhow::Result<StateCommit> {
        update.validate()?;
        let mut fingerprint = serde_json::json!({
            "operation": "workspace.update",
            "selectors": selectors,
            "title": update.title,
            "color": update.color,
            "icon": update.icon,
            "description": update.description,
            "task_status": update.task_status,
        });
        if let Some(pinned) = update.pinned {
            fingerprint.set("pinned", pinned.into());
        }
        // The raw tree (`list-workspaces`) carries the title, color, icon, and pin
        // but not the notes (description, task status): those reach every
        // client in the workspace's `extra` on the state feed. A notes-only
        // update sends no `tree-changed`, which made every delta client
        // refetch and re-apply the whole tree for one workspace's status
        // (the app's sidebar churn: ~10 Hz of `--task-status`).
        let shown = update.title.is_some()
            || update.color.is_some()
            || update.icon.is_some()
            || update.pinned.is_some();
        // A shown field reaches delta clients as that workspace's entity
        // (`workspace-presentation-changed`), never as a `tree-changed` that makes
        // each of them read the whole tree for one workspace (#32408).
        let changed = std::cell::Cell::new(None);
        let commit = self.commit_state(
            mutation,
            "workspace.update",
            &fingerprint,
            expected_revision,
            StateEffects::NOTES,
            |transaction, state| {
                let resolved =
                    self.resolve_in_state(state, crate::ResourceTarget::Workspace, selectors)?;
                let (key, public_id) = workspace_identity(state, resolved.workspace)?;
                changed.set(resolved.workspace);
                let mut changes = Vec::new();
                if let Some(pinned) = update.pinned
                    && super::sidebar_doc_store::is_migrated(transaction)?
                {
                    changes =
                        super::sidebar_doc_ops::apply_ops(transaction, &mutation.id, |tx, doc| {
                            let local = super::values::local_registry_id(tx)?;
                            Ok(super::workspace_sidebar::pin_ops(
                                doc,
                                &local,
                                public_id.as_str(),
                                pinned,
                            ))
                        })?
                        .changes;
                }
                write_workspace_identity(transaction, &key, &update)?;
                changes.extend(fresh_upserts(transaction, &[public_id.to_string()], &[], &[])?);
                let mut result = upserted_value(&changes, "workspace", public_id.as_str())
                    .context("updated workspace has no public value")?;
                if update.pinned.is_some() {
                    super::workspace_sidebar::decorate(
                        transaction,
                        std::slice::from_mut(&mut result),
                    )?;
                }
                Ok(StateChanges::new(result, changes))
            },
        )?;
        if shown && !commit.replayed {
            match changed.get() {
                Some(workspace) => self.emit(MuxEvent::WorkspacePresentationChanged(workspace)),
                None => self.emit(MuxEvent::TreeChanged),
            }
        }
        Ok(commit)
    }

    /// `workspace_status.*`, `workspace_progress.*`, `workspace_log.*`.
    pub(crate) fn state_workspace_status(
        &self,
        mutation: &WorkspaceMutation,
        operation: &'static str,
        expected_revision: Option<u64>,
        selectors: &crate::ResourceSelectors,
        change: WorkspaceStatusChange,
    ) -> anyhow::Result<StateCommit> {
        let fingerprint = serde_json::json!({
            "operation": operation,
            "selectors": selectors,
            "change": change,
        });
        self.commit_state(
            mutation,
            operation,
            &fingerprint,
            expected_revision,
            StateEffects::EVENTS_ONLY,
            |transaction, state| {
                let resolved =
                    self.resolve_in_state(state, crate::ResourceTarget::Workspace, selectors)?;
                let (_, public_id) = workspace_identity(state, resolved.workspace)?;
                let workspace = public_id.as_str();
                let now = now_ms();
                match &change {
                    WorkspaceStatusChange::Set { key, text, icon, color, meta } => {
                        meta.validate(|id| state.terminal_catalog.contains_key(id))?;
                        // `tail:term_…` is a terminal tail pin's record
                        // (`mux/terminal_tail_pins.rs`): only the daemon sets one.
                        if key.starts_with(RESERVED_TAIL_KEY_PREFIX)
                            && !matches!(mutation.actor, Actor::Daemon)
                        {
                            anyhow::bail!(
                                "bad request: status keys starting with {RESERVED_TAIL_KEY_PREFIX} are reserved for terminal tail pins"
                            );
                        }
                        // Checked here, after the replay check, so a retry of
                        // a committed set returns its stored result.
                        let owner_process = match meta.owner_pid {
                            Some(pid) => Some(OwnerProcess::current(pid).ok_or_else(|| {
                                anyhow::anyhow!("bad request: owner.pid {pid} is not running")
                            })?),
                            None => None,
                        };
                        status::set_status(
                            transaction,
                            workspace,
                            key,
                            text,
                            icon.as_deref(),
                            color.as_deref(),
                            now,
                        )?;
                        // A process owner is honored only on the machine that accepted it.
                        crate::state::status_meta::write_meta(
                            transaction,
                            workspace,
                            key,
                            meta,
                            owner_process,
                            self.machine_public_id.as_str(),
                            now,
                        )?;
                    }
                    WorkspaceStatusChange::Clear { key } => {
                        status::clear_status(transaction, workspace, key.as_deref())?;
                    }
                    WorkspaceStatusChange::Progress { value, label } => {
                        status::set_progress(
                            transaction,
                            workspace,
                            *value,
                            label.as_deref(),
                            now,
                        )?;
                    }
                    WorkspaceStatusChange::ProgressClear => {
                        status::clear_progress(transaction, workspace)?;
                    }
                    WorkspaceStatusChange::Log { level, source, text } => status::append_log(
                        transaction,
                        workspace,
                        level,
                        source.as_deref(),
                        text,
                        now,
                    )?,
                    WorkspaceStatusChange::LogClear => status::clear_log(transaction, workspace)?,
                }
                let snapshot = status::status_snapshot(transaction, workspace)?;
                Ok(StateChanges::new(
                    snapshot.clone(),
                    vec![state_upsert("workspace_status", workspace, snapshot)],
                ))
            },
        )
    }

    /// Status snapshots: one workspace, or every workspace with status.
    pub(crate) fn workspace_status_snapshots(
        &self,
        selectors: &crate::ResourceSelectors,
    ) -> Result<Vec<Value>, ResourceError> {
        let workspace = if selectors.workspace.is_some() {
            Some(self.resolve_resource_path(crate::ResourceTarget::Workspace, selectors)?.workspace)
        } else {
            self.resolve_resource_path(crate::ResourceTarget::Session, selectors)?;
            None
        };
        self.read_registry_state(|connection| match workspace {
            Some(Some(workspace)) => {
                Ok(vec![status::status_snapshot(connection, workspace.as_str())?])
            }
            Some(None) => Ok(Vec::new()),
            None => status::status_snapshots(connection),
        })
        .map_err(crate::resource_api::operation_failed)
    }

    /// The newest `limit` log lines of one workspace, oldest first.
    pub(crate) fn workspace_log_lines(
        &self,
        selectors: &crate::ResourceSelectors,
        limit: usize,
    ) -> Result<Vec<Value>, ResourceError> {
        let workspace = self
            .resolve_resource_path(crate::ResourceTarget::Workspace, selectors)?
            .workspace
            .ok_or_else(|| ResourceError::not_found("workspace", "<resolved>"))?;
        self.read_registry_state(|connection| {
            status::log_lines(connection, workspace.as_str(), limit)
        })
        .map_err(crate::resource_api::operation_failed)
    }
}

impl Mux {
    /// Close every ephemeral workspace left by an earlier run, and end the
    /// terminals that only it showed. Runs once at daemon start.
    pub(crate) fn close_ephemeral_workspaces(self: &Arc<Self>) -> anyhow::Result<()> {
        // Owned status entries a previous run left: re-arm their watches and
        // drop the ones whose TTL passed while the daemon was down.
        crate::state::status_owners::resume(self);
        self.clear_stale_terminal_tails();
        self.reconcile_terminal_ports();
        let ephemeral = self.read_registry_state(crate::state::store::ephemeral_workspaces)?;
        for workspace_id in ephemeral {
            // Noted first: one the close keeps (failing closed) stays hidden from a remote
            // device's streams, which read nothing while nothing was noted (incognito_stream.rs).
            crate::state::store::note_ephemeral(&workspace_id);
            self.close_ephemeral_workspace(&workspace_id, TerminalCloseGuard::None)?;
        }
        Ok(())
    }

    /// Close ephemeral workspace `workspace_id` (a public id) and end the
    /// terminals that only it showed. Nothing when it is not live or not
    /// ephemeral (a workspace this daemon does not hold is skipped). With
    /// `guard` [`TerminalCloseGuard::UnplacedAndNotKept`] (a running
    /// daemon), the placement check repeats atomically with each terminal's
    /// close, so a terminal another connection placed since keeps running.
    pub(crate) fn close_ephemeral_workspace(
        self: &Arc<Self>,
        workspace_id: &str,
        guard: TerminalCloseGuard,
    ) -> anyhow::Result<()> {
        let ephemeral = self.read_registry_state(crate::state::store::ephemeral_workspaces)?;
        if !ephemeral.iter().any(|id| id == workspace_id) {
            return Ok(());
        }
        let target = self.with_state(|state| {
            let index = state
                .workspaces
                .iter()
                .position(|workspace| workspace.public_id.as_str() == workspace_id)?;
            let workspace = &state.workspaces[index];
            let terminals = state
                .panes
                .values()
                .filter(|pane| state.screen_of(pane.id).is_some_and(|(owner, _)| owner == index))
                .flat_map(|pane| pane.tabs.iter())
                // From the topology, not the surfaces: a host still
                // adopting on its own thread has no surface yet.
                .filter_map(|tab| match state.resource_indexes.content_ids.get(tab) {
                    Some(ContentPublicId::Terminal(terminal)) => Some(terminal.clone()),
                    _ => None,
                })
                .collect::<Vec<_>>();
            Some((workspace.id, terminals))
        });
        let Some((slot, terminals)) = target else { return Ok(()) };
        // Adopted terminals of an incognito workspace, shown or not:
        // private before the close drops the workspace's flag, so their
        // exit and output keep nothing (incognito_terminals.rs).
        // Fail closed: with no list, the workspace stays (and its flag with
        // it, so its terminals stay private) until a later close can mark them.
        let created_here = match self.read_registry_state(|connection| {
            crate::state::store::workspace_terminal_public_ids(connection, workspace_id)
        }) {
            Ok(created_here) => created_here,
            Err(error) => {
                eprintln!(
                    "cmux-tui: kept ephemeral workspace {workspace_id}: could not list its terminals: {error:#}"
                );
                return Ok(());
            }
        };
        for terminal in created_here
            .iter()
            .filter_map(|id| crate::resource::TerminalPublicId::parse(id.clone()).ok())
            .chain(terminals.iter().cloned())
        {
            self.output_store.mark_private(&terminal);
        }
        if !self.close_workspace_as(&Actor::Daemon, slot) {
            eprintln!("cmux-tui: could not close ephemeral workspace {workspace_id}");
            return Ok(());
        }
        for terminal in terminals {
            let orphan = self.with_state(|state| {
                state.placements_of_content(&ContentPublicId::Terminal(terminal.clone())).is_empty()
            });
            if !orphan {
                continue;
            }
            let host = self.workspace_registry.lock().unwrap().terminal_host_id(&terminal)?;
            if let Some(host) = host
                && let Err(error) = self.close_terminal_guarded(
                    &host,
                    None,
                    None,
                    None,
                    &WorkspaceMutation::daemon_local("cmux-tui-ephemeral"),
                    guard,
                )
                && error.downcast_ref::<TerminalCloseGuardFailed>().is_none()
            {
                eprintln!(
                    "cmux-tui: could not end terminal {terminal} of an ephemeral workspace: {error}"
                );
            }
        }
        Ok(())
    }
}
