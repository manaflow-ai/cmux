//! When a Cloud machine's carrier starts (`cloud_lazy_carrier`): at the list read, or on its first use
//! (`CMUX_CLOUD_LAZY_CARRIERS=1`). The rules are `cmux-cloud-start-core`'s [`lazy_carriers`].

use cmux_cloud_start_core::lazy_carriers;

use crate::ERR_INVALID;

pub(crate) fn handles(operation: &[u8]) -> bool {
    operation == b"cloud_lazy_carrier"
}

pub(crate) fn respond(_operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let request: lazy_carriers::Request =
        serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
    serde_json::to_vec(&lazy_carriers::answer(&request)).map_err(|_| ERR_INVALID)
}
