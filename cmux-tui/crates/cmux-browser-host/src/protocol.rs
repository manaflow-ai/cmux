//! Driver protocol values shared by every driver.
//!
//! The contract is `docs/browser-repl/driver-protocol.md` from PR #15570:
//! methods take and return JSON, errors are `{ code, message }`, and events
//! carry a `targetId`. This module holds the typed pieces that drivers and the
//! provider connection share.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::time::Duration;

/// Default deadline for one driver call when the caller passes no `timeoutMs`.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);

/// Error codes of the driver protocol, plus the host's own codes
/// (`forbidden` for policy refusals, `ambiguous` for input whose result was
/// lost and must not be replayed).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    NotFound,
    Stale,
    Timeout,
    Unsupported,
    Invalid,
    Closed,
    Evaluation,
    Forbidden,
    Ambiguous,
    /// The host stopped the call (a fetch whose cell timed out, or whose
    /// session ended): classic main's `cancelled`.
    Cancelled,
    /// The peer's protocol range does not overlap this build's (hq RFD 0246 rule 7); `data` says
    /// which side to update. Older readers decode it as `Unknown`.
    #[serde(rename = "version.incompatible")]
    VersionIncompatible,
    /// A code this build does not know (a newer peer's): decoding never
    /// fails on one, so adding a code breaks no older reader of this enum.
    #[serde(other)]
    Unknown,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::NotFound => "not_found",
            ErrorCode::Stale => "stale",
            ErrorCode::Timeout => "timeout",
            ErrorCode::Unsupported => "unsupported",
            ErrorCode::Invalid => "invalid",
            ErrorCode::Closed => "closed",
            ErrorCode::Evaluation => "evaluation",
            ErrorCode::Forbidden => "forbidden",
            ErrorCode::Ambiguous => "ambiguous",
            ErrorCode::Cancelled => "cancelled",
            ErrorCode::VersionIncompatible => "version.incompatible",
            ErrorCode::Unknown => "unknown",
        }
    }
}

/// A driver error as it crosses every boundary (`{ code, message, errorName?, data? }`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DriverError {
    pub code: ErrorCode,
    pub message: String,
    #[serde(rename = "errorName", default, skip_serializing_if = "Option::is_none")]
    pub error_name: Option<String>,
    /// Structured detail for a refusal (for example `{reason, extensions}`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

impl DriverError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        DriverError { code, message: message.into(), error_name: None, data: None }
    }

    pub fn unsupported_method(method: &str) -> Self {
        DriverError::new(ErrorCode::Unsupported, format!("Unsupported driver method {method}"))
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        DriverError::new(ErrorCode::Invalid, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        DriverError::new(ErrorCode::NotFound, message)
    }

    pub fn closed(message: impl Into<String>) -> Self {
        DriverError::new(ErrorCode::Closed, message)
    }

    pub fn cancelled(message: impl Into<String>) -> Self {
        DriverError::new(ErrorCode::Cancelled, message)
    }

    pub fn timeout(message: impl Into<String>) -> Self {
        DriverError::new(ErrorCode::Timeout, message)
    }

    pub fn to_json(&self) -> Value {
        serde_json::to_value(self).unwrap_or(Value::Null)
    }
}

impl fmt::Display for DriverError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for DriverError {}

/// One driver event (`driver.on(name, handler)`); the payload carries `targetId`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DriverEvent {
    pub name: String,
    #[serde(default)]
    pub payload: Value,
}

/// `waitUntil` of navigation methods.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WaitUntil {
    Commit,
    DomContentLoaded,
    Load,
    NetworkIdle,
}

impl WaitUntil {
    /// Parses the protocol value; absent means `load`, as Playwright.
    pub fn parse(value: Option<&str>) -> Result<Self, DriverError> {
        match value {
            None | Some("load") => Ok(WaitUntil::Load),
            Some("commit") => Ok(WaitUntil::Commit),
            Some("domcontentloaded") => Ok(WaitUntil::DomContentLoaded),
            Some("networkidle") => Ok(WaitUntil::NetworkIdle),
            Some(other) => Err(DriverError::invalid(format!(
                "waitUntil: expected one of \"commit\", \"domcontentloaded\", \"load\", \"networkidle\", got {other:?}"
            ))),
        }
    }
}

/// Reads `timeoutMs` from params, else the default deadline.
/// `timeoutMs: 0` means no timeout, as in Playwright; it is capped here so
/// deadline arithmetic cannot overflow.
pub const NO_TIMEOUT: Duration = Duration::from_secs(24 * 60 * 60);

pub fn timeout_of(params: &Value) -> Duration {
    match params.get("timeoutMs").and_then(Value::as_f64).filter(|ms| ms.is_finite() && *ms >= 0.0)
    {
        Some(0.0) => NO_TIMEOUT,
        Some(ms) => Duration::from_millis(f64_to_u64_trunc(ms, u64::MAX)).min(NO_TIMEOUT),
        None => DEFAULT_TIMEOUT,
    }
}

/// Truncates a finite, non-negative `f64` to `u64`, clamped to `max`, without
/// an unchecked float-to-integer `as` cast.
pub(crate) fn f64_to_u64_trunc(v: f64, max: u64) -> u64 {
    if !v.is_finite() || v < 1.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp = i32::try_from((bits >> 52) & 0x7ff).unwrap_or(0).saturating_sub(1023);
    if exp < 0 {
        return 0;
    }
    if exp >= 64 {
        return max;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    let raw = if exp >= 52 {
        let shift = u32::try_from(exp.saturating_sub(52)).unwrap_or(0);
        mantissa.checked_shl(shift).unwrap_or(u64::MAX)
    } else {
        let shift = u32::try_from(52i32.saturating_sub(exp)).unwrap_or(0);
        mantissa >> shift
    };
    raw.min(max)
}

/// `Instant::now() + duration` saturating safely if the platform clock overflows.
pub(crate) fn deadline_after(duration: Duration) -> std::time::Instant {
    let now = std::time::Instant::now();
    now.checked_add(duration).unwrap_or(now)
}

/// A required string parameter.
pub fn required_str<'a>(params: &'a Value, name: &str) -> Result<&'a str, DriverError> {
    params
        .get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| DriverError::invalid(format!("{name}: expected a string")))
}

/// A required number parameter.
pub fn required_f64(params: &Value, name: &str) -> Result<f64, DriverError> {
    params
        .get(name)
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite())
        .ok_or_else(|| DriverError::invalid(format!("{name}: expected a number")))
}

#[cfg(test)]
#[path = "protocol_tests.rs"]
mod tests;
