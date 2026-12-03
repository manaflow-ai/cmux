//! The `cloud_home` area: what the cloud Home source (`CloudHomeSource+Events.swift`) and the window
//! Homes (`WindowHomes.swift`) decide. The source's events arrive as scalars (a head's last seq,
//! revision and time, a message's seq and time) and leave as the patch the Swift side lays over its
//! state; the window Homes' membership rules take the workspace ids and their flags. Locks, timers,
//! streams and daemon calls stay in Swift.

pub mod events;
pub mod windows;

use crate::ops::OpError;
use serde_json::Value;

/// This area's op names (without the `cloud_home.` prefix).
pub const OPS: &[&str] = &["changed", "report", "window_home", "window_surplus"];

/// Runs `cloud_home.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "changed" => events::changed_op(request),
        "report" => events::report_op(request),
        "window_home" => windows::home_op(request),
        "window_surplus" => windows::surplus_op(request),
        _ => Err(OpError::Unknown),
    }
}
