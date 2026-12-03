//! The retry spacing (CmuxNextWakeups/Backoff.swift) and the auto-retry schedule
//! (CmuxNextDesign/AutoRetry.swift) as a state machine: the app sends what happened (a failure,
//! a success, the view in or out of sight, time passing) and runs the attempts this answers.
//!
//! Time is the machine's own clock in nanoseconds (`nowNs`), moved only by `advance`, so a
//! deadline lands exactly where Swift's `Duration` put it (no float drift at the 10 s line).
//! `AutoRetrySightView` (the NSView that reports its window's occlusion) stays in Swift.

use super::ns;
use serde::{Deserialize, Serialize};

/// `Backoff`: each `next` waits longer, up to `maximum`, with jitter.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Backoff {
    /// The first wait, in seconds.
    pub initial: f64,
    /// The longest wait, in seconds.
    pub maximum: f64,
    /// Each wait's growth over the last.
    pub multiplier: f64,
    /// The share of a wait the jitter may move it (0...1).
    pub jitter: f64,
    /// Full jitter: a wait is anywhere from 0 to its base.
    pub full: bool,
    /// Waits handed out since the last reset.
    pub attempt: u32,
}

impl Default for Backoff {
    /// `Backoff()`: 100 ms growing twofold to 30 s, 20% jitter.
    fn default() -> Self {
        Self::new(0.1, 30.0, 2.0, 0.2)
    }
}

impl Backoff {
    /// `Backoff.init`: a non-positive initial is 100 ms, the maximum is at least the initial, a
    /// multiplier under 1 is 1, a NaN jitter is 0 and any other is clamped to 0...1.
    pub fn new(initial: f64, maximum: f64, multiplier: f64, jitter: f64) -> Self {
        let initial = if initial > 0.0 { initial } else { 0.1 };
        Self {
            initial,
            maximum: maximum.max(initial),
            multiplier: if multiplier >= 1.0 { multiplier } else { 1.0 },
            jitter: if jitter.is_nan() { 0.0 } else { jitter.clamp(0.0, 1.0) },
            full: false,
            attempt: 0,
        }
    }

    /// `Backoff.fullJitter`: twofold growth, each wait anywhere from 0 to its base.
    pub fn full_jitter(initial: f64, maximum: f64) -> Self {
        Self { full: true, ..Self::new(initial, maximum, 2.0, 1.0) }
    }

    /// The `AutoRetry` default: 1 s growing twofold to 30 s, 30% jitter.
    pub fn auto_retry() -> Self {
        Self::new(1.0, 30.0, 2.0, 0.3)
    }

    /// `next()` with `random` as the draw (Swift's default draws from 0..<1), in seconds.
    pub fn next(&mut self, random: f64) -> f64 {
        let exponent = f64::from(self.attempt.min(62));
        let base = (self.initial * self.multiplier.powf(exponent)).min(self.maximum);
        self.attempt = self.attempt.saturating_add(1);
        if self.full {
            return base * random.clamp(0.0, 1.0);
        }
        let spread = base * self.jitter * (random * 2.0 - 1.0);
        (base + spread).max(self.initial * (1.0 - self.jitter)).min(self.maximum)
    }

    /// `reset()`: the next wait is the first again.
    pub fn reset(&mut self) {
        self.attempt = 0;
    }
}

/// `NoticeTiming.connectionQuiet` (CmuxNextDesignTokens/NoticeTiming.swift:10): how long a
/// failure lasts before the quiet line shows, in seconds.
pub const CONNECTION_QUIET: f64 = 10.0;

/// One `AutoRetry`: its published flags, its backoff and its two timers.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AutoRetry {
    /// The quiet line shows: the failure outlasted `quiet`.
    pub shows_notice: bool,
    /// The last load failed and no success came since.
    pub is_failing: bool,
    /// The view is in sight (an occluded window or a hidden tab retries nothing).
    pub in_sight: bool,
    /// The spacing of the retries.
    pub backoff: Backoff,
    /// How long a failure lasts before the line shows, in seconds.
    pub quiet: f64,
    /// The machine's clock.
    pub now_ns: i64,
    /// When the retry timer fires; none when it is not armed (`isScheduled` is false).
    pub retry_at_ns: Option<i64>,
    /// When the notice timer fires.
    pub notice_at_ns: Option<i64>,
}

impl Default for AutoRetry {
    fn default() -> Self {
        Self::new(Backoff::auto_retry(), CONNECTION_QUIET)
    }
}

/// What happened, as the app reports it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum RetryEvent {
    /// `failed()`; `random` is the backoff's draw (0.5: no jitter spread).
    Failed {
        #[serde(default = "half")]
        random: f64,
    },
    /// `succeeded()`.
    Succeeded,
    /// `setInSight(_:)`.
    SetInSight { in_sight: bool },
    /// `stop()`.
    Stop,
    /// Time passes: the timers due by then fire, in deadline order.
    Advance { seconds: f64 },
}

fn half() -> f64 {
    0.5
}

/// What the app does.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum RetryEffect {
    /// Run the load again (the `attempt` closure); then report `failed` or `succeeded`.
    Attempt { at_ns: i64 },
    /// The quiet line shows now.
    ShowNotice { at_ns: i64 },
}

impl AutoRetry {
    /// A schedule with this backoff and quiet bound, nothing failing, in sight.
    pub fn new(backoff: Backoff, quiet: f64) -> Self {
        Self {
            shows_notice: false,
            is_failing: false,
            in_sight: true,
            backoff,
            quiet,
            now_ns: 0,
            retry_at_ns: None,
            notice_at_ns: None,
        }
    }

    /// `isScheduled`: a retry is armed.
    pub fn is_scheduled(&self) -> bool {
        self.retry_at_ns.is_some()
    }

    /// Applies one event, pushing what the app runs.
    pub fn apply(&mut self, event: RetryEvent, effects: &mut Vec<RetryEffect>) {
        match event {
            RetryEvent::Failed { random } => self.failed(random),
            RetryEvent::Succeeded => {
                self.is_failing = false;
                self.shows_notice = false;
                self.backoff.reset();
                self.retry_at_ns = None;
                self.notice_at_ns = None;
            }
            RetryEvent::SetInSight { in_sight } => self.set_in_sight(in_sight, effects),
            RetryEvent::Stop => {
                // Swift's stop keeps the backoff where it was.
                self.retry_at_ns = None;
                self.notice_at_ns = None;
                self.is_failing = false;
                self.shows_notice = false;
            }
            RetryEvent::Advance { seconds } => self.advance(ns(seconds), effects),
        }
    }

    fn failed(&mut self, random: f64) {
        if !self.is_failing {
            self.is_failing = true;
            self.notice_at_ns = Some(self.now_ns.saturating_add(ns(self.quiet)));
        }
        // armRetry: a pending retry is replaced (DemandTimer.schedule).
        if self.in_sight {
            let wait = self.backoff.next(random);
            self.retry_at_ns = Some(self.now_ns.saturating_add(ns(wait)));
        }
    }

    fn set_in_sight(&mut self, visible: bool, effects: &mut Vec<RetryEffect>) {
        if visible == self.in_sight {
            return;
        }
        self.in_sight = visible;
        if !visible {
            self.retry_at_ns = None;
            return;
        }
        if !self.is_failing {
            return;
        }
        self.retry_at_ns = None;
        effects.push(RetryEffect::Attempt { at_ns: self.now_ns });
    }

    fn advance(&mut self, by_ns: i64, effects: &mut Vec<RetryEffect>) {
        let until = self.now_ns.saturating_add(by_ns.max(0));
        loop {
            // The earlier deadline fires first; on a tie the notice (armed first by `failed`).
            let notice = self.notice_at_ns.filter(|&at| at <= until);
            let retry = self.retry_at_ns.filter(|&at| at <= until);
            match (notice, retry) {
                (Some(n), r) if r.is_none_or(|r| n <= r) => {
                    self.now_ns = n;
                    self.notice_at_ns = None;
                    if self.is_failing {
                        self.shows_notice = true;
                        effects.push(RetryEffect::ShowNotice { at_ns: n });
                    }
                }
                (_, Some(r)) => {
                    self.now_ns = r;
                    self.retry_at_ns = None;
                    if self.is_failing && self.in_sight {
                        effects.push(RetryEffect::Attempt { at_ns: r });
                    }
                }
                _ => break,
            }
        }
        self.now_ns = until;
    }
}
