//! The JSON ops of the C ABI (`cmux_update_prewarm_call`): one op name and
//! one request object in, one reply object out.
//!
//! - `marker.encode` `{build, state, reason?}` -> `{line}`; `state` is
//!   `started`, `main`, `full` or `skipped` (`reason` is read only then).
//! - `marker.verdict` `{build, marker: string|null}` ->
//!   `{pre_warmed, reason, consume}`; `marker` is the file's text, null
//!   when there is no file.

use crate::{MarkerState, encode_marker, launch_verdict};
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

fn de<T: DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    T::deserialize(request).map_err(|_| OpError::Invalid)
}

fn starts_with_json_object(bytes: &[u8]) -> bool {
    bytes.iter().find(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n')) == Some(&b'{')
}

#[derive(Serialize)]
struct LineReply {
    line: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum StateWord {
    Started,
    Main,
    Full,
    Skipped,
}

#[derive(Deserialize)]
struct Encode {
    build: String,
    state: StateWord,
    #[serde(default)]
    reason: String,
}

#[derive(Deserialize)]
struct ReadVerdict {
    build: String,
    #[serde(default)]
    marker: Option<String>,
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "marker.encode" => {
            let r: Encode = de(request)?;
            let state = match r.state {
                StateWord::Started => MarkerState::Started,
                StateWord::Main => MarkerState::Main,
                StateWord::Full => MarkerState::Full,
                StateWord::Skipped => MarkerState::Skipped(r.reason),
            };
            let line = encode_marker(&r.build, &state).ok_or(OpError::Invalid)?;
            Ok(json!({ "line": line }))
        }
        "marker.verdict" => {
            let r: ReadVerdict = de(request)?;
            serde_json::to_value(launch_verdict(&r.build, r.marker.as_deref()))
                .map_err(|_| OpError::Invalid)
        }
        _ => Err(OpError::Unknown),
    }
}

/// Runs one op directly from UTF-8 JSON bytes (empty means `{}`), avoiding intermediate
/// `serde_json::Value` DOM allocation on the FFI path while preserving object/error validation.
pub(crate) fn call_bytes(op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    let slice = if bytes.is_empty() {
        b"{}".as_slice()
    } else if starts_with_json_object(bytes) {
        bytes
    } else {
        return Err(OpError::Invalid);
    };
    match op {
        "marker.encode" => {
            let r: Encode = serde_json::from_slice(slice).map_err(|_| OpError::Invalid)?;
            let state = match r.state {
                StateWord::Started => MarkerState::Started,
                StateWord::Main => MarkerState::Main,
                StateWord::Full => MarkerState::Full,
                StateWord::Skipped => MarkerState::Skipped(r.reason),
            };
            let line = encode_marker(&r.build, &state).ok_or(OpError::Invalid)?;
            serde_json::to_vec(&LineReply { line }).map_err(|_| OpError::Invalid)
        }
        "marker.verdict" => {
            let r: ReadVerdict = serde_json::from_slice(slice).map_err(|_| OpError::Invalid)?;
            let verdict = launch_verdict(&r.build, r.marker.as_deref());
            serde_json::to_vec(&verdict).map_err(|_| OpError::Invalid)
        }
        _ => {
            // Preserve exact error precedence: invalid JSON reports `Invalid` before `Unknown`.
            serde_json::from_slice::<IgnoredAny>(slice).map_err(|_| OpError::Invalid)?;
            Err(OpError::Unknown)
        }
    }
}
