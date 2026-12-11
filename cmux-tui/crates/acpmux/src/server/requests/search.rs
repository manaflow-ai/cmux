//! The two search requests: one chat's own log (`session-search`) and every transcript the
//! person's machines hold (`transcript-search`).

use super::*;

pub(super) async fn session(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    let query =
        crate::session_search::Query::from_params(params).map_err(RpcError::invalid_params)?;
    // A first search of a long log reads it whole: off the runtime.
    let hub = Arc::clone(hub);
    tokio::task::spawn_blocking(move || hub.session_search(&s.id, &query))
        .await
        .map_err(|e| RpcError::internal(format!("session search stopped: {e}")))?
}

/// Every chat's transcript is its person's (C5): the local socket, the app, and the person's
/// own peer daemons (whose fan-out this is) only.
pub(super) async fn transcripts(
    hub: &Arc<Hub>,
    params: &Value,
    origin: Origin,
) -> Result<Value, RpcError> {
    if !matches!(origin, Origin::Local | Origin::LocalApp | Origin::Peer) {
        return Err(RpcError::method_not_found(method::MUX_TRANSCRIPT_SEARCH));
    }
    hub.transcript_search(params, origin == Origin::Peer).await
}
