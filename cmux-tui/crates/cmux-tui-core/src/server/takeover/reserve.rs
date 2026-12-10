//! The take-over target is set before the handoff reservation, so no request
//! meets the reservation without a place to wait.
//!
//! Before: the reservation (`begin_daemon_handoff`) refused every message,
//! then `set_target` made the accept loop and `first_line` hold new
//! connections. A first request that ran in between was refused.
//!
//! Now: [`reserve`] makes the phase `Pending` first. A first request taking
//! the phase lock later waits for the outcome ([`super::first_line`]); one
//! that took it earlier is already in `asking`, and `reserve` waits for its
//! answer before the reservation starts, so the reservation never meets it.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use super::{ARRIVING_WITHIN, ASKED_WITHIN, Phase, entry, lock};
use crate::mux::Mux;

/// Before the handoff reservation: hold what the accept loop takes and what
/// `client`s first request would otherwise be answered here, for `target`
/// (a side socket next to this owners; anything else is no take-over).
/// True when this call made the phase `Pending`: the caller then calls
/// [`super::cancelled`] if the reservation fails.
pub(in crate::server) fn reserve(
    mux: &Mux,
    requesting_client: u64,
    target: Option<PathBuf>,
) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    let Some(target) = target.filter(|target| target.parent() == path.parent()) else {
        return false;
    };
    {
        let mut phase = lock(&handover.phase);
        if !matches!(*phase, Phase::Serving) {
            return false;
        }
        *phase = Phase::Pending { target, waiting: Vec::new() };
    }
    // Connections this owner accepted while serving and has not yet
    // registered would be closed with the process: let them register.
    let deadline = Instant::now() + ARRIVING_WITHIN;
    while handover.arriving() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(1));
    }
    // First requests that saw `Serving` are being answered by this owner:
    // let them finish before the reservation refuses messages.
    let deadline = Instant::now() + ASKED_WITHIN;
    let mut asking = lock(&handover.asking);
    while asking.iter().any(|client| *client != requesting_client) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        asking = handover
            .answered
            .wait_timeout(asking, left)
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .0;
    }
    true
}
