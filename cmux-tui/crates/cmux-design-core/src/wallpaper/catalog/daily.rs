//! (in progress)

use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// Runs this part's ops.
pub fn call(_name: &str, _request: &Value) -> OpResult {
    Err(OpError::Unknown)
}
