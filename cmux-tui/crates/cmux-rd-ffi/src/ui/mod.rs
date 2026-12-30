//! The Mac Screen and cmux Remote UI rules (`cmux_rd_ui_call`): what the
//! Swift views ask and show, decided here. Stateless JSON in, JSON out, no
//! I/O, no clock (a caller passes `now_ms`). One module per Swift area, so
//! each moves on its own:
//!
//! - `remote`: `CmuxRemote/` (sharing setup steps, the share consent, the
//!   `remote.confirm` request, Computer Use activity, the status lines).
//! - `service`: `CmuxRemoteService*` and its app socket (capture results, the
//!   Computer Use worker's status and approvals, channel lines and answers).
//! - `toolbar`, `buttons`, `pane`, `pages`: the viewer chrome's enable and
//!   label rules and layout math (`MacScreenToolbar`, `MacScreenButtons`,
//!   `MacScreenPane`, `MacScreenPages`).
//! - `appPane`: the app pane's offered windows and `app-pane open`'s window (`MacScreenLocalHost`).
//! - `actions`, `card`, `home_sharing`, `viewer_look`: `MacScreenActions`,
//!   `MacScreenCardView`, `MacScreenHomeView+Sharing`, `MacScreenViewerLook+*`.
//!
//! A request is `{"op": "<area>.<name>", "args": {...}}`; the answer is
//! `{"ok": <value>}` or `{"err": "<why>"}`. Strings shown to the person stay
//! localized in Swift: an answer names which string (a key), never its words.

mod actions;
mod agents;
mod app_pane;
mod app_pane_follow;
mod buttons;
mod card;
mod home_sharing;
mod pages;
mod pane;
pub(crate) mod remote;
mod service;
mod toolbar;
mod viewer_look;

use std::borrow::Cow;
use std::panic::{AssertUnwindSafe, catch_unwind};

use serde_json::Value;

use crate::{CMUX_RD_ERR_NULL, CMUX_RD_ERR_PANIC, CMUX_RD_OK, bytes_in};

/// Borrowed raw JSON bytes for a request's `"args"` field (or `Null` when
/// absent), avoiding intermediate `serde_json::Value` DOM allocation and double
/// cloning on the hot FFI path.
#[derive(Clone, Copy)]
pub(crate) enum RawArgs<'a> {
    Bytes(&'a [u8]),
    Null,
    Value(&'a Value),
}

impl<'a> RawArgs<'a> {
    /// Materializes a `Value` only for the few dynamic-schema ops that inspect
    /// arbitrary JSON fields.
    pub(crate) fn to_value(self) -> Cow<'a, Value> {
        match self {
            Self::Bytes(bytes) => Cow::Owned(serde_json::from_slice(bytes).unwrap_or(Value::Null)),
            Self::Null => Cow::Owned(Value::Null),
            Self::Value(v) => Cow::Borrowed(v),
        }
    }
}

/// What one area answers: `None` when it has no such op; `Some(Ok(bytes))` is
/// the complete `{"ok":...}` JSON payload written directly without a `Value` DOM.
pub(crate) type Answer = Option<Result<Vec<u8>, String>>;

fn dispatch(op: &str, raw: RawArgs<'_>) -> Vec<u8> {
    let (area, name) = op.split_once('.').unwrap_or((op, ""));
    let answer = match area {
        "remote" => remote::handle_raw(name, raw),
        "agents" => agents::handle_raw(name, raw),
        "service" => service::handle_raw(name, raw),
        "toolbar" => toolbar::handle_raw(name, raw),
        "buttons" => buttons::handle_raw(name, raw),
        "pane" => pane::handle_raw(name, raw),
        "pages" => pages::handle_raw(name, raw),
        "actions" => actions::handle_raw(name, raw),
        "appPane" => app_pane::handle_raw(name, raw),
        "card" => card::handle_raw(name, raw),
        "homeSharing" => home_sharing::handle_raw(name, raw),
        "viewerLook" => viewer_look::handle_raw(name, raw),
        _ => None,
    };
    match answer {
        Some(Ok(bytes)) => bytes,
        Some(Err(why)) => encode_err(&why),
        None => encode_err(&format!("unknown op {op}")),
    }
}

fn encode_err(why: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(16 + why.len());
    out.extend_from_slice(b"{\"err\":");
    let _ = serde_json::to_writer(&mut out, why);
    out.push(b'}');
    out
}

/// Answers one request directly as UTF-8 JSON bytes (`{"ok":...}` or
/// `{"err":...}`) with zero intermediate `serde_json::Value` DOM allocation
/// on valid object envelopes.
pub fn call_bytes(request: &[u8]) -> Vec<u8> {
    if let Some(env) = crate::json_scan::scan_ui_envelope(request) {
        let raw = env.args.map_or(RawArgs::Null, RawArgs::Bytes);
        return dispatch(env.op, raw);
    }
    let request: Value = match serde_json::from_slice(request) {
        Ok(value) => value,
        Err(error) => return encode_err(&format!("not JSON: {error}")),
    };
    let Some(op) = request.get("op").and_then(Value::as_str) else {
        return encode_err("no op");
    };
    let raw = match request.get("args") {
        Some(val) => RawArgs::Value(val),
        None => RawArgs::Null,
    };
    dispatch(op, raw)
}

/// Answers one request (the C entry's body, also used by tests).
pub fn call(request: &[u8]) -> Value {
    serde_json::from_slice(&call_bytes(request)).unwrap_or(Value::Null)
}

/// Decodes `args` into `T`, or says why not.
pub(crate) fn args<T: serde::de::DeserializeOwned>(args: RawArgs<'_>) -> Result<T, String> {
    match args {
        RawArgs::Bytes(bytes) => {
            serde_json::from_slice(bytes).map_err(|error| format!("bad args: {error}"))
        }
        RawArgs::Null => {
            serde_json::from_slice(b"null").map_err(|error| format!("bad args: {error}"))
        }
        RawArgs::Value(val) => {
            serde_json::from_value(val.clone()).map_err(|error| format!("bad args: {error}"))
        }
    }
}

/// Encodes an answer directly as `{"ok":<value>}` JSON bytes.
pub(crate) fn answer<T: serde::Serialize>(value: &T) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(128);
    out.extend_from_slice(b"{\"ok\":");
    serde_json::to_writer(&mut out, value).map_err(|error| error.to_string())?;
    out.push(b'}');
    Ok(out)
}

/// Answers one request. On `CMUX_RD_OK`, `*out` and `*out_len` hold the
/// answer JSON, which the caller frees with [`cmux_rd_ui_free`].
///
/// # Safety
/// `json` is readable for `json_len` bytes; `out` and `out_len` are NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_ui_call(
    json: *const u8,
    json_len: usize,
    out: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out.is_null() || out_len.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    // SAFETY: readable for `json_len` bytes by contract.
    let Some(request) = (unsafe { bytes_in(json, json_len) }) else { return CMUX_RD_ERR_NULL };
    let Ok(bytes) = catch_unwind(AssertUnwindSafe(|| call_bytes(request))) else {
        return CMUX_RD_ERR_PANIC;
    };
    let mut boxed = bytes.into_boxed_slice();
    let len = boxed.len();
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    // SAFETY: both checked non-NULL; writable by contract.
    unsafe {
        *out = ptr;
        *out_len = len;
    }
    CMUX_RD_OK
}

/// Frees an answer of [`cmux_rd_ui_call`]; NULL is ignored.
///
/// # Safety
/// `ptr` and `len` came from one [`cmux_rd_ui_call`] and are not used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_ui_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    // SAFETY: the pointer and length of a boxed slice made by `cmux_rd_ui_call`.
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
}

#[cfg(test)]
pub(crate) fn handle_value(ans: Answer) -> Option<Result<Value, String>> {
    ans.map(|res| {
        res.map(|bytes| {
            let v: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
            v.get("ok").cloned().unwrap_or(Value::Null)
        })
    })
}

/// Exact pre-optimization Value-DOM baseline for differential oracle & paired
/// benchmark verification (parses full `Value`, clones `args`, dispatches via
/// `RawArgs::Value` which runs `from_value(args.clone())`, converts response
/// through `Value` DOM, and serializes via `Value::to_string`).
#[cfg(test)]
pub(crate) fn call_value_dom_baseline(request: &[u8]) -> Vec<u8> {
    let request: Value = match serde_json::from_slice(request) {
        Ok(value) => value,
        Err(error) => {
            return serde_json::json!({"err": format!("not JSON: {error}")})
                .to_string()
                .into_bytes();
        }
    };
    let Some(op) = request.get("op").and_then(Value::as_str) else {
        return serde_json::json!({"err": "no op"}).to_string().into_bytes();
    };
    let args = request.get("args").cloned().unwrap_or(Value::Null);
    let raw_bytes = dispatch(op, RawArgs::Value(&args));
    let val: Value = serde_json::from_slice(&raw_bytes).unwrap_or(Value::Null);
    val.to_string().into_bytes()
}

#[cfg(test)]
mod tests;
