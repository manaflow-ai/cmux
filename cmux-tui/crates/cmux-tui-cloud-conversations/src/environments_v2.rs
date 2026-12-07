//! Cloud v2 (`cloud-ts`) routing for Cloud environment settings (`cloud.environment.*`).
//!
//! When Cloud v2 is enabled (`CMUX_CLOUD_V2=1`, or `cloud.backend: "v2"` in the user's
//! cmux-next settings), environment list/get/create/update/delete calls route directly to
//! Cloud v2's `/v1/environments` endpoints instead of Cloud v1's `/v1/cloud-environments`.

use std::path::PathBuf;

use serde_json::{Map, Value, json};

use super::{CloudConversations, CloudError, HttpReply, identifier, invalid, refused};

pub(super) const DEFAULT_V2_URL: &str = "http://127.0.0.1:4780";
const CLOUD_V2_SWITCH_ENV: &str = "CMUX_CLOUD_V2";
const CLOUD_V2_URL_ENV: &str = "CMUX_CLOUD_V2_URL";
const CLOUD_V2_TOKEN_ENV: &str = "CMUX_CLOUD_V2_TOKEN";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct V2Target {
    pub(super) base_url: String,
    pub(super) token: String,
}

/// Pure decision matching `acpmux::config::discover::cloud_v2_on`.
pub(super) fn cloud_v2_on(switch: Option<&str>, setting: Option<&str>) -> bool {
    match switch.map(str::trim) {
        Some("1") => true,
        Some("0") => false,
        _ => setting == Some("v2"),
    }
}

fn read_cloud_backend_setting() -> Option<String> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .filter(|v| !v.is_empty())
                .map(|h| PathBuf::from(h).join(".config"))
        })?;
    let folder = if cfg!(target_os = "macos") { "cmux-next" } else { "cmux" };
    let text = std::fs::read_to_string(base.join(folder).join("settings.json")).ok()?;
    let doc: Value = serde_json::from_str(&text).ok()?;
    doc.get("cloud.backend")
        .and_then(Value::as_str)
        .or_else(|| doc.get("cloud").and_then(|c| c.get("backend")).and_then(Value::as_str))
        .map(str::to_owned)
}

pub(super) fn active_target(fallback_token: &str) -> Option<V2Target> {
    let switch = std::env::var(CLOUD_V2_SWITCH_ENV).ok();
    let setting = if matches!(switch.as_deref().map(str::trim), Some("0" | "1")) {
        None
    } else {
        read_cloud_backend_setting()
    };
    if !cloud_v2_on(switch.as_deref(), setting.as_deref()) {
        return None;
    }
    let base_url = std::env::var(CLOUD_V2_URL_ENV)
        .ok()
        .map(|s| s.trim().trim_end_matches('/').to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_V2_URL.to_owned());
    let token = std::env::var(CLOUD_V2_TOKEN_ENV)
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback_token.to_owned());
    Some(V2Target { base_url, token })
}

fn repo_spec_from_ui(obj: &Map<String, Value>) -> Option<Value> {
    let raw = obj.get("repo")?;
    if raw.is_null() {
        return Some(Value::Null);
    }
    let repo_str = raw.as_str()?.trim();
    if repo_str.is_empty() {
        return Some(Value::Null);
    }
    let git_ref = obj.get("ref").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let mut spec = Map::new();
    if repo_str.contains("://") {
        spec.insert("url".into(), Value::String(repo_str.to_owned()));
    } else if let Some((owner, name)) = repo_str.split_once('/') {
        spec.insert("owner".into(), Value::String(owner.to_owned()));
        spec.insert("name".into(), Value::String(name.to_owned()));
    } else {
        spec.insert("url".into(), Value::String(repo_str.to_owned()));
    }
    if let Some(r) = git_ref {
        spec.insert("ref".into(), Value::String(r.to_owned()));
    }
    Some(Value::Object(spec))
}

fn collect_env_entries(obj: &Map<String, Value>, keys: &[&str]) -> Map<String, Value> {
    let mut out = Map::new();
    for key in keys {
        let Some(entries) = obj.get(*key).and_then(Value::as_array) else { continue };
        for entry in entries {
            let Some(item) = entry.as_object() else { continue };
            let Some(name) = item.get("name").and_then(Value::as_str).filter(|s| !s.is_empty())
            else {
                continue;
            };
            let Some(value) = item.get("value").and_then(Value::as_str) else { continue };
            out.insert(name.to_owned(), Value::String(value.to_owned()));
        }
    }
    out
}

pub(super) fn v2_create_body(env_obj: &Map<String, Value>) -> Value {
    let mut body = Map::new();
    if let Some(name) = env_obj.get("name").and_then(Value::as_str) {
        body.insert("name".into(), Value::String(name.to_owned()));
    }
    if let Some(repo) = repo_spec_from_ui(env_obj)
        && !repo.is_null()
    {
        body.insert("repo".into(), repo);
    }
    if let Some(setup) = env_obj.get("setup_script").and_then(Value::as_str) {
        body.insert("setup".into(), Value::String(setup.to_owned()));
    }
    let vars = collect_env_entries(env_obj, &["env_vars", "secrets"]);
    if !vars.is_empty() {
        body.insert("env".into(), Value::Object(vars));
    }
    Value::Object(body)
}

pub(super) fn v2_update_body(patch: &Map<String, Value>) -> Value {
    let mut body = Map::new();
    if let Some(name) = patch.get("name").and_then(Value::as_str) {
        body.insert("name".into(), Value::String(name.to_owned()));
    }
    if let Some(repo) = repo_spec_from_ui(patch) {
        body.insert("repo".into(), repo);
    }
    if let Some(setup) = patch.get("setup_script").and_then(Value::as_str) {
        body.insert("setup".into(), Value::String(setup.to_owned()));
    }
    let set_vars = collect_env_entries(patch, &["env_vars", "set_secrets"]);
    if !set_vars.is_empty() {
        body.insert("setEnv".into(), Value::Object(set_vars));
    }
    if let Some(removed) = patch.get("remove_secrets").and_then(Value::as_array) {
        let names: Vec<Value> = removed
            .iter()
            .filter_map(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(|s| Value::String(s.to_owned()))
            .collect();
        if !names.is_empty() {
            body.insert("removeEnv".into(), Value::Array(names));
        }
    }
    Value::Object(body)
}

/// Maps Cloud v2's `EnvironmentInfo` into the UI's environment JSON shape.
/// Cloud v2 stores all environment variables write-only (`envKeys` only; values are never returned).
pub(super) fn v2_to_ui(env: &Value) -> Value {
    let Some(obj) = env.as_object() else { return Value::Null };
    let id = obj.get("id").and_then(Value::as_str).unwrap_or("");
    let name = obj.get("name").and_then(Value::as_str).unwrap_or("");
    let scope =
        if obj.get("teamId").and_then(Value::as_str).is_some() { "team" } else { "personal" };
    let setup = obj.get("setup").and_then(Value::as_str).unwrap_or("");
    let updated_at = obj.get("updatedAt").and_then(Value::as_i64).unwrap_or(0);
    let created_at = obj.get("createdAt").and_then(Value::as_i64).unwrap_or(0);
    let status = obj.get("status").and_then(Value::as_str).unwrap_or("none");

    let (repo_label, repo_ref) = match obj.get("repo").and_then(Value::as_object) {
        Some(r) => {
            let owner = r.get("owner").and_then(Value::as_str).unwrap_or("");
            let rname = r.get("name").and_then(Value::as_str).unwrap_or("");
            let url = r.get("url").and_then(Value::as_str).unwrap_or("");
            let label = if !owner.is_empty() && !rname.is_empty() {
                Some(format!("{owner}/{rname}"))
            } else if !url.is_empty() {
                Some(url.to_owned())
            } else {
                None
            };
            let rf =
                r.get("ref").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned);
            (label, rf)
        }
        None => (None, None),
    };

    let secrets: Vec<Value> = obj
        .get("envKeys")
        .and_then(Value::as_array)
        .map(|keys| {
            keys.iter()
                .filter_map(Value::as_str)
                .map(|k| json!({ "name": k, "updated_at": updated_at }))
                .collect()
        })
        .unwrap_or_default();

    let mut out = Map::new();
    out.insert("id".into(), Value::String(id.to_owned()));
    out.insert("name".into(), Value::String(name.to_owned()));
    out.insert("scope".into(), Value::String(scope.to_owned()));
    out.insert("setup_script".into(), Value::String(setup.to_owned()));
    out.insert("env_vars".into(), Value::Array(Vec::new()));
    out.insert("secrets".into(), Value::Array(secrets));
    out.insert("status".into(), Value::String(status.to_owned()));
    out.insert("created_at".into(), json!(created_at));
    out.insert("updated_at".into(), json!(updated_at));
    out.insert("backend".into(), Value::String("v2".into()));
    if let Some(label) = repo_label {
        out.insert("repo".into(), Value::String(label));
    }
    if let Some(rf) = repo_ref {
        out.insert("ref".into(), Value::String(rf));
    }
    Value::Object(out)
}

pub(super) fn dispatch(
    service: &CloudConversations,
    action: &str,
    params: &Map<String, Value>,
    target: &V2Target,
) -> Result<Value, CloudError> {
    let send = |method: &str, path: &str, body: &Value| -> Result<HttpReply, CloudError> {
        service
            .backend()
            .platform(method, &format!("{}{path}", target.base_url), &target.token, body)
            .map_err(|_| {
                CloudError::Unavailable("The Cloud v2 control plane could not be reached.".into())
            })
    };
    match action {
        "list" if params.is_empty() => {
            let reply = send("GET", "/v1/environments", &Value::Null)?;
            refused(&reply)?;
            let items = reply
                .body
                .get("environments")
                .and_then(Value::as_array)
                .map(|arr| arr.iter().map(v2_to_ui).collect())
                .unwrap_or_default();
            Ok(Value::Array(items))
        }
        "get" if params.len() == 1 => {
            let id = identifier(params.get("id"))?;
            let reply = send("GET", &format!("/v1/environments/{id}"), &Value::Null)?;
            refused(&reply)?;
            Ok(v2_to_ui(reply.body.get("environment").unwrap_or(&reply.body)))
        }
        "create" if params.len() == 1 => {
            let env_obj =
                params.get("environment").and_then(Value::as_object).ok_or_else(invalid)?;
            if env_obj.get("name").and_then(Value::as_str).is_none_or(|name| name.trim().is_empty())
            {
                return Err(invalid());
            }
            let reply = send("POST", "/v1/environments", &v2_create_body(env_obj))?;
            refused(&reply)?;
            Ok(v2_to_ui(reply.body.get("environment").unwrap_or(&reply.body)))
        }
        "update" if params.len() == 2 => {
            let id = identifier(params.get("id"))?;
            let patch = params.get("patch").and_then(Value::as_object).ok_or_else(invalid)?;
            let reply = send("PATCH", &format!("/v1/environments/{id}"), &v2_update_body(patch))?;
            refused(&reply)?;
            Ok(v2_to_ui(reply.body.get("environment").unwrap_or(&reply.body)))
        }
        "delete" if params.len() == 1 => {
            let id = identifier(params.get("id"))?;
            let reply = send("DELETE", &format!("/v1/environments/{id}"), &Value::Null)?;
            refused(&reply)?;
            Ok(reply.body)
        }
        "default-get" if params.len() == 1 => Ok(Value::Array(Vec::new())),
        _ => Err(invalid()),
    }
}
