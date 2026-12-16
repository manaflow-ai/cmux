//! The iOS terminal page's size-claim debounce.
//!
//! This keeps the public Swift value type and its injected clock in Swift while the pure state
//! transition lives in `cmux-terminal-sizing::claim::debounce`.

use cmux_terminal_sizing::claim::debounce::{self, State, Update};

/// The page flags and last claim sent to the terminal session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalSizeClaimState {
    pub page_shown: bool,
    pub app_active: bool,
    pub covered: bool,
    pub obscured: bool,
    pub neighbour: bool,
    pub ever_shown: bool,
    pub claims: bool,
    pub release_at_ns: Option<i64>,
}

impl Default for TerminalSizeClaimState {
    fn default() -> Self {
        State::default().into()
    }
}

impl From<TerminalSizeClaimState> for State {
    fn from(value: TerminalSizeClaimState) -> Self {
        Self {
            page_shown: value.page_shown,
            app_active: value.app_active,
            covered: value.covered,
            obscured: value.obscured,
            neighbour: value.neighbour,
            ever_shown: value.ever_shown,
            claims: value.claims,
            release_at_ns: value.release_at_ns,
        }
    }
}

impl From<State> for TerminalSizeClaimState {
    fn from(value: State) -> Self {
        Self {
            page_shown: value.page_shown,
            app_active: value.app_active,
            covered: value.covered,
            obscured: value.obscured,
            neighbour: value.neighbour,
            ever_shown: value.ever_shown,
            claims: value.claims,
            release_at_ns: value.release_at_ns,
        }
    }
}

/// The state transition at an injected instant.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalSizeClaimUpdate {
    pub state: TerminalSizeClaimState,
    pub claims: Option<bool>,
    pub recheck_at_ns: Option<i64>,
}

impl From<Update> for TerminalSizeClaimUpdate {
    fn from(value: Update) -> Self {
        Self {
            state: value.state.into(),
            claims: value.claims,
            recheck_at_ns: value.recheck_at_ns,
        }
    }
}

/// The default debounce delay in milliseconds.
#[uniffi::export]
pub fn terminal_size_claim_default_delay_ms() -> u64 {
    debounce::DEFAULT_DELAY_MS
}

/// Advance the pure claim reducer. Instants are signed nanoseconds relative to a Swift-owned
/// origin, so this function never owns or sleeps on a clock.
#[uniffi::export]
pub fn terminal_size_claim_update(
    state: TerminalSizeClaimState,
    delay_ns: i64,
    now_ns: i64,
) -> TerminalSizeClaimUpdate {
    State::from(state).update(now_ns, delay_ns).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 10_000;
    const DELAY: i64 = 1_000;

    #[test]
    fn the_binding_carries_the_debounce() {
        assert_eq!(terminal_size_claim_default_delay_ms(), 1_000);
        let state = TerminalSizeClaimState { page_shown: true, ..Default::default() };
        let shown = terminal_size_claim_update(state, DELAY, NOW);
        assert_eq!(shown.claims, None);
        let left = terminal_size_claim_update(
            TerminalSizeClaimState { page_shown: false, ..shown.state },
            DELAY,
            NOW,
        );
        assert_eq!(left.claims, None);
        assert_eq!(left.recheck_at_ns, Some(NOW + DELAY));
        let released = terminal_size_claim_update(left.state, DELAY, NOW + DELAY);
        assert_eq!(released.claims, Some(false));
    }
}
