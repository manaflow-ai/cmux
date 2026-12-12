//! Part of `agent-session-start` (`agent_session_start.rs`): a link to this machine's acpmux,
//! starting it once when nothing listens, and a new one when acpmux went away under a call or a
//! phone's lane ended because its Full access changed. A phone's lane acpmux refuses is never
//! started over or opened as the daemon's own link instead.

use std::sync::Arc;
use std::time::Instant;

use serde_json::Value;

use super::super::agent_session_link::{
    AcpmuxLink, AcpmuxSocket, LinkError, lane_refusal, lane_refused,
};
use super::{RECONNECT_PAUSE, RECONNECT_WAIT, Refusal};
use crate::mux::Mux;
use crate::server::MuxClientRegistryExt as _;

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
        Unopened::RefusedLane(refusal) => refusal,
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
        Unopened::RefusedLane(_) => None,
        Unopened::Down(cause) => cause,
    })
}

/// Why [`connect_starting`] has no link.
enum Unopened {
    /// acpmux refused a phone's lane ([`lane_refusal`]): never retried as the daemon's own.
    RefusedLane(Refusal),
    /// acpmux did not answer: the starter's own error when it ran and failed.
    Down(Option<String>),
}

fn connect_starting(mux: &Mux, socket: &AcpmuxSocket) -> Result<(Arc<AcpmuxLink>, bool), Unopened> {
    let open = || match AcpmuxLink::open(socket, |_| {}) {
        Ok(link) => Ok(link),
        Err(error) => Err(lane_refusal(&error).map_or(Unopened::Down(None), Unopened::RefusedLane)),
    };
    match open() {
        Ok(link) => return Ok((link, false)),
        Err(refused @ Unopened::RefusedLane(_)) => return Err(refused),
        Err(Unopened::Down(_)) => {}
    }
    let starts = &mux.control_clients().agent_sessions.starts;
    let starter = starts.starter().ok_or(Unopened::Down(None))?;
    let _one_start = starts.start_lock.lock().unwrap_or_else(|e| e.into_inner());
    // Another start may have brought acpmux up while this one waited.
    match open() {
        Ok(link) => return Ok((link, false)),
        Err(refused @ Unopened::RefusedLane(_)) => return Err(refused),
        Err(Unopened::Down(_)) => {}
    }
    starter().map_err(|cause| Unopened::Down(Some(cause)))?;
    open().map(|link| (link, true))
}

/// acpmux went away under a call (restarting): it closed the link, or its stop answered the
/// call it cut with the typed `daemon.restarting` (retryable) refusal before it hung up (acpmux
/// `shutdown_drain.rs`). The staging Cloud chat proof (cmux run 46167191461, 2026-11-28) got
/// the typed answer to its `session/new` and refused, where a close was already sent again.
pub(super) fn gone_under(error: &LinkError) -> bool {
    match error {
        LinkError::Closed => true,
        LinkError::Rpc(_, data) => {
            data.get("errorKind").and_then(Value::as_str) == Some("daemon.restarting")
                && data.get("retryable").and_then(Value::as_bool) == Some(true)
        }
        _ => false,
    }
}

/// A new link to an acpmux that closed this start's (restarting): a restart brings its acpmux up
/// in seconds; one that stays down past [`RECONNECT_WAIT`] (or the start's `until`) is gone.
/// It never runs the starter again: the restart brings its own acpmux, and a second start here
/// would race it.
pub(super) fn reconnect(socket: &AcpmuxSocket, until: Instant) -> Option<Arc<AcpmuxLink>> {
    let back_by = until.min(Instant::now() + RECONNECT_WAIT);
    loop {
        std::thread::sleep(RECONNECT_PAUSE);
        match AcpmuxLink::open(socket, |_| {}) {
            Ok(link) => return Some(link),
            // A phone's lane acpmux refuses (the phone was removed meanwhile) stays refused.
            Err(error) if lane_refused(&error) => return None,
            Err(_) if Instant::now() < back_by => {}
            Err(_) => return None,
        }
    }
}

/// acpmux refused a call on a phone's lane because the phone's Full access changed since the lane
/// opened, on or off (`device.full_access_changed`, acpmux `pairing::device_refusal`): it ran
/// nothing and ended the lane, and a new lane is served by the setting as it is now.
pub(in crate::server) fn access_changed(error: &LinkError) -> bool {
    matches!(error, LinkError::Rpc(_, data)
        if data.get("reason").and_then(Value::as_str) == Some("device.full_access_changed"))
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
