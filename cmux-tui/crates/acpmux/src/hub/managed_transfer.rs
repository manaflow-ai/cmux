//! `DisableFileTransfer`, forced by an administrator, for the files of a chat.

use serde_json::json;

use crate::rpc::{RpcError, method};

/// Refuses upload or file read `m` between this computer and another one while an administrator
/// forces `DisableFileTransfer`. Only what starts one is refused: a started upload may still be
/// cancelled, and a file that is open is read to its end.
pub(crate) fn check_allowed(m: &str) -> Result<(), RpcError> {
    let starts = matches!(
        m,
        method::MUX_FILE_PUT
            | method::MUX_FILE_PUT_BEGIN
            | method::MUX_FILE_PUT_CHUNK
            | method::MUX_FILE_PUT_DATA
            | method::MUX_MEDIA_OPEN
    );
    if !starts || !cmux_config::managed::locked("DisableFileTransfer") {
        return Ok(());
    }
    Err(RpcError::invalid_params("file transfer is turned off by your organization")
        .with_data(json!({"reason": "policy.fileTransfer"})))
}
