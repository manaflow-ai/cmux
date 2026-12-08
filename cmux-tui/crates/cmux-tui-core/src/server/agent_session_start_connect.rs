//! Part of `agent-session-start` (`agent_session_start.rs`): a link to this machine's acpmux,
//! starting it once when nothing listens. A phone's lane acpmux refuses is never started over or
//! opened as the daemon's own link instead.

use std::sync::Arc;

use super::super::agent_session_link::{AcpmuxLink, AcpmuxSocket, lane_refused};
use super::Refusal;
use crate::mux::Mux;

/// A link to acpmux, starting it once when nothing listens (also an
/// `agent-update-apply`, `agent_update.rs`).
pub(in crate::server) fn connect(
    mux: &Mux,
    socket: &AcpmuxSocket,
) -> Result<Arc<AcpmuxLink>, Refusal> {
    connect_noting(mux, socket).map(|(link, _)| link)
}

/// [`connect`], and whether this call ran the starter (nothing listened).
pub(super) fn connect_noting(
    mux: &Mux,
    socket: &AcpmuxSocket,
) -> Result<(Arc<AcpmuxLink>, bool), Refusal> {
    connect_starting(mux, socket).map_err(|failed| match failed {
        Unopened::RefusedLane => Refusal::NotTrusted,
        Unopened::Down(_) => Refusal::AcpmuxUnavailable,
    })
}

/// [`connect`] keeping why it failed: the starter's own error when the starter ran and failed,
/// `None` when there is no starter or acpmux still did not answer. The daemon's own link.
pub(in crate::server) fn connect_with_cause(
    mux: &Mux,
    socket: &std::path::Path,
) -> Result<Arc<AcpmuxLink>, Option<String>> {
    let own = AcpmuxSocket::local(socket.to_path_buf());
    connect_starting(mux, &own).map(|(link, _)| link).map_err(|failed| match failed {
        Unopened::RefusedLane => None,
        Unopened::Down(cause) => cause,
    })
}

/// Why [`connect_starting`] has no link.
enum Unopened {
    /// acpmux refused a phone's lane ([`lane_refused`]): never retried as the daemon's own.
    RefusedLane,
    /// acpmux did not answer: the starter's own error when it ran and failed.
    Down(Option<String>),
}

fn connect_starting(mux: &Mux, socket: &AcpmuxSocket) -> Result<(Arc<AcpmuxLink>, bool), Unopened> {
    let open = || match AcpmuxLink::open(socket, |_| {}) {
        Ok(link) => Ok(link),
        Err(error) if lane_refused(&error) => Err(Unopened::RefusedLane),
        Err(_) => Err(Unopened::Down(None)),
    };
    match open() {
        Ok(link) => return Ok((link, false)),
        Err(Unopened::RefusedLane) => return Err(Unopened::RefusedLane),
        Err(Unopened::Down(_)) => {}
    }
    let starts = &mux.control_clients().agent_sessions.starts;
    let starter = starts.starter().ok_or(Unopened::Down(None))?;
    let _one_start = starts.start_lock.lock().unwrap_or_else(|e| e.into_inner());
    // Another start may have brought acpmux up while this one waited.
    match open() {
        Ok(link) => return Ok((link, false)),
        Err(Unopened::RefusedLane) => return Err(Unopened::RefusedLane),
        Err(Unopened::Down(_)) => {}
    }
    starter().map_err(|cause| Unopened::Down(Some(cause)))?;
    open().map(|link| (link, true))
}

/// Runs `restart` (an acpmux handoff, `agent_update.rs`: the running acpmux
/// stopped, this binary's started) under the start lock, so no start here
/// runs while acpmux is down; then a link to the acpmux that answers. A failed
/// restart still connects once (another process may have started acpmux),
/// and is logged.
pub(in crate::server) fn restart_with(
    mux: &Mux,
    socket: &std::path::Path,
    restart: impl FnOnce() -> Result<(), String>,
) -> Option<Arc<AcpmuxLink>> {
    let starts = &mux.control_clients().agent_sessions.starts;
    let _one_start = starts.start_lock.lock().unwrap_or_else(|e| e.into_inner());
    if let Err(error) = restart() {
        eprintln!("cmux-tui: acpmux handoff for an agent update failed: {error}");
    }
    AcpmuxLink::connect(socket, |_| {}).ok()
}
