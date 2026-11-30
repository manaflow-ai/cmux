//! `cmux_layout_reducer::window_membership` over the JSON channel (ops `membership_*`): the
//! window manager's membership decisions (`WindowManager+Membership`). The app sends the facts
//! it gathered and runs the registry transition and window changes the answer names.

use cmux_layout_reducer::window_membership;

use crate::ERR_INVALID;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    std::str::from_utf8(operation).is_ok_and(window_membership::handles)
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let operation = std::str::from_utf8(operation).map_err(|_| ERR_INVALID)?;
    let answer = window_membership::respond(operation, request).ok_or(ERR_INVALID)?;
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
