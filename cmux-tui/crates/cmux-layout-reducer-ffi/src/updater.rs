//! `cmux-updater-core`'s rules over the JSON channel (ops `updater_*`): Sparkle's version order,
//! the appcast reader and the offer, the numeric build order, the rollback target and the ring
//! return.

use crate::ERR_INVALID;
use cmux_updater_core::ops;

pub(crate) fn handles(operation: &[u8]) -> bool {
    matches!(
        operation,
        b"updater_version_compare"
            | b"updater_appcast_parse"
            | b"updater_appcast_select"
            | b"updater_system_version"
            | b"updater_numeric_compare"
            | b"updater_rollback"
            | b"updater_ring_return"
    )
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    match operation {
        b"updater_version_compare" => {
            let request: ops::CompareRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::compare(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_appcast_parse" => {
            let request: ops::ParseRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::parse(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_appcast_select" => {
            let request: ops::SelectRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::select(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_system_version" => {
            let request: ops::SystemVersionRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::system_versions(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_numeric_compare" => {
            let request: ops::CompareRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::numeric_compare(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_rollback" => {
            let request: ops::RollbackRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::rollback(&request)).map_err(|_| ERR_INVALID)
        }
        b"updater_ring_return" => {
            let request: ops::RingReturnRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            serde_json::to_vec(&ops::ring_return(&request)).map_err(|_| ERR_INVALID)
        }
        _ => Err(ERR_INVALID),
    }
}
