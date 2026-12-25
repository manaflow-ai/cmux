//! `classic.vm`: the signed-in person's cmux Cloud classic VMs, as cmux NEXT lists, wakes and opens
//! them before (or instead of) moving them to cmux Cloud. Classic cmux.com's `/api/vm` routes, under
//! `stack` auth only (the Stack session classic and NEXT share: the access token as the bearer, the
//! refresh token in `X-Stack-Refresh-Token`, the team in `X-Cmux-Team-Id`); another auth is refused
//! before any request. `api` is classic's web origin (`cmux.com` in production; the app sends its
//! sign-in web origin, `CloudConfiguration.authWebOrigin`).
//!
//! `args.verb` names one route, and nothing else is sent:
//!
//! - `list`: `GET /api/vm` (15 s). Answers `{machines: [{id, name, status, stage}]}`: each VM the
//!   account's team has, its shown name (`displayName`, else `slug`, else the id), classic's status
//!   word and the composer's stage for it ([`stage`]); a deleted VM is left out. `memoryOptionsMb`
//!   is added when classic names the sizes the plan may create (`limits.memoryOptionsMb`).
//! - `create`: `POST /api/vm` (300 s) with `{displayName?, memoryMb?}` (`args.name`, `memory_mb`) and
//!   the `Idempotency-Key` header (`args.idempotency_key`, required: a create costs money, so a
//!   repeat of one press never makes a second VM). Answers the new VM's row.
//! - `pause`: `POST /api/vm/{id}/pause` (60 s). Answers `{}`.
//! - `rename`: `PATCH /api/vm/{id}` (20 s) with `{displayName}` (`args.name`). Answers `{}`.
//! - `delete`: `DELETE /api/vm/{id}` (60 s). Answers `{}`.
//! - `resume`: `POST /api/vm/{id}/resume` (60 s). Answers `{}`.
//! - `attach`: `POST /api/vm/{id}/attach-endpoint` (20 s) with `{transport: "cmux-remote",
//!   deviceFingerprint, clientCapabilities}` (`args.device_fingerprint`; the capabilities are
//!   always `wireguard-hub`). Answers `{route, session, trustedCarrier, networkAddresses?,
//!   daemonBuild?}` once [`attachable`] says this build can dial it, else the refusal
//!   [`DAEMON_INCOMPATIBLE`]: a VM whose daemon speaks a remote protocol outside this build's range,
//!   or one older than the trusted listener (it wants a device enrollment this build no longer
//!   makes). The route's token is never answered: a trusted-carrier route needs none.
//! - `enroll`: `POST /api/vm/tunnel` (20 s) with this Mac's WireGuard public key and its device
//!   (`args.client_public_key`, `device_id`, `device_fingerprint`, `tunnel_purpose`, optional
//!   `device_name`). Answers `{clientConfig, tunnelId, deviceFingerprint}`: the wg-quick config
//!   with its `PrivateKey` line blank. The private key never leaves the Mac: the app fills it in
//!   and hands the config to `cmux-tui wg hub --config -` on stdin.
//!
//! A refusal is classic's own (`vm_error`: its code and message; a paid plan's refusal is
//! `plan_required`). Nothing is cached and no redirect is followed.

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::http::{Body, Http, vm_error};
use super::{Auth, Failure, optional_text, text};

/// The refusal code of an attach this build cannot dial ([`attachable`]).
pub(crate) const DAEMON_INCOMPATIBLE: &str = "cloud.classic.daemon_incompatible";

/// The client capability classic's attach is told this build has.
const CAPABILITIES: [&str; 1] = ["wireguard-hub"];

/// `classic.vm`.
pub(crate) async fn run(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    if http.auth != Auth::Stack {
        return Err(Failure::Transport("classic.vm takes the Stack session (stack auth)".into()));
    }
    match text(args, "verb")? {
        "list" => list(http).await,
        "create" => create(http, args).await,
        verb @ ("resume" | "pause") => {
            let segments = ["api", "vm", vm_id(args)?, verb];
            send(http, Method::POST, &segments, Some(json!({})), 60).await?;
            Ok(json!({}))
        }
        "rename" => {
            let segments = ["api", "vm", vm_id(args)?];
            let body = json!({ "displayName": text(args, "name")?.trim() });
            send(http, Method::PATCH, &segments, Some(body), 20).await?;
            Ok(json!({}))
        }
        "delete" => {
            send(http, Method::DELETE, &["api", "vm", vm_id(args)?], None, 60).await?;
            Ok(json!({}))
        }
        "attach" => {
            let id = vm_id(args)?;
            let mut body =
                json!({ "transport": "cmux-remote", "clientCapabilities": CAPABILITIES });
            if let Some(fingerprint) =
                optional_text(args, "device_fingerprint").map(str::trim).filter(|f| !f.is_empty())
            {
                put(&mut body, "deviceFingerprint", json!(fingerprint));
            }
            let answer =
                send(http, Method::POST, &["api", "vm", id, "attach-endpoint"], Some(body), 20)
                    .await?;
            attachable(&answer)
        }
        "enroll" => enroll(http, args).await,
        other => Err(Failure::Transport(format!("classic.vm has no verb {other:?}"))),
    }
}

async fn list(http: &Http) -> Result<Value, Failure> {
    let answer = send(http, Method::GET, &["api", "vm"], None, 15).await?;
    let vms = answer
        .get("vms")
        .and_then(Value::as_array)
        .ok_or_else(|| Failure::Decoding("/api/vm: no vms".into()))?;
    let mut out = json!({ "machines": vms.iter().filter_map(row).collect::<Vec<_>>() });
    if let Some(options) = answer.pointer("/limits/memoryOptionsMb").filter(|o| o.is_array()) {
        put(&mut out, "memoryOptionsMb", options.clone());
    }
    Ok(out)
}

async fn create(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let key = text(args, "idempotency_key")?.trim();
    if key.is_empty() {
        return Err(Failure::Transport("a create needs an idempotency_key".into()));
    }
    let mut body = Map::new();
    if let Some(name) = optional_text(args, "name").map(str::trim).filter(|n| !n.is_empty()) {
        body.insert("displayName".into(), json!(name));
    }
    if let Some(memory) = args.get("memory_mb").and_then(Value::as_u64) {
        body.insert("memoryMb".into(), json!(memory));
    }
    let answer =
        send_keyed(http, Method::POST, &["api", "vm"], Some(Value::Object(body)), Some(key), 300)
            .await?;
    // A create that answers no status has finished: classic's own app reads it as running.
    let mut vm = answer;
    if vm.get("status").and_then(Value::as_str).is_none_or(str::is_empty) {
        put(&mut vm, "status", json!("running"));
    }
    row(&vm).ok_or_else(|| Failure::Decoding("/api/vm: the create answered no machine".into()))
}

/// One listed VM, or none for a record with no id or a deleted VM.
pub(crate) fn row(vm: &Value) -> Option<Value> {
    let id = vm.get("id")?.as_str().map(str::trim).filter(|id| !id.is_empty())?;
    let status = vm.get("status").and_then(Value::as_str).map(str::trim).unwrap_or("unknown");
    let stage = stage(status)?;
    let name = ["displayName", "slug"]
        .iter()
        .filter_map(|key| vm.get(*key).and_then(Value::as_str).map(str::trim))
        .find(|name| !name.is_empty())
        .unwrap_or(id);
    Some(json!({ "id": id, "name": name, "status": status, "stage": stage }))
}

/// The composer's stage (`CloudMachineStage` in webviews cloudMachines.ts) for classic's status
/// word; none for a VM that is gone or going.
pub(crate) fn stage(status: &str) -> Option<&'static str> {
    Some(match status {
        "running" => "ready",
        "paused" | "pausing" | "stopped" => "paused",
        "starting" => "resuming",
        "provisioning" => "creating",
        "failed" => "failed",
        "deleting" | "destroyed" | "deleted" => return None,
        // A word this build does not know: listed, and Open tells.
        _ => "ready",
    })
}

/// The attach answer the app dials, or [`DAEMON_INCOMPATIBLE`] when this build cannot.
pub(crate) fn attachable(answer: &Value) -> Result<Value, Failure> {
    let field = |name: &str| answer.get(name).and_then(Value::as_str).map(str::trim);
    let route = field("route").filter(|route| !route.is_empty());
    let (Some("cmux-remote"), Some(route)) = (field("transport"), route) else {
        return Err(Failure::Decoding("attach-endpoint: no cmux-remote route".into()));
    };
    let incompatible = || {
        Failure::http(
            409,
            Some(DAEMON_INCOMPATIBLE.into()),
            Some(
                "This classic machine runs an older cmux. Move it to cmux Cloud to use it here."
                    .into(),
            ),
        )
    };
    // A control plane older than the trusted listener: its daemon wants a device enrollment.
    if answer.get("trustedCarrier").and_then(Value::as_bool) != Some(true) {
        return Err(incompatible());
    }
    let build = answer.get("daemonBuild").filter(|b| b.is_object());
    if let Some(protocol) = build.and_then(|b| b.get("remoteProtocol")).and_then(Value::as_u64) {
        let range = cmux_remote_protocol::REMOTE_PROTOCOL_MIN as u64
            ..=cmux_remote_protocol::REMOTE_PROTOCOL_VERSION as u64;
        if !range.contains(&protocol) {
            return Err(incompatible());
        }
    }
    let mut out = json!({ "route": route, "session": field("session").unwrap_or_default(),
        "trustedCarrier": true });
    if let Some(addresses) =
        answer.get("networkAddresses").or_else(|| answer.get("network_addresses"))
    {
        put(&mut out, "networkAddresses", addresses.clone());
    }
    if let Some(build) = build {
        put(&mut out, "daemonBuild", build.clone());
    }
    Ok(out)
}

async fn enroll(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let mut body = Map::new();
    for (arg, field) in [
        ("client_public_key", "clientPublicKey"),
        ("device_id", "deviceId"),
        ("device_fingerprint", "deviceFingerprint"),
        ("tunnel_purpose", "tunnelPurpose"),
    ] {
        let value = text(args, arg)?.trim();
        if value.is_empty() {
            return Err(Failure::Transport(format!("the call needs {arg}")));
        }
        body.insert(field.into(), json!(value));
    }
    if let Some(name) = optional_text(args, "device_name").map(str::trim).filter(|n| !n.is_empty())
    {
        body.insert("deviceName".into(), json!(name));
    }
    let answer =
        send(http, Method::POST, &["api", "vm", "tunnel"], Some(Value::Object(body)), 20).await?;
    let config = answer
        .get("clientConfig")
        .and_then(Value::as_str)
        .filter(|config| config.contains("[Interface]"))
        .ok_or_else(|| Failure::Decoding("/api/vm/tunnel: no clientConfig".into()))?;
    Ok(json!({
        "clientConfig": config,
        "tunnelId": answer.get("tunnelId").cloned().unwrap_or(Value::Null),
        "deviceFingerprint": answer.get("deviceFingerprint").cloned().unwrap_or(Value::Null),
    }))
}

/// A VM id as classic makes them: letters, digits, `_` and `-`, so it is one path segment.
fn vm_id(args: &Map<String, Value>) -> Result<&str, Failure> {
    let id = text(args, "id")?.trim();
    let ok = !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if !ok {
        return Err(Failure::Transport("the call needs a classic VM id".into()));
    }
    Ok(id)
}

/// Sets `key` of a JSON object; any other value has no keys and stays as it is.
fn put(object: &mut Value, key: &str, value: Value) {
    if let Some(object) = object.as_object_mut() {
        object.insert(key.into(), value);
    }
}

/// One classic route: its JSON answer, or classic's refusal.
async fn send(
    http: &Http,
    method: Method,
    segments: &[&str],
    body: Option<Value>,
    seconds: u64,
) -> Result<Value, Failure> {
    send_keyed(http, method, segments, body, None, seconds).await
}

/// [`send`] with an `Idempotency-Key`.
async fn send_keyed(
    http: &Http,
    method: Method,
    segments: &[&str],
    body: Option<Value>,
    key: Option<&str>,
    seconds: u64,
) -> Result<Value, Failure> {
    let path = format!("/{}", segments.join("/"));
    let reply = http
        .send(
            method,
            http.url(segments, &[]),
            body.map(Body::Json),
            key,
            Duration::from_secs(seconds),
            &path,
        )
        .await?;
    if !reply.ok() {
        return Err(vm_error(reply.status, &reply.body, reply.header_code.as_deref()));
    }
    if reply.body.is_empty() {
        return Ok(json!({}));
    }
    reply.json().ok_or_else(|| Failure::Decoding(format!("{path}: not JSON")))
}
