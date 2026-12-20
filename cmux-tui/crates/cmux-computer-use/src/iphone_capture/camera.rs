//! The worker's Camera grant, which a wired iPhone's live screen needs ([`super`]): read at any
//! time (`camera_status`), asked for only when the person presses Allow in the app's iPhone Use
//! setup (`camera_request`). Nothing else here, and nothing in the hub, ever asks.
//!
//! - `camera_status`: `{"camera": STATE}`, read without asking.
//! - `camera_request`: asks macOS once when the grant was never decided (its one dialog, under the
//!   helper's name with its `NSCameraUsageDescription`), then waits up to [`REQUEST_WAIT`] for the
//!   person's answer: `{"camera": STATE, "asked": bool, "answered": bool}`. A decided grant is
//!   answered at once (`asked: false`): macOS shows no dialog for it, so the app offers System
//!   Settings › Privacy & Security › Camera instead. A dialog still open at the wait's end is
//!   `answered: false`; the app reads `camera_status` again later.
//!
//! STATE: `granted`, `not_determined`, `denied`, `restricted` (a profile or parental control
//! decides), `unavailable` (no AVFoundation).

use std::time::Duration;

use serde_json::{Value, json};

use super::{Backend, Failure};

/// The ops this file answers.
pub const OPS: [&str; 2] = ["camera_status", "camera_request"];
/// How long `camera_request` waits for the person's answer: under the daemon's 20 s for one call.
pub const REQUEST_WAIT: Duration = Duration::from_secs(15);

/// The Camera grant, as `AVAuthorizationStatus` says it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Camera {
    NotDetermined,
    Restricted,
    Denied,
    Granted,
    Unavailable,
}

impl Camera {
    /// `+[AVCaptureDevice authorizationStatusForMediaType:]`'s value.
    pub fn from_status(status: isize) -> Camera {
        match status {
            0 => Camera::NotDetermined,
            1 => Camera::Restricted,
            2 => Camera::Denied,
            3 => Camera::Granted,
            _ => Camera::Unavailable,
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Camera::NotDetermined => "not_determined",
            Camera::Restricted => "restricted",
            Camera::Denied => "denied",
            Camera::Granted => "granted",
            Camera::Unavailable => "unavailable",
        }
    }
}

/// The answer to a Camera op, or None when `request` is not one.
pub fn answer(backend: &dyn Backend, request: &Value) -> Option<Result<Value, Failure>> {
    match request.get("op").and_then(Value::as_str)? {
        "camera_status" => Some(Ok(json!({"camera": backend.camera().wire()}))),
        "camera_request" => Some(Ok(ask(backend, REQUEST_WAIT))),
        _ => None,
    }
}

/// Asks only while the grant is undecided; any other state is answered as it is.
pub fn ask(backend: &dyn Backend, wait: Duration) -> Value {
    let before = backend.camera();
    if before != Camera::NotDetermined {
        return json!({"camera": before.wire(), "asked": false, "answered": true});
    }
    match backend.request_camera(wait) {
        Some(after) => json!({"camera": after.wire(), "asked": true, "answered": true}),
        None => json!({"camera": backend.camera().wire(), "asked": true, "answered": false}),
    }
}
