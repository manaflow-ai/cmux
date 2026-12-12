//! Durable `get-frontend-projection`, `put-frontend-projection`, and `flush-launch-snapshot`
//! handlers backed by crash-safe `cmuxd-kernel::v12_store` persistence.

use crate::compat_v12::helpers::V12CommandOutcome;
use crate::compat_v12::ordered_tx::{OrderedLock, ReadOnly};
use crate::compat_v12::tree::{V12Meta, build_daemon_tree_locked};
use crate::runtime::DaemonRuntime;
pub use cmuxd_kernel::{ProjectionKey, StoredProjection, load_projections};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

/// Atomically write `<state_dir>/launch-snapshot.json` from current tree + projections.
pub(crate) fn flush_launch_snapshot_now(rt: &DaemonRuntime, meta: &Arc<Mutex<V12Meta>>) -> bool {
    let Some(ref dir) = rt.state_dir else {
        return false;
    };
    let (tree, projections) = {
        let lock = OrderedLock::<ReadOnly>::read(rt, meta);
        (
            build_daemon_tree_locked(rt, &lock),
            lock.meta().projections.clone(),
        )
    };
    cmuxd_kernel::write_launch_snapshot(
        dir,
        &rt.session_name,
        &rt.registry_id,
        &rt.generation.to_string(),
        &tree,
        &projections,
    )
    .is_ok()
}

pub(crate) fn handle_flush_launch_snapshot(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
) -> V12CommandOutcome {
    rt.checkpoint_terminals(true);
    let flushed = flush_launch_snapshot_now(rt, meta);
    V12CommandOutcome::ok(json!({ "flushed": flushed }))
}

pub(crate) fn handle_get_frontend_projection(
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let key = match ProjectionKey::from_msg(msg) {
        Ok(k) => k,
        Err(e) => return V12CommandOutcome::err("invalid_params", e),
    };
    let m = V12Meta::lock(meta);
    let (schema_version, revision, projection) = match m.projections.get(&key) {
        Some(rec) => (rec.schema_version, rec.revision, rec.projection.clone()),
        None => (0, 0, Value::Null),
    };
    V12CommandOutcome::ok(json!({
        "frontend": key.frontend,
        "scope": key.scope,
        "subject_key": key.subject_key,
        "schema_version": schema_version,
        "projection_revision": revision,
        "projection": projection,
        "replayed": false,
    }))
}

pub(crate) fn handle_put_frontend_projection(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let key = match ProjectionKey::from_msg(msg) {
        Ok(k) => k,
        Err(e) => return V12CommandOutcome::err("invalid_params", e),
    };
    let schema_version = msg
        .get("schema_version")
        .and_then(Value::as_u64)
        .unwrap_or(0) as u32;
    let expected = msg
        .get("expected_projection_revision")
        .and_then(Value::as_u64);
    let projection = msg.get("projection").cloned().unwrap_or(Value::Null);

    let next_rev = {
        let mut m = V12Meta::lock(meta);
        let current_rev = m.projections.get(&key).map(|r| r.revision).unwrap_or(0);
        if let Some(exp) = expected
            && exp != current_rev
        {
            return V12CommandOutcome::err(
                "revision_conflict",
                format!("projection revision conflict: expected {exp}, actual {current_rev}"),
            );
        }
        let next = current_rev.saturating_add(1);
        m.projections.insert(
            key.clone(),
            StoredProjection {
                schema_version,
                revision: next,
                projection: projection.clone(),
            },
        );
        cmuxd_kernel::save_projections(m.state_dir.as_deref(), &m.projections);
        next
    };
    let _ = flush_launch_snapshot_now(rt, meta);
    V12CommandOutcome::ok(json!({
        "frontend": key.frontend,
        "scope": key.scope,
        "subject_key": key.subject_key,
        "schema_version": schema_version,
        "projection_revision": next_rev,
        "projection": projection,
        "replayed": false,
    }))
}
