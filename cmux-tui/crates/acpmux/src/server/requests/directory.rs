//! The directory requests: the model catalog (`catalog.get`, `catalog.refresh`) and the skills and
//! MCP directory (`skills.directory.list|status|install|remove`, `skills_directory.rs`). Reads
//! answer any client; an install or a remove writes harness config on this machine, so only the
//! cmux app's own pane may ask for one.

use super::*;
use crate::skills_directory as skills;

/// Whether `m` is one of them.
pub(super) fn handles(m: &str) -> bool {
    matches!(
        m,
        crate::catalog::RPC_GET
            | crate::catalog::RPC_REFRESH
            | skills::RPC_LIST
            | skills::RPC_STATUS
            | skills::RPC_INSTALL
            | skills::RPC_REMOVE
    )
}

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    let invalid = |e: anyhow::Error| RpcError::invalid_params(e.to_string());
    match m {
        crate::catalog::RPC_GET => Ok(hub.catalog.get()),
        crate::catalog::RPC_REFRESH => Ok(hub.catalog.refresh(false).await),
        skills::RPC_LIST => Ok(skills::list(params, None)),
        skills::RPC_STATUS => skills::status(params, None).map_err(invalid),
        skills::RPC_INSTALL | skills::RPC_REMOVE if conn.origin != Origin::LocalApp => {
            Err(RpcError::invalid_params("skills directory changes require the cmux app"))
        }
        skills::RPC_INSTALL => skills::install(params, None).map_err(invalid),
        _ => skills::remove(params, None).map_err(invalid),
    }
}
