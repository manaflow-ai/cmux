//! Design settings (DesignSettings.swift): the metric override keys and their ranges, the
//! scalar defaults, the interface scale script, the chrome and metric tunables and the type scale.
//!
//! Ops: `tokens.settings_*`. Live values (density, overrides, zoom) come in the request.

use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// Runs `tokens.settings_*`.
pub fn call(name: &str, _request: &Value) -> OpResult {
    match name {
        _ => Err(OpError::Unknown),
    }
}
