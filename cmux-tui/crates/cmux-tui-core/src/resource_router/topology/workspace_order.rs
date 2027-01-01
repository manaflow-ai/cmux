//! `workspace.list {order}` (`personal-mixed-order-v1`). With the sidebar
//! document (`sidebar-doc-v1`) the default and `personal` are the
//! document's order of this machine's workspaces (one order with the
//! sidebar, see `state::sidebar_doc_order`); `session` stays the session
//! order. Without the document the default is the session order and
//! `personal` the personal sidebar order (loose workspaces and each group's
//! members at the group's slot), then the workspaces without a personal
//! row, in session order. A window's Dock panel (`kind: "dock"`) is never
//! listed.

use super::*;
use cmux_json::JsonSet as _;
use cmux_tui_util::sort::SliceSortErased as _;

/// `workspace.create {kind}` (`workspace-kind-dock-v1`), checked before
/// either creation path commits.
pub(super) fn create_mark(
    fields: &serde_json::Map<String, Value>,
) -> Result<crate::state::home_store::EmptyWorkspaceMark, ResourceError> {
    crate::state::home_store::EmptyWorkspaceMark::of_create(fields)
        .map_err(|reason| validation_error(reason, json!({"field": "kind"})))
}

pub(super) fn list_workspaces(
    mux: &Arc<Mux>,
    request: &ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    // The workspaces alone, not the whole session snapshot filtered: the
    // session scope keeps every workspace (`SnapshotPathIndex::contains`).
    mux.resolve_resource_path(ResourceTarget::Session, &request.selectors)?;
    let listed = Value::Array(crate::resource_api::public_workspaces(mux)?);
    let pinned = request.fields.get("pinned").and_then(Value::as_bool);
    let order = optional_string(&request.fields, "order")?;
    let session_order = order.as_deref() == Some("session");
    let personal = match order.as_deref() {
        Some("session") => false,
        None => false,
        Some("personal") => true,
        Some(other) => {
            return Err(validation_error(
                "order must be session or personal",
                json!({"field":"order","value":other}),
            ));
        }
    };
    let Value::Array(mut workspaces) = listed else { return Ok(listed) };
    // `workspace-kind-dock-v1`: a window's Dock panel is no workspace of the
    // list (state/dock_kind.rs); `workspace.get` still reads it by id.
    workspaces.retain(|workspace| !is_dock_panel(workspace));
    // Committed rows on the read-only connection, as the list itself: no
    // wait for a writer that holds the registry lock.
    let document_order = crate::resource_api::read_committed_registry(mux, |connection, _| {
        crate::state::sidebar_doc_order::document_order(connection)
    })
    .map_err(crate::resource_api::operation_failed)?;
    if let Some(order) = document_order {
        crate::state::sidebar_doc_order::sort_workspaces(
            &mut workspaces,
            "id",
            &order,
            crate::user_settings::NewWorkspacePlacement::current(),
        );
    } else if personal {
        let order = crate::resource_api::read_committed_registry(mux, |connection, _| {
            crate::state::sidebar_doc_legacy::workspace_order(connection)
        })
        .map_err(crate::resource_api::operation_failed)?;
        let rank = order
            .iter()
            .enumerate()
            .map(|(rank, id)| (id.as_str(), rank))
            .collect::<HashMap<_, _>>();
        workspaces.sort_by_key_erased(|workspace| {
            workspace["id"].as_str().and_then(|id| rank.get(id).copied()).unwrap_or(usize::MAX)
        });
    }
    for (position, workspace) in workspaces.iter_mut().enumerate() {
        workspace.set("sidebar_position", json!(position));
    }
    if session_order {
        workspaces.sort_by_key_erased(|workspace| workspace["index"].as_u64());
    }
    if let Some(pinned) = pinned {
        workspaces.retain(|workspace| workspace["pinned"].as_bool().unwrap_or(false) == pinned);
    }
    Ok(Value::Array(workspaces))
}

/// Whether a `workspace.list` row is a window's Dock panel (`extra.kind`).
pub(super) fn is_dock_panel(workspace: &Value) -> bool {
    workspace["extra"]["kind"].as_str() == Some(crate::state::home_store::DOCK_KIND)
}
