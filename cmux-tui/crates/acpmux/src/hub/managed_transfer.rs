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

/// The refusal of a command that would copy a chat's folder or bundle to or from another machine.
#[derive(Debug)]
pub(crate) struct Refused;

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("file transfer is turned off by your organization, so the files stay here")
    }
}

impl std::error::Error for Refused {}

/// Refuses copying files to or from another machine while an administrator forbids that.
pub(crate) fn check_copy() -> anyhow::Result<()> {
    if cmux_config::managed::locked("DisableFileTransfer") {
        return Err(Refused.into());
    }
    Ok(())
}
