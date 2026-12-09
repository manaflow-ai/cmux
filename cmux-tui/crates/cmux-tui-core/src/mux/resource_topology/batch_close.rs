//! Batch closes: many tabs, or one pane, screen, workspace, or tab group,
//! plus the terminals the close ends, in one durable commit.
//!
//! Closing views one command at a time costs one journal fsync per view.
//! `close-tabs` and the container closes with `end_terminals` plan every
//! removal on one clone of the live state, project it once, and commit the
//! resource tombstones, the legacy workspace ledger, and the terminal host
//! tombstones in one SQLite transaction. Hosts are signaled only after that
//! commit, through the same parallel exit pool as `close-terminal`.
//!
//! With `end_terminals`, a terminal ends when every one of its views is in
//! the closed set and it is not marked `keep`. A terminal still shown in
//! another tab, or kept, is left running with its remaining views (or none,
//! for a kept one), exactly as a plain close leaves it.

use super::*;
use crate::mux::terminal_runtime_index::remove_unplaced_terminal_from_state;
use crate::workspace_registry::TopologyCloseCommit;
use cmux_json::JsonSet as _;

/// What one batch close removes.
pub(crate) enum BatchCloseTarget {
    /// These tab placements, in any panes and workspaces.
    Tabs(Vec<SurfaceId>),
    Pane(PaneId),
    Screen(ScreenId),
    Workspace(WorkspaceId),
    /// Every member placement of this tab group; the group row is removed in
    /// the same commit.
    TabGroup(String),
}

pub(crate) struct BatchCloseRequest<'a> {
    pub target: BatchCloseTarget,
    pub end_terminals: bool,
    pub operation: &'a str,
    /// The single close whose permanent and pinned column rule a tab set
    /// keeps (`pinned-dock-v1`): `TabClose` for `close-tabs`, a tab group
    /// or a tab stash, `PaneClose`/`ScreenClose` for those `layout.bulk`
    /// levels, `WorkspaceClose` (no rule) for a whole-workspace close.
    pub rule: ResourceOperation,
    pub fingerprint: &'a Value,
    pub mutation: &'a WorkspaceMutation,
    pub expected_generation: Option<&'a str>,
    /// Legacy workspace revision guard, checked when a workspace closes.
    pub expected_workspace_revision: Option<u64>,
    /// Hold the provider workspace authority (workspace lifecycle closes).
    pub authorize_workspace: bool,
    /// Record the close in the closed history (false: a session-end close).
    pub record_closed: bool,
    /// The close is part of a space delete: its change and closed group.
    pub room: Option<RoomClose<'a>>,
    /// The request's own result, stored for its replay (`layout.bulk`);
    /// None: the closed surfaces and the ended terminals.
    pub result: Option<Value>,
    /// `close-workspace` `if_empty`: refuse (`workspace_not_empty`) when the
    /// target workspace has a tab at commit time.
    pub if_empty: bool,
    /// A tab of `Tabs` that is no longer placed at commit time is skipped,
    /// not refused (`layout.bulk`: a close asks for it to be gone, and it is).
    pub skip_gone: bool,
    /// Workspaces with no tab that close in the same plan (`layout.bulk`'s chosen
    /// empty workspaces); a space delete passes its own in `room`.
    pub bare: Vec<WorkspaceId>,
    /// `close-sizing-policy-v1`: post-close equalization applied atomically in
    /// the close commit.
    pub close_sizing: Option<crate::CloseSizingPolicy>,
}

/// The space delete a batch close is part of (SPACE-DELETE-CLOSES-ITS-
/// WORKSPACES): `before_patch` deletes the space and announces the closed
/// group in the close's transaction; `result` is the request's result.
/// `bare` are the space's workspaces with no tab: they close in the same plan.
pub(crate) struct RoomClose<'a> {
    pub before_patch: &'a dyn Fn(&rusqlite::Transaction<'_>) -> anyhow::Result<()>,
    pub result: Value,
    pub bare: Vec<WorkspaceId>,
}

/// Why a client closes tabs (`close-reason-v1`, SDK type `CloseReason`).
/// An unknown value fails the request's deserialization (`bad request`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum CloseReason {
    /// A browser session ended and closes the tabs it opened for itself.
    SessionEnd,
}

impl CloseReason {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::SessionEnd => "session_end",
        }
    }
}

/// A terminal the batch close ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EndedTerminal {
    pub terminal_id: String,
    pub terminal_incarnation: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct BatchCloseOutcome {
    /// The committed (or replayed) result: `closed` surfaces and `terminals`.
    pub result: Value,
    pub resource_revision: u64,
    pub workspace_revision: Option<u64>,
    pub replayed: bool,
}

impl BatchCloseOutcome {
    pub(crate) fn closed(&self) -> Vec<SurfaceId> {
        self.result["closed"].as_array().into_iter().flatten().filter_map(Value::as_u64).collect()
    }

    pub(crate) fn terminals(&self) -> Vec<EndedTerminal> {
        self.result["terminals"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|terminal| {
                Some(EndedTerminal {
                    terminal_id: terminal["terminal_id"].as_str()?.to_string(),
                    terminal_incarnation: terminal["terminal_incarnation"]
                        .as_str()
                        .map(str::to_string),
                })
            })
            .collect()
    }
}

impl Mux {
    /// Plan, commit, and apply one batch close. Nothing changes unless the
    /// whole set commits; an unknown target changes nothing.
    #[track_caller]
    pub(crate) fn commit_batch_close(
        &self,
        request: BatchCloseRequest<'_>,
    ) -> anyhow::Result<BatchCloseOutcome> {
        let _creation_handoff = self.resource_creation_handoff.write().unwrap();
        let _creation_fence = self.resource_creation_execution.lock().unwrap();
        let _authority = request
            .authorize_workspace
            .then(|| {
                self.authorize_workspace_lifecycle_mutation(
                    WorkspaceMutationAuthority::Ordinary,
                    "close",
                )
            })
            .transpose()?;
        // A retry of a committed close replays before its targets resolve:
        // they are gone by then.
        if let Some(replay) = self.workspace_registry.lock().unwrap().replay_resource_patch(
            request.mutation,
            request.operation,
            request.fingerprint,
        )? {
            return Ok(BatchCloseOutcome {
                result: replay.result,
                resource_revision: replay.revision,
                workspace_revision: None,
                replayed: true,
            });
        }
        let (workspace, decorations_workspace) =
            self.with_state(|state| Self::batch_close_target_workspaces(state, &request));
        if matches!(
            request.target,
            BatchCloseTarget::Pane(_)
                | BatchCloseTarget::Screen(_)
                | BatchCloseTarget::Workspace(_)
        ) && workspace.is_none()
        {
            anyhow::bail!("close target disappeared");
        }
        let lifecycle = workspace.map(|workspace| self.workspace_lifecycle(workspace));
        let workspace_lifecycle = lifecycle.as_ref().map(|lifecycle| lifecycle.lock().unwrap());
        // Single-workspace closes (workspace, pane, screen, single-workspace close-tabs)
        // serialize that workspace only instead of walking every surface in the session.
        let mut notifications = match decorations_workspace {
            Some(workspace) => self.tree_decorations_of_workspace(workspace),
            None => self.tree_decorations(),
        };
        let mut registry = self.workspace_registry.lock().unwrap();
        let mut state = self.lock_state_pinned(&registry).unwrap();
        if decorations_workspace.is_some()
            && Self::batch_close_target_workspaces(&state, &request).1 != decorations_workspace
        {
            drop(state);
            drop(registry);
            notifications = self.tree_decorations();
            registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            state = self.lock_state_pinned(&registry).unwrap_or_else(PoisonError::into_inner);
        }
        // The closed workspace's public id and its position before the close.
        let mut closed_workspace = None;
        if let BatchCloseTarget::Workspace(workspace) = &request.target {
            let index = state.workspace_index(*workspace).context("close target disappeared")?;
            Self::require_empty_workspace_for_close(&state, index, request.if_empty)?;
            let closed = state.workspaces.get(index).context("close target disappeared")?;
            closed_workspace = Some((closed.public_id.clone(), index));
        }

        let mut tab_groups = None;
        let mut affected_workspaces: Vec<WorkspacePublicId> = Vec::new();
        let mut affected_workspace_set: HashSet<WorkspacePublicId> = HashSet::new();
        let mut push_workspace = |ws: WorkspacePublicId| {
            if affected_workspace_set.insert(ws.clone()) {
                affected_workspaces.push(ws);
            }
        };
        if let Some((ref ws, _)) = closed_workspace {
            push_workspace(ws.clone());
        }
        let mut plan = match &request.target {
            BatchCloseTarget::Tabs(surfaces) => {
                let bare = request.room.as_ref().map_or(&request.bare[..], |room| &room.bare[..]);
                let placed;
                let surfaces = if request.skip_gone {
                    placed = surfaces
                        .iter()
                        .copied()
                        .filter(|surface| state.pane_of(*surface).is_some())
                        .collect::<Vec<_>>();
                    &placed
                } else {
                    surfaces
                };
                if request.skip_gone && surfaces.is_empty() && bare.is_empty() {
                    anyhow::bail!("close target disappeared");
                }
                for surface in surfaces {
                    if let Some((index, _)) =
                        state.pane_of(*surface).and_then(|pane| state.screen_of(pane))
                    {
                        push_workspace(state.workspaces[index].public_id.clone());
                    }
                }
                for id in bare {
                    if let Some(ws) = state.workspace_by_id(*id) {
                        push_workspace(ws.public_id.clone());
                    }
                }
                self.tabs_close_plan_locked(
                    surfaces,
                    bare,
                    (request.rule, request.operation),
                    &state,
                    &registry,
                    &notifications,
                    request.close_sizing,
                )?
            }
            BatchCloseTarget::TabGroup(group) => {
                let mut groups = self.presentation_snapshot().tab_groups.clone();
                let members = tab_groups::take_tab_group(&state, &mut groups, group)?;
                for surface in &members {
                    if let Some((index, _)) =
                        state.pane_of(*surface).and_then(|pane| state.screen_of(pane))
                    {
                        push_workspace(state.workspaces[index].public_id.clone());
                    }
                }
                tab_groups = Some(groups);
                self.tabs_close_plan_locked(
                    &members,
                    &[],
                    (request.rule, request.operation),
                    &state,
                    &registry,
                    &notifications,
                    request.close_sizing,
                )?
            }
            BatchCloseTarget::Pane(pane) => {
                if let Some((index, _)) = state.screen_of(*pane) {
                    push_workspace(state.workspaces[index].public_id.clone());
                }
                self.resource_close_plan_locked(
                    ResourceOperation::PaneClose,
                    batch_slots(workspace, None, Some(*pane)),
                    &registry,
                    &state,
                    &notifications,
                    true,
                    request.close_sizing,
                )?
            }
            BatchCloseTarget::Screen(screen) => {
                if let Some(ws) = state
                    .workspaces
                    .iter()
                    .find(|ws| ws.screens.iter().any(|item| item.id == *screen))
                {
                    push_workspace(ws.public_id.clone());
                }
                self.resource_close_plan_locked(
                    ResourceOperation::ScreenClose,
                    batch_slots(workspace, Some(*screen), None),
                    &registry,
                    &state,
                    &notifications,
                    true,
                    None,
                )?
            }
            BatchCloseTarget::Workspace(_) => self.resource_close_plan_locked(
                ResourceOperation::WorkspaceClose,
                batch_slots(workspace, None, None),
                &registry,
                &state,
                &notifications,
                true,
                None,
            )?,
        };
        let closed = plan.removed.iter().map(|surface| surface.id).collect::<Vec<_>>();
        let (ended_runtimes, ended_ids, ended) = if request.end_terminals {
            self.end_unplaced_terminals_locked(&mut plan, &registry)?
        } else {
            (Vec::new(), Vec::new(), Vec::new())
        };
        let mut result = json!({
            "closed": closed,
            "terminals": ended.iter().map(|terminal| json!({
                "terminal_id": terminal.terminal_id,
                "terminal_incarnation": terminal.terminal_incarnation,
            })).collect::<Vec<_>>(),
        });
        if let Some(room) = request.room.as_ref() {
            result = room.result.clone();
        }
        if let Some(own) = request.result.as_ref() {
            result = own.clone();
        }
        // A cascaded close (an emptied workspace) keeps the request's result shape.
        if let Some(close) = plan.workspace_close.as_ref()
            && matches!(request.target, BatchCloseTarget::Workspace(_))
            && let Some(fields) = close.legacy_result.as_object()
        {
            for (key, value) in fields {
                result[key] = value.clone();
            }
        }
        let projection = self.close_projection_locked(
            &registry,
            &state,
            &mut plan.state,
            &affected_workspaces,
            plan.workspace_close.is_some() || closed_workspace.is_some(),
        )?;
        let committed: TopologyCloseCommit = registry.commit_topology_close(
            request.mutation,
            request.operation,
            request.fingerprint,
            request.expected_generation,
            request.expected_workspace_revision,
            &projection.patch,
            &result,
            &projection.changes,
            &plan.terminal_batch,
            plan.workspace_close.as_ref(),
            tab_groups.as_ref(),
            request.record_closed,
            request.room.as_ref().map(|room| room.before_patch),
            projection.restates_all,
        )?;
        if committed.resource.replayed {
            state.resource_revision = state.resource_revision.max(committed.resource.revision);
            return Ok(BatchCloseOutcome {
                result: committed.resource.result,
                resource_revision: committed.resource.revision,
                workspace_revision: None,
                replayed: true,
            });
        }
        registry.mark_workspaces_whole(committed.resource.revision, &projection.restated);
        let mut effects =
            plan.install(&mut state, committed.resource.revision, committed.workspace_revision);
        drop(state);
        if committed.terminal_batch.closed != 0 {
            self.emit_terminal_registry_changed(&registry, committed.terminal_batch.revision);
        }
        if tab_groups.is_some() {
            self.reload_presentation(&registry)?;
        }
        self.publish_revisioned_workspace_delta(&registry, &mut effects);
        drop(registry);
        drop(workspace_lifecycle);
        drop(_creation_fence);
        drop(_creation_handoff);
        let outcome = BatchCloseOutcome {
            result: committed.resource.result.clone(),
            resource_revision: committed.resource.revision,
            workspace_revision: committed.workspace_revision,
            replayed: false,
        };
        self.finish_resource_close(CommittedResourceClose { commit: committed.resource, effects });
        self.notify_terminal_exit_waiters(ended_ids);
        // ARCHIVE-1: the close committed; keep each ended terminal's screen
        // and running program before its host is asked to stop.
        self.store_terminal_archives(self.capture_terminal_archives(&ended_runtimes));
        for runtime in &ended_runtimes {
            self.purge_terminal_runtime_side_tables(runtime);
        }
        self.terminate_terminal_runtimes_deferred(ended_runtimes);
        Ok(outcome)
    }

    /// Remove `surfaces` from a clone of the live state. Every surface must
    /// be a placed tab; duplicates are ignored. A workspace left without a
    /// tab closes in the same plan (LAST-TAB-CLOSES-WORKSPACE), and so does
    /// each of `bare`, workspaces that have no tab (a space delete's). The
    /// plan keeps the permanent and pinned columns as the single close
    /// `rule` does (`dock_columns::close_keeping_permanent`), refused under
    /// the operation name `rule` carries.
    #[allow(clippy::too_many_arguments)]
    fn tabs_close_plan_locked(
        &self,
        surfaces: &[SurfaceId],
        bare: &[WorkspaceId],
        rule: (ResourceOperation, &str),
        state: &State,
        registry: &WorkspaceRegistry,
        notifications: &TreeDecorations,
        close_sizing: Option<crate::CloseSizingPolicy>,
    ) -> anyhow::Result<ResourceClosePlan> {
        let mut unique = HashSet::with_capacity(surfaces.len());
        let surfaces =
            surfaces.iter().copied().filter(|surface| unique.insert(*surface)).collect::<Vec<_>>();
        anyhow::ensure!(
            !surfaces.is_empty() || !bare.is_empty(),
            "close-tabs needs at least one surface"
        );
        for surface in &surfaces {
            anyhow::ensure!(
                state.surfaces.contains_key(surface) && state.pane_of(*surface).is_some(),
                "unknown surface {surface}"
            );
        }
        let selection_before = active_tree_selection(state);
        let changed_screens = unique_screen_ids(
            surfaces.iter().filter_map(|surface| surface_screen_id(state, *surface)),
        );
        let removed = surfaces
            .iter()
            .filter_map(|surface| state.surfaces.get(surface).cloned())
            .collect::<Vec<_>>();
        let mut projected = state.clone();
        let mut split_index_changed = false;
        for surface in &surfaces {
            let (_, changed) = remove_surface(self, &mut projected, *surface);
            anyhow::ensure!(
                projected.pane_of(*surface).is_none(),
                "close target surface {surface} remained attached"
            );
            split_index_changed |= changed;
        }
        if let Some(policy) = close_sizing {
            crate::state::layout_sizing::apply_close_sizing(
                state,
                &mut projected,
                &changed_screens,
                policy,
            );
        }
        if split_index_changed {
            Self::reindex_workspaces_after_close(state, &mut projected, &changed_screens);
        }
        let mut selection_resync = selection_before != active_tree_selection(&projected);
        let emptied = self.close_emptied_workspaces_with_locked(
            registry,
            state,
            &mut projected,
            Some(notifications),
            bare,
        )?;
        let (workspace_close, delta, changed_screens) = match emptied {
            Some(emptied) => {
                selection_resync = emptied.was_active && !projected.workspaces.is_empty();
                (Some(emptied.close), emptied.delta, emptied.changed_screens)
            }
            None => (None, None, changed_screens),
        };
        Ok(ResourceClosePlan {
            state: dock_columns::close_keeping_permanent(rule.0, rule.1, state, projected)?,
            removed,
            terminal_runtime: None,
            closed_terminal_public_id: None,
            terminal_batch: Vec::new(),
            workspace_close,
            delta,
            changed_screens,
            selection_resync,
        })
    }

    /// End every terminal whose views all left in `plan` and that is not
    /// kept: drop its catalog runtime from the planned state and add its
    /// host to the plan's terminal batch.
    #[allow(clippy::type_complexity)]
    fn end_unplaced_terminals_locked(
        &self,
        plan: &mut ResourceClosePlan,
        registry: &WorkspaceRegistry,
    ) -> anyhow::Result<(Vec<Arc<Surface>>, Vec<TerminalPublicId>, Vec<EndedTerminal>)> {
        let mut seen = HashSet::new();
        let candidates = plan
            .removed
            .iter()
            .filter_map(|view| view.terminal_public_id().cloned())
            .filter(|terminal| seen.insert(terminal.clone()))
            .collect::<Vec<_>>();
        if candidates.is_empty() {
            return Ok((Vec::new(), Vec::new(), Vec::new()));
        }
        // Build the placed runtime set once for multi-terminal batches so each candidate check is
        // O(1) instead of scanning `plan.state.surfaces` twice per ended terminal (O(T * S)).
        let placed_runtimes: Option<HashSet<SurfaceId>> = (candidates.len() > 1).then(|| {
            plan.state.surfaces.values().filter_map(|view| view.terminal_runtime_id()).collect()
        });
        let mut runtimes = Vec::new();
        let mut public_ids = Vec::new();
        let mut ended = Vec::new();
        for public_id in candidates {
            let Some(runtime) = plan.state.terminal_catalog.get(&public_id).cloned() else {
                continue;
            };
            let content_id = ContentPublicId::Terminal(public_id.clone());
            let still_placed = !plan.state.placements_of_content(&content_id).is_empty()
                || match &placed_runtimes {
                    Some(placed) => {
                        runtime.terminal_runtime_id().is_some_and(|id| placed.contains(&id))
                    }
                    None => plan
                        .state
                        .surfaces
                        .values()
                        .any(|view| view.shares_terminal_runtime(&runtime)),
                };
            if still_placed {
                continue;
            }
            let Some(host) = self.resource_terminal_host_identity(&runtime) else { continue };
            if registry.terminal_keep(&host.terminal_id)? {
                continue;
            }
            let incarnation = registry
                .terminal_record(&host.terminal_id)?
                .with_context(|| format!("terminal {public_id} has no durable receipt"))?
                .incarnation;
            let removed_runtime =
                remove_unplaced_terminal_from_state(self, &mut plan.state, &public_id)?;
            if let Some(removed_runtime) = removed_runtime {
                runtimes.push(removed_runtime);
            }
            plan.terminal_batch.push((host.terminal_id.clone(), incarnation.clone()));
            public_ids.push(public_id);
            ended.push(EndedTerminal {
                terminal_id: host.terminal_id,
                terminal_incarnation: incarnation,
            });
        }
        Ok((runtimes, public_ids, ended))
    }

    fn batch_close_target_workspaces(
        state: &State,
        request: &BatchCloseRequest,
    ) -> (Option<WorkspaceId>, Option<WorkspaceId>) {
        match &request.target {
            BatchCloseTarget::Tabs(surfaces) => {
                if !request.bare.is_empty() || request.room.is_some() {
                    return (None, None);
                }
                let mut found: Option<WorkspaceId> = None;
                for surface in surfaces {
                    if let Some((index, _)) =
                        state.pane_of(*surface).and_then(|pane| state.screen_of(pane))
                    {
                        let id = state.workspaces[index].id;
                        if found.is_some_and(|prev| prev != id) {
                            return (None, None);
                        }
                        found = Some(id);
                    }
                }
                (None, found)
            }
            BatchCloseTarget::TabGroup(_) => (None, None),
            BatchCloseTarget::Pane(pane) => {
                let ws =
                    state.screen_of(*pane).map(|(workspace, _)| state.workspaces[workspace].id);
                (ws, ws)
            }
            BatchCloseTarget::Screen(screen) => {
                let ws = state
                    .workspaces
                    .iter()
                    .find(|workspace| workspace.screens.iter().any(|item| item.id == *screen))
                    .map(|workspace| workspace.id);
                (ws, ws)
            }
            BatchCloseTarget::Workspace(workspace) => {
                let ws = state.workspace_index(*workspace).map(|_| *workspace);
                (ws, ws)
            }
        }
    }
}

impl Mux {
    /// `close-tabs`: close these tab placements in one commit.
    #[cfg(test)]
    pub(crate) fn close_tabs(
        &self,
        surfaces: Vec<SurfaceId>,
        end_terminals: bool,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.close_tabs_for(surfaces, end_terminals, None, mutation)
    }

    /// `close-tabs` with an optional `reason` (`close-reason-v1`): a
    /// `session_end` close commits the same way but is not recorded in the
    /// closed history. The reason is part of the request a key names.
    pub(crate) fn close_tabs_for(
        &self,
        surfaces: Vec<SurfaceId>,
        end_terminals: bool,
        reason: Option<CloseReason>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.close_tabs_for_with_sizing(surfaces, end_terminals, reason, None, mutation)
    }

    /// [`Self::close_tabs_for`] with an optional atomic [`CloseSizingPolicy`].
    pub(crate) fn close_tabs_for_with_sizing(
        &self,
        surfaces: Vec<SurfaceId>,
        end_terminals: bool,
        reason: Option<CloseReason>,
        close_sizing: Option<crate::CloseSizingPolicy>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<BatchCloseOutcome> {
        let mut fingerprint = json!({
            "op": "close-tabs",
            "surfaces": surfaces,
            "end_terminals": end_terminals,
        });
        if let Some(reason) = reason {
            fingerprint.set("reason", json!(reason.as_str()));
        }
        if let Some(policy) = close_sizing.filter(|policy| policy.is_active()) {
            fingerprint.set("close_sizing", json!(policy));
        }
        self.commit_batch_close(BatchCloseRequest {
            target: BatchCloseTarget::Tabs(surfaces),
            end_terminals,
            operation: "tabs.close",
            rule: ResourceOperation::TabClose,
            fingerprint: &fingerprint,
            mutation,
            expected_generation: None,
            expected_workspace_revision: None,
            authorize_workspace: false,
            record_closed: reason.is_none(),
            room: None,
            result: None,
            if_empty: false,
            skip_gone: false,
            bare: Vec::new(),
            close_sizing,
        })
    }

    /// The batch close of a space delete (SPACE-DELETE-CLOSES-ITS-
    /// WORKSPACES): these tabs, ending their terminals, recorded as one
    /// closed group, with `room` (the space's delete, its result and its
    /// workspaces with no tab) in the same transaction. `rule` is the single
    /// close it keeps: `WorkspaceClose` when whole workspaces close,
    /// `TabClose` for a tab stash.
    pub(crate) fn close_tabs_for_room_delete(
        &self,
        surfaces: Vec<SurfaceId>,
        operation: &str,
        rule: ResourceOperation,
        fingerprint: &Value,
        mutation: &WorkspaceMutation,
        room: RoomClose<'_>,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.commit_batch_close(BatchCloseRequest {
            target: BatchCloseTarget::Tabs(surfaces),
            end_terminals: true,
            operation,
            rule,
            fingerprint,
            mutation,
            expected_generation: None,
            expected_workspace_revision: None,
            authorize_workspace: true,
            record_closed: true,
            room: Some(room),
            result: None,
            if_empty: false,
            skip_gone: false,
            bare: Vec::new(),
            close_sizing: None,
        })
    }

    /// One `layout.bulk` close (cx-gzh.5): these tabs, from any panes,
    /// screens and workspaces, in one commit and ONE closed group; the
    /// containers they empty close in the same plan and join the group.
    /// `result` is the request's result, stored for its replay. `rule` is
    /// the single close of the request's level.
    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn close_tabs_for_bulk(
        &self,
        surfaces: Vec<SurfaceId>,
        end_terminals: bool,
        operation: &str,
        rule: ResourceOperation,
        fingerprint: &Value,
        mutation: &WorkspaceMutation,
        authorize_workspace: bool,
        result: Value,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.close_tabs_and_bare_for_bulk(
            surfaces,
            Vec::new(),
            end_terminals,
            operation,
            rule,
            fingerprint,
            mutation,
            authorize_workspace,
            result,
        )
    }

    /// `close_tabs_for_bulk` plus `bare`, chosen workspaces with no tab:
    /// they close in the same plan and join the group (`layout-bulk-bare-v1`).
    /// A chosen tab that left before the commit is skipped (`skip_gone`).
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn close_tabs_and_bare_for_bulk(
        &self,
        surfaces: Vec<SurfaceId>,
        bare: Vec<WorkspaceId>,
        end_terminals: bool,
        operation: &str,
        rule: ResourceOperation,
        fingerprint: &Value,
        mutation: &WorkspaceMutation,
        authorize_workspace: bool,
        result: Value,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.commit_batch_close(BatchCloseRequest {
            target: BatchCloseTarget::Tabs(surfaces),
            end_terminals,
            operation,
            rule,
            fingerprint,
            mutation,
            expected_generation: None,
            expected_workspace_revision: None,
            authorize_workspace: authorize_workspace || !bare.is_empty(),
            record_closed: true,
            room: None,
            result: Some(result),
            if_empty: false,
            skip_gone: true,
            bare,
            close_sizing: None,
        })
    }

    /// `close-pane`, `close-screen`, or `close-tab-group` with
    /// `end_terminals`: the container and the terminals it ends, one commit.
    pub(crate) fn close_container_ending_terminals_as(
        &self,
        actor: &Actor,
        target: BatchCloseTarget,
    ) -> anyhow::Result<BatchCloseOutcome> {
        self.close_container_ending_terminals_with_sizing_as(actor, target, None)
    }

    /// [`Self::close_container_ending_terminals_as`] with an optional atomic
    /// [`CloseSizingPolicy`].
    pub(crate) fn close_container_ending_terminals_with_sizing_as(
        &self,
        actor: &Actor,
        target: BatchCloseTarget,
        close_sizing: Option<crate::CloseSizingPolicy>,
    ) -> anyhow::Result<BatchCloseOutcome> {
        let (operation, rule, fingerprint) = match &target {
            BatchCloseTarget::Pane(pane) => {
                ("pane.close", ResourceOperation::PaneClose, json!({"op":"close-pane","pane":pane}))
            }
            BatchCloseTarget::Screen(screen) => (
                "screen.close",
                ResourceOperation::ScreenClose,
                json!({"op":"close-screen","screen":screen}),
            ),
            BatchCloseTarget::TabGroup(group) => (
                "tab.group.close",
                ResourceOperation::TabClose,
                json!({"op":"close-tab-group","group":group}),
            ),
            BatchCloseTarget::Tabs(_) | BatchCloseTarget::Workspace(_) => {
                anyhow::bail!("not a container close target")
            }
        };
        let mut fingerprint = json!({"target": fingerprint, "end_terminals": true});
        if let Some(policy) = close_sizing.filter(|policy| policy.is_active()) {
            fingerprint.set("close_sizing", json!(policy));
        }
        let mutation = WorkspaceMutation::local("cmux-tui", actor.clone());
        self.commit_batch_close(BatchCloseRequest {
            target,
            end_terminals: true,
            operation,
            rule,
            fingerprint: &fingerprint,
            mutation: &mutation,
            expected_generation: None,
            expected_workspace_revision: None,
            authorize_workspace: false,
            record_closed: true,
            room: None,
            result: None,
            if_empty: false,
            skip_gone: false,
            bare: Vec::new(),
            close_sizing,
        })
    }

    /// `close-workspace` with `end_terminals`. Same selectors, guards, and
    /// replay as `close-workspace`, plus the ended terminals in the commit.
    #[cfg(test)]
    pub(crate) fn close_workspace_ending_terminals(
        &self,
        target: Option<WorkspaceId>,
        requested_key: Option<&str>,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<(WorkspaceMutationResult, BatchCloseOutcome)> {
        self.close_workspace_ending_terminals_for(
            target,
            requested_key,
            expected_generation,
            expected_revision,
            mutation,
            None,
            false,
        )
    }

    /// Same, with an optional `reason` (`close-reason-v1`): a `session_end` close commits the
    /// same way but is not recorded in the closed history. The reason is part of the request a
    /// key names.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn close_workspace_ending_terminals_for(
        &self,
        target: Option<WorkspaceId>,
        requested_key: Option<&str>,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
        reason: Option<CloseReason>,
        if_empty: bool,
    ) -> anyhow::Result<(WorkspaceMutationResult, BatchCloseOutcome)> {
        let mut fingerprint = json!({
            "op": "close-workspace",
            "workspace": target,
            "key": requested_key,
            "end_terminals": true,
        });
        if let Some(reason) = reason {
            fingerprint.set("reason", json!(reason.as_str()));
        }
        // A retry of a committed close replays before the selector resolves.
        {
            let registry = self.workspace_registry.lock().unwrap();
            if let Some(commit) = registry.replay(mutation, &fingerprint)? {
                let result = workspace_mutation_result(&commit)?;
                let resource = registry
                    .replay_resource_patch(mutation, "workspace.close", &fingerprint)?
                    .context("replayed workspace close has no resource receipt")?;
                return Ok((
                    result,
                    BatchCloseOutcome {
                        result: resource.result,
                        resource_revision: resource.revision,
                        workspace_revision: Some(commit.revision),
                        replayed: true,
                    },
                ));
            }
        }
        let resolved = {
            let state = self.state.lock().unwrap();
            Self::require_workspace_revision(&state, expected_revision)?;
            let index = resolve_workspace_index(&state, target, requested_key)?;
            state.workspaces[index].id
        };
        let outcome = self.commit_batch_close(BatchCloseRequest {
            target: BatchCloseTarget::Workspace(resolved),
            end_terminals: true,
            operation: "workspace.close",
            rule: ResourceOperation::WorkspaceClose,
            fingerprint: &fingerprint,
            mutation,
            expected_generation,
            expected_workspace_revision: expected_revision,
            authorize_workspace: true,
            record_closed: reason.is_none(),
            room: None,
            result: None,
            if_empty,
            skip_gone: false,
            bare: Vec::new(),
            close_sizing: None,
        })?;
        let revision = match outcome.workspace_revision {
            Some(revision) => revision,
            None => {
                self.workspace_registry
                    .lock()
                    .unwrap()
                    .replay(mutation, &fingerprint)?
                    .context("replayed workspace close has no workspace receipt")?
                    .revision
            }
        };
        let result = WorkspaceMutationResult {
            workspace: outcome.result["workspace"].as_u64().or(Some(resolved)),
            key: outcome.result["key"]
                .as_str()
                .context("workspace close result is missing its key")?
                .to_string(),
            index: outcome.result["index"].as_u64().and_then(|index| usize::try_from(index).ok()),
            revision,
            replayed: outcome.replayed,
            changed: true,
        };
        Ok((result, outcome))
    }
}

fn batch_slots(
    workspace: Option<WorkspaceId>,
    screen: Option<ScreenId>,
    pane: Option<PaneId>,
) -> EffectSlots {
    EffectSlots { workspace, screen, pane, tab: None, terminal: None }
}

#[cfg(all(test, unix))]
mod tests;
