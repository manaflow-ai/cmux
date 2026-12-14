//! The redial budget's token bucket (moved out of `connection.rs`).

use super::RedialBudget;

/// Why a redial spends a token. A timed redial (a burst's next try, a park that ran out, a
/// suspected link) leaves the bucket's last token for a woken one (a network change or a
/// person's act): after a long outage whose dials fail at once, the act that finds the network
/// back dials at once instead of waiting out the refill (`RedialBudget`'s "one for the network
/// change or action that ends the outage").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Spend {
    Timed,
    Woken,
}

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

    /// Spend a token for `spend`, or say when one it may spend arrives. A timed spend needs two
    /// tokens in the bucket (one when the bucket holds only one).
    pub(crate) fn take(
        &mut self,
        now: tokio::time::Instant,
        spend: Spend,
    ) -> Result<(), tokio::time::Instant> {
        self.refill(now);
        let needed = match spend {
            Spend::Timed => self.budget.capacity.min(2),
            Spend::Woken => 1,
        };
        if self.tokens < needed {
            return Err(self.refilled_at + self.budget.refill_interval * (needed - self.tokens));
        }
        self.tokens -= 1;
        Ok(())
    }
}
