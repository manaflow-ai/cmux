//! The JSON ops of the C ABI (`cmux_update_prewarm_call`): one op name and
//! one request object in, one reply object out.
//!
//! - `marker.encode` `{build, state, reason?}` -> `{line}`; `state` is
//!   `started`, `main`, `full` or `skipped` (`reason` is read only then).
//! - `marker.verdict` `{build, marker: string|null}` ->
//!   `{pre_warmed, reason, consume}`; `marker` is the file's text, null
//!   when there is no file.

use crate::{encode_marker_parts, launch_verdict};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::borrow::Cow;

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum StateWord {
    Started,
    Main,
    Full,
    Skipped,
}

impl StateWord {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Started => "started",
            Self::Main => "main",
            Self::Full => "full",
            Self::Skipped => "skipped",
        }
    }
}

#[derive(Deserialize)]
struct Encode<'a> {
    #[serde(borrow)]
    build: Cow<'a, str>,
    state: StateWord,
    #[serde(default, borrow)]
    reason: Cow<'a, str>,
}

#[derive(Deserialize)]
struct ReadVerdict<'a> {
    #[serde(borrow)]
    build: Cow<'a, str>,
    #[serde(default, borrow)]
    marker: Option<Cow<'a, str>>,
}

#[derive(Serialize)]
struct LineReply<'a> {
    line: &'a str,
}

fn starts_with_json_object(bytes: &[u8]) -> bool {
    bytes.iter().find(|b| !b.is_ascii_whitespace()) == Some(&b'{')
}

/// Runs one op directly on raw JSON request bytes and serializes the reply
/// without constructing intermediate `serde_json::Value` DOM trees.
pub(crate) fn call_json_bytes(op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    if !bytes.is_empty() && !starts_with_json_object(bytes) {
        return Err(OpError::Invalid);
    }
    let slice = if bytes.is_empty() { b"{}".as_slice() } else { bytes };
    match op {
        "marker.encode" => {
            let r: Encode<'_> = serde_json::from_slice(slice).map_err(|_| OpError::Invalid)?;
            let skipped = matches!(r.state, StateWord::Skipped).then_some(r.reason.as_ref());
            let line = encode_marker_parts(r.build.as_ref(), r.state.as_str(), skipped)
                .ok_or(OpError::Invalid)?;
            serde_json::to_vec(&LineReply { line: &line }).map_err(|_| OpError::Invalid)
        }
        "marker.verdict" => {
            let r: ReadVerdict<'_> = serde_json::from_slice(slice).map_err(|_| OpError::Invalid)?;
            let verdict = launch_verdict(r.build.as_ref(), r.marker.as_deref());
            serde_json::to_vec(&verdict).map_err(|_| OpError::Invalid)
        }
        _ => {
            if !bytes.is_empty() {
                match serde_json::from_slice::<Value>(bytes) {
                    Ok(Value::Object(_)) => {}
                    _ => return Err(OpError::Invalid),
                }
            }
            Err(OpError::Unknown)
        }
    }
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "marker.encode" => {
            let r = Encode::deserialize(request).map_err(|_| OpError::Invalid)?;
            let skipped = matches!(r.state, StateWord::Skipped).then_some(r.reason.as_ref());
            let line = encode_marker_parts(r.build.as_ref(), r.state.as_str(), skipped)
                .ok_or(OpError::Invalid)?;
            Ok(json!({ "line": line }))
        }
        "marker.verdict" => {
            let r = ReadVerdict::deserialize(request).map_err(|_| OpError::Invalid)?;
            serde_json::to_value(launch_verdict(r.build.as_ref(), r.marker.as_deref()))
                .map_err(|_| OpError::Invalid)
        }
        _ => Err(OpError::Unknown),
    }
}
