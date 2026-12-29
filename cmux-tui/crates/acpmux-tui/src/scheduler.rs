//! Ingest events immediately, coalesce their visual effects into bounded
//! frames, and schedule timer wakeups only for active animations, finite
//! deadlines, and focused status refreshes. A quiet, unfocused screen arms
//! no timers (0 wakeups/s); an idle keystroke draws now.
use std::time::{Duration, Instant};

const FRAME_INTERVAL: Duration = Duration::from_millis(16);
/// Cadence while a shimmer/spinner animation or edge drag-autoscroll is active (12.5 Hz).
pub(super) const ANIMATION_INTERVAL: Duration = Duration::from_millis(80);
/// Cadence while a capacity-wait countdown is visible without a faster animation (1 Hz).
pub(super) const CAPACITY_INTERVAL: Duration = Duration::from_secs(1);
/// How long a transient toast remains visible before auto-clearing.
pub(super) const TOAST_TTL: Duration = Duration::from_millis(1800);
/// `MUX_STATUS` refresh cadence while focused with peers or an unresolved web URL.
pub(super) const STATUS_REFRESH_INTERVAL: Duration = Duration::from_secs(4);
/// Relaxed `MUX_STATUS` refresh cadence while focused and idle with no peers and a known web URL.
pub(super) const IDLE_STATUS_REFRESH_INTERVAL: Duration = Duration::from_secs(30);

pub(super) struct FrameSchedule {
    pub dirty: bool,
    pub deadline: Instant,
}

impl FrameSchedule {
    pub fn new(now: Instant) -> Self {
        Self { dirty: true, deadline: now }
    }
    pub fn request(&mut self) {
        self.dirty = true;
    }
    pub fn ready(&self, now: Instant) -> bool {
        self.dirty && now >= self.deadline
    }
    pub fn presented(&mut self, now: Instant) {
        self.dirty = false;
        self.deadline = now.checked_add(FRAME_INTERVAL).unwrap_or(now);
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub(super) struct WakeInputs {
    pub animated: bool,
    pub drag_autoscroll: bool,
    pub capacity_wait: bool,
    pub focused: bool,
    pub has_peers_or_missing_url: bool,
    pub chord_deadline: Option<Instant>,
    pub toast_since: Option<Instant>,
    pub draft_deadline: Option<Instant>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct WakeActions {
    pub animate_tick: bool,
    pub autoscroll: bool,
    pub capacity_redraw: bool,
    pub expire_chord: bool,
    pub expire_toast: bool,
    pub refresh_status: bool,
}

/// Demand-driven timer scheduler for the TUI event loop: replaces an unconditional 80 ms
/// interval with the exact next deadline required by live UI state.
pub(super) struct WakeSchedule {
    next_animation: Option<Instant>,
    next_capacity: Option<Instant>,
    last_status_refresh: Instant,
}

impl WakeSchedule {
    pub fn new(now: Instant) -> Self {
        Self { next_animation: None, next_capacity: None, last_status_refresh: now }
    }

    fn status_period(inputs: WakeInputs) -> Duration {
        if inputs.has_peers_or_missing_url {
            STATUS_REFRESH_INTERVAL
        } else {
            IDLE_STATUS_REFRESH_INTERVAL
        }
    }

    /// Computes the earliest instant the event loop must wake for timer-driven work, or `None`
    /// when completely idle and unfocused (zero timer wakeups).
    pub fn next_deadline(&mut self, now: Instant, inputs: WakeInputs) -> Option<Instant> {
        let need_fast = inputs.animated || inputs.drag_autoscroll;
        if need_fast {
            if self.next_animation.is_none() {
                self.next_animation = now.checked_add(ANIMATION_INTERVAL);
            }
        } else {
            self.next_animation = None;
        }
        if !need_fast && inputs.capacity_wait {
            if self.next_capacity.is_none() {
                self.next_capacity = now.checked_add(CAPACITY_INTERVAL);
            }
        } else {
            self.next_capacity = None;
        }

        let mut earliest: Option<Instant> = None;
        let mut consider = |at: Instant| {
            earliest = Some(earliest.map_or(at, |cur| cur.min(at)));
        };
        if let Some(at) = self.next_animation {
            consider(at);
        }
        if let Some(at) = self.next_capacity {
            consider(at);
        }
        if let Some(at) = inputs.chord_deadline {
            consider(at);
        }
        if let Some(at) = inputs.toast_since.and_then(|t| t.checked_add(TOAST_TTL)) {
            consider(at);
        }
        if let Some(at) = inputs.draft_deadline {
            consider(at);
        }
        if inputs.focused
            && let Some(at) = self.last_status_refresh.checked_add(Self::status_period(inputs))
        {
            consider(at);
        }
        earliest
    }

    /// Processes all deadlines due at `now` and advances recurring schedules without burst catch-up.
    pub fn fire(&mut self, now: Instant, inputs: WakeInputs) -> WakeActions {
        let mut actions = WakeActions::default();
        let need_fast = inputs.animated || inputs.drag_autoscroll;
        if self.next_animation.is_some_and(|at| now >= at) {
            if need_fast {
                actions.animate_tick = true;
                actions.autoscroll = inputs.drag_autoscroll;
                self.next_animation = now.checked_add(ANIMATION_INTERVAL);
            } else {
                self.next_animation = None;
            }
        }
        if self.next_capacity.is_some_and(|at| now >= at) {
            if !need_fast && inputs.capacity_wait {
                actions.capacity_redraw = true;
                self.next_capacity = now.checked_add(CAPACITY_INTERVAL);
            } else {
                self.next_capacity = None;
            }
        }
        if inputs.chord_deadline.is_some_and(|at| now >= at) {
            actions.expire_chord = true;
        }
        if inputs.toast_since.is_some_and(|at| now.saturating_duration_since(at) >= TOAST_TTL) {
            actions.expire_toast = true;
        }
        if inputs.focused {
            let period = Self::status_period(inputs);
            if now.saturating_duration_since(self.last_status_refresh) >= period {
                actions.refresh_status = true;
                self.last_status_refresh = now;
            }
        }
        actions
    }

    /// On focus regain, refreshes daemon status immediately if it went stale while unfocused.
    pub fn on_focus_gained(&mut self, now: Instant) -> bool {
        if now.saturating_duration_since(self.last_status_refresh) >= STATUS_REFRESH_INTERVAL {
            self.last_status_refresh = now;
            true
        } else {
            false
        }
    }
}

#[cfg(test)]
#[path = "scheduler_tests.rs"]
mod tests;
