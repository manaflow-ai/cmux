//! Serving an earlier port again once the daemon this one replaced lets it go.
//!
//! The predecessor hands over only the main listener and still holds the extra ports it recovered
//! for earlier chats until it exits a moment later. Giving up on them at start stranded every chat
//! configured there for the rest of its life (2026-12-16 06:01Z): [`spawn`] keeps trying.

use super::{BIND_RETRY_EVERY, Gateway, PoisonError, serve};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::net::TcpListener;

/// How long [`rebind_later`] looks every [`BIND_RETRY_EVERY`].
const REBIND_FAST: Duration = Duration::from_secs(60);
/// How often [`rebind_later`] looks after [`REBIND_FAST`].
const REBIND_SLOW_EVERY: Duration = Duration::from_secs(5);

/// A task per remembered port the gateway did not get at start.
pub(super) fn spawn(gateway: &Arc<Gateway>, remembered: &[u16]) {
    let taken = gateway.recovered_ports();
    for port in remembered.iter().filter(|p| !taken.contains(p)) {
        gateway.scope.spawn_named("mcp gateway rebind", rebind_later(gateway.clone(), *port));
    }
}

/// Serves an earlier port that was taken when the gateway started, as soon as it is free: every
/// [`BIND_RETRY_EVERY`] for the first [`REBIND_FAST`], then every [`REBIND_SLOW_EVERY`], for as
/// long as the gateway lives (a chat configured at it may be alive for days).
async fn rebind_later(gateway: Arc<Gateway>, port: u16) {
    let fast_until = Instant::now() + REBIND_FAST;
    loop {
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => {
                gateway.recovered.lock().unwrap_or_else(PoisonError::into_inner).push(port);
                tracing::info!("mcp gateway: now also on 127.0.0.1:{port}, let go by its holder");
                serve(gateway, listener).await;
                return;
            }
            Err(_) => {
                let wait =
                    if Instant::now() < fast_until { BIND_RETRY_EVERY } else { REBIND_SLOW_EVERY };
                tokio::time::sleep(wait).await;
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mcp_gateway_rebind_tests.rs"]
mod tests;
