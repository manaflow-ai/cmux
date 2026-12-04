//! The redial budget's token bucket (moved out of `connection.rs` unchanged).

use super::RedialBudget;

/// The redial budget's state. Tokio's clock, so a paused test clock drives it.
#[derive(Debug)]
pub(crate) struct TokenBucket {
    budget: RedialBudget,
    tokens: u32,
    refilled_at: tokio::time::Instant,
}

impl TokenBucket {
    pub(crate) fn new(budget: RedialBudget, now: tokio::time::Instant) -> Self {
        Self { budget, tokens: budget.capacity, refilled_at: now }
    }

    fn refill(&mut self, now: tokio::time::Instant) {
        if self.tokens >= self.budget.capacity {
            self.refilled_at = now;
            return;
        }
        let interval = self.budget.refill_interval.as_nanos().max(1);
        let earned = now.saturating_duration_since(self.refilled_at).as_nanos() / interval;
        if earned == 0 {
            return;
        }
        let earned = u32::try_from(earned).unwrap_or(u32::MAX);
        self.tokens = self.tokens.saturating_add(earned).min(self.budget.capacity);
        self.refilled_at = if self.tokens >= self.budget.capacity {
            now
        } else {
            self.refilled_at + self.budget.refill_interval * earned
        };
    }

    /// Spend a token, or say when the next one arrives.
    pub(crate) fn take(&mut self, now: tokio::time::Instant) -> Result<(), tokio::time::Instant> {
        self.refill(now);
        if self.tokens == 0 {
            return Err(self.refilled_at + self.budget.refill_interval);
        }
        self.tokens -= 1;
        Ok(())
    }
}
