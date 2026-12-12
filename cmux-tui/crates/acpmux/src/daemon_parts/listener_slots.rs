//! The listeners the MCP gateway and the vault egress proxy offer for a daemon hand-over, and the
//! one a start received (`daemon/listener_handover.rs` hands them over and re-exports these). In
//! base so the gateway and the proxy offer them without the daemon (RFD 0280).

use std::os::fd::{BorrowedFd, OwnedFd};
use std::sync::Mutex;

/// A copy of the vault egress proxy's listener (`vault/egress.rs`), offered once it is bound.
pub(crate) static OFFERED_EGRESS: Mutex<Option<OwnedFd>> = Mutex::new(None);
/// A copy of the MCP gateway's kept-port listener (`mcp_gateway.rs`), offered once it is bound.
pub(crate) static OFFERED_MCP_GATEWAY: Mutex<Option<OwnedFd>> = Mutex::new(None);
/// The MCP gateway listener this start received, kept apart: the gateway starts after the daemon
/// took the rest (`daemon/listener_handover.rs` `take_received`).
pub(crate) static RECEIVED_MCP_GATEWAY: Mutex<Option<std::net::TcpListener>> = Mutex::new(None);

/// Keep a copy of the MCP gateway's kept-port listener to hand to a successor, so it never waits
/// for this daemon to exit to bind the port the harnesses dial (RFD 0082 path 5: the old carrier's
/// hand-over waits for the next daemon's registration, which came only after that bind).
pub(crate) fn offer_mcp_gateway(listener: BorrowedFd<'_>) {
    let Ok(listener) = listener.try_clone_to_owned() else { return };
    *OFFERED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(listener);
}

/// The MCP gateway listener the daemon this start took over from handed it, once.
pub(crate) fn take_mcp_gateway() -> Option<std::net::TcpListener> {
    RECEIVED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
}

/// Keep a copy of the vault egress proxy's listener to hand to a successor.
pub(crate) fn offer_egress(egress: BorrowedFd<'_>) {
    let Ok(egress) = egress.try_clone_to_owned() else { return };
    *OFFERED_EGRESS.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(egress);
}
