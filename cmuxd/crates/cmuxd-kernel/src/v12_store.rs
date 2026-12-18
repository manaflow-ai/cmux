//! Crash-safe persistence for v12 compatibility metadata, frontend projections,
//! and `launch-snapshot-v1` (`launch-snapshot.json`).

use crate::storage::atomic_write_file;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Maximum byte size accepted by `CmuxNext`'s `LaunchSnapshot.read` (8 MiB).
pub const MAX_LAUNCH_SNAPSHOT_BYTES: usize = 8 * 1024 * 1024;
/// File name matching `cmux-tui`'s `LAUNCH_SNAPSHOT_FILE`.
pub const LAUNCH_SNAPSHOT_FILE: &str = "launch-snapshot.json";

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
    pub fn from_msg(msg: &Value) -> Result<Self, &'static str> {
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

    pub fn disk_key(&self) -> String {
        format!("{}|{}|{}", self.frontend, self.scope, self.subject_key)
    }

    pub fn from_disk_key(raw: &str) -> Option<Self> {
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

/// Persisted viewport column dock metadata for `dock-columns-v1` / `pinned-dock-v1`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PersistedColumnDock {
    pub column_id: u64,
    pub pane_id: String,
    pub width: f64,
    pub edge: String,
    pub mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default)]
    pub permanent: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub allow_tabs: bool,
}

impl PersistedColumnDock {
    /// Serialize the `dock` sub-object matching `cmux-tui-core`'s `ColumnDock` schema.
    pub fn dock_json(&self) -> Value {
        let mut obj = json!({
            "edge": self.edge,
            "mode": self.mode,
        });
        if let Some(map) = obj.as_object_mut() {
            if let Some(ref role) = self.role {
                map.insert("role".into(), json!(role));
            }
            if self.permanent {
                map.insert("permanent".into(), json!(true));
            }
            if self.pinned {
                map.insert("pinned".into(), json!(true));
            }
            if self.allow_tabs {
                map.insert("allow_tabs".into(), json!(true));
            }
        }
        obj
    }
}

/// Serializable v12 metadata persisted beside `kernel.snapshot.json` in `v12_meta.json`.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct V12PersistedMeta {
    #[serde(default)]
    pub conversation_refs: BTreeMap<u64, Value>,
    #[serde(default)]
    pub terminal_wire_ids: BTreeMap<String, String>,
    #[serde(default)]
    pub workspace_keys: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_working_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home_workspace_id: Option<String>,
    #[serde(default)]
    pub screen_docks: BTreeMap<String, Vec<PersistedColumnDock>>,
    #[serde(default)]
    pub conversation_tab_keys: BTreeMap<String, u64>,
}

/// Load persisted v12 metadata (`v12_meta.json`) from `state_dir` if present.
pub fn load_v12_meta(state_dir: Option<&Path>) -> V12PersistedMeta {
    let Some(dir) = state_dir else {
        return V12PersistedMeta::default();
    };
    let path = dir.join("v12_meta.json");
    let Ok(bytes) = std::fs::read(path) else {
        return V12PersistedMeta::default();
    };
    serde_json::from_slice::<V12PersistedMeta>(&bytes).unwrap_or_default()
}

/// Atomically persist `v12_meta.json` under `state_dir` with fsync + rename.
pub fn save_v12_meta(state_dir: Option<&Path>, meta: &V12PersistedMeta) {
    let Some(dir) = state_dir else { return };
    if let Ok(bytes) = serde_json::to_vec(meta) {
        let _ = atomic_write_file(&dir.join("v12_meta.json"), &bytes);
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

/// Atomically persist `<state_dir>/projections.json` with fsync + rename.
pub fn save_projections(state_dir: Option<&Path>, map: &HashMap<ProjectionKey, StoredProjection>) {
    let Some(dir) = state_dir else { return };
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
    if let Ok(bytes) = serde_json::to_vec(&Value::Object(obj)) {
        let _ = atomic_write_file(&dir.join("projections.json"), &bytes);
    }
}

/// Write `<state_dir>/launch-snapshot.json` matching `CmuxNext`'s `LaunchSnapshot.File` schema.
pub fn write_launch_snapshot(
    state_dir: &Path,
    session: &str,
    registry_id: &str,
    generation: &str,
    tree: &Value,
    projections: &HashMap<ProjectionKey, StoredProjection>,
) -> io::Result<PathBuf> {
    let mut proj_list: Vec<Value> = projections
        .iter()
        .map(|(k, v)| {
            json!({
                "frontend": k.frontend,
                "scope": k.scope,
                "subject_key": k.subject_key,
                "schema_version": v.schema_version,
                "projection_revision": v.revision,
                "projection": v.projection,
            })
        })
        .collect();
    proj_list.sort_by(|a, b| {
        let ka = (
            a.get("frontend").and_then(Value::as_str).unwrap_or(""),
            a.get("scope").and_then(Value::as_str).unwrap_or(""),
            a.get("subject_key").and_then(Value::as_str).unwrap_or(""),
        );
        let kb = (
            b.get("frontend").and_then(Value::as_str).unwrap_or(""),
            b.get("scope").and_then(Value::as_str).unwrap_or(""),
            b.get("subject_key").and_then(Value::as_str).unwrap_or(""),
        );
        ka.cmp(&kb)
    });

    let written_at_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);

    let build_doc = |projs: &[Value]| {
        json!({
            "schema_version": 1,
            "app": "cmux-tui",
            "version": env!("CARGO_PKG_VERSION"),
            "session": session,
            "registry_id": registry_id,
            "generation": generation,
            "written_at_ms": written_at_ms,
            "tree": tree,
            "personal": {
                "personal_revision": 0,
                "sessions": [],
                "profiles": [],
                "pins": [],
                "groups": [],
                "workspaces": [],
                "terminals": [],
                "browser_profiles": [],
            },
            "frontend_projections": projs,
            "sidebar_doc": Value::Null,
        })
    };

    let mut bytes = serde_json::to_vec(&build_doc(&proj_list))
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    if bytes.len() > MAX_LAUNCH_SNAPSHOT_BYTES {
        // Keep only the critical window state projection if full snapshot exceeds 8 MiB.
        proj_list.retain(|p| p.get("subject_key").and_then(Value::as_str) == Some("windows"));
        bytes = serde_json::to_vec(&build_doc(&proj_list))
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    }
    if bytes.len() > MAX_LAUNCH_SNAPSHOT_BYTES {
        return Err(io::Error::other("launch snapshot exceeds 8 MiB budget"));
    }
    let target = state_dir.join(LAUNCH_SNAPSHOT_FILE);
    atomic_write_file(&target, &bytes)?;
    Ok(target)
}
