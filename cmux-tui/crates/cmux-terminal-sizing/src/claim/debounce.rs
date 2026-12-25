//! The page-level terminal size claim debounce.
//!
//! This is the pure state machine behind the iOS page's `TerminalSizeClaimDebounce`.
//! Time is supplied as signed nanoseconds from an arbitrary caller-owned origin so this
//! module has no clock or async runtime dependency.

/// The default page release debounce, in milliseconds.
pub const DEFAULT_DELAY_MS: u64 = 1_000;

/// The page state and the last claim sent to the session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct State {
    pub page_shown: bool,
    pub app_active: bool,
    pub covered: bool,
    pub obscured: bool,
    pub neighbour: bool,
    pub ever_shown: bool,
    pub claims: bool,
    pub release_at_ns: Option<i64>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            page_shown: false,
            app_active: true,
            covered: false,
            obscured: false,
            neighbour: false,
            ever_shown: false,
            claims: true,
            release_at_ns: None,
        }
    }
}

/// The state transition at `now_ns`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Update {
    pub state: State,
    pub claims: Option<bool>,
    pub recheck_at_ns: Option<i64>,
}

impl State {
    pub fn wanted(self) -> bool {
        self.page_shown && self.app_active && !self.covered && !self.obscured
    }

    /// Apply one state observation. `delay_ns` is non-negative in normal callers.
    pub fn update(self, now_ns: i64, delay_ns: i64) -> Update {
        let mut state = self;
        if state.wanted() {
            state.ever_shown = true;
            state.release_at_ns = None;
            if state.claims {
                return Update { state, claims: None, recheck_at_ns: None };
            }
            state.claims = true;
            return Update { state, claims: Some(true), recheck_at_ns: None };
        }

        if !state.claims {
            state.release_at_ns = None;
            return Update { state, claims: None, recheck_at_ns: None };
        }

        // Leaving a shown page or being covered gets the grace period. A page that was never
        // shown as a neighbour, and leaving the foreground, release immediately.
        let release_at = if state.app_active && (state.ever_shown || !state.neighbour) {
            state.release_at_ns.unwrap_or_else(|| now_ns.saturating_add(delay_ns))
        } else {
            now_ns
        };
        if now_ns >= release_at {
            state.release_at_ns = None;
            state.claims = false;
            return Update { state, claims: Some(false), recheck_at_ns: None };
        }
        state.release_at_ns = Some(release_at);
        Update { state, claims: None, recheck_at_ns: Some(release_at) }
    }
}

#[cfg(test)]
mod tests {
    use super::{State, Update};

    const NOW: i64 = 10_000;
    const DELAY: i64 = 1_000;

    fn shown() -> State {
        let state = State { page_shown: true, ..State::default() };
        let update = state.update(NOW, DELAY);
        assert_eq!(
            update,
            Update {
                state: State { ever_shown: true, ..state },
                claims: None,
                recheck_at_ns: None
            }
        );
        update.state
    }

    #[test]
    fn leaving_the_page_waits_and_then_releases() {
        let state = State { page_shown: false, ..shown() };
        let pending = state.update(NOW, DELAY);
        assert_eq!(pending.claims, None);
        assert_eq!(pending.recheck_at_ns, Some(NOW + DELAY));
        let released = pending.state.update(NOW + DELAY, DELAY);
        assert_eq!(released.claims, Some(false));
        assert!(!released.state.claims);
    }

    #[test]
    fn a_quick_return_cancels_the_pending_release() {
        let state = State { page_shown: false, ..shown() };
        let pending = state.update(NOW, DELAY);
        let back = State { page_shown: true, ..pending.state }.update(NOW + 300, DELAY);
        assert_eq!(back.claims, None);
        assert_eq!(back.recheck_at_ns, None);
        assert!(back.state.claims);
        assert_eq!(back.state.release_at_ns, None);
    }

    #[test]
    fn background_releases_immediately() {
        let state = State { app_active: false, ..shown() };
        let released = state.update(NOW, DELAY);
        assert_eq!(released.claims, Some(false));
        assert_eq!(released.recheck_at_ns, None);
    }

    #[test]
    fn covered_releases_after_the_delay() {
        let state = State { covered: true, ..shown() };
        let pending = state.update(NOW, DELAY);
        assert_eq!(pending.claims, None);
        let released = pending.state.update(NOW + DELAY, DELAY);
        assert_eq!(released.claims, Some(false));
    }

    #[test]
    fn a_neighbour_that_was_never_shown_releases_now() {
        let state = State { neighbour: true, ..State::default() };
        let released = state.update(NOW, DELAY);
        assert_eq!(released.claims, Some(false));
        assert_eq!(released.recheck_at_ns, None);
    }

    #[test]
    fn a_released_page_reclaims_immediately() {
        let state = State { claims: false, page_shown: true, ..State::default() };
        let reclaimed = state.update(NOW, DELAY);
        assert_eq!(reclaimed.claims, Some(true));
        assert!(reclaimed.state.claims);
    }
}
