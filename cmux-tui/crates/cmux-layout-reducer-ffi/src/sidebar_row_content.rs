//! `cmux-layout-reducer`'s workspace row content rules over the JSON channel:
//! `sidebar_row_content` (a row's name, badge and lines, and the profile bar's rules).

use cmux_layout_reducer::sidebar_row_content;

use crate::ERR_INVALID;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    operation == b"sidebar_row_content"
}

/// Answers `operation` for `request`.
pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    debug_assert!(handles(operation));
    let request: sidebar_row_content::Request =
        serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
    serde_json::to_vec(&sidebar_row_content::respond(request)).map_err(|_| ERR_INVALID)
}
