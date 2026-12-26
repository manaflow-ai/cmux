//! A person's machines on Cloud v3: cmux-platform's `/api/vm` routes for them, under Cloud's mount
//! (`/v1/cloud/v2/v1/cloud-v3/gui/api/vm`), as the person (`auth` owner or worker, the person's cmux
//! token, `team`).
//!
//! `machine.personal_read` (`action`):
//! - `list`: `{"backend": "v3", "machines": [...], "limits": {...}}`.
//! - `status` (`id`): `{"backend": "v3", "machine": {...}}`.
//!
//! `machine.personal_change` (`action`), each answer with `backend`:
//! - `create` (optional `name`, `image`, `vcpus`, `memMib`): `machine`.
//! - `start`, `stop`, `pause`, `resume` (`id`): `machine`, as it is afterwards. Cloud v3 has no stop
//!   of its own and pauses the machine; the answer to `stop` then has a `message` that says so.
//! - `delete` (`id`): `deleted`, the id.
//! - `exec` (`id`, `command`, optional `timeoutMs`): `exitCode`, `stdout`, `stderr`. It wakes a
//!   paused machine.
//!
//! Nothing here is sent twice. An answer that was lost can belong to a change that happened, so the
//! caller looks at the machines before it asks again; the failure of such a change says so.
//!
//! The API decides per person which backend holds their machines and names it in every answer. Only
//! an answer that names v3 is given on as one. A person whose machines are on the other backend gets
//! the API's own refusal, 404 `cloud_v3.cohort_v1_fallback`, and nothing falls back here.

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::http::{Auth, Body, Http, Reply, path_text};
use super::{Failure, text};

pub(crate) const READ: &str = "machine.personal_read";
pub(crate) const CHANGE: &str = "machine.personal_change";

const MOUNT: [&str; 8] = ["v1", "cloud", "v2", "v1", "cloud-v3", "gui", "api", "vm"];
const READ_TIMEOUT: Duration = Duration::from_secs(20);
/// A machine that is made or woken answers when it runs.
const CHANGE_TIMEOUT: Duration = Duration::from_secs(120);
/// For a caller to show as it is: a list right after the stop says `paused`.
const PAUSED_NOT_STOPPED: &str =
    "The machine is paused, not stopped: Cloud v3 has no separate stop. Start it to go on.";
/// What the API takes and what it does without one.
const EXEC_MS: std::ops::RangeInclusive<u64> = 100..=300_000;
const EXEC_DEFAULT_MS: u64 = 30_000;
/// The API's own time around a command, on top of the command's.
const EXEC_GRACE: Duration = Duration::from_secs(30);

pub(crate) async fn read(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    match text(args, "action")? {
        "list" => {
            let mut answer = asked(http, Method::GET, &[], None, READ_TIMEOUT).await?;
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
            let machine = asked(http, Method::GET, &[id], None, READ_TIMEOUT).await?;
            one_machine(machine)
        }
        other => Err(Failure::Transport(format!("{READ} has no action {other:?}"))),
    }
}

pub(crate) async fn change(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let answer = changed(http, args).await;
    if !http.may_have_arrived() {
        return answer;
    }
    answer.map_err(|failure| or_it_happened(failure, text(args, "action") == Ok("exec")))
}

/// A failure that does not say whether the change was made (the answer was lost, cannot be read,
/// names another backend, or is a server error without the API's own code) says that it may have
/// been. A refusal by the API stays as it is.
fn or_it_happened(failure: Failure, command: bool) -> Failure {
    let then = if command {
        "The command may have run all the same: check the machine before you try again."
    } else {
        "The change may have happened all the same: look at the list of machines before you try again."
    };
    let said = format!("{failure}. {then}");
    match failure {
        Failure::Decoding(_) => Failure::Decoding(said),
        // A timeout's own kind has no words, only the path.
        Failure::TimedOut(_) | Failure::Transport(_) => Failure::Transport(said),
        Failure::Http { status: 500.., code: None, .. } => Failure::Transport(said),
        refusal => refusal,
    }
}

async fn changed(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    match text(args, "action")? {
        "create" => {
            let body: Map<String, Value> = ["name", "image", "vcpus", "memMib"]
                .into_iter()
                .filter_map(|key| Some((key.to_owned(), args.get(key)?.clone())))
                .collect();
            one_machine(asked(http, Method::POST, &[], Some(body.into()), CHANGE_TIMEOUT).await?)
        }
        action @ ("start" | "stop" | "pause" | "resume") => {
            let rest = [machine_id(args)?, action];
            let mut answer =
                one_machine(asked(http, Method::POST, &rest, None, CHANGE_TIMEOUT).await?)?;
            let paused = answer.pointer("/machine/status").is_some_and(|s| s == "paused");
            if let Some(answer) = answer.as_object_mut().filter(|_| action == "stop" && paused) {
                answer.insert("message".into(), PAUSED_NOT_STOPPED.into());
            }
            Ok(answer)
        }
        "delete" => {
            let id = machine_id(args)?;
            let answer = asked(http, Method::DELETE, &[id], None, CHANGE_TIMEOUT).await?;
            if answer.get("deleted") != Some(&Value::Bool(true)) {
                return Err(Failure::Decoding(
                    "the answer does not say the machine is gone".into(),
                ));
            }
            Ok(json!({ "backend": "v3", "deleted": id }))
        }
        "exec" => exec(http, args).await,
        other => Err(Failure::Transport(format!("{CHANGE} has no action {other:?}"))),
    }
}

async fn exec(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let (id, command) = (machine_id(args)?, text(args, "command")?);
    let ms = match args.get("timeoutMs") {
        None | Some(Value::Null) => EXEC_DEFAULT_MS,
        Some(ms) => ms.as_u64().filter(|ms| EXEC_MS.contains(ms)).ok_or_else(|| {
            Failure::Transport(format!(
                "timeoutMs is a number from {} to {}",
                EXEC_MS.start(),
                EXEC_MS.end()
            ))
        })?,
    };
    let body = json!({ "command": command, "timeoutMs": ms });
    let timeout = Duration::from_millis(ms) + EXEC_GRACE;
    let answer = asked(http, Method::POST, &[id, "exec"], Some(body), timeout).await?;
    let read = |name: &str| answer.get(name).and_then(Value::as_str);
    match (answer.get("exitCode").and_then(Value::as_i64), read("stdout"), read("stderr")) {
        (Some(code), Some(out), Some(err)) => {
            Ok(json!({ "backend": "v3", "exitCode": code, "stdout": out, "stderr": err }))
        }
        _ => Err(Failure::Decoding("the command's answer has no exit code and output".into())),
    }
}

fn one_machine(machine: Value) -> Result<Value, Failure> {
    if machine.get("id").is_none_or(|id| !id.is_string()) {
        return Err(Failure::Decoding("the machine has no id".into()));
    }
    Ok(json!({ "backend": "v3", "machine": machine }))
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
    body: Option<Value>,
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
    let reply = http
        .send(method, http.url(&segments, &[]), body.map(Body::Json), None, timeout, &path)
        .await?;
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
