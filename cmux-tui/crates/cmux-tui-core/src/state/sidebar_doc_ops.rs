//! The `sidebar.*` wire methods (`sidebar-doc-v1`, CONTRACT.md "Wire"): each
//! mutation is one list of reducer ops committed on the state commit path
//! (rows, replay record and one `session.events` batch with a
//! `state_upsert`/`state_delete` per changed `sidebar_item` and
//! `sidebar_section`, plus the `sidebar_doc` change `{revision,
//! previous_revision, idempotency_key}`). The result is `{revision,
//! inverse}`; `sidebar.apply {ops: inverse}` undoes it (and returns the
//! redo). A refusal is `validation.invalid` with the reducer's reason
//! (`cross_machine`, `provider_owned`, `nesting`, ...) and writes nothing.
//!
//! When Pinned changes, the batch also restates the old `sidebar_layout`
//! (its `sec_pinned` tiles are the Pinned items). The changed items are
//! written back to the old personal rows and groups
//! ([`crate::state::sidebar_doc_sync::write_back`]) and `personal_revision`
//! advances, so clients of `sidebar-layout-v1` and `profiles-v1` follow.
//!
//! `reset` and `unpin` also close this machine's placed workspaces that are
//! no longer open ([`closes_for_reset`]): Pinned and custom sections kept
//! them, and the machine sections a reset or an unpin moves them into do
//! not. The close removes the groups it empties there, as closing the last
//! workspace does.

use std::collections::HashSet;

use rusqlite::Connection;
use serde_json::{Map, json};

use cmux_layout_reducer::sidebar_doc::reduce::{self, Applied};
use cmux_layout_reducer::sidebar_doc::{
    Doc, Item, Op, PINNED_SECTION_ID, Target, WorkspaceRef, machine_section_id,
};
use cmux_tui_util::user_settings::NewWorkspacePlacement;

use crate::mux::*;
use crate::state::commit::StateEffects;
use crate::state::prelude::*;
use crate::state::sidebar_doc_legacy::{mint_item_id, project_layout};
use crate::state::sidebar_doc_store as store;
use crate::state::sidebar_layout_store as layout_store;
use crate::state::store::{StateChanges, StateCommit, state_upsert};
use crate::workspace_registry::personal_store::commit_personal;

/// The largest request a client may send.
const MAX_OPS_BYTES: usize = 256 * 1024;
const MAX_OPS: usize = 500;

/// The reducer ops of one `sidebar.*` mutation's fields.
pub(crate) fn ops_of(operation: &str, fields: &Map<String, Value>) -> anyhow::Result<Vec<Op>> {
    anyhow::ensure!(
        serde_json::to_string(fields)?.len() <= MAX_OPS_BYTES,
        "bad request: request exceeds {MAX_OPS_BYTES} bytes"
    );
    if operation == "sidebar.apply" {
        let ops = fields.get("ops").cloned().unwrap_or_default();
        let ops: Vec<Op> = serde_json::from_value(ops)
            .map_err(|error| anyhow::anyhow!("bad request: ops: {error}"))?;
        anyhow::ensure!(ops.len() <= MAX_OPS, "bad request: too_many");
        return client_ops(ops);
    }
    let tag = operation.strip_prefix("sidebar.").context("not a sidebar operation")?;
    let mut object = fields.clone();
    object.insert("op".into(), Value::String(tag.into()));
    let op: Op = serde_json::from_value(Value::Object(object))
        .map_err(|error| anyhow::anyhow!("bad request: {error}"))?;
    client_ops(vec![op])
}

/// A client's ops, without `machine.forget`: only the daemon's
/// `forget-session` forgets a machine (it never names this Mac), so no
/// client can drop a live machine's section and placements.
fn client_ops(ops: Vec<Op>) -> anyhow::Result<Vec<Op>> {
    anyhow::ensure!(
        !ops.iter().any(|op| matches!(op, Op::MachineForget { .. })),
        "bad request: machine.forget is forget-session's"
    );
    Ok(ops)
}

/// When `ops` hold a `reset` or an `unpin`, append a `close` of this machine's placed
/// workspaces that are not open (a reset or an unpin moves them from Pinned
/// or a custom section into their machine section, which does not keep
/// closed items).
pub(crate) fn closes_for_reset(
    connection: &Connection,
    doc: &Doc,
    ops: &mut Vec<Op>,
) -> anyhow::Result<()> {
    if !returns_closed_items(ops) || !crate::state::store::state_tables_ready(connection)? {
        return Ok(());
    }
    let local = crate::state::values::local_registry_id(connection)?;
    let open: HashSet<String> = {
        let mut statement = connection
            .prepare("SELECT public_id FROM resource_workspaces WHERE deleted_revision IS NULL")?;
        statement.query_map([], |row| row.get::<_, String>(0))?.collect::<Result<_, _>>()?
    };
    let refs: Vec<WorkspaceRef> = doc
        .items_unordered()
        .filter_map(|item| item.body.workspace())
        .filter(|reference| {
            reference.session_id == local && !open.contains(&reference.workspace_id)
        })
        .cloned()
        .collect();
    if !refs.is_empty() {
        ops.push(Op::Close { refs });
    }
    Ok(())
}

/// Take this machine's closed workspaces out of each `adopt` that would place
/// them in a section that does not keep closed items (a machine section).
/// `adopt` places live workspaces. A client's tree can be older than a
/// close: the app's document mirror hears of the close first, sees live
/// workspaces "the document lacks" and asks to adopt them. Placing them again
/// left an item for a closed workspace, and the write-back of that item took
/// the group and the place from the personal row the close kept for Reopen
/// Closed: the workspace came back outside its group, and a group the close
/// had emptied was recorded with no member, so its Undo brought it back empty.
pub(crate) fn drop_closed_adopts(
    connection: &Connection,
    doc: &Doc,
    ops: &mut [Op],
) -> anyhow::Result<()> {
    if !ops.iter().any(|op| matches!(op, Op::Adopt { .. }))
        || !crate::state::store::state_tables_ready(connection)?
    {
        return Ok(());
    }
    let local = crate::state::values::local_registry_id(connection)?;
    for op in ops.iter_mut() {
        let Op::Adopt { refs, to } = op else { continue };
        // A target section the document does not hold yet is left to the
        // reducer; Pinned and custom sections keep closed items.
        let keeps_closed = to
            .as_ref()
            .is_some_and(|to| doc.section(&to.section).is_none_or(|section| section.keeps_closed));
        if keeps_closed {
            continue;
        }
        let mut live = Vec::with_capacity(refs.len());
        for reference in refs.drain(..) {
            if reference.session_id != local || !is_closed(connection, &reference.workspace_id)? {
                live.push(reference);
            }
        }
        *refs = live;
    }
    Ok(())
}

/// Put another machine's new workspaces where `workspaces.newPlacement` puts
/// every new workspace: first in their machine section under `top` (the
/// default) and `afterCurrent` (the current workspace is this machine's),
/// last under `bottom`. This daemon writes no personal row for another
/// machine's create, so the app adopts it once it shows live and unplaced;
/// an adopt with no target placed it at the end of its section (Lawrence
/// 2026-11-12: "by default all new workspaces should go to the top"). A
/// machine's first adopt (no section yet) keeps that machine's order. This
/// machine's own workspaces are placed from their personal rows. The app adopts
/// every unplaced workspace at once, so one adopt can hold several machines'
/// refs, or a new one beside one placed already: each machine's new refs are
/// placed on their own (cmux#47677: such a batch listed a new Cloud workspace last).
pub(crate) fn place_remote_adopts(
    connection: &Connection,
    doc: &Doc,
    ops: &mut Vec<Op>,
    placement: NewWorkspacePlacement,
) -> anyhow::Result<()> {
    if placement == NewWorkspacePlacement::Bottom
        || !ops.iter().any(|op| matches!(op, Op::Adopt { to: None, .. }))
        || !crate::state::store::state_tables_ready(connection)?
    {
        return Ok(());
    }
    let local = crate::state::values::local_registry_id(connection)?;
    let mut placed = Vec::with_capacity(ops.len());
    for op in ops.drain(..) {
        let refs = match op {
            Op::Adopt { refs, to: None } => refs,
            other => {
                placed.push(other);
                continue;
            }
        };
        // Each machine's new refs whose section exists go first in it, newest
        // first as a create lists them (the app adopts in the order the
        // machine made them); the rest keep the reducer's own placement.
        let mut rest = Vec::new();
        let mut firsts: Vec<(String, Vec<WorkspaceRef>)> = Vec::new();
        for reference in refs {
            let session = reference.session_id.clone();
            if session == local
                || doc.workspace_item(&reference).is_some()
                || doc.section(&machine_section_id(&session)).is_none()
            {
                rest.push(reference);
            } else if let Some((_, group)) = firsts.iter_mut().find(|(id, _)| *id == session) {
                group.push(reference);
            } else {
                firsts.push((session, vec![reference]));
            }
        }
        if !rest.is_empty() || firsts.is_empty() {
            placed.push(Op::Adopt { refs: rest, to: None });
        }
        for (session, mut refs) in firsts {
            refs.reverse();
            let section = machine_section_id(&session);
            placed.push(Op::Adopt {
                refs,
                to: Some(Target { index: Some(0), ..Target::end(&section) }),
            });
        }
    }
    *ops = placed;
    Ok(())
}

/// Whether workspace `id` of this machine closed (its row is tombstoned). An
/// id the registry does not know is not closed: the reducer decides on it.
fn is_closed(connection: &Connection, id: &str) -> anyhow::Result<bool> {
    use rusqlite::OptionalExtension;
    Ok(connection
        .query_row(
            "SELECT 1 FROM resource_workspaces
             WHERE public_id = ?1 AND deleted_revision IS NOT NULL",
            [id],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Whether `ops` can move closed workspaces out of a section that keeps them
/// (Pinned, custom) into a machine section, which does not.
fn returns_closed_items(ops: &[Op]) -> bool {
    ops.iter().any(|op| matches!(op, Op::Reset | Op::Unpin { .. }))
}

/// Whether a commit changed what Pinned shows (an item that is in Pinned,
/// or was at its top level), so the old `sidebar_layout` projection must be
/// restated.
fn touches_pinned(applied: &Applied) -> bool {
    let was_pinned = |item: &Item| item.section == PINNED_SECTION_ID && item.parent.is_none();
    applied.changes.items.iter().any(|item| item.section == PINNED_SECTION_ID)
        || applied.previous_items.values().flatten().any(was_pinned)
        || applied.changes.sections.iter().any(|section| section.id == PINNED_SECTION_ID)
        || applied.changes.deleted_sections.iter().any(|id| id == PINNED_SECTION_ID)
}

/// `op`'s wire name (`move`, `item.update`, ...), for the refusal log.
fn op_kind(op: &Op) -> String {
    serde_json::to_value(op)
        .ok()
        .and_then(|value| value.get("op")?.as_str().map(str::to_owned))
        .unwrap_or_default()
}

impl Mux {
    /// Take a forgotten machine's rows out of the sidebar document
    /// ([`Op::MachineForget`]): its machine section with everything in it,
    /// and every placement of its workspaces in Pinned and custom sections.
    /// `forget-session` runs it, so a machine that is gone for good (a
    /// deleted Cloud machine, a forgotten SSH computer or server) leaves no
    /// section behind (issue 74711: 55 sections of deleted Cloud machines).
    /// This machine's own session is never forgotten here. `None` when the
    /// store has no document.
    pub(crate) fn state_sidebar_forget_machine(
        &self,
        session: &str,
    ) -> anyhow::Result<Option<StateCommit>> {
        if !self.read_registry_state(store::is_migrated)? {
            return Ok(None);
        }
        let operation = "sidebar.machine.forget";
        let fingerprint = json!({"operation": operation, "session_id": session});
        let session = session.to_string();
        self.commit_sidebar_ops(
            &WorkspaceMutation::daemon_local(operation),
            operation,
            &fingerprint,
            move |transaction, _| {
                let local = crate::state::values::local_registry_id(transaction)?;
                if session == local {
                    return Ok(Vec::new());
                }
                Ok(vec![Op::MachineForget { session_id: session }])
            },
        )
        .map(Some)
    }

    /// Commit `ops` of `operation` under `mutation`'s idempotency key.
    pub(crate) fn state_sidebar_apply(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fields: &Map<String, Value>,
    ) -> anyhow::Result<StateCommit> {
        let ops = ops_of(operation, fields)?;
        let fingerprint = json!({"operation": operation, "fields": fields});
        self.commit_sidebar_ops(mutation, operation, &fingerprint, |_, _| Ok(ops))
    }

    /// Commit the reducer ops `ops_for` gives for the current document (read
    /// in the commit's transaction, after the old writes are synced) under
    /// `mutation`'s idempotency key and `fingerprint`: the rows, the
    /// `session.events` batch and the write-back to the old personal rows,
    /// as every `sidebar.*` mutation does. The result is `{revision, inverse}`.
    pub(crate) fn commit_sidebar_ops(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        ops_for: impl FnOnce(&rusqlite::Transaction<'_>, &Doc) -> anyhow::Result<Vec<Op>>,
    ) -> anyhow::Result<StateCommit> {
        let key = mutation.id.clone();
        self.commit_state(
            mutation,
            operation,
            fingerprint,
            None,
            StateEffects::EVENTS_ONLY,
            |transaction, _| {
                // Old writes first (normally none are pending).
                crate::state::sidebar_doc_sync::sync_from_legacy(transaction)?;
                // A migration that failed at open (logged, retried at the
                // next open) leaves no document to change.
                anyhow::ensure!(
                    store::is_migrated(transaction)?,
                    "sidebar document unavailable: its migration did not complete"
                );
                store::with_doc_mut(transaction, |doc| {
                    let mut ops = ops_for(transaction, doc)?;
                    drop_closed_adopts(transaction, doc, &mut ops)?;
                    place_remote_adopts(
                        transaction,
                        doc,
                        &mut ops,
                        NewWorkspacePlacement::current(),
                    )?;
                    closes_for_reset(transaction, doc, &mut ops)?;
                    anyhow::ensure!(
                        !reduce::changes_app_kind(doc, &ops),
                        "bad request: {}",
                        cmux_layout_reducer::sidebar_doc::Refusal::InvalidValue.as_str()
                    );
                    let previous_revision = doc.revision;
                    let mut mint = mint_item_id;
                    let applied =
                        reduce::apply_in_place(doc, &ops, &mut mint).map_err(|refusal| {
                            // The app shows this only for the person's own change; the log keeps every
                            // refusal with its key and op kinds, so one can be read back after the fact.
                            let kinds: Vec<String> = ops.iter().map(op_kind).collect();
                            eprintln!(
                                "cmux-tui: sidebar change {key} refused: {} (ops {kinds:?})",
                                refusal.as_str()
                            );
                            anyhow::anyhow!("bad request: {}", refusal.as_str())
                        })?;
                    let result = json!({
                        "revision": doc.revision.to_string(),
                        "inverse": applied.inverse,
                    });
                    if applied.changes.is_empty() {
                        return Ok(StateChanges::new(result, Vec::new()));
                    }
                    let mut events = store::write_changes(
                        transaction,
                        previous_revision,
                        doc.revision,
                        &applied.changes,
                        Some(&key),
                    )?;
                    let pinned = touches_pinned(&applied);
                    if pinned {
                        let layout = project_layout(&layout_store::document(transaction)?, doc);
                        let value = layout_store::snapshot_value(&layout)?;
                        events.push(state_upsert(layout_store::RESOURCE, layout_store::ID, value));
                    }
                    // Old readers (the TUI, iOS) follow through the personal
                    // rows and `personal-changed`.
                    let wrote =
                        crate::state::sidebar_doc_sync::write_back(transaction, doc, &applied)?;
                    if wrote || pinned {
                        commit_personal(
                            transaction,
                            "personal.sidebar_doc.updated",
                            Vec::new(),
                            &json!({"revision": doc.revision}),
                        )?;
                    }
                    Ok(StateChanges::new(result, events))
                })
            },
        )
    }
}

#[cfg(test)]
#[path = "sidebar_doc_ops_tests.rs"]
mod tests;
