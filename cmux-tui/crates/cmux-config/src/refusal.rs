//! Why the owner refused an op. Codes match the Swift socket stopgap
//! (`ControlRouter+Settings.swift`): a managed key is `managed`, a value the
//! schema refuses is `invalid_params`.

use std::fmt;

use serde_json::{Value, json};

use crate::managed::ManagedSource;
use crate::render::compact;
use crate::schema::Accepted;

#[derive(Debug, Clone, PartialEq)]
pub enum Refusal {
    /// The write would change a key an MDM profile or the team policy manages.
    Managed { key: String, source: ManagedSource },
    /// The schema refuses the value.
    InvalidValue { key: String, kind: &'static str, accepted: Accepted, value: Value },
    /// The key was retired (Swift `SettingRetired`, code `removed`).
    Removed { key: String, reason: String },
    /// The request itself is malformed (an empty path, ...).
    InvalidParams { message: String },
    /// Origin `mcp` may not change this key (or any non-schema path).
    /// `also`: the other keys one write (an undo, a reset) would change, refused for the same reason.
    /// `revision`: the settings revision such a write was refused at, for the write after the person's yes.
    AgentRefused { key: String, reason: Option<String>, also: Vec<String>, revision: Option<u64> },
    /// The idempotency key was used for a different op or params.
    /// `committed_operation` is the operation the key committed (`settings.set`, ...).
    IdempotencyConflict { idempotency_key: String, committed_operation: String },
    /// `if_revision` does not match the owner's revision.
    RevisionConflict { expected: u64, actual: u64 },
    /// cmux.json is not valid JSONC (or its root is not an object); writing
    /// would lose what the user wrote.
    FileUnreadable { message: String },
    /// The atomic publish failed.
    Io { message: String },
}

impl Refusal {
    /// This refusal, naming the key of `other` too when both have one reason.
    pub(crate) fn and(mut self, other: Refusal) -> Refusal {
        if let (
            Refusal::AgentRefused { key, reason, also, .. },
            Refusal::AgentRefused { key: next, reason: why, .. },
        ) = (&mut self, other)
            && *reason == why
            && *key != next
            && !also.contains(&next)
        {
            also.push(next);
        }
        self
    }

    /// The wire error code.
    pub fn code(&self) -> &'static str {
        match self {
            Refusal::Managed { .. } => "managed",
            Refusal::InvalidValue { .. } | Refusal::InvalidParams { .. } => "invalid_params",
            Refusal::Removed { .. } => "removed",
            Refusal::AgentRefused { .. } => "agent_refused",
            Refusal::IdempotencyConflict { .. } => "idempotency_conflict",
            Refusal::RevisionConflict { .. } => "revision_conflict",
            Refusal::FileUnreadable { .. } => "file_unreadable",
            Refusal::Io { .. } => "io_error",
        }
    }

    /// Structured details for the wire error's `data`.
    pub fn data(&self) -> Value {
        match self {
            Refusal::Managed { key, source } => {
                json!({"key": key, "source": source.wire_name(), "team": source.team_name(), "reason": source.reason(key)})
            }
            Refusal::InvalidValue { key, kind, accepted, value } => {
                json!({"key": key, "kind": kind, "accepted": accepted.to_json(), "value": value})
            }
            Refusal::Removed { key, reason } => json!({"key": key, "reason": reason}),
            Refusal::InvalidParams { .. } => Value::Null,
            Refusal::AgentRefused { key, reason, also, revision } => {
                let mut data = json!({"key": key, "reason": reason});
                if !also.is_empty() {
                    data["keys"] = json!(std::iter::once(key).chain(also).collect::<Vec<_>>());
                }
                if let Some(revision) = revision {
                    data["revision"] = json!(revision.to_string());
                }
                data
            }
            Refusal::IdempotencyConflict { idempotency_key, committed_operation } => {
                json!({"idempotency_key": idempotency_key, "committed_operation": committed_operation})
            }
            Refusal::RevisionConflict { expected, actual } => {
                json!({"expected": expected, "actual": actual})
            }
            Refusal::FileUnreadable { .. } | Refusal::Io { .. } => Value::Null,
        }
    }

    /// `{code, message, data}`.
    pub fn to_json(&self) -> Value {
        json!({"code": self.code(), "message": self.to_string(), "data": self.data()})
    }
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Refusal::Managed { key, source } => f.write_str(&source.reason(key)),
            // A document is too long to quote: the refusal says where it goes wrong instead.
            Refusal::InvalidValue {
                key, accepted: Accepted::Document { schema, reason }, ..
            } => write!(f, "{key} is not a {schema} document: {reason}"),
            Refusal::InvalidValue { key, value, accepted, .. } => {
                write!(f, "{key} does not accept {}", compact(value))?;
                // A nested value says where it went wrong (`...lines[3]: tooManyLines`).
                match accepted.first_problem() {
                    Some(problem) => write!(f, " ({problem})"),
                    None => Ok(()),
                }
            }
            Refusal::Removed { key, reason } => write!(f, "{key} was removed: {reason}"),
            Refusal::InvalidParams { message } => f.write_str(message),
            Refusal::AgentRefused { key, reason, also, .. }
                if reason.as_deref() == Some(crate::schema::PERSON) && !also.is_empty() =>
            {
                write!(
                    f,
                    "only the person at this machine changes {key}, {}: use Settings in the cmux app there",
                    also.join(", ")
                )
            }
            Refusal::AgentRefused { key, reason, .. } => match reason {
                Some(reason) if reason == crate::schema::PERSON => write!(
                    f,
                    "only the person at this machine changes {key}: use Settings in the cmux app \
                     there, or `cmux settings set {key} <value> --confirm`"
                ),
                Some(reason) => write!(f, "agents may not change {key} ({reason})"),
                None => write!(f, "agents may not change {key}: it is not a setting"),
            },
            Refusal::IdempotencyConflict { idempotency_key, .. } => {
                write!(f, "idempotency key {idempotency_key} was used for a different request")
            }
            Refusal::RevisionConflict { expected, actual } => {
                write!(f, "settings changed: expected revision {expected}, now {actual}")
            }
            Refusal::FileUnreadable { message } => {
                write!(f, "cmux.json is not valid JSONC: {message}")
            }
            Refusal::Io { message } => write!(f, "could not write cmux.json: {message}"),
        }
    }
}

impl std::error::Error for Refusal {}
