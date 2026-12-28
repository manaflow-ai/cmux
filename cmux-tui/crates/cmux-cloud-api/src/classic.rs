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
//!   word and the composer's stage for it ([`stage`]), and what its menu needs ([`DETAILS`]) when
//!   classic names it; a deleted VM is left out. `limits` is the plan's (sizes, ceilings, the shared
//!   pool, the saved-machine count) as classic answers it, and `memoryOptionsMb` its sizes.
//! - `create`: `POST /api/vm` (300 s) with `{displayName?, memoryMb?, networkPolicy?, agentUpdates?}`
//!   (`args.name`, `memory_mb`, `network_policy`, `agent_updates`) and the `Idempotency-Key` header
//!   (`args.idempotency_key`, required: a create costs money, so a repeat of one press never makes a
//!   second VM). Answers the new VM's row.
//! - `fork`: `POST /api/vm/{id}/fork` (300 s) with `{name?}`, keyed like a create. Answers the row.
//! - `snapshot`: `POST /api/vm/{id}/snapshot` (300 s) with `{name?}`, keyed. Answers `{snapshotId}`.
//! - `restart`: `POST /api/vm/{id}/restart` (180 s). Answers `{}`.
//! - `stats`: `GET /api/vm/{id}/stats` (20 s). Answers the VM's gauges as classic does.
//! - `usage`: `GET /api/coderouter/vm-usage/team` (15 s). Answers `{periodDays, machines: [{id,
//!   totalTokens, apiEquivalentUsd}]}`: what each VM's agents used in the last days ([`usage`]).
//! - `invite`: `POST /api/teams/{team_id}/invitations` (30 s) with `{emails, role}` (`member` or
//!   `admin`). Answers `{failed: [email]}`, the addresses it could not ask.
//! - `invite_link`: `POST /api/teams/{team_id}/links` (30 s): a link that joins as a member for 7
//!   days. Answers `{url}`.
//! - `resize`: `POST /api/vm/{id}/resize` (300 s) with the one or more of `{cpu, memoryMb, storageMb}`
//!   the caller names (`args.cpu`, `memory_mb`, `storage_mb`). Answers the gauges after it.
//! - `network`: `GET /api/vm/{id}/network` (20 s), or `PUT` (60 s) when `args.policy` is an object.
//!   Answers the policy, whether it is applied, and the preset catalog.
//! - `network_presets`: `GET /api/vm/network-presets` (20 s). Answers the preset catalog.
//! - `agent_updates`: `PUT /api/vm/{id}/agent-updates` (20 s) with `{agentUpdates}`
//!   (`args.setting`: `latest` or `image`). Answers `{}`.
//! - `open_port`: `POST /api/vm/{id}/open-port` (150 s) with `{port}`. Answers `{url, openUrl}`; the
//!   answer's token is never passed on.
//! - `open_browser`: open a new Chrome window on the VM’s first desktop. Answers `{}`.
//! - `displays`: `POST /api/vm/{id}/exec` (75 s) with classic's own display helper. Answers
//!   `{displays}`, their numbers.
//! - `new_display`: `POST /api/vm/{id}/exec` (75 s) with classic's own display helper
//!   ([`super::classic_display`]), keyed by `args.request_id` (a UUID): a repeat of one press answers
//!   the display the first made. Answers `{created, displays}`, their numbers.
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
use super::{Auth, Failure, classic_display, optional_text, text};

/// The refusal code of an attach this build cannot dial ([`attachable`]).
pub(crate) const DAEMON_INCOMPATIBLE: &str = "cloud.classic.daemon_incompatible";

/// The client capability classic's attach is told this build has.
const CAPABILITIES: [&str; 1] = ["wireguard-hub"];

/// What a listed VM carries beyond its row, passed on as classic answers it: the address to copy, the
/// image and its kind, who made it, the verbs its provider honors, its agents' update setting and
/// its size.
const DETAILS: [&str; 9] = [
    "address",
    "image",
    "createdBy",
    "kind",
    "capabilities",
    "agentUpdates",
    "resources",
    "resourceReservation",
    "createdAt",
];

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
            let body = json!({ "displayName": args.get("name").and_then(Value::as_str).map(str::trim).filter(|name| !name.is_empty()) });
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
        "fork" => fork(http, args).await,
        "snapshot" => {
            let segments = ["api", "vm", vm_id(args)?, "snapshot"];
            let key = idempotency_key(args)?;
            let body = named(args, "name");
            let answer =
                send_keyed(http, Method::POST, &segments, Some(body), Some(key), 300).await?;
            Ok(json!({ "snapshotId": answer.get("snapshotId").cloned().unwrap_or(Value::Null) }))
        }
        "restart" => {
            let segments = ["api", "vm", vm_id(args)?, "restart"];
            send(http, Method::POST, &segments, Some(json!({})), 180).await?;
            Ok(json!({}))
        }
        "usage" => {
            let segments = ["api", "coderouter", "vm-usage", "team"];
            let answer = send(http, Method::GET, &segments, None, 15).await?;
            Ok(usage(&answer))
        }
        "invite" => {
            let role = if text(args, "role")? == "admin" { "admin" } else { "member" };
            let body = json!({ "emails": args.get("emails"), "role": role });
            let segments = ["api", "teams", team_id(args)?, "invitations"];
            let answer = send(http, Method::POST, &segments, Some(body), 30).await?;
            let failed = answer.get("failed").and_then(Value::as_array);
            let emails = failed.into_iter().flatten().filter_map(|row| row.get("email"));
            Ok(json!({ "failed": emails.collect::<Vec<_>>() }))
        }
        "invite_link" => {
            let body = json!({ "expiresInDays": 7, "maxUses": null });
            let segments = ["api", "teams", team_id(args)?, "links"];
            let answer = send(http, Method::POST, &segments, Some(body), 30).await?;
            Ok(json!({ "url": answer.get("url") }))
        }
        "stats" => send(http, Method::GET, &["api", "vm", vm_id(args)?, "stats"], None, 20).await,
        "resize" => {
            let segments = ["api", "vm", vm_id(args)?, "resize"];
            let mut body = Map::new();
            for (arg, field) in
                [("cpu", "cpu"), ("memory_mb", "memoryMb"), ("storage_mb", "storageMb")]
            {
                if let Some(size) = args.get(arg).and_then(Value::as_u64) {
                    body.insert(field.into(), json!(size));
                }
            }
            if body.is_empty() {
                return Err(Failure::Transport(
                    "a resize needs cpu, memory_mb or storage_mb".into(),
                ));
            }
            send(http, Method::POST, &segments, Some(Value::Object(body)), 300).await
        }
        "network" => {
            let segments = ["api", "vm", vm_id(args)?, "network"];
            match args.get("policy").filter(|policy| policy.is_object()) {
                Some(policy) => send(http, Method::PUT, &segments, Some(policy.clone()), 60).await,
                None => send(http, Method::GET, &segments, None, 20).await,
            }
        }
        "network_presets" => {
            send(http, Method::GET, &["api", "vm", "network-presets"], None, 20).await
        }
        "agent_updates" => {
            let segments = ["api", "vm", vm_id(args)?, "agent-updates"];
            let body = json!({ "agentUpdates": text(args, "setting")? });
            send(http, Method::PUT, &segments, Some(body), 20).await?;
            Ok(json!({}))
        }
        "open_port" => {
            let segments = ["api", "vm", vm_id(args)?, "open-port"];
            let port = args
                .get("port")
                .and_then(Value::as_u64)
                .filter(|port| (1..=65_535).contains(port))
                .ok_or_else(|| Failure::Transport("the call needs a port, 1 to 65535".into()))?;
            let answer =
                send(http, Method::POST, &segments, Some(json!({ "port": port })), 150).await?;
            let field = |name: &str| answer.get(name).cloned().unwrap_or(Value::Null);
            Ok(json!({ "url": field("url"), "openUrl": field("openUrl") }))
        }
        verb @ ("displays" | "new_display" | "open_browser") => {
            let command = match verb {
                "open_browser" => classic_display::open_browser(),
                "new_display" => classic_display::create(text(args, "request_id")?)?,
                _ => classic_display::list(),
            };
            let body = json!({ "command": command, "timeoutMs": 65_000 });
            let segments = ["api", "vm", vm_id(args)?, "exec"];
            let answer = send(http, Method::POST, &segments, Some(body), 75).await?;
            match verb {
                "open_browser" => classic_display::browser_opened(&answer),
                "new_display" => classic_display::made(&answer),
                _ => classic_display::listed(&answer),
            }
        }
        other => Err(Failure::Transport(format!("classic.vm has no verb {other:?}"))),
    }
}

async fn list(http: &Http) -> Result<Value, Failure> {
    let answer = send(http, Method::GET, &["api", "vm"], None, 25).await?;
    let vms = answer
        .get("vms")
        .and_then(Value::as_array)
        .ok_or_else(|| Failure::Decoding("/api/vm: no vms".into()))?;
    let mut out = json!({ "machines": vms.iter().filter_map(row).collect::<Vec<_>>() });
    if let Some(options) = answer.pointer("/limits/memoryOptionsMb").filter(|o| o.is_array()) {
        put(&mut out, "memoryOptionsMb", options.clone());
    }
    if let Some(limits) = answer.get("limits").filter(|limits| limits.is_object()) {
        put(&mut out, "limits", limits.clone());
    }
    Ok(out)
}

async fn create(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let key = idempotency_key(args)?;
    let mut body = Map::new();
    if let Some(name) = optional_text(args, "name").map(str::trim).filter(|n| !n.is_empty()) {
        body.insert("displayName".into(), json!(name));
    }
    if let Some(memory) = args.get("memory_mb").and_then(Value::as_u64) {
        body.insert("memoryMb".into(), json!(memory));
    }
    if let Some(policy) = args.get("network_policy").filter(|policy| policy.is_object()) {
        body.insert("networkPolicy".into(), policy.clone());
    }
    if let Some(setting) = optional_text(args, "agent_updates").filter(|s| !s.is_empty()) {
        body.insert("agentUpdates".into(), json!(setting));
    }
    let answer =
        send_keyed(http, Method::POST, &["api", "vm"], Some(Value::Object(body)), Some(key), 300)
            .await?;
    made(answer)
}

async fn fork(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    let segments = ["api", "vm", vm_id(args)?, "fork"];
    let key = idempotency_key(args)?;
    let body = named(args, "name");
    let mut answer =
        send_keyed(http, Method::POST, &segments, Some(body.clone()), Some(key), 300).await?;
    // The fork's answer leaves out the name it was given.
    if let (None, Some(name)) = (answer.get("displayName"), body.get("name")) {
        put(&mut answer, "displayName", name.clone());
    }
    made(answer)
}

/// The row of a VM a create or a fork just made.
fn made(answer: Value) -> Result<Value, Failure> {
    // A create that answers no status has finished: classic's own app reads it as running.
    let mut vm = answer;
    if vm.get("status").and_then(Value::as_str).is_none_or(str::is_empty) {
        put(&mut vm, "status", json!("running"));
    }
    row(&vm).ok_or_else(|| Failure::Decoding("/api/vm: the create answered no machine".into()))
}

/// `{name}` when `args` names one, else `{}`.
fn named(args: &Map<String, Value>, arg: &str) -> Value {
    match optional_text(args, arg).map(str::trim).filter(|name| !name.is_empty()) {
        Some(name) => json!({ "name": name }),
        None => json!({}),
    }
}

/// The key of a call that makes something: a repeat with it never makes a second one.
fn idempotency_key(args: &Map<String, Value>) -> Result<&str, Failure> {
    let key = text(args, "idempotency_key")?.trim();
    if key.is_empty() {
        return Err(Failure::Transport("the call needs an idempotency_key".into()));
    }
    Ok(key)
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
    let mut out = json!({ "id": id, "name": name, "status": status, "stage": stage });
    for key in DETAILS {
        if let Some(value) = vm.get(key).filter(|value| !value.is_null()) {
            put(&mut out, key, value.clone());
        }
    }
    Some(out)
}

/// What each listed VM's agents used, by the id `list` answers for it; none while classic has no
/// reading, which is not the same as a reading of zero.
pub(crate) fn usage(answer: &Value) -> Value {
    let ready = answer.get("kind").and_then(Value::as_str) == Some("ready");
    let machines = answer.get("machines").and_then(Value::as_array).filter(|_| ready);
    let rows = machines.into_iter().flatten().filter_map(|machine| {
        let id = machine.get("providerVmId")?.as_str().filter(|id| !id.is_empty())?;
        let field = |name: &str| machine.pointer(&format!("/totals/{name}")).cloned();
        Some(json!({ "id": id, "totalTokens": field("totalTokens")?,
            "apiEquivalentUsd": field("apiEquivalentUsd")? }))
    });
    json!({ "periodDays": answer.get("periodDays").cloned().unwrap_or(json!(30)),
        "machines": rows.collect::<Vec<_>>() })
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
    id(args, "id", "the call needs a classic VM id")
}

fn team_id(args: &Map<String, Value>) -> Result<&str, Failure> {
    id(args, "team_id", "the call needs a team id")
}

/// The id at `key`, safe as one path segment.
fn id<'a>(args: &'a Map<String, Value>, key: &str, missing: &str) -> Result<&'a str, Failure> {
    let id = text(args, key)?.trim();
    let ok = !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if !ok {
        return Err(Failure::Transport(missing.into()));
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
