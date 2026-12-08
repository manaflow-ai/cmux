//! The device hub client of a screen host (docs/device-hub/PROTOCOL.md): device-signed
//! requests, the account session (a Stack token exchanged once at `enable`, then device-key
//! renewal of a host-scoped session; or a joined machine's sign-in with its machine
//! credential), and the hub's two WebSockets.

use crate::Res;
use crate::b64;
use crate::identity::{Device, Signer};
use crate::net::{self, Url, WebSocket};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

/// The folder the cmux Cloud image keeps its markers in (mirrors `acpmux::cloud_host`).
const CLOUD_ETC: &str = "/etc/cmux";
/// Any one of these in [`CLOUD_ETC`] marks a cmux Cloud VM.
const CLOUD_MARKS: [&str; 3] = ["image-stamp", "bake-instance-id", "vm-kind"];
const CMUX_VM_ID_VAR: &str = "CMUX_VM_ID";

/// The device kind this host registers with (`POST /v1/devices` `kind`): `"cloud"` when running
/// on a cmux Cloud VM, else the locally detected hardware kind (`macbook`, `linux-desktop`, …).
pub(crate) fn registered_kind() -> &'static str {
    static CLOUD: OnceLock<bool> = OnceLock::new();
    let is_cloud = *CLOUD.get_or_init(|| {
        let vm_id = std::env::var(CMUX_VM_ID_VAR).ok();
        is_cloud_vm_in(Path::new(CLOUD_ETC), vm_id.as_deref())
    });
    if is_cloud {
        cmux_device_kind::DeviceKind::Cloud.as_str()
    } else {
        cmux_device_kind::this_device().kind.as_str()
    }
}

/// [`registered_kind`] for a given `/etc/cmux` directory, `CMUX_VM_ID` value, and detected kind.
pub(crate) fn registered_kind_in(
    etc: &Path,
    vm_id: Option<&str>,
    detected: cmux_device_kind::DeviceKind,
) -> &'static str {
    if is_cloud_vm_in(etc, vm_id) {
        cmux_device_kind::DeviceKind::Cloud.as_str()
    } else {
        detected.as_str()
    }
}

fn is_cloud_vm_in(etc: &Path, vm_id: Option<&str>) -> bool {
    vm_id.is_some_and(|id| !id.trim().is_empty())
        || CLOUD_MARKS.iter().any(|mark| std::fs::symlink_metadata(etc.join(mark)).is_ok())
}

/// Renew the account session when less than this is left (ms).
const RENEW_BEFORE_MS: u64 = 5 * 60 * 1000;

/// This process's hub build space (`CMUX_BUILD_SPACE`, `dev:<slug>`), the one [`Hub::new`]
/// sends; an error when a tagged dev build's launcher gave none or a malformed one.
pub fn process_build_space() -> Res<Option<&'static str>> {
    Ok(cmux_build_space::process()?.map(cmux_build_space::BuildSpace::as_str))
}

/// A refusal from the hub: `{error:{code, message}}`.
#[derive(Debug, Clone, PartialEq)]
pub struct HubError {
    pub status: u16,
    pub code: String,
    pub message: String,
}

impl HubError {
    #[allow(
        clippy::indexing_slicing,
        reason = "serde_json's Value index reads Null for a missing key; the cut is within the body"
    )]
    pub fn from_body(status: u16, body: &[u8]) -> Self {
        let value: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
        let field = |k: &str| value["error"][k].as_str().unwrap_or_default().to_owned();
        let mut message = field("message");
        if message.is_empty() {
            message = String::from_utf8_lossy(&body[..body.len().min(200)]).into_owned();
        }
        Self { status, code: field("code"), message }
    }
}

impl std::fmt::Display for HubError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The hub's own text, printed to the journal: no terminal control characters.
        write!(
            f,
            "device hub {} {}: {}",
            self.status,
            crate::printable(&self.code),
            crate::printable(&self.message)
        )
    }
}

impl std::error::Error for HubError {}

/// The string a device signs: `"<METHOD>\n<path+query>\n<ts>\n<hex sha256 of body or empty>"`.
pub fn signing_string(method: &str, target: &str, ts: u64, body: Option<&[u8]>) -> String {
    let digest = body
        .map(|b| crate::hex(ring::digest::digest(&ring::digest::SHA256, b).as_ref()))
        .unwrap_or_default();
    format!("{method}\n{target}\n{ts}\n{digest}")
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// How the hub client renews the account session when it is about to end.
#[derive(Clone, PartialEq)]
pub enum Renewal {
    /// `POST /v1/auth/device`: the device key alone, for a device `enable` anchored.
    DeviceAnchor,
    /// `POST /v1/auth/machine`: a machine the person joined to cmux signs in again with its
    /// cmux-platform machine credential (the hub never anchors it).
    Machine { credential: String },
}

impl std::fmt::Debug for Renewal {
    // The credential is a secret: never in a log line.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::DeviceAnchor => f.write_str("DeviceAnchor"),
            Self::Machine { .. } => f.write_str("Machine { credential: <redacted> }"),
        }
    }
}

pub struct Hub {
    pub origin: String,
    pub device: Device,
    signer: Signer,
    renewal: Renewal,
    user_id: Mutex<Option<String>>,
    /// The account session and when it ends (ms).
    session: Mutex<Option<(String, u64)>>,
    /// The hub data space every request names (`X-Cmux-Build-Space`): a tagged dev build's
    /// `dev:<slug>`, else none (the default space). The hub keeps one account per space, so a
    /// host in another space than its viewers is a device they cannot find (404 not_found).
    space: Option<cmux_build_space::BuildSpace>,
}

impl Hub {
    /// A hub client that renews with the device anchor.
    pub fn new(origin: &str, device: Device, user_id: Option<String>) -> Res<Self> {
        Self::with_renewal(origin, device, user_id, Renewal::DeviceAnchor)
    }

    /// A hub client that renews the account session the way `renewal` says.
    pub fn with_renewal(
        origin: &str,
        device: Device,
        user_id: Option<String>,
        renewal: Renewal,
    ) -> Res<Self> {
        Self::in_space(origin, device, user_id, renewal, cmux_build_space::process()?.cloned())
    }

    /// [`Self::with_renewal`] in an explicit build space instead of this process's
    /// (`CMUX_BUILD_SPACE`).
    pub fn in_space(
        origin: &str,
        device: Device,
        user_id: Option<String>,
        renewal: Renewal,
        space: Option<cmux_build_space::BuildSpace>,
    ) -> Res<Self> {
        Url::parse(origin)?;
        Ok(Self {
            space,
            origin: origin.trim_end_matches('/').to_owned(),
            signer: device.signer()?,
            device,
            renewal,
            user_id: Mutex::new(user_id),
            session: Mutex::new(None),
        })
    }

    /// The build space this client's requests name (`dev:<slug>`), if any.
    pub fn build_space(&self) -> Option<&str> {
        self.space.as_ref().map(cmux_build_space::BuildSpace::as_str)
    }

    pub fn user_id(&self) -> Option<String> {
        self.user_id.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    #[cfg(test)]
    pub fn signing_key(&self) -> String {
        self.signer.public_key()
    }

    pub fn sign(&self, message: &[u8]) -> Res<Vec<u8>> {
        self.signer.sign(message)
    }

    /// `X-Device-Id`, `X-Device-Ts`, `X-Device-Sig` for one request, and the build space's
    /// `X-Cmux-Build-Space` when the client has one (every request and socket goes through here).
    pub fn device_headers(
        &self,
        method: &str,
        target: &str,
        body: Option<&[u8]>,
    ) -> Res<Vec<(String, String)>> {
        let ts = now_ms() / 1000;
        let sig = self.signer.sign(signing_string(method, target, ts, body).as_bytes())?;
        let mut headers = vec![
            ("X-Device-Id".into(), self.device.id.clone()),
            ("X-Device-Ts".into(), ts.to_string()),
            ("X-Device-Sig".into(), b64::encode(&sig)),
        ];
        headers.extend(self.space_header());
        Ok(headers)
    }

    fn space_header(&self) -> Option<(String, String)> {
        self.space.as_ref().map(|s| (cmux_build_space::HEADER.into(), s.as_str().to_owned()))
    }

    fn send(
        &self,
        method: &str,
        path: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
        signed: bool,
    ) -> Res<Value> {
        let url = Url::join(&self.origin, path)?;
        let bytes = body.map(serde_json::to_vec).transpose()?;
        let mut headers = if signed {
            self.device_headers(method, &url.target, bytes.as_deref())?
        } else {
            self.space_header().into_iter().collect()
        };
        if let Some(token) = bearer {
            headers.push(("Authorization".into(), format!("Bearer {token}")));
        }
        let response = net::request(method, &url, &headers, bytes.as_deref())?;
        if !(200..300).contains(&response.status) {
            return Err(HubError::from_body(response.status, &response.body).into());
        }
        if response.body.is_empty() {
            return Ok(Value::Null);
        }
        Ok(serde_json::from_slice(&response.body)?)
    }

    /// `POST /v1/auth/stack`: the account session for a Stack access token (`enable`).
    #[allow(
        clippy::indexing_slicing,
        reason = "serde_json's Value index reads Null for a missing key"
    )]
    pub fn sign_in_with_stack(&self, token: &str) -> Res<String> {
        let answer =
            self.send("POST", "/v1/auth/stack", Some(&json!({ "token": token })), None, false)?;
        let session =
            answer["session"].as_str().ok_or("no session in the hub's answer")?.to_owned();
        let user = answer["userId"].as_str().ok_or("no userId in the hub's answer")?.to_owned();
        let expires = answer["expiresAt"].as_u64().unwrap_or(now_ms() + 30 * 60 * 1000);
        *self.user_id.lock().unwrap_or_else(|e| e.into_inner()) = Some(user.clone());
        *self.session.lock().unwrap_or_else(|e| e.into_inner()) = Some((session, expires));
        Ok(user)
    }

    /// A fresh account session and when it ends (ms), the way `renewal` says.
    #[allow(
        clippy::indexing_slicing,
        reason = "serde_json's Value index reads Null for a missing key"
    )]
    fn renew(&self) -> Res<(String, u64)> {
        let answer = match &self.renewal {
            // A host-scoped session from the device key alone (the anchor that `enable`
            // recorded lets this device renew for 30 days).
            Renewal::DeviceAnchor => {
                #[cfg(not(windows))]
                const NOT_ENABLED: &str = "not enabled: run `cmux-rd linux-host enable` first";
                #[cfg(windows)]
                const NOT_ENABLED: &str = "not enabled: run `cmux-rd windows-host enable` first";
                let user = self.user_id().ok_or(NOT_ENABLED)?;
                let body = json!({ "userId": user });
                self.send("POST", "/v1/auth/device", Some(&body), None, true)?
            }
            // A `machine` session for this one device. Unsigned, like `/v1/auth/stack`: the
            // hub asks cmux-platform whose credential it is and names that person in `userId`.
            Renewal::Machine { credential } => {
                let body = json!({ "credential": credential, "deviceId": self.device.id });
                let answer = self.send("POST", "/v1/auth/machine", Some(&body), None, false)?;
                let user =
                    answer["userId"].as_str().ok_or("no userId in the hub's answer")?.to_owned();
                *self.user_id.lock().unwrap_or_else(|e| e.into_inner()) = Some(user);
                answer
            }
        };
        let session =
            answer["session"].as_str().ok_or("no session in the hub's answer")?.to_owned();
        let expires = answer["expiresAt"].as_u64().unwrap_or(now_ms() + 30 * 60 * 1000);
        Ok((session, expires))
    }

    /// The account session, renewed when it is about to end.
    pub fn session(&self) -> Res<String> {
        let mut slot = self.session.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((token, expires)) = slot.as_ref()
            && *expires > now_ms() + RENEW_BEFORE_MS
        {
            return Ok(token.clone());
        }
        let fresh = self.renew()?;
        let token = fresh.0.clone();
        *slot = Some(fresh);
        Ok(token)
    }

    /// One account call, signed by the device.
    pub fn call(&self, method: &str, path: &str, body: Option<&Value>) -> Res<Value> {
        let session = self.session()?;
        self.send(method, path, body, Some(&session), true)
    }

    /// `POST /v1/devices`: registers this device as `platform` (`linux`, `macos`), with
    /// `"cloud"` on a cmux Cloud VM or its locally detected hardware kind otherwise.
    pub fn register(&self, platform: &str) -> Res<Value> {
        self.register_with(platform, serde_json::Map::new())
    }

    /// [`Hub::register`] with `extra` fields in the body, e.g. the acpmux share host's
    /// `shareByJoin`. The device's own fields win over an extra of the same name.
    pub fn register_with(
        &self,
        platform: &str,
        extra: serde_json::Map<String, Value>,
    ) -> Res<Value> {
        let mut body = extra;
        body.insert("id".into(), json!(self.device.id));
        body.insert("name".into(), json!(self.device.name));
        body.insert("platform".into(), json!(platform));
        body.insert("kind".into(), json!(registered_kind()));
        body.insert("signingKey".into(), json!(self.signer.public_key()));
        body.insert("agreementKey".into(), json!(self.device.agreement_key()?));
        self.call("POST", "/v1/devices", Some(&Value::Object(body)))
    }

    /// `POST /v1/auth/device/anchor`: lets this device renew its own host session. Returns
    /// when the anchor ends (ms).
    #[allow(
        clippy::indexing_slicing,
        reason = "serde_json's Value index reads Null for a missing key"
    )]
    pub fn anchor(&self) -> Res<u64> {
        let answer = self.call("POST", "/v1/auth/device/anchor", Some(&json!({})))?;
        Ok(answer["anchoredUntil"].as_u64().unwrap_or(0))
    }

    /// `PUT /v1/devices/:id/mac-screen`: this device's sharing switch.
    pub fn set_shared(&self, shared: bool) -> Res<Value> {
        let path = format!("/v1/devices/{}/mac-screen", self.device.id);
        self.call("PUT", &path, Some(&json!({ "shared": shared })))
    }

    /// `POST /v1/sessions/:id/decision`.
    #[allow(
        clippy::indexing_slicing,
        reason = "the body is a JSON object, so setting a key cannot fail"
    )]
    pub fn decide(&self, session: &str, decision: &str, scope: Option<&str>) -> Res<Value> {
        let mut body = json!({ "decision": decision });
        if let Some(scope) = scope {
            body["scope"] = json!(scope);
        }
        self.call("POST", &format!("/v1/sessions/{}/decision", path_segment(session)?), Some(&body))
    }

    /// `POST /v1/sessions/:id/end`.
    pub fn end(&self, session: &str, reason: &str) -> Res<()> {
        let body = json!({ "reason": reason });
        self.call("POST", &format!("/v1/sessions/{}/end", path_segment(session)?), Some(&body))
            .map(|_| ())
    }

    /// The User DO socket (`GET /v1/user/ws`).
    pub fn user_socket(&self) -> Res<WebSocket> {
        let url = Url::join(&self.origin, "/v1/user/ws")?;
        let mut headers = self.device_headers("GET", &url.target, None)?;
        headers.push(("Authorization".into(), format!("Bearer {}", self.session()?)));
        WebSocket::connect(&url, &headers)
    }

    /// A session's signaling socket: `signalURL?ticket=<jws>` with the device headers (the
    /// ticket admits it; no account session).
    pub fn session_socket(&self, signal_url: &str, ticket: &str) -> Res<WebSocket> {
        if !ticket.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)) {
            return Err("the ticket is not a compact JWS".into());
        }
        let separator = if signal_url.contains('?') { '&' } else { '?' };
        let url = Url::parse(&format!("{signal_url}{separator}ticket={ticket}"))?;
        // The ticket goes only to this hub.
        let hub = Url::parse(&self.origin)?;
        if url.host != hub.host || url.tls != hub.tls || url.port != hub.port {
            return Err(format!("the ticket's signal URL is not on {}", self.origin).into());
        }
        let headers = self.device_headers("GET", &url.target, None)?;
        WebSocket::connect(&url, &headers)
    }
}

/// A hub id as one path segment (ids are UUIDs; anything else is refused).
fn path_segment(id: &str) -> Res<&str> {
    if !id.is_empty()
        && id.len() <= 100
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        Ok(id)
    } else {
        Err(format!("{id:?} is not a session id").into())
    }
}

/// Verifies a raw r||s P-256 signature with a base64 X9.63 public key.
pub fn verify(public_key: &str, message: &[u8], signature: &[u8]) -> bool {
    let Some(key) = b64::decode(public_key) else { return false };
    ring::signature::UnparsedPublicKey::new(&ring::signature::ECDSA_P256_SHA256_FIXED, key)
        .verify(message, signature)
        .is_ok()
}

#[cfg(test)]
#[path = "hub_tests.rs"]
mod tests;
