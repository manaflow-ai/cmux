//! Failing the deliveries a refused start leaves waiting ([`Outbox::fail_unsettled_to`]).

use super::*;

/// Local socket: cancel or expire unsettled outbox deliveries (`server/outbox_cancel.rs`).
pub(crate) const MUX_SEND_CANCEL: &str = "_acpmux/send_cancel";

pub(super) fn stats_snapshot(
    deliveries: &BTreeMap<String, Delivery>,
    stats: &crate::hub::outbox_stats::Counters,
    now: u64,
) -> (usize, Value) {
    let bound_ms = RETRY_TAIL_CAP_SECS * 1000;
    let (mut depth, mut oldest, mut past_bound) = (0usize, None::<u64>, 0usize);
    for d in deliveries.values().filter(|d| !d.settled()) {
        depth += 1;
        if !d.projection_only() && !d.is_team_receipt() {
            oldest = Some(oldest.map_or(d.created_at, |o| o.min(d.created_at)));
            if now.saturating_sub(d.created_at) >= bound_ms {
                past_bound += 1;
            }
        }
    }
    let mut value = stats.status(depth, oldest.map(|c| now.saturating_sub(c)));
    if let Some(obj) = value.as_object_mut() {
        obj.insert("pastBound".into(), json!(past_bound));
    }
    (depth, value)
}

impl Outbox {
    /// Fails every delivery not settled yet whose target `named` matches, with `error`, and
    /// answers their ids: a start of the session they wait for was refused, so none of them can
    /// arrive (`mesh_control_send::starting`). Each one goes into failed once and bounces once
    /// (`hub/dead_letters.rs`); one a later attempt fails again is settled and left alone.
    pub fn fail_unsettled_to(&self, named: impl Fn(&str) -> bool, error: &str) -> Vec<String> {
        let ids: Vec<String> = self
            .book()
            .deliveries
            .values()
            .filter(|d| {
                !d.settled() && !d.projection_only() && !d.is_team_receipt() && named(&d.target)
            })
            .map(|d| d.id.clone())
            .collect();
        for id in &ids {
            self.update(id, |d| {
                if d.settled() {
                    return;
                }
                d.state = State::Failed;
                let last = d.error.take().map(|e| format!("; last error: {e}")).unwrap_or_default();
                d.error = Some(format!("{error}{last}"));
                crate::attach::strip(&mut d.request);
            });
        }
        ids
    }

    /// Cancels unsettled delivery `id`, failing it with `reason` (keeping any prior error),
    /// stripping its attachment bytes, and bouncing it to `dead-letters.jsonl` and its sender.
    /// Returns `None` when `id` is unknown (or a team receipt), else `(delivery, cancelled, saved)`.
    pub fn cancel(&self, id: &str, reason: &str) -> Option<(Delivery, bool, bool)> {
        let current = self.get(id)?;
        if current.settled() || current.projection_only() {
            return Some((current, false, false));
        }
        let mut cancelled = false;
        let saved = self.update_saved(id, |d| {
            if d.settled() || d.projection_only() {
                return;
            }
            d.state = State::Failed;
            let last = d.error.take().map(|e| format!("; last error: {e}")).unwrap_or_default();
            d.error = Some(format!("{reason}{last}"));
            crate::attach::strip(&mut d.request);
            cancelled = true;
        });
        let updated = self.get(id).unwrap_or(current);
        Some((updated, cancelled, saved))
    }

    /// Expires every unsettled delivery (not a projection intent or team receipt) whose age at
    /// `now` is at least `min_age_ms`, failing each with `reason` so it bounces and never holds
    /// past its bound silently. Returns `(delivery, saved)` for each delivery expired.
    pub fn expire_older_than(
        &self,
        min_age_ms: u64,
        now: u64,
        reason: &str,
    ) -> Vec<(Delivery, bool)> {
        let ids: Vec<String> = self
            .book()
            .deliveries
            .values()
            .filter(|d| {
                !d.settled()
                    && !d.projection_only()
                    && !d.is_team_receipt()
                    && now.saturating_sub(d.created_at) >= min_age_ms
            })
            .map(|d| d.id.clone())
            .collect();
        let mut expired = Vec::with_capacity(ids.len());
        for id in ids {
            if let Some((delivery, true, saved)) = self.cancel(&id, reason) {
                expired.push((delivery, saved));
            }
        }
        expired
    }
}
