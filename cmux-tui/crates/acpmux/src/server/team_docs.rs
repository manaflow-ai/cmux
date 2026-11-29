//! RFD 0170 shared-document RPCs (`cmux_team_messaging::doc_store`; the store is
//! `hub/team_docs.rs`): `team/docs` lists the documents the calling principal can read, and
//! `team/doc` creates one or acts on one (open with a presence lease, leave, propose, accept,
//! reject, withdraw, edit, grant, revoke, request access, approve, decline) and answers its page.
//!
//! Behind the same gate as the rest of team messaging (`team.rs` `authorize`, so
//! `meshRelay.teamMessaging`). The rules live in the crate; this file reads params, finds the
//! viewer in the published team directory and answers the crate's typed page (camelCase). A page
//! says what the viewer may do, so a view never decides it.

use super::*;
use cmux_team_messaging::doc_store::{DocAction, DocStore, DocStoreError, NewDoc, World};
use cmux_team_messaging::shared_doc::MAX_DOC_BYTES;

/// The largest params read, in bytes of JSON: a whole document body and room for the rest.
pub(crate) const MAX_PARAMS_BYTES: usize = MAX_DOC_BYTES * 2 + 16 * 1024;

/// The answer to `method` if it is one of the document RPCs; None for every other method.
pub(super) fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    method: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(method, crate::rpc::method::MUX_TEAM_DOCS | crate::rpc::method::MUX_TEAM_DOC) {
        return None;
    }
    let view = hub.team_view();
    let now = crate::store::now_ms();
    Some(hub.team_docs().with(|store| {
        answer(view.as_deref(), store, conn.is_person(), conn.caller(), method, params, now)
    }))
}

/// One document call for the connection that is `person` or runs in session `caller`.
pub(crate) fn answer(
    view: Option<&crate::hub::TeamView>,
    store: &mut DocStore,
    person: bool,
    caller: Option<&str>,
    method: &str,
    params: &Value,
    now_ms: u64,
) -> Result<Value, RpcError> {
    let view = view.ok_or_else(|| {
        RpcError::invalid_params("the team directory is not read yet: no address book from the hub")
            .with_data(json!({"reason": "team_directory_unavailable"}))
    })?;
    let viewer = view.viewer(person, caller).ok_or_else(|| {
        RpcError::invalid_params("this connection is not a principal of the team directory")
            .with_data(json!({"reason": "team_directory_unknown_viewer"}))
    })?;
    if serde_json::to_vec(params).map_or(true, |b| b.len() > MAX_PARAMS_BYTES) {
        return Err(refused(DocStoreError::Bad("params are too large")));
    }
    let world = World { teams: &view.teams, spaces: &view.spaces, principals: &view.principals };
    let text = |name: &str| params.get(name).and_then(Value::as_str);
    let mut body = if method == crate::rpc::method::MUX_TEAM_DOCS {
        let docs =
            store.list(world, viewer, text("spaceId"), text("threadId"), text("sessionId"), now_ms);
        json!({"docs": docs})
    } else if let Some(raw) = params.get("create") {
        let new: NewDoc =
            serde_json::from_value(raw.clone()).map_err(|e| bad_shape("create", e))?;
        to_value(store.create(world, viewer, new, now_ms).map_err(refused)?)?
    } else {
        let id = text("docId").ok_or_else(|| {
            RpcError::invalid_params("docId (or create) is required")
                .with_data(json!({"reason": "doc_bad_param"}))
        })?;
        let action: DocAction = match params.get("action") {
            None | Some(Value::Null) => {
                DocAction::Open { conn_id: None, lease_ms: None, known_revision: None }
            }
            Some(raw) => serde_json::from_value(raw.clone()).map_err(|e| bad_shape("action", e))?,
        };
        to_value(store.act(world, viewer, id, action, now_ms).map_err(refused)?)?
    };
    if let Value::Object(map) = &mut body {
        map.insert("generation".into(), json!(view.generation));
    }
    Ok(body)
}

fn to_value(v: impl serde::Serialize) -> Result<Value, RpcError> {
    serde_json::to_value(v).map_err(|e| RpcError::internal(e.to_string()))
}

fn bad_shape(name: &str, e: serde_json::Error) -> RpcError {
    RpcError::invalid_params(format!("{name}: {e}")).with_data(json!({"reason": "doc_bad_param"}))
}

fn refused(e: DocStoreError) -> RpcError {
    RpcError::invalid_params(e.to_string()).with_data(json!({"reason": e.reason()}))
}
