//! A person's machines on Cloud v3: cmux-platform's `/api/vm` routes for them, under Cloud's mount
//! (`/v1/cloud/v2/v1/cloud-v3/gui/api/vm`), as the person (`auth` owner or worker, the person's cmux
//! token, `team`).
//!
//! `machine.personal_read` (`action`):
//! - `list`: `{"backend": "v3", "machines": [...], "limits": {...}}`.
//! - `status` (`id`): `{"backend": "v3", "machine": {...}}`.
//!
//! The API decides per person which backend holds their machines and names it in every answer. Only
//! an answer that names v3 is given on as one. A person whose machines are on the other backend gets
//! the API's own refusal, 404 `cloud_v3.cohort_v1_fallback`, and nothing falls back here.

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::http::{Auth, Http, Reply, path_text};
use super::{Failure, text};

pub(crate) const READ: &str = "machine.personal_read";

const MOUNT: [&str; 8] = ["v1", "cloud", "v2", "v1", "cloud-v3", "gui", "api", "vm"];
const READ_TIMEOUT: Duration = Duration::from_secs(20);

pub(crate) async fn read(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    match text(args, "action")? {
        "list" => {
            let mut answer = asked(http, Method::GET, &[], READ_TIMEOUT).await?;
            let machines = answer
                .get_mut("vms")
                .filter(|list| list.is_array())
                .map(Value::take)
                .ok_or_else(|| Failure::Decoding("the machine list has no machines".into()))?;
            let limits = answer.get_mut("limits").map(Value::take).unwrap_or(Value::Null);
            Ok(json!({ "backend": "v3", "machines": machines, "limits": limits }))
        }
        "status" => {
            let id = machine_id(args)?;
            let machine = asked(http, Method::GET, &[id], READ_TIMEOUT).await?;
            if machine.get("id").is_none_or(|id| !id.is_string()) {
                return Err(Failure::Decoding("the machine has no id".into()));
            }
            Ok(json!({ "backend": "v3", "machine": machine }))
        }
        other => Err(Failure::Transport(format!("{READ} has no action {other:?}"))),
    }
}

/// The id as the API takes it: a letter or digit, then up to 63 letters, digits, `.`, `_` or `-`.
fn machine_id(args: &Map<String, Value>) -> Result<&str, Failure> {
    let id = text(args, "id")?;
    let first = id.bytes().next().is_some_and(|b| b.is_ascii_alphanumeric());
    let rest = id.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
    if first && rest && id.len() <= 64 && !id.contains("..") {
        Ok(id)
    } else {
        Err(Failure::Transport("not a Cloud machine id".into()))
    }
}

/// One request under the mount, and its JSON when a v3 backend gave it.
async fn asked(
    http: &Http,
    method: Method,
    rest: &[&str],
    timeout: Duration,
) -> Result<Value, Failure> {
    if http.auth == Auth::Stack {
        return Err(Failure::Transport(
            "machines on Cloud v3 are cmux-platform's: send the call with auth owner or worker"
                .into(),
        ));
    }
    let segments: Vec<&str> = MOUNT.iter().chain(rest).copied().collect();
    let path = path_text(&segments);
    let reply = http.send(method, http.url(&segments, &[]), None, None, timeout, &path).await?;
    if !reply.ok() {
        return Err(refusal(&reply));
    }
    if http.resolved_backend().as_deref() != Some("v3") {
        return Err(Failure::Decoding(format!("{path}: the answer does not name Cloud v3")));
    }
    reply.json().ok_or_else(|| Failure::Decoding(format!("{path}: the answer is not JSON")))
}

/// These routes refuse with `{"error": "<words>", "code": "<code>"}`.
fn refusal(reply: &Reply) -> Failure {
    let body = reply.json();
    let said = |name: &str| {
        body.as_ref().and_then(|b| b.get(name)).and_then(Value::as_str).map(str::to_owned)
    };
    match (said("code"), said("error")) {
        (Some(code), Some(message)) => Failure::http(reply.status, Some(code), Some(message)),
        _ => super::http::worker_error(reply.status, body.as_ref()),
    }
}
