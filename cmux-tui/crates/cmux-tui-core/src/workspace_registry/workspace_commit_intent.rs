//! Workspace registry commits (the legacy workspace ledger plus, with
//! `project_resource`, its resource projection) as journal writer intents
//! (PR5 of plans/cmux-tui-journal-write-path.md).
//!
//! The request thread validates the input, renders canonical JSON and reads
//! the previous resource topology while it holds the registry (topology
//! writers stay serialized until the receipt, so that read cannot go stale).
//! The replay check, the revision CAS and every write run inside the commit
//! transaction: the writer's SAVEPOINT, or a request-side transaction when
//! the writer does not run or the caller still holds the connection.

use super::public_fold::{StatedDigests, workspace_value_stated};
use super::*;
use cmux_json::JsonGet as _;

#[path = "workspace_insert_commit.rs"]
mod insert;
pub(crate) use insert::WorkspaceInsert;

/// One prepared workspace registry commit.
#[derive(Debug)]
pub(crate) struct WorkspaceCommitIntent {
    mutation: WorkspaceMutation,
    /// Canonical fingerprint.
    fingerprint: String,
    expected_generation: Option<String>,
    /// The registry generation at prepare.
    generation: String,
    expected_revision: Option<u64>,
    event_kind: String,
    workspace_key: String,
    workspaces: Vec<RegistryWorkspace>,
    active_workspace: Option<WorkspacePublicId>,
    result: Value,
    result_json: String,
    project_resource: bool,
    /// The resource topology before this commit (with `project_resource`).
    previous_topology: Option<ResourceTopologySnapshot>,
    /// What the journal states for each workspace before this commit (the public fold at its head, read at
    /// prepare on the registry's thread), or `None` when the journal head could not be read. The commit
    /// journals only the workspace upserts the fold does not state already (#32408). A fold that was lost
    /// and started again (a daemon start) holds no workspace: of the ones it does not hold, the commit
    /// journals only the ones it changes.
    stated_workspaces: Option<(u64, HashMap<String, StatedDigests>)>,
    session_id: SessionPublicId,
    /// Rows written after the ledger, before the resource batch.
    extra: Option<ExtraRows>,
    /// The public value of each terminal that this commit's close leaves running with no view
    /// ([`Self::leaving_terminals`]).
    left_running: Vec<Value>,
    /// A commit that adds one workspace and changes nothing else (`workspaces` is then empty):
    /// it runs [`insert`]'s path, whose work does not follow the count of workspaces.
    insert: Option<insert::InsertedWorkspace>,
}

/// [`OwnedTransactionWrite`] with a `Debug` for the intent.
struct ExtraRows(OwnedTransactionWrite);

impl std::fmt::Debug for ExtraRows {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("ExtraRows")
    }
}

/// A committed (or replayed) workspace registry revision.
#[derive(Debug)]
pub(crate) struct WorkspaceCommitReceipt {
    pub(crate) commit: RegistryCommit,
    /// The resource revision the commit installed (`project_resource`, not
    /// replayed).
    pub(crate) resource_revision: Option<u64>,
}

impl WorkspaceRegistry {
    /// Validate a workspace registry commit and read what it needs.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn prepare_workspace_commit(
        &mut self,
        mutation: &WorkspaceMutation,
        fingerprint: &Value,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        event_kind: &str,
        workspace_key: &str,
        workspaces: &[RegistryWorkspace],
        active_workspace: Option<&WorkspacePublicId>,
        result: &Value,
        project_resource: bool,
    ) -> anyhow::Result<WorkspaceCommitIntent> {
        validate_identifier("mutation id", &mutation.id)?;
        validate_identifier("mutation origin", &mutation.origin)?;
        // `workspaces.to_vec()`, the frame read and the fold's workspace digests below each
        // walk the whole list.
        #[cfg(test)]
        crate::walk_counters::workspace_list_walked(workspaces.len());
        let stated_workspaces = if project_resource { self.stated_workspaces() } else { None };
        Ok(WorkspaceCommitIntent {
            mutation: mutation.clone(),
            fingerprint: canonical_json(fingerprint)?,
            expected_generation: expected_generation.map(str::to_string),
            generation: self.generation.clone(),
            expected_revision,
            event_kind: event_kind.to_string(),
            workspace_key: workspace_key.to_string(),
            workspaces: workspaces.to_vec(),
            active_workspace: active_workspace.cloned(),
            result: result.clone(),
            result_json: canonical_json(result)?,
            project_resource,
            previous_topology: project_resource
                .then(|| self.resource_topology_for_workspace_commit(workspaces, active_workspace))
                .transpose()?,
            stated_workspaces,
            session_id: self.session_id.clone(),
            extra: None,
            left_running: Vec::new(),
            insert: None,
        })
    }

    /// [`Self::commit_with_active_workspace`] for a close that ends no terminal: the record
    /// states each terminal of `left_running` (its public value, with no tab) where it stated
    /// its delete ([`WorkspaceCommitIntent::leaving_terminals`]).
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn commit_workspace_close_leaving_terminals(
        &mut self,
        mutation: &WorkspaceMutation,
        fingerprint: &Value,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        event_kind: &str,
        workspace_key: &str,
        workspaces: &[RegistryWorkspace],
        active_workspace: Option<&WorkspacePublicId>,
        result: &Value,
        left_running: Vec<Value>,
    ) -> anyhow::Result<RegistryCommit> {
        let intent = self
            .prepare_workspace_commit(
                mutation,
                fingerprint,
                expected_generation,
                expected_revision,
                event_kind,
                workspace_key,
                workspaces,
                active_workspace,
                result,
                true,
            )?
            .leaving_terminals(left_running);
        self.commit_workspace_intent(intent, None)
    }

    /// Commit a workspace registry revision: through the journal writer when
    /// it runs and the caller does not hold the connection, else locally. A
    /// borrowed `extra` cannot leave this thread, so it commits locally.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn commit_workspace_registry(
        &mut self,
        mutation: &WorkspaceMutation,
        fingerprint: &Value,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        event_kind: &str,
        workspace_key: &str,
        workspaces: &[RegistryWorkspace],
        active_workspace: Option<&WorkspacePublicId>,
        result: &Value,
        project_resource: bool,
        extra: Option<RegistryTransactionWrite<'_>>,
    ) -> anyhow::Result<RegistryCommit> {
        let intent = self.prepare_workspace_commit(
            mutation,
            fingerprint,
            expected_generation,
            expected_revision,
            event_kind,
            workspace_key,
            workspaces,
            active_workspace,
            result,
            project_resource,
        )?;
        self.commit_workspace_intent(intent, extra)
    }

    /// Commit a prepared workspace registry intent: through the journal writer when it runs
    /// and the caller does not hold the connection, else locally. A borrowed `extra` cannot
    /// leave this thread, so it commits locally.
    pub(super) fn commit_workspace_intent(
        &mut self,
        intent: WorkspaceCommitIntent,
        extra: Option<RegistryTransactionWrite<'_>>,
    ) -> anyhow::Result<RegistryCommit> {
        let Some(extra) = extra else {
            return Ok(self
                .commit_registry_intent(RegistryIntent::Workspace(Box::new(intent)))?
                .into_workspace()?
                .commit);
        };
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        let receipt = intent.apply(&tx, Some(extra))?;
        tx.commit()?;
        drop(db);
        self.connection.write_path_stats().request_effect_committed();
        Ok(receipt.commit)
    }
}

impl WorkspaceCommitIntent {
    /// Write `extra` after the ledger, before the resource batch.
    #[allow(dead_code)]
    pub(crate) fn with_extra_rows(mut self, extra: OwnedTransactionWrite) -> Self {
        self.extra = Some(ExtraRows(extra));
        self
    }

    /// The commit closes a workspace and ends no terminal: each terminal of `left_running` (its
    /// public value, with no tab) stays in the terminal catalog, running and with no view, and
    /// the record states it so. The deltas of a removed workspace state a delete for the
    /// terminal of each removed tab (`normalized_workspace_resource_deltas`), which holds only
    /// for a terminal that ends with its tab.
    pub(crate) fn leaving_terminals(mut self, left_running: Vec<Value>) -> Self {
        self.left_running = left_running;
        self
    }

    /// The body of a workspace registry commit inside the caller's
    /// transaction. `extra` (borrowed, local commits only) replaces the
    /// intent's own extra rows.
    pub(super) fn apply(
        &self,
        tx: &Transaction<'_>,
        extra: Option<RegistryTransactionWrite<'_>>,
    ) -> anyhow::Result<WorkspaceCommitReceipt> {
        if let Some(replayed) = self.replayed(tx)? {
            return Ok(replayed);
        }
        self.check_generation()?;
        if let Some(insert) = &self.insert {
            return self.apply_insert(tx, extra, insert);
        }
        let mutation = &self.mutation;
        let fingerprint: &str = &self.fingerprint;
        let expected_revision = self.expected_revision;
        let event_kind: &str = &self.event_kind;
        let workspace_key: &str = &self.workspace_key;
        let workspaces: &[RegistryWorkspace] = &self.workspaces;
        let active_workspace = self.active_workspace.as_ref();
        let result = &self.result;
        let result_json: &str = &self.result_json;
        let project_resource = self.project_resource;
        let previous_topology = &self.previous_topology;

        validate_workspace_key(workspace_key)?;
        validate_registry(workspaces)?;
        if let Some(active_workspace) = active_workspace {
            anyhow::ensure!(
                workspaces.iter().any(|workspace| &workspace.public_id == active_workspace),
                "active workspace is absent from the desired registry: {active_workspace}"
            );
        }
        let (revision, _, written) = commit_workspace_rows_in_transaction(
            tx,
            mutation,
            fingerprint,
            expected_revision,
            event_kind,
            workspace_key,
            workspaces,
            result_json,
        )?;
        // Presentation rows land before the resource batch, so its restated
        // workspaces carry the new identity fields.
        let mut extra_ran = false;
        if let Some(extra) = extra {
            extra(tx)?;
            extra_ran = true;
        } else if let Some(ExtraRows(extra)) = &self.extra {
            extra(tx)?;
            extra_ran = true;
        }
        let previous_resource_revision =
            project_resource.then(|| transaction_resource_revision(tx)).transpose()?;
        let resource_revision = previous_resource_revision
            .map(|revision| {
                revision
                    .checked_add(1)
                    .ok_or_else(|| anyhow::anyhow!("resource revision exhausted"))
            })
            .transpose()?;
        let sqlite_resource_revision = resource_revision
            .map(|revision| {
                i64::try_from(revision).context("resource revision exceeds SQLite integer range")
            })
            .transpose()?;
        if let (Some(previous_topology), Some(sqlite_resource_revision)) =
            (previous_topology.as_ref(), sqlite_resource_revision)
        {
            let active_screens =
                previous_topology.active_screens.iter().cloned().collect::<HashMap<_, _>>();
            let live_workspace_ids = workspaces
                .iter()
                .map(|workspace| workspace.public_id.clone())
                .collect::<HashSet<_>>();
            // Only the workspaces whose row this commit wrote, or that have no
            // live resource row yet: every other one is stored as desired
            // already (its row unchanged, its active screen read from the
            // store), so the patch's prune would drop it after one query
            // each. Restating them all made every create O(workspaces) in
            // queries (#40449: 113 ms per create at 1,000).
            let mut resource_changes = workspaces
                .iter()
                .enumerate()
                .filter(|(_, workspace)| {
                    written.contains(&workspace.key)
                        || !active_screens.contains_key(&workspace.public_id)
                })
                .map(|(position, workspace)| ResourceChange::UpsertWorkspace {
                    workspace: workspace.clone(),
                    position,
                    active_screen: active_screens.get(&workspace.public_id).cloned().flatten(),
                })
                .collect::<Vec<_>>();
            resource_changes.extend(
                previous_topology
                    .active_screens
                    .iter()
                    .filter(|(workspace_id, _)| !live_workspace_ids.contains(workspace_id))
                    .map(|(workspace_id, _)| ResourceChange::TombstoneWorkspace {
                        workspace_id: workspace_id.clone(),
                    }),
            );
            resource_changes.push(ResourceChange::SetWorkspaceOrder {
                workspace_ids: workspaces
                    .iter()
                    .map(|workspace| workspace.public_id.clone())
                    .collect(),
            });
            resource_changes.push(ResourceChange::SetActiveWorkspace {
                workspace_id: active_workspace.cloned(),
            });
            apply_resource_patch(
                tx,
                &ResourcePatch { changes: resource_changes },
                sqlite_resource_revision,
            )?;
        }
        if project_resource {
            if let Some(active_workspace) = active_workspace {
                tx.execute(
                    "INSERT INTO meta(key, value) VALUES('active_workspace_id', ?1)
                     ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                    [active_workspace.as_str()],
                )?;
            } else {
                tx.execute("DELETE FROM meta WHERE key = 'active_workspace_id'", [])?;
            }
        }
        if let Some(resource_revision) = resource_revision {
            tx.execute(
                "UPDATE meta SET value = ?1 WHERE key = 'resource_revision'",
                [resource_revision.to_string()],
            )?;
        }
        if let (
            Some(previous_topology),
            Some(previous_resource_revision),
            Some(sqlite_resource_revision),
            Some(resource_revision),
        ) = (
            previous_topology.as_ref(),
            previous_resource_revision,
            sqlite_resource_revision,
            resource_revision,
        ) {
            insert_resource_mutation(
                tx,
                mutation,
                event_kind,
                fingerprint,
                result_json,
                sqlite_resource_revision,
            )?;
            // Only what the journal does not state already (#32408): each upsert is compared, decorated as the
            // journal writes it, with the public fold read at prepare. The commit's own workspace always goes
            // when extra rows ran (a metadata commit changes only its decorations). With no fold, or one
            // behind this commit's base revision, every workspace is stated, as before.
            //
            // A fold that was lost and started again (each daemon start) holds no workspace. Of the
            // workspaces that it does not hold, the commit states only the ones that it changes: its own
            // workspace, a row that it wrote (new, moved, renamed), a workspace with no resource row yet,
            // and the two ends of a focus move (`focused` is a field of the value). Before, the first workspace commit
            // after a start stated the value of each workspace of the session (826 values for one new
            // workspace); the restatement in parts states the others
            // (`mux/startup_restore/restate_parts.rs`).
            //
            // With a fold at this base, the same set (`changed`) is all that is built: the fold holds the
            // value of every other workspace, whose row this commit did not write, so its upsert is
            // dropped by the prune below, and building it first (a JSON value for each workspace of the
            // session) was most of the cost of a create.
            let stated = self
                .stated_workspaces
                .as_ref()
                .filter(|(fold_revision, _)| *fold_revision == previous_resource_revision)
                .map(|(_, workspaces)| workspaces);
            let keep = extra_ran.then_some(workspace_key);
            let changed = stated.map(|_| {
                #[cfg(test)]
                crate::walk_counters::workspace_list_walked(workspaces.len());
                let resourced = previous_topology
                    .active_screens
                    .iter()
                    .map(|(workspace, _)| workspace)
                    .collect::<HashSet<_>>();
                let mut changed = workspaces
                    .iter()
                    .filter(|workspace| {
                        workspace.key == workspace_key
                            || written.contains(&workspace.key)
                            || !resourced.contains(&workspace.public_id)
                    })
                    .map(|workspace| workspace.public_id.as_str())
                    .collect::<HashSet<_>>();
                let was_active = previous_topology.active_workspace.as_ref();
                if was_active != active_workspace {
                    changed.extend(
                        [was_active, active_workspace]
                            .into_iter()
                            .flatten()
                            .map(WorkspacePublicId::as_str),
                    );
                }
                changed
            });
            let resource_deltas = normalized_workspace_resource_deltas(
                &self.session_id,
                workspaces,
                active_workspace.map(WorkspacePublicId::as_str),
                previous_topology,
                changed.as_ref(),
            )?;
            let resource_deltas = state_terminals_left_running(resource_deltas, &self.left_running);
            let resource_deltas = match (stated, changed.as_ref()) {
                (Some(stated), Some(changed)) => {
                    prune_stated_workspace_upserts(tx, &resource_deltas, stated, changed, keep)?
                }
                _ => resource_deltas,
            };
            append_resource_journal_record(
                tx,
                resource_revision,
                previous_resource_revision,
                &mutation.origin,
                &mutation.id,
                event_kind,
                None,
                result,
                &resource_deltas,
            )?;
            resource_store::prune_resource_mutations(tx)?;
        }
        Ok(WorkspaceCommitReceipt {
            commit: RegistryCommit { revision, result: result.clone(), replayed: false },
            resource_revision,
        })
    }
}

impl WorkspaceCommitIntent {
    /// The receipt of this mutation when the ledger holds it already (a retry): its original
    /// result, nothing written.
    fn replayed(&self, tx: &Transaction<'_>) -> anyhow::Result<Option<WorkspaceCommitReceipt>> {
        let mutation = &self.mutation;
        let Some((stored_fingerprint, stored_result, revision)) = tx
            .query_row(
                "SELECT fingerprint, result_json, committed_revision
                 FROM mutations WHERE origin = ?1 AND mutation_id = ?2",
                params![mutation.origin, mutation.id],
                |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, i64>(2)?))
                },
            )
            .optional()?
        else {
            return Ok(None);
        };
        let ids = StoredIds::load(tx)?;
        if ids.fingerprint(stored_fingerprint)? != self.fingerprint {
            anyhow::bail!(
                "mutation {} from {} was retried with a different payload",
                mutation.id,
                mutation.origin
            );
        }
        Ok(Some(WorkspaceCommitReceipt {
            commit: RegistryCommit {
                revision: u64::try_from(revision)
                    .context("stored mutation revision is negative")?,
                result: serde_json::from_str(&ids.text(stored_result))?,
                replayed: true,
            },
            resource_revision: None,
        }))
    }

    fn check_generation(&self) -> anyhow::Result<()> {
        if let Some(expected) = self.expected_generation.as_deref()
            && expected != self.generation
        {
            anyhow::bail!(
                "workspace generation conflict: expected {expected}, current {}",
                self.generation
            );
        }
        Ok(())
    }
}

/// Add to `deltas` what a workspace commit that moves the active workspace
/// changes below the workspaces: the active screen and its active pane at
/// each end that stays live get a new `focused` (as `focus_deltas` states
/// for a focus change). `before` holds those screens (see
/// `resource_topology_for_workspace_commit`). Without these two upserts per
/// end the journal kept `focused: true` for the screen and the pane of the
/// workspace the focus left, until a later projection had that workspace in
/// its scope: an events client then showed two focused screens.
pub(super) fn push_focus_move_upserts(
    deltas: &mut Vec<Value>,
    before: &ResourceTopologySnapshot,
    live_workspaces: &HashSet<WorkspacePublicId>,
    active_workspace: Option<&str>,
) -> anyhow::Result<()> {
    let previous = before.active_workspace.as_ref().map(WorkspacePublicId::as_str);
    if previous == active_workspace {
        return Ok(());
    }
    let tabs_by_pane = crate::resource_screen::tabs_by_pane(&before.tabs);
    let panes_by_id = crate::resource_screen::panes_by_id(&before.panes);
    for workspace in [previous, active_workspace].into_iter().flatten() {
        let Some(screen) = before
            .active_screens
            .iter()
            .find(|(id, _)| id.as_str() == workspace && live_workspaces.contains(id))
            .and_then(|(_, screen)| screen.as_ref())
            .and_then(|id| before.screens.iter().find(|screen| &screen.public_id == id))
        else {
            continue;
        };
        let focused = active_workspace == Some(workspace);
        let sequence = deltas.len();
        deltas.push(serde_json::json!({
            "kind":"upsert",
            "sequence":sequence,
            "resource":"screen",
            "id":screen.public_id,
            "value":crate::resource_screen::screen_value(
                screen,
                focused,
                &tabs_by_pane,
                &panes_by_id,
            )?,
        }));
        if let Some(pane) = panes_by_id.get(&screen.active_pane) {
            let sequence = deltas.len();
            deltas.push(serde_json::json!({
                "kind":"upsert",
                "sequence":sequence,
                "resource":"pane",
                "id":pane.public_id,
                "value":{
                    "id":pane.public_id,
                    "screen_id":pane.screen_id,
                    "name":pane.name,
                    "focused":focused,
                    "zoomed":screen.zoomed_pane.as_ref() == Some(&pane.public_id),
                },
            }));
        }
    }
    Ok(())
}

/// `deltas` with the upsert of each terminal of `left_running` (a public value, with its `id`)
/// where they state its delete, one time for a terminal that 2 removed tabs showed, and each
/// change numbered again. A terminal that `deltas` do not delete is not stated.
fn state_terminals_left_running(deltas: Value, left_running: &[Value]) -> Value {
    if left_running.is_empty() {
        return deltas;
    }
    let changes = match deltas {
        Value::Array(changes) => changes,
        other => return other,
    };
    let left = left_running
        .iter()
        .filter_map(|value| Some((value.get_str("id")?, value)))
        .collect::<HashMap<_, _>>();
    let mut stated = HashSet::new();
    let mut kept = Vec::with_capacity(changes.len());
    for change in changes {
        let deleted = (change.get_str("kind") == Some("delete")
            && change.get_str("resource") == Some("terminal"))
        .then(|| change.get_str("id").and_then(|id| left.get_key_value(id)))
        .flatten();
        let mut change = match deleted {
            Some((id, _)) if !stated.insert(*id) => continue,
            Some((id, value)) => serde_json::json!({
                "kind":"upsert",
                "sequence":0,
                "resource":"terminal",
                "id":id,
                "value":value,
            }),
            None => change,
        };
        if let Some(object) = change.as_object_mut()
            && object.contains_key("sequence")
        {
            object.insert("sequence".into(), Value::from(kept.len()));
        }
        kept.push(change);
    }
    Value::Array(kept)
}

/// `deltas` without the workspace upserts whose decorated value `stated` holds already (the public fold:
/// what the journal states), and without the ones of a workspace that `stated` does not hold and that this
/// commit did not change (`changed`, public ids). Every other change stays, renumbered. `keep` (a
/// workspace key) is never dropped.
fn prune_stated_workspace_upserts(
    tx: &Transaction<'_>,
    deltas: &Value,
    stated: &HashMap<String, StatedDigests>,
    changed: &HashSet<&str>,
    keep: Option<&str>,
) -> anyhow::Result<Value> {
    let raw = deltas.as_array().context("resource deltas are not an array")?;
    // An upsert whose own fields the journal states already is dropped before it is decorated:
    // its decorations (presentation, kind, folder, creator) are journaled by the commits that
    // write them (state/values.rs `fresh_upserts`), and this commit writes none of another
    // workspace's. Decorating every workspace made each create read the whole session (#40449).
    let candidates = raw
        .iter()
        .filter(|change| {
            !(is_workspace_upsert(change)
                && (raw_upsert_stated(change, stated, keep)
                    || raw_upsert_not_owed(change, stated, changed)))
        })
        .cloned()
        .collect::<Vec<_>>();
    let mut decorated = Value::Array(candidates.clone());
    crate::state::values::decorate_changes(tx, &mut decorated)?;
    let changes = decorated.as_array().context("resource deltas are not an array")?;
    let mut kept = Vec::with_capacity(candidates.len());
    for (change, decorated_change) in candidates.iter().zip(changes) {
        if is_workspace_upsert(change) {
            let id = change.get_str("id").unwrap_or_default();
            let value = decorated_change.get("value").unwrap_or(&Value::Null);
            let own = keep.is_some_and(|key| {
                value.pointer("/extra/key").and_then(Value::as_str) == Some(key)
            });
            if !own && stated.get(id).is_some_and(|stated| workspace_value_stated(stated, value)) {
                continue;
            }
        }
        let mut change = change.clone();
        if let Some(object) = change.as_object_mut()
            && object.contains_key("sequence")
        {
            object.insert("sequence".into(), Value::from(kept.len()));
        }
        kept.push(change);
    }
    Ok(Value::Array(kept))
}

fn is_workspace_upsert(change: &Value) -> bool {
    change.get_str("kind") == Some("upsert") && change.get_str("resource") == Some("workspace")
}

/// Whether this raw workspace upsert is of a workspace that `stated` does not hold and that the commit
/// did not change: the commit does not owe its value (see the caller).
fn raw_upsert_not_owed(
    change: &Value,
    stated: &HashMap<String, StatedDigests>,
    changed: &HashSet<&str>,
) -> bool {
    change.get_str("id").is_some_and(|id| !stated.contains_key(id) && !changed.contains(id))
}

/// Whether `stated` holds every field of this raw (undecorated) workspace upsert, its
/// `extra` fields included, so the upsert decorated would equal what the journal states.
/// The upsert of the workspace keyed `keep` is never dropped here.
fn raw_upsert_stated(
    change: &Value,
    stated: &HashMap<String, StatedDigests>,
    keep: Option<&str>,
) -> bool {
    let Some(value) = change.get("value").and_then(Value::as_object) else { return false };
    let Some(stated) = change.get_str("id").and_then(|id| stated.get(id)) else {
        return false;
    };
    if keep.is_some_and(|key| stated.has_workspace_key(key)) {
        return false;
    }
    stated.holds_fields(value)
}
