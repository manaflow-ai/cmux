//! Upstream's health as the proxy last saw it, so a failing upstream costs one request its
//! deadline instead of costing every request it.
//!
//! On cosmic-gray (2026-12-07) the cache's own requests to github.com failed ("upstream: error
//! sending request", "access check answered 502") while git's own reached it, and each request
//! paid the failure in series before github.com answered it: `ls-remote` took 42-60 s through
//! the cache against 7-32 s direct, and ws-deploy fetches timed out. One failure (an error, no
//! answer within `Config::upstream_deadline`, or a 502/503/504) opens the breaker: for
//! `cooldown`, the ref advertisement redirects git to github.com at once and the access check
//! answers "unreachable" without asking. After the cooldown one request probes upstream again;
//! its success closes the breaker, its failure opens it for another cooldown. No request
//! retries upstream in series.

use std::sync::Mutex;
use std::time::{Duration, Instant};

/// How long a failure keeps the proxy off upstream before one request tries it again.
pub const COOLDOWN: Duration = Duration::from_secs(30);

pub struct Breaker {
    cooldown: Duration,
    /// `Some(until)`: open until then. The first `allow` after it takes the probe (moves
    /// `until` one cooldown on, so concurrent requests keep going straight to github.com).
    open_until: Mutex<Option<Instant>>,
}

impl Breaker {
    pub fn new(cooldown: Duration) -> Self {
        Self { cooldown, open_until: Mutex::new(None) }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, Option<Instant>> {
        self.open_until.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Whether this request may try upstream: closed, or open with its cooldown over (this
    /// request is the one probe).
    pub fn allow(&self) -> bool {
        let mut open = self.state();
        match *open {
            None => true,
            Some(until) if Instant::now() >= until => {
                *open = Some(Instant::now() + self.cooldown);
                true
            }
            Some(_) => false,
        }
    }

    /// Whether the breaker is open now (for health and tests; does not take the probe).
    pub fn is_open(&self) -> bool {
        self.state().is_some_and(|until| Instant::now() < until)
    }

    pub fn succeeded(&self) {
        *self.state() = None;
    }

    pub fn failed(&self) {
        *self.state() = Some(Instant::now() + self.cooldown);
    }

    /// Records an upstream answer's status: 502, 503 and 504 are upstream failing; any other
    /// answer (a 401 or 404 included) is upstream answering.
    pub fn record(&self, status: u16) {
        if matches!(status, 502..=504) {
            self.failed();
        } else {
            self.succeeded();
        }
    }
}

#[cfg(test)]
#[path = "breaker_tests.rs"]
mod tests;
