//! When an outbox change sweeps: only once a delivery can lapse open, age out settled, or a
//! settled class can pass its count bound ([`Book::changed_one`]).

use super::*;

impl Book {
    /// Counts a change that may have touched any delivery, and sweeps; returns its number.
    pub(super) fn changed(&mut self) -> u64 {
        self.sweep_at = 0;
        self.note_change()
    }

    /// Counts a change to delivery `id` alone; returns its number. It sweeps only when that
    /// delivery or the one due soonest can lapse or age out now, or a class can be over its
    /// bound: a daemon holding 25,000 deliveries walked them all on every change
    /// (2026-11-28, 160% CPU on a control plane, every peer snapshot write a change).
    pub(super) fn changed_one(&mut self, id: &str) -> u64 {
        // Only a settled, closed delivery counts against a class bound, and a change makes at
        // most one more of those; a change to a live one spends no room.
        if let Some(d) = self.deliveries.get(id) {
            self.sweep_at = self.sweep_at.min(d.sweep_due());
            if d.settled() && !d.open_on_peer {
                self.cap_room = self.cap_room.saturating_sub(1);
            }
        }
        self.note_change()
    }

    fn note_change(&mut self) -> u64 {
        self.pending_targets = None;
        let now = crate::store::now_ms();
        if now >= self.sweep_at || self.cap_room == 0 {
            self.sweep(now);
        }
        self.changes += 1;
        self.changes
    }

    /// Fails what lapsed open, drops what settled long ago and what is past the count bounds,
    /// and notes when the next of those can be due.
    pub(super) fn sweep(&mut self, now: u64) {
        self.sweeps += 1;
        // Close open deliveries whose peer already returned a final duplicate outcome (e.g. loaded
        // from disk with a non-rerunnable `inbox` proof, or whose peer went away after answering)
        // before checking `open_lapsed`, so they settle as delivered instead of failing at 30 days.
        for d in self
            .deliveries
            .values_mut()
            .filter(|d| d.open_on_peer && crate::hub::open_delivery::done_on_peer(d))
        {
            crate::hub::open_delivery::release(d);
            crate::attach::strip(&mut d.request);
            d.strip_settled_payload(now);
            d.updated_at = now;
            self.dirty.insert(d.id.clone());
        }
        let mut lapsed = 0usize;
        let mut sample: Option<(String, String)> = None;
        let mut targets = std::collections::HashSet::new();
        for d in self.deliveries.values_mut().filter(|d| d.open_lapsed(now)) {
            lapsed += 1;
            if sample.is_none() {
                sample = Some((d.id.clone(), d.target.clone()));
            }
            targets.insert(d.target.clone());
            let before = (d.state, d.attempts);
            d.fail_open(OPEN_LAPSED.to_owned());
            self.stats.note_change(
                before,
                d.state,
                d.attempts,
                d.created_at,
                d.error.as_deref(),
                now,
            );
            crate::attach::strip(&mut d.request);
            d.strip_settled_payload(now);
            d.updated_at = now;
            // The journal gets its failed state too, not only the next snapshot.
            self.dirty.insert(d.id.clone());
        }
        if let Some((delivery, target)) = sample {
            if lapsed == 1 {
                tracing::warn!(%delivery, %target, "an open delivery lapsed; failed");
            } else {
                tracing::warn!(
                    count = lapsed,
                    targets = targets.len(),
                    %delivery,
                    %target,
                    "open deliveries lapsed; failed"
                );
            }
        }
        self.deliveries.retain(|_, d| {
            // Team bodies/receipts live at the hub for seven days; retain their origin
            // for that entire lifetime, including owner sends with no caller session.
            let keep = if d.is_team_receipt() { 7 * KEEP_SETTLED_MS } else { KEEP_SETTLED_MS };
            // Open on its peer is not settled for this: kept until it closes or lapses.
            !d.settled() || d.open_on_peer || now.saturating_sub(d.updated_at) < keep
        });
        self.cap_settled();
        self.sweep_at = self.deliveries.values().map(Delivery::sweep_due).min().unwrap_or(u64::MAX);
        self.cap_room = self.cap_room();
    }
}

impl Delivery {
    /// Open on its peer past [`OPEN_ON_PEER_FOR_MS`].
    pub fn open_lapsed(&self, now: u64) -> bool {
        self.open_on_peer && now >= self.created_at.saturating_add(OPEN_ON_PEER_FOR_MS)
    }

    /// Closes an open delivery that cannot be delivered again (it lapsed, or the peer refused it
    /// for good): failed, with `error` and its proof cleared, never a quiet drop.
    pub fn fail_open(&mut self, error: String) {
        self.open_on_peer = false;
        self.proof = None;
        self.state = State::Failed;
        self.error = Some(error);
    }

    /// Strips heavy payload fields (`request.prompt`, `proof`, `relay_post`) once a delivery is
    /// terminal and closed (`!open_on_peer`), preserving `_meta.acpmux.promptId` and status fields
    /// for `send --status` and `promptId` deduplication. Retryable watch wakes (failed within
    /// [`RETRY_FOR_MS`] with `_meta.acpmux.watchId`), team receipts, projection intents, `Held`
    /// deliveries, and deliveries still `open_on_peer` keep their payloads untouched.
    pub(super) fn strip_settled_payload(&mut self, now: u64) -> bool {
        if self.open_on_peer
            || !matches!(self.state, State::Delivered | State::Failed)
            || self.is_team_receipt()
            || self.projection_only()
        {
            return false;
        }
        if self.state == State::Failed
            && acpmux_meta(&self.request, "watchId").is_some()
            && !self.past_retry_window(now)
        {
            return false;
        }
        let mut stripped = false;
        if self.proof.take().is_some() {
            stripped = true;
        }
        if self.relay_post.take().is_some() {
            stripped = true;
        }
        if let Some(obj) = self.request.as_object_mut()
            && obj.remove("prompt").is_some()
        {
            stripped = true;
        }
        stripped
    }
}

impl Book {
    /// Compacts settled closed deliveries in memory on startup without forcing an eager snapshot.
    pub(super) fn strip_settled_loaded(&mut self, now: u64) {
        for d in self.deliveries.values_mut() {
            d.strip_settled_payload(now);
        }
    }
}
