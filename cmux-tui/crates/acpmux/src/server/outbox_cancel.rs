//! Local-only cancellation and age-based expiration of unsettled outbox deliveries
//! (`_acpmux/send_cancel`), plus the once-per-delivery warning past the 30-min retry bound.

use super::*;

pub(in crate::server) fn handles(m: &str) -> bool {
    matches!(
        m,
        method::MUX_SEND_QUEUE
            | method::MUX_SEND_STATUS
            | crate::hub::outbox::fail::MUX_SEND_CANCEL
    )
}

/// `_acpmux/send_cancel`: local-only explicit cancellation or age-based expiration of unsettled
/// outbox deliveries, failing and bouncing each one so nothing is dropped silently.
pub(super) async fn cancel(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let reason = str_param(params, "reason")
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("expired by operator");
    if let Some(older_ms) = params.get("olderThanMs").and_then(Value::as_u64) {
        let now = crate::store::now_ms();
        let expired = hub.outbox.expire_older_than(older_ms, now, reason);
        let mut items = Vec::with_capacity(expired.len());
        for (delivery, saved) in expired {
            if saved && let Some(path) = hub.outbox.attachments_path(&delivery) {
                forget_attachments(path).await;
            }
            items.push(delivery.status());
        }
        return Ok(json!({"expired": items, "count": items.len()}));
    }
    let id = str_param(params, "deliveryId")
        .ok_or_else(|| RpcError::invalid_params("deliveryId or olderThanMs is required"))?;
    let Some((delivery, cancelled, saved)) = hub.outbox.cancel(id, reason) else {
        return Err(RpcError::invalid_params(format!("no delivery {id}"))
            .with_data(json!({"reason": "outbox.unknown", "deliveryId": id})));
    };
    if cancelled
        && saved
        && let Some(path) = hub.outbox.attachments_path(&delivery)
    {
        forget_attachments(path).await;
    }
    Ok(json!({"delivery": delivery.status(), "cancelled": cancelled}))
}

pub(super) fn warn_if_past_bound(warned: &mut bool, id: &str, delivery: &Delivery, now: u64) {
    if !*warned
        && !delivery.projection_only()
        && now.saturating_sub(delivery.created_at) >= RETRY_TAIL_CAP_SECS * 1000
    {
        *warned = true;
        tracing::warn!(
            delivery = %id,
            target = %delivery.target,
            age_secs = now.saturating_sub(delivery.created_at) / 1000,
            attempts = delivery.attempts,
            error = delivery.error.as_deref().unwrap_or(""),
            "outbox: delivery held past retry bound"
        );
    }
}

/// Deletes a settled delivery's kept attachments.
pub(super) async fn forget_attachments(path: std::path::PathBuf) {
    let _ = tokio::task::spawn_blocking(move || crate::home_fs::remove_file(path)).await;
}

/// A delivery the team hub did not take when the send was made (`mesh_send::post_or_queue`: a 5xx,
/// no answer within `INLINE_WAIT`, a shut gate) and that only the outbox's relay posts again: its
/// first attempt may be a probe that waits the whole `RELAY_WAIT` on a hub that holds requests
/// (`hubslow`), so a sender's quick wait learns nothing more by waiting for it. Before, `send
/// --no-wait` waited its full 500 ms on every send whose delivery was mid-probe (hubslow send p99
/// 521 ms on the duress bench, 24 of 100 sends; `all` 748 ms with the CPU-starved start).
pub(super) fn hub_waiting(delivery: &Delivery) -> bool {
    !delivery.settled() && delivery.relay_post.is_some() && delivery.error.is_some()
}

/// Resume a `projection_only` intent's bounded retry schedule from its persisted attempt count so
/// daemon restarts never reset it back to attempt 0 (which left unconfirmed projections stuck in
/// `State::Held` across updates).
pub(super) fn initial_delays(hub: &Hub, id: &str) -> std::slice::Iter<'static, u64> {
    let skip = hub
        .outbox
        .get(id)
        .filter(|d| d.projection_only())
        .map_or(0, |d| (d.attempts as usize).min(RETRY_DELAYS_SECS.len()));
    RETRY_DELAYS_SECS[skip..].iter()
}

pub(super) fn retry_delay(
    delays: &mut std::slice::Iter<'_, u64>,
    tail: &mut u64,
    delivery: &Delivery,
    now: u64,
) -> Option<u64> {
    if delivery.projection_only() && (delivery.attempts as usize) >= RETRY_DELAYS_SECS.len() {
        return None;
    }
    if let Some(secs) = delays.next() {
        *tail = *secs;
        return Some(*secs);
    }
    let within = now < delivery.created_at.saturating_add(RETRY_FOR_MS);
    if !within || delivery.projection_only() {
        return None;
    }
    let last = RETRY_DELAYS_SECS.last().copied().unwrap_or(1);
    *tail = (*tail).max(last).saturating_mul(2).min(RETRY_TAIL_CAP_SECS.max(last));
    Some(*tail)
}
