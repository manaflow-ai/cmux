//! A hub call a person waits on (`acpmux last HOST/NAME`, `acpmux info HOST/NAME`, `acpmux
//! inbox`), tried again when the hub's failure is one that passes: no connection (`the hub: error
//! sending request`), a 408, 429 or 5xx (`503 mesh.unavailable`), or a 404 `mesh.not_found` on a
//! call that is safe to repeat. Before this a single blip failed the command, and the person ran it
//! again by hand until it went through (gcp-codex-swarm-07, 2026-11-19..20: 4 connection errors,
//! 7 `503 mesh.unavailable`, 6 `404 mesh.not_found` in two days, each passing within seconds).
//!
//! Bounded: at most [`ATTEMPTS`] tries, [`BACKOFF`] apart (or the hub's `retryAfterSeconds`, up
//! to [`MAX_RETRY_AFTER`]), so a command waits at most a few seconds more than before before it
//! says what failed. A caller with a deadline of its own (a read's `READ_WAIT`) passes it to
//! [`retry_within`], so no try runs past it. A refusal that does not pass (401, 403, 400, an unknown recipient) is never
//! tried again. The relay's own loops (inbox, heartbeat) keep their own backoff and do not come
//! through here.

use crate::mesh::HubError;
use std::future::Future;
use std::time::Duration;
use tokio::time::Instant;

/// The most tries of one call.
pub const ATTEMPTS: usize = 3;

/// The wait before the second and the third try.
pub const BACKOFF: [Duration; ATTEMPTS - 1] =
    [Duration::from_millis(500), Duration::from_millis(1500)];

/// The longest `retryAfterSeconds` honored; a longer one fails now and says so.
pub const MAX_RETRY_AFTER: Duration = Duration::from_secs(3);

/// Whether the hub's answer `e` is one that passes on its own. `not_found_passes`: the call is a
/// read or carries an idempotency key, so a 404 `mesh.not_found` (the hub briefly not listing a
/// daemon between its heartbeats, or a receipt it already let go) is worth one more try.
pub fn transient(e: &HubError, not_found_passes: bool) -> bool {
    if !e.refused {
        return true;
    }
    match e.status {
        Some(408 | 429) => true,
        Some(s) if s >= 500 => true,
        Some(404) => not_found_passes && e.code.as_deref() == Some("mesh.not_found"),
        _ => false,
    }
}

/// `call` until it succeeds, fails in a way that does not pass, or has been tried [`ATTEMPTS`]
/// times; the last failure is returned as it came.
pub async fn retry<T, F, Fut>(not_found_passes: bool, call: F) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    tries(not_found_passes, None, call).await
}

/// [`retry`] within `deadline`: a try still waiting at the deadline ends there, as a hub that
/// did not answer, and no try starts at or after it (a read's whole wait, `READ_WAIT`, bounds
/// every try of it). Whether the deadline passed is the caller's to check.
pub async fn retry_within<T, F, Fut>(
    not_found_passes: bool,
    deadline: Instant,
    call: F,
) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    tries(not_found_passes, Some(deadline), call).await
}

/// The longest `retryAfterSeconds` a send waits out ([`retry_send`]): the hub's windows are one
/// minute long, so its answer is never longer than this.
pub const SEND_MAX_RETRY_AFTER: Duration = Duration::from_secs(60);

/// A send to the hub (it carries an idempotency key, so posting it again is the same message),
/// tried again as [`retry`] does, but a 429's `retryAfterSeconds` is waited out up to
/// [`SEND_MAX_RETRY_AFTER`] instead of failing the send: before this, every send behind a full
/// rate window failed at once with `the hub answered 429 mesh.rate_limited`, though the window
/// reopened within the minute (2026-11-23, every relayed send to a busy host for two hours).
pub async fn retry_send<T, F, Fut>(call: F) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    tries_with(true, None, SEND_MAX_RETRY_AFTER, call).await
}

/// The spacing of [`ride_out`]'s tries.
pub const OUTAGE_STEP: Duration = Duration::from_secs(2);

/// A call whose caller already waits minutes for its answer (a session move's `move`,
/// `move_out`, `move_forget` control, `hub/transfer_pull.rs`), tried again on every failure that
/// passes, [`OUTAGE_STEP`] apart (or the hub's `retryAfterSeconds`), until `deadline`. [`retry`]'s
/// few seconds do not cover a hub outage of minutes: on 2026-11-28 10:15..10:18Z the hub answered
/// `503 mesh.unavailable` for about three minutes, and a move begun in it failed in 338 ms though
/// it had ten minutes to land. The call must carry an idempotency key or be a read;
/// `not_found_passes` as [`transient`] takes it (false for a receipt read: a 404 there is gone).
pub async fn ride_out<T, F, Fut>(
    not_found_passes: bool,
    deadline: Instant,
    mut call: F,
) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    loop {
        let e = match tokio::time::timeout_at(deadline, call()).await {
            Ok(Ok(value)) => return Ok(value),
            Ok(Err(e)) => e,
            Err(_) => return Err(HubError::unavailable("the mesh hub did not answer in time")),
        };
        if !transient(&e, not_found_passes) {
            return Err(e);
        }
        let wait = e.retry_after.map_or(OUTAGE_STEP, |after| after.max(OUTAGE_STEP));
        if Instant::now() + wait >= deadline {
            return Err(e);
        }
        tracing::debug!(error = %e, "mesh hub call failed; riding it out to the caller's deadline");
        tokio::time::sleep(wait).await;
    }
}

async fn tries<T, F, Fut>(
    not_found_passes: bool,
    deadline: Option<Instant>,
    call: F,
) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    tries_with(not_found_passes, deadline, MAX_RETRY_AFTER, call).await
}

async fn tries_with<T, F, Fut>(
    not_found_passes: bool,
    deadline: Option<Instant>,
    max_retry_after: Duration,
    mut call: F,
) -> Result<T, HubError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    let mut attempt = 0;
    loop {
        let answered = match deadline {
            Some(deadline) => tokio::time::timeout_at(deadline, call()).await,
            None => Ok(call().await),
        };
        let e = match answered {
            Ok(Ok(value)) => return Ok(value),
            Ok(Err(e)) => e,
            Err(_) => return Err(HubError::unavailable("the mesh hub did not answer in time")),
        };
        let Some(wait) = BACKOFF.get(attempt).copied() else { return Err(e) };
        if !transient(&e, not_found_passes) {
            return Err(e);
        }
        let wait = match e.retry_after {
            Some(after) if after > max_retry_after => return Err(e),
            Some(after) => after.max(wait),
            None => wait,
        };
        if deadline.is_some_and(|deadline| Instant::now() + wait >= deadline) {
            return Err(e);
        }
        tracing::debug!(attempt, error = %e, "mesh hub call failed; trying again");
        tokio::time::sleep(wait).await;
        attempt += 1;
    }
}

/// How long a control to a daemon this machine already resolved (a move's target, a move's
/// source) rides out the hub's `404 mesh.unknown_recipient`: two heartbeats
/// (`server/mesh_relay.rs` `heartbeat_every`, 30 s) and a step. The hub lists a daemon only from
/// its live heartbeat, so a daemon whose beat is late, or whose hub link is reconnecting, is
/// briefly unknown to it though it is up. Before this the first such answer failed the move at
/// once: gcp-agent-lane-21's moves to a fleet host on 2026-11-30 17:03..17:44Z failed 12 of 48 so
/// while the other 35 landed, each leaving its chat frozen for the move's lease.
pub const UNLISTED_RIDE: Duration = Duration::from_secs(65);

/// Whether `e` is the hub saying it lists no such recipient (`404 mesh.unknown_recipient`).
pub fn unlisted(e: &HubError) -> bool {
    e.refused && e.status == Some(404) && e.code.as_deref() == Some("mesh.unknown_recipient")
}

/// Whether the failure `e` proves the hub holds nothing of the call: it never left this daemon,
/// or the hub answered a 4xx refusal (it checks a send before it queues it). A lost answer or a
/// 5xx may come after the hub took it.
pub fn nothing_held(e: &HubError) -> bool {
    e.unsent || (e.refused && e.status.is_some_and(|s| (400..500).contains(&s)))
}

/// What [`ride_out_listing`] ended on, when it failed.
#[derive(Debug)]
pub struct Unsent {
    pub error: HubError,
    /// Every try failed in a way that proves the hub holds nothing ([`nothing_held`]): the
    /// caller may end what it began, for no message of it can arrive later.
    pub nothing_held: bool,
}

/// [`ride_out`] for a send to a daemon the caller already resolved: a `404
/// mesh.unknown_recipient` passes too, for [`UNLISTED_RIDE`] from the first try (and never past
/// `deadline`). The failure says whether the hub provably holds nothing of the send.
pub async fn ride_out_listing<T, F, Fut>(deadline: Instant, mut call: F) -> Result<T, Unsent>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, HubError>>,
{
    let unlisted_until = Instant::now() + UNLISTED_RIDE;
    let mut held_nothing = true;
    loop {
        let e = match tokio::time::timeout_at(deadline, call()).await {
            Ok(Ok(value)) => return Ok(value),
            Ok(Err(e)) => e,
            Err(_) => {
                let error = HubError::unavailable("the mesh hub did not answer in time");
                return Err(Unsent { error, nothing_held: false });
            }
        };
        held_nothing &= nothing_held(&e);
        let passes = transient(&e, true) || (unlisted(&e) && Instant::now() < unlisted_until);
        let wait = e.retry_after.map_or(OUTAGE_STEP, |after| after.max(OUTAGE_STEP));
        if !passes || Instant::now() + wait >= deadline {
            return Err(Unsent { error: e, nothing_held: held_nothing });
        }
        tracing::debug!(error = %e, "mesh hub send failed; riding it out");
        tokio::time::sleep(wait).await;
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_retry_tests.rs"]
mod tests;
