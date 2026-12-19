//! A draft's folder menu asks only the selected machine. No caller-supplied path, recursive
//! filesystem browser or trust change. The ordinary session/new checks still run at send time.
use crate::hub::Hub;
use crate::rpc::RpcError;
use crate::server::remote_guard::{configured_web_roots, owner_control, web_roots};
use crate::server::{Conn, Origin};
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::Arc;

pub(crate) const METHOD: &str = "_acpmux/start_folders";

pub(super) async fn handle(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if matches!(conn.origin, Origin::Local | Origin::LocalApp) {
        let name = params.get("peer").and_then(Value::as_str).unwrap_or_default();
        let peer =
            hub.peer_by_name(name).ok_or_else(|| RpcError::invalid_params("unknown peer"))?;
        // Forward no metadata, session selector or folder from the pane.
        return crate::server::peer_targeted::request(&peer, METHOD, json!({})).await;
    }
    if params.get("peer").is_some() || !owner_control(conn.origin, conn.auth, params) {
        return Err(RpcError::invalid_params("only the owner's daemon may list start folders"));
    }

    let roots = configured_web_roots(hub).await;
    let known = web_roots(hub).await;
    let folders = tokio::task::spawn_blocking(move || checkouts(roots, known))
        .await
        .map_err(|_| RpcError::internal("could not list start folders"))?;
    Ok(json!({"folders": folders}))
}

// Only configured roots are enumerated. A previous chat or workspace can contribute its own
// checkout, never a directory listing. Root links were resolved by guarded_roots. Skip links
// below them, including a link out of a served folder.
fn checkouts(roots: Vec<PathBuf>, known: Vec<PathBuf>) -> BTreeSet<String> {
    let mut folders = BTreeSet::new();
    let mut remaining = 4096;
    for root in roots {
        if crate::hub::remote_cwd::in_work_tree(&root) || !known.contains(&root) {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&root) else { continue };
        for entry in entries.take(remaining) {
            remaining -= 1;
            let Ok(entry) = entry else { continue };
            if entry.file_name().to_string_lossy().starts_with('.')
                || !entry.file_type().is_ok_and(|kind| kind.is_dir())
            {
                continue;
            }
            let path = entry.path();
            if path.canonicalize().is_ok_and(|resolved| resolved == path)
                && path.join(".git").symlink_metadata().is_ok_and(|m| m.is_dir() || m.is_file())
                && let Some(path) = path.to_str()
            {
                folders.insert(path.to_owned());
            }
        }
        if remaining == 0 {
            break;
        }
    }
    for path in known {
        if path.is_dir()
            && path.canonicalize().is_ok_and(|resolved| resolved == path)
            && crate::hub::remote_cwd::in_work_tree(&path)
            && let Some(path) = path.to_str()
        {
            folders.insert(path.to_owned());
        }
    }
    folders.into_iter().take(256).collect()
}
