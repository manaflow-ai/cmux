//! JSON-RPC handlers for the persistent local artifact store (`artifact_store.rs`):
//! - `artifact/create`
//! - `artifact/update`
//! - `artifact/list`
//! - `artifact/get`
//! - `artifact/delete`
//! - `artifact/export`
//!
//! Available to local person clients and local agent sessions; refused on remote WebSocket /
//! peer connections, matching `server/goal.rs`.

use std::path::PathBuf;
use std::sync::Arc;

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use serde_json::{Value, json};

use super::{Conn, str_param};
use crate::artifact_store::{
    ArtifactKind, CreateArtifactInput, ListArtifactsFilter, UpdateArtifactInput,
};
use crate::hub::Hub;
use crate::rpc::{RpcError, method};

/// Reply to an `artifact/*` method, or `None` for any other method.
pub(super) fn dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(
        m,
        method::ARTIFACT_CREATE
            | method::ARTIFACT_UPDATE
            | method::ARTIFACT_LIST
            | method::ARTIFACT_GET
            | method::ARTIFACT_DELETE
            | method::ARTIFACT_EXPORT
    ) {
        return None;
    }
    if conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        ))));
    }
    Some(handle(hub, conn, m, params))
}

fn handle(hub: &Hub, conn: &Conn, m: &str, params: &Value) -> Result<Value, RpcError> {
    match m {
        method::ARTIFACT_CREATE => handle_create(hub, conn, params),
        method::ARTIFACT_UPDATE => handle_update(hub, params),
        method::ARTIFACT_LIST => handle_list(hub, conn, params),
        method::ARTIFACT_GET => handle_get(hub, params),
        method::ARTIFACT_DELETE => handle_delete(hub, params),
        method::ARTIFACT_EXPORT => handle_export(hub, params),
        _ => Err(RpcError::method_not_found(m)),
    }
}

fn parse_kind(params: &Value) -> Result<Option<ArtifactKind>, RpcError> {
    match str_param(params, "kind") {
        None => Ok(None),
        Some(raw) => ArtifactKind::parse(raw)
            .map(Some)
            .ok_or_else(|| RpcError::invalid_params(format!("unsupported artifact kind `{raw}`"))),
    }
}

fn parse_payload(params: &Value) -> Result<Option<Vec<u8>>, RpcError> {
    let text = str_param(params, "content");
    let b64 = str_param(params, "contentBase64");
    if text.is_some() && b64.is_some() {
        return Err(RpcError::invalid_params("provide either content or contentBase64, not both"));
    }
    if let Some(t) = text {
        return Ok(Some(t.as_bytes().to_vec()));
    }
    if let Some(encoded) = b64 {
        let bytes = BASE64
            .decode(encoded.trim())
            .map_err(|e| RpcError::invalid_params(format!("invalid contentBase64: {e}")))?;
        return Ok(Some(bytes));
    }
    Ok(None)
}

fn parse_u32_param(params: &Value, key: &str) -> Result<Option<u32>, RpcError> {
    match params.get(key).filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(v) => {
            v.as_u64().and_then(|n| u32::try_from(n).ok()).filter(|n| *n > 0).map(Some).ok_or_else(
                || RpcError::invalid_params(format!("{key} must be a positive integer")),
            )
        }
    }
}

fn handle_create(hub: &Hub, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let session_id = str_param(params, "sessionId")
        .or_else(|| conn.caller())
        .map(str::to_owned)
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
    let input = CreateArtifactInput {
        id: str_param(params, "id").map(str::to_owned),
        session_id,
        workspace_id: str_param(params, "workspaceId").map(str::to_owned),
        title: str_param(params, "title").map(str::to_owned),
        kind: parse_kind(params)?,
        mime_type: str_param(params, "mimeType").map(str::to_owned),
        pinned: params.get("pinned").and_then(Value::as_bool).unwrap_or(false),
        source_path: str_param(params, "sourcePath").map(PathBuf::from),
        content: parse_payload(params)?,
        note: str_param(params, "note").map(str::to_owned),
    };
    let record = hub
        .artifacts()
        .create(input)
        .map_err(|e| RpcError::invalid_params(format!("artifact/create: {e:#}")))?;
    Ok(json!({ "artifact": record }))
}

fn handle_update(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let id = str_param(params, "id")
        .ok_or_else(|| RpcError::invalid_params("id is required"))?
        .to_owned();
    let input = UpdateArtifactInput {
        id,
        title: str_param(params, "title").map(str::to_owned),
        kind: parse_kind(params)?,
        mime_type: str_param(params, "mimeType").map(str::to_owned),
        pinned: params.get("pinned").and_then(Value::as_bool),
        source_path: str_param(params, "sourcePath").map(PathBuf::from),
        content: parse_payload(params)?,
        note: str_param(params, "note").map(str::to_owned),
    };
    let record = hub
        .artifacts()
        .update(input)
        .map_err(|e| RpcError::invalid_params(format!("artifact/update: {e:#}")))?;
    Ok(json!({ "artifact": record }))
}

fn handle_list(hub: &Hub, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let session_id = str_param(params, "sessionId").map(str::to_owned).or_else(|| {
        if params.get("allSessions").and_then(Value::as_bool).unwrap_or(false) {
            None
        } else {
            conn.caller().map(str::to_owned)
        }
    });
    let filter = ListArtifactsFilter {
        session_id,
        workspace_id: str_param(params, "workspaceId").map(str::to_owned),
        kind: parse_kind(params)?,
        pinned: params.get("pinned").and_then(Value::as_bool),
        query: str_param(params, "query").map(str::to_owned),
        limit: params.get("limit").and_then(Value::as_u64).map(|n| n as usize),
    };
    let items = hub
        .artifacts()
        .list(&filter)
        .map_err(|e| RpcError::internal(format!("artifact/list: {e:#}")))?;
    Ok(json!({ "artifacts": items }))
}

fn handle_get(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let id = str_param(params, "id").ok_or_else(|| RpcError::invalid_params("id is required"))?;
    let version = parse_u32_param(params, "version")?;
    let include_content = params.get("includeContent").and_then(Value::as_bool).unwrap_or(true);
    let content = hub
        .artifacts()
        .get(id, version)
        .map_err(|e| RpcError::invalid_params(format!("artifact/get: {e:#}")))?;
    let mut out = json!({
        "artifact": content.record,
        "version": content.version,
        "sha256": content.sha256,
        "mimeType": content.mime_type,
        "sizeBytes": content.bytes.len(),
        "assets": content.assets,
        "storagePath": content.storage_path.map(|p| p.display().to_string()),
    });
    if include_content {
        if let Some(obj) = out.as_object_mut() {
            if let Some(text) = content.text {
                obj.insert("content".to_owned(), Value::String(text));
            } else {
                obj.insert(
                    "contentBase64".to_owned(),
                    Value::String(BASE64.encode(&content.bytes)),
                );
            }
        }
    }
    Ok(out)
}

fn handle_delete(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let id = str_param(params, "id").ok_or_else(|| RpcError::invalid_params("id is required"))?;
    let deleted = hub
        .artifacts()
        .delete(id)
        .map_err(|e| RpcError::invalid_params(format!("artifact/delete: {e:#}")))?;
    Ok(json!({ "id": id, "deleted": deleted }))
}

fn handle_export(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let id = str_param(params, "id").ok_or_else(|| RpcError::invalid_params("id is required"))?;
    let dest = str_param(params, "outputPath")
        .or_else(|| str_param(params, "out"))
        .ok_or_else(|| RpcError::invalid_params("outputPath is required"))?;
    let version = parse_u32_param(params, "version")?;
    let result = hub
        .artifacts()
        .export(id, dest, version)
        .map_err(|e| RpcError::invalid_params(format!("artifact/export: {e:#}")))?;
    Ok(json!({ "export": result }))
}
