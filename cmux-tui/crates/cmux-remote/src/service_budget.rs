use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use cmux_remote_protocol::Lane;

struct BudgetTier {
    used: AtomicUsize,
    limit: usize,
}

impl BudgetTier {
    fn new(limit: usize) -> Self {
        Self { used: AtomicUsize::new(0), limit }
    }

    fn try_reserve(&self, bytes: usize) -> bool {
        self.used
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |used| {
                used.checked_add(bytes).filter(|next| *next <= self.limit)
            })
            .is_ok()
    }

    fn release(&self, bytes: usize) {
        self.used.fetch_sub(bytes, Ordering::Release);
    }
}

struct IncomingBudgetState {
    total: BudgetTier,
    non_interactive: BudgetTier,
    bulk_tunnel: BudgetTier,
    bulk: BudgetTier,
}

pub(super) struct IncomingBudget {
    state: Arc<IncomingBudgetState>,
}

impl IncomingBudget {
    pub(super) fn new(total_bytes: usize) -> Self {
        Self {
            state: Arc::new(IncomingBudgetState {
                total: BudgetTier::new(total_bytes),
                non_interactive: BudgetTier::new(Self::scaled_eighths(total_bytes, 7)),
                bulk_tunnel: BudgetTier::new(Self::scaled_eighths(total_bytes, 6)),
                bulk: BudgetTier::new(Self::scaled_eighths(total_bytes, 5)),
            }),
        }
    }

    fn scaled_eighths(total_bytes: usize, eighths: usize) -> usize {
        debug_assert!(eighths <= 8);
        (total_bytes / 8).saturating_mul(eighths).saturating_add(((total_bytes % 8) * eighths) / 8)
    }

    pub(super) fn try_acquire(&self, lane: Lane, bytes: u32) -> Option<StreamBudget> {
        let amount = usize::try_from(bytes).ok()?;
        let state = &self.state;
        if !state.total.try_reserve(amount) {
            return None;
        }
        if lane != Lane::Interactive && !state.non_interactive.try_reserve(amount) {
            state.total.release(amount);
            return None;
        }
        if matches!(lane, Lane::Bulk | Lane::Tunnel) && !state.bulk_tunnel.try_reserve(amount) {
            state.non_interactive.release(amount);
            state.total.release(amount);
            return None;
        }
        if lane == Lane::Bulk && !state.bulk.try_reserve(amount) {
            state.bulk_tunnel.release(amount);
            state.non_interactive.release(amount);
            state.total.release(amount);
            return None;
        }
        Some(StreamBudget { state: Arc::clone(&self.state), lane, bytes: amount })
    }
}

pub(crate) struct StreamBudget {
    state: Arc<IncomingBudgetState>,
    lane: Lane,
    bytes: usize,
}

impl std::fmt::Debug for StreamBudget {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("StreamBudget")
            .field("lane", &self.lane)
            .field("bytes", &self.bytes)
            .finish()
    }
}

impl Drop for StreamBudget {
    fn drop(&mut self) {
        let state = &self.state;
        if self.lane == Lane::Bulk {
            state.bulk.release(self.bytes);
        }
        if matches!(self.lane, Lane::Bulk | Lane::Tunnel) {
            state.bulk_tunnel.release(self.bytes);
        }
        if self.lane != Lane::Interactive {
            state.non_interactive.release(self.bytes);
        }
        state.total.release(self.bytes);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incoming_budget_enforces_tier_caps_and_rolls_back_on_failure() {
        let budget = IncomingBudget::new(800);
        // Bulk cap is 5/8 = 500.
        let bulk1 = budget.try_acquire(Lane::Bulk, 400);
        assert!(bulk1.is_some());
        // Requesting 200 more Bulk fails (600 > 500) and must not leak total/non_interactive/bulk_tunnel.
        assert!(budget.try_acquire(Lane::Bulk, 200).is_none());
        // Tunnel cap is 6/8 = 600, 400 used -> 200 Tunnel still fits.
        let tunnel1 = budget.try_acquire(Lane::Tunnel, 200);
        assert!(tunnel1.is_some());
        // Interactive uses total only (800 - 600 = 200 left).
        let inter1 = budget.try_acquire(Lane::Interactive, 200);
        assert!(inter1.is_some());
        assert!(budget.try_acquire(Lane::Interactive, 1).is_none());
        drop(bulk1);
        drop(tunnel1);
        drop(inter1);
        // After dropping all permits, full 500 Bulk and 800 Interactive are available again.
        let bulk_full = budget.try_acquire(Lane::Bulk, 500);
        assert!(bulk_full.is_some());
        drop(bulk_full);
        let inter_full = budget.try_acquire(Lane::Interactive, 800);
        assert!(inter_full.is_some());
    }
}
