//! The owner's control of a Chief brain (`ChiefControlClient`, `HomeChiefEngineError`): which
//! engine fields a `chief.engine.set` sends, how a request names its Chief, and what a daemon
//! error means to the client and then to Home's engine bar. Swift keeps the socket and the
//! request envelopes.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// The fields `chief.engine.set` takes; any other key is dropped before the request.
pub const ENGINE_SET_KEYS: &[&str] = &[
    "classifier_harness",
    "classifier_model",
    "classifier_prompt",
    "compactor_harness",
    "compactor_model",
    "compactor_speed",
    "computer",
    "effort",
    "harness",
    "model",
    "reactions_can_wake",
    "speed",
];

/// `params` with `chief` added when one is named (a nil or empty name is the default Chief).
/// A named Chief wins over a `chief` key already in `params`.
pub fn naming(chief: Option<&str>, mut params: Map<String, Value>) -> Map<String, Value> {
    if let Some(chief) = chief.filter(|c| !c.is_empty()) {
        params.insert("chief".into(), Value::String(chief.into()));
    }
    params
}

/// The `chief.engine.set` params: the known fields as strings, then the Chief's name.
pub fn engine_set_params(fields: &Map<String, Value>, chief: Option<&str>) -> Map<String, Value> {
    let kept = fields
        .iter()
        .filter(|(k, v)| ENGINE_SET_KEYS.contains(&k.as_str()) && v.is_string())
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    naming(chief, kept)
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ParamsRequest {
    #[serde(default)]
    pub fields: Map<String, Value>,
    #[serde(default)]
    pub chief: Option<String>,
}

/// A daemon error, flat: `transport` for a connection that failed or closed (no code), else
/// the command error's `code`, `message`, `details.reason` and `details.extra.message`. Nothing
/// set at all is an error the client did not recognise (`describe` is its text).
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DaemonError {
    pub transport: bool,
    pub command: bool,
    pub code: Option<String>,
    pub message: Option<String>,
    pub reason: Option<String>,
    pub extra_message: Option<String>,
    pub describe: Option<String>,
}

/// `ChiefControlError` (and, through [`engine_error`], `HomeChiefEngineError`) as `{kind,
/// reason?, message?}`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorWire {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub message: Option<String>,
}

impl ErrorWire {
    fn kind(kind: &str) -> Self {
        Self { kind: kind.into(), ..Self::default() }
    }

    fn other(message: String) -> Self {
        Self { kind: "other".into(), message: Some(message), ..Self::default() }
    }
}

/// What a daemon error means to `ChiefControlClient`: a lost connection is `unreachable`; an
/// owner-only refusal `forbidden`; an op the daemon does not know `unsupported`; a failed op
/// by its reason (`not_configured`, `unavailable`, else `refused` with the brain's own text).
pub fn control_error(e: &DaemonError) -> ErrorWire {
    if e.transport {
        return ErrorWire::kind("unreachable");
    }
    if !e.command {
        return ErrorWire::other(e.describe.clone().unwrap_or_default());
    }
    let message = e.message.clone().unwrap_or_default();
    match e.code.as_deref() {
        Some("origin.forbidden") => ErrorWire::kind("forbidden"),
        Some("validation.invalid") => ErrorWire::kind("unsupported"),
        Some("operation.failed") => {
            let reason = e.reason.clone().unwrap_or_default();
            match reason.as_str() {
                "not_configured" => ErrorWire::kind("notConfigured"),
                "unavailable" => ErrorWire::kind("unreachable"),
                _ => ErrorWire {
                    kind: "refused".into(),
                    reason: Some(reason),
                    message: Some(e.extra_message.clone().unwrap_or(message)),
                },
            }
        }
        _ => ErrorWire::other(message),
    }
}

/// `HomeChiefEngineError` from a `ChiefControlError`: the same kinds, except the daemon's typed
/// refusal while agents are off (`agent_launch_disabled`, cx-tgf4h) is `agentsDisabled`.
pub fn engine_error(control: &ErrorWire) -> ErrorWire {
    match control.kind.as_str() {
        "refused" if control.reason.as_deref() == Some("agent_launch_disabled") => {
            ErrorWire::kind("agentsDisabled")
        }
        "unreachable" | "forbidden" | "notConfigured" | "unsupported" => {
            ErrorWire::kind(&control.kind)
        }
        "refused" => ErrorWire {
            kind: "refused".into(),
            reason: Some(control.reason.clone().unwrap_or_default()),
            message: Some(control.message.clone().unwrap_or_default()),
        },
        _ => ErrorWire::other(control.message.clone().unwrap_or_default()),
    }
}

#[derive(Debug, Deserialize)]
pub struct EngineErrorRequest {
    pub error: ErrorWire,
}
