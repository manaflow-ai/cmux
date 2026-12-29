//! Relay <-> Worker wire frames.
//!
//! TEMPORARY HAND-MODELED SUBSET — REPLACE WITH GENERATED CODE.
//! The canonical contract is chatmux `packages/protocol/src/relay.ts`
//! (emitted to `generated/schema/relay-client.schema.json`). A Rust serde
//! emitter is landing in the chatmux protocol codegen alongside the wire-v6
//! pane verbs; once `packages/protocol/generated/rust/` exists, vendor that
//! file here (see the crate README's "Vendored protocol" section) and delete
//! everything in this module except the parse-tolerance helpers.
//!
//! This subset models only what slice 1 (pairing, hello/heartbeat, trust,
//! managed enrollment) sends and receives. Incoming frames are decoded
//! tolerantly, mirroring `parseServerFrame` in the JS relay: an unusable
//! frame is ignored (never a socket close), and unknown frame TYPES pass
//! through so the caller can apply the N/N-1 tolerance rule.

use serde::Serialize;
use serde_json::Value;

use crate::config::ManagedIdentity;

/// Relay wire dialect this build advertises. Workspace/watch/preview frames
/// use v6; lower dialect features remain capability-gated.
pub const ADVERTISED_PROTOCOL_VERSION: u64 = 6;
/// Frame dialect marker (`RelayFrameVersion`, >= 2) on every sent frame.
pub const FRAME_VERSION: u64 = 2;
/// Verbs exist from this dialect on.
pub const EXEC_PROTOCOL_VERSION: u64 = 3;
/// PTY verbs exist from this dialect on.
pub const PTY_PROTOCOL_VERSION: u64 = 4;
/// The pairing ceremony wire (separate from the relay dialect).
pub const PAIRING_WIRE_VERSION: u64 = 1;

pub const CLI_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Test-only override so e2e can provoke the server's upgrade_required path
/// (same env contract as the JS relay).
pub fn advertised_protocol() -> u64 {
    std::env::var("CHATMUX_RELAY_PROTOCOL")
        .ok()
        .filter(|value| !value.is_empty())
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(ADVERTISED_PROTOCOL_VERSION)
}

// ---------------------------------------------------------------------------
// Relay -> Worker
// ---------------------------------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HelloFrame<'a> {
    pub version: u64,
    #[serde(rename = "type")]
    pub frame_type: &'static str,
    pub relay_protocol_version: u64,
    pub cli_version: &'static str,
    pub machine_id: &'a str,
    pub token: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allowed_roots: Option<&'a Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub managed_enrollment: Option<&'a ManagedIdentity>,
}

pub fn heartbeat_frame(at_ms: i64) -> Value {
    serde_json::json!({
        "version": FRAME_VERSION,
        "type": "heartbeat",
        "at": at_ms,
    })
}

pub fn set_trust_frame(trust: &str) -> Value {
    serde_json::json!({
        "version": FRAME_VERSION,
        "type": "set_trust",
        "trust": trust,
    })
}

// ---------------------------------------------------------------------------
// Worker -> Relay (tolerant decode)
// ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct HelloAccepted {
    pub relay_protocol_version: u64,
    pub heartbeat_interval_ms: u64,
    pub machine_name: String,
    pub scope: String,
    pub trust: String,
    pub owner_user_id: Option<String>,
    pub managed_session_token: Option<String>,
}

#[derive(Debug)]
pub enum ServerFrame {
    HelloAccepted(HelloAccepted),
    UpgradeRequired {
        min_version: u64,
        message: String,
    },
    HeartbeatAck,
    TrustAck {
        trust: String,
    },
    ActionRequest {
        action_id: String,
        verb: String,
        raw: Value,
    },
    Pty {
        frame_type: String,
        raw: Value,
    },
    Error {
        code: String,
        message: Option<String>,
    },
    /// A v6 workspace frame (workspace_request / fs_watch_open /
    /// fs_watch_close): routed to the workspace module, which decodes it
    /// with the vendored generated types (relay_wire.rs).
    Workspace {
        frame: Value,
    },
    /// A newer server may send frame types this build predates; ignoring
    /// them (once, loudly) is the forward half of the tolerance rule.
    Unknown {
        frame_type: String,
    },
}

fn get_str(frame: &Value, name: &str) -> Option<String> {
    frame.get(name).and_then(Value::as_str).map(str::to_owned)
}

fn get_u64(frame: &Value, name: &str) -> Option<u64> {
    frame.get(name).and_then(Value::as_u64)
}

fn is_supported_version(version: Option<u64>, minimum: u64) -> bool {
    version.is_some_and(|version| (minimum..=ADVERTISED_PROTOCOL_VERSION).contains(&version))
}

fn minimum_version_for_type(frame_type: &str) -> Option<u64> {
    match frame_type {
        "action_request" => Some(EXEC_PROTOCOL_VERSION),
        "pty_open" | "pty_input" | "pty_resize" | "pty_flow" | "pty_close" | "surface_list" => {
            Some(PTY_PROTOCOL_VERSION)
        }
        "workspace_request" | "fs_watch_open" | "fs_watch_close" => {
            Some(crate::workspace::WORKSPACE_FRAME_VERSION as u64)
        }
        "hello_accepted" | "upgrade_required" | "heartbeat_ack" | "trust_ack" | "error" => {
            Some(FRAME_VERSION)
        }
        _ => None,
    }
}

fn needs_raw_value_type(frame_type: &str) -> bool {
    matches!(
        frame_type,
        "action_request"
            | "workspace_request"
            | "fs_watch_open"
            | "fs_watch_close"
            | "pty_open"
            | "pty_input"
            | "pty_resize"
            | "pty_flow"
            | "pty_close"
            | "surface_list"
    )
}

fn might_carry_raw_value(raw: &str) -> bool {
    raw.contains("\"pty_")
        || raw.contains("\"action_request\"")
        || raw.contains("\"workspace_request\"")
        || raw.contains("\"fs_watch_")
        || raw.contains("\"surface_list\"")
}

#[path = "wire_envelope.rs"]
mod envelope;
use envelope::WireEnvelope;

fn finish_envelope(env: WireEnvelope) -> Option<ServerFrame> {
    let frame_type = env.frame_type?;
    if minimum_version_for_type(&frame_type)
        .is_some_and(|minimum| !is_supported_version(env.version, minimum))
    {
        return None;
    }
    match frame_type.as_str() {
        "hello_accepted" => {
            let heartbeat_interval_ms =
                env.heartbeat_interval_ms.filter(|value| (1..=i32::MAX as u64).contains(value))?;
            let relay_protocol_version = env
                .relay_protocol_version
                .filter(|value| (FRAME_VERSION..=ADVERTISED_PROTOCOL_VERSION).contains(value))?;
            Some(ServerFrame::HelloAccepted(HelloAccepted {
                relay_protocol_version,
                heartbeat_interval_ms,
                machine_name: env.machine_name?,
                scope: env.scope?,
                trust: env.trust?,
                owner_user_id: env.owner_user_id.filter(|value| !value.is_empty()),
                managed_session_token: env.managed_session_token,
            }))
        }
        "upgrade_required" => Some(ServerFrame::UpgradeRequired {
            min_version: env.min_version?,
            message: env.message?,
        }),
        "heartbeat_ack" => Some(ServerFrame::HeartbeatAck),
        "trust_ack" => {
            let trust = env.trust?;
            crate::trust::Trust::parse(&trust)?;
            Some(ServerFrame::TrustAck { trust })
        }
        "error" => Some(ServerFrame::Error { code: env.code?, message: env.message }),
        _ => Some(ServerFrame::Unknown { frame_type }),
    }
}

fn parse_raw_server_frame(raw: &str) -> Option<ServerFrame> {
    let frame: Value = serde_json::from_str(raw).ok()?;
    let frame_type = frame.get("type").and_then(Value::as_str)?;
    if minimum_version_for_type(frame_type)
        .is_some_and(|minimum| !is_supported_version(get_u64(&frame, "version"), minimum))
    {
        return None;
    }
    match frame_type {
        "action_request" => Some(ServerFrame::ActionRequest {
            action_id: get_str(&frame, "actionId")?,
            verb: get_str(&frame, "verb")?,
            raw: frame,
        }),
        "workspace_request" | "fs_watch_open" | "fs_watch_close" => {
            Some(ServerFrame::Workspace { frame })
        }
        "pty_open" | "pty_input" | "pty_resize" | "pty_flow" | "pty_close" | "surface_list" => {
            Some(ServerFrame::Pty { frame_type: frame_type.to_owned(), raw: frame })
        }
        _ => finish_envelope(WireEnvelope {
            frame_type: Some(frame_type.to_owned()),
            version: get_u64(&frame, "version"),
            heartbeat_interval_ms: get_u64(&frame, "heartbeatIntervalMs"),
            relay_protocol_version: get_u64(&frame, "relayProtocolVersion"),
            machine_name: get_str(&frame, "machineName"),
            scope: get_str(&frame, "scope"),
            trust: get_str(&frame, "trust"),
            owner_user_id: get_str(&frame, "ownerUserId"),
            managed_session_token: get_str(&frame, "managedSessionToken"),
            min_version: get_u64(&frame, "minVersion"),
            message: get_str(&frame, "message"),
            code: get_str(&frame, "code"),
        }),
    }
}

/// Minimal runtime validator for server frames. Returns `None` only for
/// frames that are not usable at all (the caller ignores them and keeps the
/// socket); unknown types come back as `ServerFrame::Unknown`.
pub fn parse_server_frame(raw: &str) -> Option<ServerFrame> {
    if might_carry_raw_value(raw) {
        return parse_raw_server_frame(raw);
    }
    let env: WireEnvelope = serde_json::from_str(raw).ok()?;
    if env.frame_type.as_deref().is_some_and(needs_raw_value_type) {
        return parse_raw_server_frame(raw);
    }
    finish_envelope(env)
}

#[cfg(test)]
#[path = "wire_tests.rs"]
mod tests;
