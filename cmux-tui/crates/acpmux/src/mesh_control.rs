//! Sender-side lifecycle controls for the shared mesh relay client.
//!
//! Wire contract: cmux-platform openapi 1.3.0 (`POST /v1/mesh/messages`). This module
//! owns control payloads only; the relay client owns HTTP, authentication, inbox leasing,
//! receipts and acknowledgements. A successful enqueue is not successful execution.
//!
//! The receiver in `server/mesh_relay.rs` admits only hub-stamped daemon ids explicitly
//! allowed by the target owner's `meshRelay.controlFrom`, then uses existing peer rules, held to
//! the entry's `maxPolicy` (`ask` unless the owner granted more).
//! Claimed user, host, name and session fields never confer authority.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::future::Future;
use std::sync::Arc;

const MAX_BODY_BYTES: usize = 64 * 1024;
pub(crate) const DEFAULT_TURN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);

/// What an authenticated driver asks the holder to move. The local RPC names a source in
/// `moveOut`; on the mesh the envelope carries the protocol `version` instead.
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MoveOutParams {
    pub session_id: String,
    pub to: String,
    #[serde(default)]
    pub after_turn: bool,
    #[serde(default)]
    pub interrupt: bool,
    #[serde(default = "move_timeout_secs")]
    pub timeout_secs: u64,
}

fn move_timeout_secs() -> u64 {
    DEFAULT_TURN_TIMEOUT.as_secs()
}

impl MoveOutParams {
    pub fn parse(mut value: Value, envelope_field: &str) -> Result<Self, String> {
        if let Some(object) = value.as_object_mut() {
            object.remove(envelope_field);
        }
        let args: Self =
            serde_json::from_value(value).map_err(|e| format!("invalid move_out: {e}"))?;
        if args.session_id.trim().is_empty() || args.to.trim().is_empty() {
            return Err("move_out needs a sessionId and a target".into());
        }
        if args.after_turn && args.interrupt {
            return Err("move_out cannot combine afterTurn and interrupt".into());
        }
        Ok(args)
    }
}

/// Hub lookup keys. Names remain names until the hub resolves them, refusing ambiguity.
#[derive(Clone, Debug, Serialize)]
#[serde(untagged)]
pub enum Recipient {
    Session {
        #[serde(rename = "sessionId")]
        session_id: String,
    },
    Name {
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        host: Option<String>,
    },
    Daemon {
        #[serde(rename = "daemonId")]
        daemon_id: String,
    },
    Host {
        host: String,
    },
}

impl Recipient {
    fn validate(&self) -> Result<(), InvalidControl> {
        let valid = |s: &str| !s.trim().is_empty() && s.chars().count() <= 128;
        let valid = match self {
            Self::Session { session_id } => valid(session_id),
            Self::Name { name, host } => valid(name) && host.as_deref().is_none_or(valid),
            Self::Daemon { daemon_id } => valid(daemon_id),
            Self::Host { host } => valid(host),
        };
        if valid { Ok(()) } else { Err(InvalidControl::Recipient) }
    }
}

/// The body is versioned independently from the hub, which stores it as opaque text.
/// Start params are the existing `session/new` object, including requested policy/mode;
/// the target must authorize those fields. Resume releases held prompts; stop closes
/// the agent without purging the stored session, matching the peer lifecycle commands.
#[derive(Clone, Debug)]
pub enum Command {
    Start { params: Map<String, Value> },
    Resume,
    Stop,
}

/// Older receivers reject a v2 start before they can ignore its privacy or billing choice.
/// The hub stores the envelope as opaque text, so both ends must agree on its version.
fn start_version(meta: Option<&Value>) -> Result<u64, InvalidControl> {
    let mode = crate::session_env::inference::requested(meta)
        .map_err(|_| InvalidControl::InferenceMode)?;
    Ok(if mode.is_some() { 2 } else { 1 })
}

pub(crate) fn supports_version(op: &str, body: &Value) -> bool {
    let version = body.get("version").and_then(Value::as_u64);
    if op == "start" {
        return start_version(body.pointer("/params/_meta/acpmux"))
            .is_ok_and(|expected| version == Some(expected));
    }
    version == Some(1)
}

impl Command {
    fn wire(&self) -> Result<(&'static str, Value), InvalidControl> {
        Ok(match self {
            Self::Start { params } => {
                let version = start_version(params.get("_meta").and_then(|m| m.get("acpmux")))?;
                ("start", serde_json::json!({"version": version, "params": params}))
            }
            Self::Resume => ("resume", serde_json::json!({"version": 1})),
            Self::Stop => ("stop", serde_json::json!({"version": 1})),
        })
    }
}

/// Constructed once and reused after transport failures. No sender identity is accepted
/// from the command: the shared relay client supplies the authenticated sender context.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ControlRequest {
    to: Recipient,
    kind: &'static str,
    op: &'static str,
    body: String,
    mode: &'static str,
    idempotency_key: String,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum InvalidControl {
    #[error("control recipient fields must contain 1–128 characters")]
    Recipient,
    #[error(
        "control idempotency key must contain 8–128 ASCII letters, digits, '.', '_', ':' or '-'"
    )]
    IdempotencyKey,
    #[error("control body exceeds 64 KiB")]
    BodyTooLarge,
    #[error("invalid cmux inference mode")]
    InferenceMode,
}

impl ControlRequest {
    pub fn new(
        to: Recipient,
        command: Command,
        idempotency_key: String,
    ) -> Result<Self, InvalidControl> {
        to.validate()?;
        if !(8..=128).contains(&idempotency_key.len())
            || !idempotency_key.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
        {
            return Err(InvalidControl::IdempotencyKey);
        }
        let (op, body) = command.wire()?;
        let body = body.to_string();
        if body.len() > MAX_BODY_BYTES {
            return Err(InvalidControl::BodyTooLarge);
        }
        Ok(Self { to, kind: "control", op, body, mode: "now", idempotency_key })
    }
}

/// Adapter seam for piece 1b's client. Implementations preserve the hub's ambiguity
/// candidates and refusal errors; callers must not retry a different recipient on error.
/// The associated types are the shared client's receipt/error types, not a second copy.
pub trait ControlRelay {
    type Receipt;
    type Error;

    fn enqueue_control(
        &self,
        request: &ControlRequest,
    ) -> impl Future<Output = Result<Self::Receipt, Self::Error>> + Send;
}

/// Submit exactly the validated request. The durable receipt belongs to the relay client;
/// this layer never polls or claims delivery merely because the hub accepted the message.
pub async fn submit<R: ControlRelay>(
    relay: &R,
    request: &ControlRequest,
) -> Result<R::Receipt, R::Error> {
    relay.enqueue_control(request).await
}

/// Adapter over the landed relay client. It deliberately takes the sender context from the
/// daemon, never from a control command or the hub's `from.user` field.
pub struct MeshControlRelay {
    hub: Arc<dyn crate::mesh::MeshHub>,
    sender: crate::mesh::Sender,
}

impl MeshControlRelay {
    pub fn new(hub: Arc<dyn crate::mesh::MeshHub>, sender: crate::mesh::Sender) -> Self {
        Self { hub, sender }
    }
}

impl ControlRelay for MeshControlRelay {
    type Receipt = crate::mesh::Receipt;
    type Error = crate::mesh::HubError;

    fn enqueue_control(
        &self,
        request: &ControlRequest,
    ) -> impl Future<Output = Result<Self::Receipt, Self::Error>> + Send {
        let message = crate::mesh::OutMessage {
            to: request.to.clone().into(),
            from: self.sender.clone(),
            kind: crate::mesh::Kind::Control,
            op: Some(request.op.to_owned()),
            body: request.body.clone(),
            mode: crate::mesh::Mode::Now,
            idempotency_key: request.idempotency_key.clone(),
        };
        async move { self.hub.send(&message).await }
    }
}

impl From<Recipient> for crate::mesh::Target {
    fn from(recipient: Recipient) -> Self {
        match recipient {
            Recipient::Session { session_id } => {
                Self { session_id: Some(session_id), ..Self::default() }
            }
            Recipient::Name { name, host } => Self { name: Some(name), host, ..Self::default() },
            Recipient::Daemon { daemon_id } => {
                Self { daemon_id: Some(daemon_id), ..Self::default() }
            }
            Recipient::Host { host } => Self { host: Some(host), ..Self::default() },
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_control_tests.rs"]
mod tests;
