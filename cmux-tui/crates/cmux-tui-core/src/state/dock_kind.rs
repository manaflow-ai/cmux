//! `workspace-kind-dock-v1`: the workspace behind a window's Dock panel
//! (Toggle Right Dock, plans/cmux-next/docked-workspace-DESIGN.md "The Dock
//! sidebar") has kind `dock`. It is window chrome, not a workspace the person
//! made: the raw tree names its kind, and `workspace.list` (the CLI, MCP and
//! SDKs), the Mac's sidebar and the phone's Workspaces list leave it out.
//!
//! A window's Dock is an ordinary daemon workspace (W3 of the design: the
//! daemon cannot tell it apart). Before this kind, only the Mac's own window
//! record knew which workspace was the Dock panel (`docks[].sidebar_panel`),
//! so every other reader of the workspace list showed a "Dock" workspace
//! (cmux iOS listed it as a workspace row).
//!
//! Two writes mark it:
//! - `workspace.create {kind: "dock"}`: the creation commit writes the kind
//!   row (`EmptyWorkspaceMark::Dock`), as for home and app workspaces.
//! - A window record put or patch whose `docks` names a Dock panel
//!   (`sidebar_panel: true`) marks that workspace when it is live and has no
//!   kind yet, in the record's own commit ([`mark_panels`]). That is how a
//!   Dock made before the kind (or by an app that does not send it) gets it;
//!   nothing is closed or deleted. A workspace docked by hand (Dock Workspace
//!   Left/Right/Top/Bottom) has no `sidebar_panel` and stays a normal,
//!   listed workspace.

use std::collections::HashSet;

use rusqlite::{OptionalExtension, Transaction};

use serde_json::Value;

use crate::WorkspaceId;
use crate::mux::*;

pub(crate) const CAPABILITY: &str = "workspace-kind-dock-v1";

/// The workspace keys a window record's `docks` names as Dock panels
/// (`sidebar_panel: true`), in record order.
pub(crate) fn panel_keys(record: &Value) -> Vec<&str> {
    let Some(docks) = record.get("docks").and_then(Value::as_array) else { return Vec::new() };
    docks
        .iter()
        .filter(|dock| dock.get("sidebar_panel").and_then(Value::as_bool) == Some(true))
        .filter_map(|dock| dock.get("workspace_key").and_then(Value::as_str))
        .collect()
}

/// Marks each live workspace that `record` names as a Dock panel and that
/// has no kind yet (`known`: the Dock panels the daemon knows already, which
/// are skipped without a read). Answers the keys it marked.
pub(crate) fn mark_panels(
    transaction: &Transaction<'_>,
    record: &Value,
    known: &HashSet<String>,
) -> anyhow::Result<Vec<String>> {
    let mut marked = Vec::new();
    for key in panel_keys(record) {
        if known.contains(key) || marked.iter().any(|done| done == key) {
            continue;
        }
        let public_id: Option<String> = transaction
            .query_row(
                "SELECT public_id FROM resource_workspaces
                 WHERE workspace_key = ?1 AND deleted_revision IS NULL",
                [key],
                |row| row.get(0),
            )
            .optional()?;
        let Some(public_id) = public_id else { continue };
        if crate::state::home_store::mark_workspace_dock(transaction, &public_id, key)? {
            marked.push(key.to_string());
        }
    }
    Ok(marked)
}

impl Mux {
    /// After a window record commit marked `keys` as Dock panels: the raw
    /// tree reads their kind from the presentation snapshot, and each
    /// client re-reads the workspace (`workspace-presentation-changed`).
    pub(crate) fn publish_dock_panels(&self, keys: Vec<String>) {
        if keys.is_empty() {
            return;
        }
        self.patch_presentation(|snapshot| snapshot.dock_workspaces.extend(keys.iter().cloned()));
        let ids: Vec<WorkspaceId> = self.with_state(|state| {
            keys.iter()
                .filter_map(|key| {
                    Some(state.workspaces.get(state.workspace_index_by_key(key)?)?.id)
                })
                .collect()
        });
        for id in ids {
            self.emit(MuxEvent::WorkspacePresentationChanged(id));
        }
    }
}

/// The mark of a stored `workspace.create` intent's fields (the router
/// checked them when it took the request).
pub(crate) fn intent_mark(fields: &Value) -> anyhow::Result<super::home_store::EmptyWorkspaceMark> {
    let mark = fields.as_object().map(super::home_store::EmptyWorkspaceMark::of_create).transpose();
    Ok(mark.map_err(anyhow::Error::msg)?.unwrap_or_default())
}
