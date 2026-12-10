//! `_acpmux/connections.changed`: the connection state sent to watching connections.

use std::sync::Arc;

use serde_json::json;

use super::{CONNECTIONS_NOTE, blocking, include_native_sign_ins, places, state};
use crate::hub::Hub;

/// Sends the current state to watching connections; with `only_changed`, only when it is not
/// the state the last note sent (`Hub::send_connections_note`).
async fn announce(hub: &Arc<Hub>, only_changed: bool) {
    let (dir, home, sources) = places(hub).await;
    if let Ok(state) = blocking(move || state(dir.as_deref(), &home, &sources)).await {
        let state = include_native_sign_ins(hub, state).await;
        hub.send_connections_note(json!({ CONNECTIONS_NOTE: state }), only_changed);
    }
}

/// `announce` without holding up the caller's answer.
pub(crate) fn announce_later(hub: &Arc<Hub>) {
    // An account added, removed or edited: the account watch reads the accounts again, so it
    // follows the new account's files too (`account_sign_in/watch.rs`).
    crate::server::account_sign_in::watch::wake();
    let hub = hub.clone();
    announce_scope()
        .spawn_named("connections announce", async move { announce(&hub, false).await });
}

/// `announce_later` for a credential read that failed: a watcher that hears it reads the
/// credential again, so a failure on a state nothing changed sends nothing (it looped with the
/// app's Cloud key sync at the request round trip).
pub(super) fn announce_if_changed_later(hub: &Arc<Hub>) {
    let hub = hub.clone();
    announce_scope().spawn_named("connections announce", async move { announce(&hub, true).await });
}

/// The owner of the connection-state announcements [`announce_later`] sends.
pub(crate) fn announce_scope() -> &'static cmux_scope::Scope {
    static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("connections announce"))
}
