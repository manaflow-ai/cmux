//! The app's small schedules and decisions CmuxNextDesign made in Swift: the auto-retry
//! schedule, the dock badge label, the open panel's warm gate and made-ahead store, and the
//! frame notice hold.
//!
//! Ops: `app.NAME` (see [`call`]).

use crate::ops::{OpError, OpResult};
use serde_json::Value;

/// Runs `app.NAME`.
pub fn call(name: &str, _request: &Value) -> OpResult {
    match name {
        _ => Err(OpError::Unknown),
    }
}
