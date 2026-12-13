//! `cmux_layout_reducer::pane_intents` over the JSON channel (ops `pane_intents_*`): a pane's
//! tab strip intent decisions (`PaneController`, `+Intents`, `+Groups`). The app sends the facts
//! it gathered and runs the daemon commands, focus sends and view changes the answer names.

use cmux_layout_reducer::pane_intents;

use crate::ERR_INVALID;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    std::str::from_utf8(operation).is_ok_and(pane_intents::handles)
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let operation = std::str::from_utf8(operation).map_err(|_| ERR_INVALID)?;
    let answer = pane_intents::respond(operation, request).ok_or(ERR_INVALID)?;
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
