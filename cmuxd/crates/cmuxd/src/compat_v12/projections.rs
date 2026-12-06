//! Durable `get-frontend-projection` and `put-frontend-projection` storage for `CmuxNextDaemon` v12.

use crate::compat_v12::helpers::V12CommandOutcome;
use crate::compat_v12::tree::V12Meta;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

/// Stored frontend projection record (`FrontendProjection` wire schema).
#[derive(Debug, Clone)]
pub struct StoredProjection {
    pub schema_version: u32,
    pub revision: u64,
    pub projection: Value,
}

/// Key identifying one frontend projection slot (`frontend`, `scope`, `subject_key`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ProjectionKey {
    pub frontend: String,
    pub scope: String,
    pub subject_key: String,
}

impl ProjectionKey {
    fn from_msg(msg: &Value) -> Result<Self, &'static str> {
        let frontend = msg
            .get("frontend")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or("missing frontend")?;
        let scope = msg
            .get("scope")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or("missing scope")?;
        let subject_key = msg
            .get("subject_key")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or("missing subject_key")?;
        Ok(Self {
            frontend: frontend.to_string(),
            scope: scope.to_string(),
            subject_key: subject_key.to_string(),
        })
    }

    fn disk_key(&self) -> String {
        format!("{}|{}|{}", self.frontend, self.scope, self.subject_key)
    }

    fn from_disk_key(raw: &str) -> Option<Self> {
        let mut parts = raw.splitn(3, '|');
        let frontend = parts.next()?.to_string();
        let scope = parts.next()?.to_string();
        let subject_key = parts.next()?.to_string();
        Some(Self {
            frontend,
            scope,
            subject_key,
        })
    }
}

/// Load persisted frontend projections from `<state_dir>/projections.json` if present.
pub fn load_projections(state_dir: Option<&Path>) -> HashMap<ProjectionKey, StoredProjection> {
    let mut map = HashMap::new();
    let Some(dir) = state_dir else { return map };
    let path = dir.join("projections.json");
    let Ok(bytes) = std::fs::read(&path) else {
        return map;
    };
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(&bytes) else {
        return map;
    };
    for (k, v) in root {
        let Some(pk) = ProjectionKey::from_disk_key(&k) else {
            continue;
        };
        let schema_version = v.get("schema_version").and_then(Value::as_u64).unwrap_or(0) as u32;
        let revision = v.get("revision").and_then(Value::as_u64).unwrap_or(0);
        let projection = v.get("projection").cloned().unwrap_or(Value::Null);
        map.insert(
            pk,
            StoredProjection {
                schema_version,
                revision,
                projection,
            },
        );
    }
    map
}

fn persist_projections(state_dir: Option<&Path>, map: &HashMap<ProjectionKey, StoredProjection>) {
    let Some(dir) = state_dir else { return };
    let _ = std::fs::create_dir_all(dir);
    let mut obj = serde_json::Map::with_capacity(map.len());
    for (k, v) in map {
        obj.insert(
            k.disk_key(),
            json!({
                "schema_version": v.schema_version,
                "revision": v.revision,
                "projection": v.projection,
            }),
        );
    }
    let Ok(bytes) = serde_json::to_vec(&Value::Object(obj)) else {
        return;
    };
    let tmp = dir.join("projections.json.tmp");
    let final_path = dir.join("projections.json");
    if std::fs::write(&tmp, &bytes).is_ok() {
        let _ = std::fs::rename(&tmp, &final_path);
    }
}

pub(crate) fn handle_get_frontend_projection(
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> V12CommandOutcome {
    let key = match ProjectionKey::from_msg(msg) {
        Ok(k) => k,
        Err(e) => return V12CommandOutcome::err("invalid_params", e),
    };
    let m = meta.lock().unwrap_or_else(|e| e.into_inner());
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

    let mut m = meta.lock().unwrap_or_else(|e| e.into_inner());
    let current_rev = m.projections.get(&key).map(|r| r.revision).unwrap_or(0);
    if let Some(exp) = expected
        && exp != current_rev
    {
        return V12CommandOutcome::err(
            "revision_conflict",
            format!("projection revision conflict: expected {exp}, actual {current_rev}"),
        );
    }
    let next_rev = current_rev.saturating_add(1);
    m.projections.insert(
        key.clone(),
        StoredProjection {
            schema_version,
            revision: next_rev,
            projection: projection.clone(),
        },
    );
    persist_projections(m.state_dir.as_deref(), &m.projections);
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
