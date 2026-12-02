//! The app's device channel, `share-host/device.sock`: this Mac's one hub device, lent to the
//! app in the JSON lines the cmux Remote Screen Sharing worker speaks (the app's
//! `CmuxRemoteDevices` and `RemoteDeviceChannel`), so the app signs, opens relay secrets and
//! hears pushes as the daemon's device. Only this user's processes connect (the kernel's peer
//! uid). Requests are `{"id":N,"method":M,"params":{..}}`; answers `{"id":N,"ok":true,
//! "result":{..}}` or `{"id":N,"ok":false,"error":{"message":..,"code"?:..}}`; a subscribed
//! channel also gets `{"event":"push","text":"<push json>"}`, and a watching one
//! (`device.watch`) `{"event":"online","id":..,"user_id":..}` each time the daemon comes online
//! as its device.
//!
//! `share-host serve` serves the channel whether or not this machine is joined: `host.status`,
//! `capabilities`, the consent calls and the person proof answer always; the device's own
//! methods need a joined machine's hub device and refuse with `not_joined` until then.
//!
//! Consent ([`CAPABILITY_CONSENT`]): `consent.get` reads this machine's consent record (the
//! object the agent daemon's `machine_consent_get` answered); `consent.set {surface, granted}`
//! changes it. A revoke (`granted: false`) narrows and any connection of this user may send it;
//! a grant (`true`), or `null` (screen or control: the signed grants decide again), only a
//! connection proven as the person ([`crate::person`]).

use super::state::Shared;
use cmux_hub_host::b64;
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::PoisonError;
use tokio_util::codec::{Framed, LinesCodec};

/// The consent calls' capability.
pub(crate) const CAPABILITY_CONSENT: &str = "machine-consent-v1";
/// The person proof's capability (`person.challenge`, `person.prove`, `person.holds`,
/// `person.enroll`).
pub(crate) const CAPABILITY_PERSON: &str = "person-proof-v1";
/// What this channel serves beyond the device's methods.
pub(crate) const CAPABILITIES: [&str; 2] = [CAPABILITY_CONSENT, CAPABILITY_PERSON];

/// The longest request line (a relay blob to open is far smaller).
const MAX_LINE: usize = 1 << 20;

/// What one request does to its channel besides the answer.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum After {
    Nothing,
    /// `hub.subscribe`: the channel gets every push from now on.
    Subscribe,
    /// `device.watch`: the channel hears `{"event":"online","id":..,"user_id":..}` now when the
    /// daemon is online and each time it comes online again (a new sign-in or device).
    Watch,
}

/// One connection's state: its person challenge and its peer.
pub(crate) struct Conn {
    pub(crate) challenge: crate::person::Challenge,
    /// The peer is the signed cmux app that contains this binary (read at accept, macOS only).
    pub(crate) app_peer: bool,
}

/// A request line, parsed: its id, method and params; Err with the answer for a line that is
/// not a request.
fn parse(line: &str) -> Result<(Value, String, Value), Value> {
    let Ok(request) = serde_json::from_str::<Value>(line) else {
        return Err(json!({"ok": false, "error": {"message": "not a JSON request"}}));
    };
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let method = request.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
    let params = request.get("params").cloned().unwrap_or_else(|| json!({}));
    Ok((id, method, params))
}

/// A failed request's error: its words and, for a refusal the app acts on, a code.
pub(crate) struct Refusal {
    message: String,
    code: Option<&'static str>,
}

impl From<String> for Refusal {
    fn from(message: String) -> Self {
        Self { message, code: None }
    }
}

impl From<&str> for Refusal {
    fn from(message: &str) -> Self {
        Self { message: message.to_owned(), code: None }
    }
}

fn reply(id: Value, result: Result<Value, Refusal>) -> Value {
    match result {
        Ok(result) => json!({"id": id, "ok": true, "result": result}),
        Err(refusal) => {
            let mut error = json!({"message": refusal.message});
            if let (Some(code), Some(fields)) = (refusal.code, error.as_object_mut()) {
                fields.insert("code".into(), json!(code));
            }
            json!({"id": id, "ok": false, "error": error})
        }
    }
}

/// The answer to one request line that is not a consent call ([`is_consent`]).
pub(crate) fn answer(conn: &mut Conn, line: &str) -> (Value, After) {
    let (id, method, params) = match parse(line) {
        Ok(request) => request,
        Err(answer) => return (answer, After::Nothing),
    };
    match method_result(conn, &method, &params) {
        Ok((result, after)) => (reply(id, Ok(result)), after),
        Err(refusal) => (reply(id, Err(refusal)), After::Nothing),
    }
}

/// Whether `line` is a consent call (answered off the async threads: it reads and writes files
/// under a lock).
fn is_consent(line: &str) -> bool {
    parse(line).is_ok_and(|(_, method, _)| method.starts_with("consent."))
}

/// The answer to a consent call; `person` says whether the connection proved the person.
/// Blocking (file reads and writes).
pub(crate) fn consent_answer(line: &str, person: bool) -> Value {
    let (id, method, params) = match parse(line) {
        Ok(request) => request,
        Err(answer) => return answer,
    };
    reply(id, consent_result(&method, &params, person))
}

fn consent_result(method: &str, params: &Value, person: bool) -> Result<Value, Refusal> {
    let account = crate::machine_record::machine_user_id();
    match method {
        "consent.get" => {
            let mut status = crate::consent::consent_status_for(params);
            if let Some(fields) = status.as_object_mut() {
                fields.insert("account".into(), json!(account));
                let folder =
                    crate::machine_record::authority().ok().map(|a| a.root().to_path_buf());
                fields.insert("folder".into(), json!(folder));
            }
            Ok(status)
        }
        "consent.set" => {
            let surface = params
                .get("surface")
                .and_then(Value::as_str)
                .filter(|surface| crate::machine_record::is_consent_surface(surface))
                .ok_or("surface must be screen, control or signedInMachines")?;
            // A grant widens what reaches this Mac, and null lets signed grants decide again
            // (which may widen): the person only. A revoke narrows: any connection of this user.
            let widens = match params.get("granted") {
                Some(Value::Bool(granted)) => *granted,
                Some(Value::Null) if matches!(surface, "screen" | "control") => true,
                _ => {
                    return Err(
                        "granted must be true or false (or null for screen or control)".into()
                    );
                }
            };
            if widens && !person {
                return Err(Refusal {
                    message: "changing this machine's consent needs the person proof; use the local cmux app"
                        .to_owned(),
                    code: Some("person_required"),
                });
            }
            let authority = crate::machine_record::authority()
                .map_err(|_| Refusal::from("the local consent store is unavailable"))?;
            let consent = match params.get("granted") {
                Some(Value::Bool(granted)) => authority.set_as(surface, *granted, account.clone()),
                _ => authority.set_local(surface, None, account.as_deref()),
            }
            .map_err(|e| Refusal::from(format!("the consent was not changed: {e}")))?;
            // As the account this machine is joined as now reads it, like `consent.get`.
            Ok(crate::machine_consent::for_account(json!({"consent": consent}), account.as_deref()))
        }
        _ => Err(format!("unknown method {}", cmux_hub_host::printable(method)).into()),
    }
}

/// `host.status`: this serve's status. `running` says that `share-host serve` runs (it answers
/// here); `hostRunning` whether its share host serves (joined, link started).
pub(crate) fn serving_status(mut status: Value) -> Value {
    if let Some(fields) = status.as_object_mut() {
        let host = fields.get("running").and_then(Value::as_bool).unwrap_or(false);
        fields.insert("hostRunning".into(), json!(host));
        fields.insert("running".into(), json!(true));
        fields.insert("capabilities".into(), json!(CAPABILITIES));
        fields.insert("personKey".into(), json!(crate::person::keyed()));
    }
    status
}

fn method_result(conn: &mut Conn, method: &str, params: &Value) -> Result<(Value, After), Refusal> {
    let text = |key: &str| params.get(key).and_then(Value::as_str);
    let done = |result: Value| Ok((result, After::Nothing));
    match method {
        // `cmux share-host status` from another process: this serve's status.
        "host.status" => return done(serving_status(super::state::status_now())),
        "capabilities" => return done(json!({"capabilities": CAPABILITIES})),
        "person.challenge" => return done(conn.challenge.json()),
        "person.prove" => {
            conn.challenge.prove(text("proof").unwrap_or_default())?;
            return done(json!({"person": true}));
        }
        "person.holds" => return done(conn.challenge.holds(text("nonce").unwrap_or_default())?),
        "person.enroll" => {
            crate::person::enroll(conn.app_peer, text("key"))?;
            return done(json!({"enrolled": true}));
        }
        _ => {}
    }
    let Some(shared) = super::state::running() else {
        return Err(Refusal {
            message: "this machine has no hub device yet: it is not joined".to_owned(),
            code: Some("not_joined"),
        });
    };
    device_result(&shared, method, params)
}

/// The device's own methods, on a joined machine's share host.
fn device_result(shared: &Shared, method: &str, params: &Value) -> Result<(Value, After), Refusal> {
    let text = |key: &str| params.get(key).and_then(Value::as_str);
    let bytes =
        |key: &str| text(key).and_then(b64::decode).ok_or_else(|| format!("{key} is not base64"));
    let hub = shared.hub();
    let done = |result: Value| Ok((result, After::Nothing));
    match method {
        // This device is the daemon's: its registration (and a new identity when the hub
        // refused the old one) is the daemon's too, so a renewal answers the identity it holds.
        "device.identity" | "device.renew" => {
            let signing = hub.device.signer().map_err(|e| e.to_string())?.public_key();
            let agreement = hub.device.agreement_key().map_err(|e| e.to_string())?;
            let mut result = json!({"id": hub.device.id, "signing_key": signing,
                                    "agreement_key": agreement});
            // The account the daemon signed in as: the app uses this device only for its own.
            // A link the hub stopped (it removed or signed out this device, link.rs `Hold::Fatal`)
            // names no account: the hub no longer lists the device, so an app that took it would
            // draw no This Mac and its socket would never connect (hq run 45954248647:
            // host.open_sharing.not_found). The app keeps its own identity instead.
            let usable = shared.link().state != "stopped";
            if let (true, Some(user), Some(fields)) =
                (usable, hub.user_id(), result.as_object_mut())
            {
                fields.insert("user_id".into(), Value::String(user));
            }
            done(result)
        }
        "device.sign" => {
            let signature = hub.sign(&bytes("message")?).map_err(|e| e.to_string())?;
            done(json!({"signature": b64::encode(&signature)}))
        }
        "device.open" => {
            let plaintext = hub
                .device
                .open_sealed(&bytes("ciphertext")?, &bytes("encapsulated_key")?, &bytes("info")?)
                .map_err(|e| e.to_string())?;
            done(json!({"plaintext": b64::encode(&plaintext)}))
        }
        "hub.subscribe" => Ok((json!({}), After::Subscribe)),
        "device.watch" => Ok((json!({}), After::Watch)),
        // The app's settings for the worker: accepted, and shown by `share-host status`.
        "host.mode" | "consent" | "hub.anchored" | "hub.signed_out" => {
            let mut app = shared.app.lock().unwrap_or_else(PoisonError::into_inner);
            match method {
                "host.mode" => app.host_mode = params.get("mode").cloned(),
                "consent" => app.consent = Some(params.clone()),
                "hub.anchored" => {
                    app.anchored = Some(params.clone());
                    app.signed_out = false;
                }
                _ => app.signed_out = true,
            }
            done(json!({}))
        }
        _ => Err(format!("unknown method {}", cmux_hub_host::printable(method)).into()),
    }
}

/// Serves the channel at `path` until the daemon stops.
pub(crate) async fn serve(path: PathBuf) {
    if let Err(e) = serve_at(&path).await {
        tracing::warn!("{}: the device channel stopped: {e}", super::LOG);
    }
}

async fn serve_at(path: &std::path::Path) -> anyhow::Result<()> {
    use std::os::unix::fs::FileTypeExt;
    if let Some(parent) = path.parent() {
        cmux_hub_host::identity::private_dir(parent).map_err(|e| anyhow::anyhow!("{e}"))?;
    }
    // A socket left by an earlier daemon; anything else at the path is not ours to remove. Read,
    // removed and narrowed in the held home (`home_fs`), never a replacement at the same path.
    if std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket()) {
        std::fs::remove_file(path)?;
    }
    let listener = tokio::net::UnixListener::bind(path)?;
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    };
    // SAFETY: geteuid has no preconditions.
    let me = unsafe { libc::geteuid() };
    let mut connections = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                if stream.peer_cred().ok().map(|cred| cred.uid()) != Some(me) {
                    continue;
                }
                let app_peer = app_peer(&stream);
                connections.spawn(connection(stream, app_peer));
            }
            Some(_) = connections.join_next(), if !connections.is_empty() => {}
        }
    }
}

/// Whether the peer of `stream` is the signed cmux app that contains this binary: its audit
/// token, read now, against the app's code requirement. False off macOS and in unsigned builds.
fn app_peer(stream: &tokio::net::UnixStream) -> bool {
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd as _;
        cmux_link::app_caller::signed_app_build()
            && cmux_link::app_caller::peer_token(stream.as_raw_fd())
                .is_some_and(|token| cmux_link::app_caller::verify_containing_app(&token).is_ok())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = stream;
        false
    }
}

/// One app connection: answers its requests in order and, once subscribed, sends it pushes.
async fn connection(stream: tokio::net::UnixStream, app_peer: bool) {
    let mut framed = Framed::new(stream, LinesCodec::new_with_max_length(MAX_LINE));
    let (sender, mut pushes) = tokio::sync::mpsc::unbounded_channel::<String>();
    let mut sender = Some(sender);
    let mut conn = Conn { challenge: crate::person::Challenge::new(), app_peer };
    loop {
        tokio::select! {
            line = framed.next() => {
                let Some(Ok(line)) = line else { return };
                let (reply, after) = if is_consent(&line) {
                    let person = conn.challenge.proven();
                    let answered = tokio::task::spawn_blocking(move || consent_answer(&line, person)).await;
                    let reply = answered.unwrap_or_else(|_| {
                        json!({"ok": false, "error": {"message": "the consent store is unavailable"}})
                    });
                    (reply, After::Nothing)
                } else {
                    answer(&mut conn, &line)
                };
                if framed.send(reply.to_string()).await.is_err() {
                    return;
                }
                if after != After::Nothing
                    && let Some(shared) = super::state::running()
                    && let Some(sender) = sender.take()
                {
                    if after == After::Watch {
                        shared.watch(sender);
                    } else {
                        shared.subscribe(sender);
                    }
                }
            }
            Some(push) = pushes.recv() => {
                if framed.send(push).await.is_err() {
                    return;
                }
            }
        }
    }
}
