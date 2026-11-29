//! WIP: the web theme (CmuxNextDesign Windows/WebTheme.swift).

use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// Runs the `theme.*` ops this module owns.
pub fn call(_name: &str, _request: &Value) -> OpResult {
    Err(OpError::Unknown)
}
