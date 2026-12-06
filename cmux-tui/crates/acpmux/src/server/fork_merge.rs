//! `_acpmux/fork_merge` (RFD 0168, Building row 7): the daemon's end of merge-back, the three
//! steps of `placement/fork_merge.rs` run in a chat's own folder. The app carries the bytes
//! between the two daemons (it holds the creator credential and a link to both chats; a Cloud
//! machine holds neither):
//! - `{op: "base", sessionId, child}` on the parent's daemon before it forks: `{base}`, the
//!   commit the fork starts from, kept under `refs/cmux/fork-base/<child>`;
//! - `{op: "pack", sessionId, base, parent}` on the child's daemon when its work is done:
//!   `{branch, bundle}`, the branch `fork/<parent>/<child>` as a base64 git bundle, `bundle` null
//!   when the child changed nothing;
//! - `{op: "apply", sessionId, branch, bundle}` on the parent's daemon: the merge written to the
//!   parent's files (`{branch, files, conflicts, note}`), and the note sent to the parent chat as
//!   a notice, so its agent reads what came back and any conflict as a merge to resolve.
//!
//! Off unless `cloud.autoCloud` is on. Only this machine's socket or the person's own app may
//! call it: it writes a chat's checkout.

use super::Origin;
use crate::hub::{Hub, PromptOptions};
use crate::placement::fork_merge;
use crate::rpc::RpcError;
use base64::Engine as _;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;

/// The notice's schema and sender.
pub(crate) const SCHEMA: &str = "cmux.fork.merged/v1";
const SENDER: &str = "acpmux";

/// Who may call it: this machine's socket or app, or a connection proven to be the person.
pub(super) fn allowed(origin: Origin, person: bool) -> bool {
    matches!(origin, Origin::Local | Origin::LocalApp) || person
}

fn field<'a>(params: &'a Value, key: &str) -> Result<&'a str, RpcError> {
    params
        .get(key)
        .and_then(Value::as_str)
        .filter(|v| !v.trim().is_empty())
        .ok_or_else(|| RpcError::invalid_params(format!("{key} is required")))
}

async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, RpcError> {
    crate::heap_future::spawn_blocking(f)
        .await
        .map_err(|e| RpcError::internal(format!("fork_merge: {e}")))?
        .map_err(RpcError::invalid_params)
}

/// `requests.rs`'s dispatch arm: writes a chat's checkout, so this machine's socket or the
/// person's own app only, and on only with `cloud.autoCloud`.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &super::Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    if !allowed(conn.origin, conn.is_person()) {
        return Err(RpcError::invalid_params(
            "_acpmux/fork_merge answers on this machine's unix socket and the person's app only",
        ));
    }
    handle(hub, params, crate::placement::auto_cloud_on()).await
}

/// The request, `enabled` the `cloud.autoCloud` setting as read now.
pub(super) async fn handle(
    hub: &Arc<Hub>,
    params: &Value,
    enabled: bool,
) -> Result<Value, RpcError> {
    if !enabled {
        return Err(RpcError::invalid_params(
            "fork merge-back is off: turn on cloud.autoCloud in the settings file",
        ));
    }
    let session = hub.resolve(field(params, "sessionId")?)?;
    let checkout: PathBuf = session.meta().cwd;
    match field(params, "op")? {
        "base" => {
            let child = field(params, "child")?.to_owned();
            let base = blocking(move || fork_merge::take_base(&checkout, &child)).await?;
            Ok(json!({"base": base}))
        }
        "pack" => {
            let base = field(params, "base")?.to_owned();
            let branch = fork_merge::branch_name(field(params, "parent")?, &session.id);
            let b = branch.clone();
            let bundle = blocking(move || fork_merge::pack(&checkout, &base, &b)).await?;
            let bundle = bundle.map(|b| base64::engine::general_purpose::STANDARD.encode(b));
            Ok(json!({"branch": branch, "bundle": bundle}))
        }
        "apply" => {
            let branch = field(params, "branch")?.to_owned();
            let bundle = base64::engine::general_purpose::STANDARD
                .decode(field(params, "bundle")?.trim())
                .map_err(|e| RpcError::invalid_params(format!("bundle is not base64: {e}")))?;
            let merged =
                blocking(move || fork_merge::merge_back(&checkout, &bundle, &branch)).await?;
            let note = fork_merge::note(&merged);
            tell(hub, &session, &merged, &note).await;
            let mut out = serde_json::to_value(&merged).unwrap_or_else(|_| json!({}));
            if let Some(obj) = out.as_object_mut() {
                obj.insert("note".into(), json!(note));
            }
            Ok(out)
        }
        other => {
            Err(RpcError::invalid_params(format!("op {other:?} is not one of base, pack, apply")))
        }
    }
}

/// The notice the parent chat gets: what came back, and a conflict as a warning to resolve.
pub(crate) fn notice(merged: &fork_merge::Merged) -> Value {
    let conflicted = !merged.conflicts.is_empty();
    let title = if conflicted {
        format!("Fork work from {} merged with conflicts", merged.branch)
    } else {
        format!("Fork work from {} brought back", merged.branch)
    };
    json!({
        "sender": SENDER,
        "severity": if conflicted { "warning" } else { "info" },
        "schema": SCHEMA,
        "title": title,
        "branch": merged.branch,
        "files": merged.files,
        "conflicts": merged.conflicts,
    })
}

async fn tell(
    hub: &Arc<Hub>,
    session: &Arc<crate::hub::Session>,
    merged: &fork_merge::Merged,
    note: &str,
) {
    let notice = notice(merged);
    let opts = PromptOptions {
        prompt_id: Some(format!("fork-merged-{}", merged.branch.replace('/', "-"))),
        resend: true,
        provenance: Some(crate::prompt_provenance::notice(&notice, &session.id)),
        agent: Some(SENDER.to_owned()),
        ..PromptOptions::default()
    };
    let blocks = vec![json!({"type": "text",
        "text": crate::prompt_provenance::notice_text(&notice, note)})];
    if let Err(e) = hub.prompt_with(session, blocks, SENDER, false, opts).await
        && e.data.as_ref().is_none_or(|d| d["held"] != true)
    {
        tracing::warn!(session = %session.id, "fork merge notice refused: {}", e.message);
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "fork_merge_tests.rs"]
mod tests;
