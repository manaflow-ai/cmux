//! Status indicators: CmuxNextDesign/StatusIndicator (work in progress).

use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// Runs `status.NAME`.
pub fn call(_name: &str, _request: &Value) -> OpResult {
    Err(OpError::Unknown)
}
