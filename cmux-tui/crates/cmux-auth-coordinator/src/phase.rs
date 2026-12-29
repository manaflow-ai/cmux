//! Phase labels, how each phase is raced against its deadline, and the
//! damper that holds a timed-out phase back from automatic retries.

use std::time::Duration;

/// The sign-in or session phase a deadline applies to (Swift `AuthPhase`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(u8)]
pub enum AuthPhase {
    SendCode = 0,
    VerifyCode = 1,
    PasswordSignIn = 2,
    Oauth = 3,
    AccessToken = 4,
    ForceRefreshAccessToken = 5,
    FetchUser = 6,
    ValidateSession = 7,
    ListTeams = 8,
    TeamSelection = 9,
    TeamManagement = 10,
    PostSignIn = 11,
    AccountDeletion = 12,
    PushRegistrationSession = 13,
    PushUnregistrationSession = 14,
}

const PHASE_COUNT: usize = 15;

impl AuthPhase {
    /// The stable label timeout diagnostics use.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::SendCode => "send_code",
            Self::VerifyCode => "verify_code",
            Self::PasswordSignIn => "password_sign_in",
            Self::Oauth => "oauth",
            Self::AccessToken => "access_token",
            Self::ForceRefreshAccessToken => "force_refresh_access_token",
            Self::FetchUser => "fetch_user",
            Self::ValidateSession => "validate_session",
            Self::ListTeams => "list_teams",
            Self::TeamSelection => "team_selection",
            Self::TeamManagement => "team_management",
            Self::PostSignIn => "post_sign_in",
            Self::AccountDeletion => "account_deletion",
            Self::PushRegistrationSession => "push_registration_session",
            Self::PushUnregistrationSession => "push_unregistration_session",
        }
    }

    /// How `runPhase` races this phase against its deadline.
    pub fn runner(self) -> PhaseRunner {
        match self {
            Self::ValidateSession => PhaseRunner::Validation,
            Self::FetchUser | Self::ListTeams => PhaseRunner::TokenTouching,
            other => {
                PhaseRunner::Prompt { blocks_retries_while_timed_out: other == Self::SendCode }
            }
        }
    }

    #[inline]
    const fn bit(self) -> u16 {
        1u16 << (self as u8)
    }
}

/// The deadline runner a phase uses (Swift `AuthCoordinator.runPhase`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PhaseRunner {
    /// A coordinator-owned validation task that sign-out cancels.
    Validation,
    /// A coordinator-owned task that may refresh or write tokens.
    TokenTouching,
    /// A plain race whose losing side is not joined.
    Prompt { blocks_retries_while_timed_out: bool },
}

/// Which of the timeout table's deadlines a call uses (Swift `AuthTimeouts`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PhaseBudget {
    /// 300 s by default: flows with a system sign-in sheet.
    Interactive,
    /// 60 s by default: backend calls.
    Network,
    /// 8 s by default: launch restore.
    SessionRestore,
}

/// The phases sign-out clears from the damper.
pub const SIGN_OUT_CLEARED_PHASES: &[AuthPhase] = &[
    AuthPhase::SendCode,
    AuthPhase::VerifyCode,
    AuthPhase::PasswordSignIn,
    AuthPhase::Oauth,
    AuthPhase::ValidateSession,
];

/// How long a timed-out phase refuses new work unless superseded.
pub const TIMED_OUT_RESET: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, Debug)]
struct TimedOut {
    id: u64,
    expires_at: u64,
}

#[derive(Clone, Copy, Debug, Default)]
struct PhaseSlot {
    /// At most one operation per phase is ever live because [`PhaseDamper::begin`] refuses
    /// concurrent begins until the active slot is cleared or expires.
    active_id: Option<u64>,
    timed_out: Option<TimedOut>,
}

/// Holds each phase's live operation and its timed-out operation, so one call
/// hung on a dead connection does not get hammered by automatic retries
/// (Swift `AuthPhaseTimeoutRegistry`). Time is passed in as monotonic
/// nanoseconds.
#[derive(Clone, Debug)]
pub struct PhaseDamper {
    reset_nanos: u64,
    slots: [PhaseSlot; PHASE_COUNT],
    /// Bit `phase as u8` is set iff that phase currently holds a `timed_out` entry.
    timed_out_mask: u16,
}

impl Default for PhaseDamper {
    fn default() -> Self {
        Self::new(TIMED_OUT_RESET)
    }
}

impl PhaseDamper {
    pub fn new(reset: Duration) -> Self {
        Self {
            reset_nanos: u64::try_from(reset.as_nanos()).unwrap_or(u64::MAX),
            slots: [PhaseSlot::default(); PHASE_COUNT],
            timed_out_mask: 0,
        }
    }

    #[inline]
    fn slot_mut(&mut self, phase: AuthPhase) -> &mut PhaseSlot {
        let [
            send_code,
            verify_code,
            password_sign_in,
            oauth,
            access_token,
            force_refresh_access_token,
            fetch_user,
            validate_session,
            list_teams,
            team_selection,
            team_management,
            post_sign_in,
            account_deletion,
            push_registration_session,
            push_unregistration_session,
        ] = &mut self.slots;
        match phase {
            AuthPhase::SendCode => send_code,
            AuthPhase::VerifyCode => verify_code,
            AuthPhase::PasswordSignIn => password_sign_in,
            AuthPhase::Oauth => oauth,
            AuthPhase::AccessToken => access_token,
            AuthPhase::ForceRefreshAccessToken => force_refresh_access_token,
            AuthPhase::FetchUser => fetch_user,
            AuthPhase::ValidateSession => validate_session,
            AuthPhase::ListTeams => list_teams,
            AuthPhase::TeamSelection => team_selection,
            AuthPhase::TeamManagement => team_management,
            AuthPhase::PostSignIn => post_sign_in,
            AuthPhase::AccountDeletion => account_deletion,
            AuthPhase::PushRegistrationSession => push_registration_session,
            AuthPhase::PushUnregistrationSession => push_unregistration_session,
        }
    }

    /// Whether `phase` could begin now.
    pub fn can_begin(&mut self, phase: AuthPhase, now: u64) -> bool {
        self.expire(phase, now);
        let slot = self.slot_mut(phase);
        slot.timed_out.is_none() && slot.active_id.is_none()
    }

    /// Registers operation `id`; false while another operation of the phase
    /// is live or a timed-out one is parked.
    pub fn begin(&mut self, phase: AuthPhase, id: u64, now: u64) -> bool {
        if !self.can_begin(phase, now) {
            return false;
        }
        self.slot_mut(phase).active_id = Some(id);
        true
    }

    /// Parks operation `id` as timed out, when it is still live.
    pub fn mark_timed_out(&mut self, phase: AuthPhase, id: u64, now: u64) {
        let expires_at = now.saturating_add(self.reset_nanos);
        let slot = self.slot_mut(phase);
        if slot.active_id != Some(id) {
            return;
        }
        slot.timed_out = Some(TimedOut { id, expires_at });
        self.timed_out_mask |= phase.bit();
    }

    /// Operation `id` finished: it no longer blocks the phase.
    pub fn end(&mut self, phase: AuthPhase, id: u64) {
        let slot = self.slot_mut(phase);
        if slot.active_id == Some(id) {
            slot.active_id = None;
        }
        if slot.timed_out.is_some_and(|parked| parked.id == id) {
            slot.timed_out = None;
            self.timed_out_mask &= !phase.bit();
        }
    }

    /// Forgets everything about `phases`.
    pub fn clear(&mut self, phases: &[AuthPhase]) {
        for &phase in phases {
            *self.slot_mut(phase) = PhaseSlot::default();
            self.timed_out_mask &= !phase.bit();
        }
    }

    /// An explicit user action reclaims every timed-out phase at once. Only
    /// the timed-out operation's slot is released; a live operation keeps
    /// refusing concurrent begins.
    pub fn supersede_timed_out(&mut self) {
        let mut mask = self.timed_out_mask;
        if mask == 0 {
            return;
        }
        self.timed_out_mask = 0;
        while mask != 0 {
            let idx = usize::try_from(mask.trailing_zeros()).unwrap_or(0);
            mask &= mask.wrapping_sub(1);
            if let Some(slot) = self.slots.get_mut(idx)
                && let Some(parked) = slot.timed_out.take()
                && slot.active_id == Some(parked.id)
            {
                slot.active_id = None;
            }
        }
    }

    fn expire(&mut self, phase: AuthPhase, now: u64) {
        let bit = phase.bit();
        if (self.timed_out_mask & bit) == 0 {
            return;
        }
        let slot = self.slot_mut(phase);
        let Some(parked) = slot.timed_out else {
            self.timed_out_mask &= !bit;
            return;
        };
        if now < parked.expires_at {
            return;
        }
        *slot = PhaseSlot::default();
        self.timed_out_mask &= !bit;
    }
}

/// The backoffs launch restore waits before each retry of a token read that
/// failed with a storage error; after the last one the cached session is kept.
pub const FAILED_TOKEN_READ_RETRY_DELAYS: [Duration; 3] =
    [Duration::from_millis(100), Duration::from_millis(300), Duration::from_millis(900)];

/// Backoff before team-scope recovery attempt `attempt` (zero-based): 2 s,
/// doubling, capped at 60 s.
pub fn team_scope_recovery_delay(attempt: u32) -> Duration {
    Duration::from_secs((2u64 << attempt.min(5)).min(60))
}

/// Exact saturating truncation of `f64` to `u64` via IEEE-754 bit fields, matching Rust's
/// `v as u64` without triggering `clippy::cast_possible_truncation`.
#[inline]
fn f64_trunc_to_u64(v: f64) -> u64 {
    if v.is_nan() || v <= 0.0 {
        return 0;
    }
    if v.is_infinite() {
        return u64::MAX;
    }
    let bits = v.to_bits();
    let exp_biased = (bits >> 52) & 0x7ff;
    if exp_biased < 1023 {
        return 0;
    }
    let exp = exp_biased.saturating_sub(1023);
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    if exp >= 52 {
        mantissa << exp.saturating_sub(52)
    } else {
        mantissa >> 52u64.saturating_sub(exp)
    }
}

/// The wait after a 429 on the session check: `Retry-After` clamped to
/// 1 s-15 min and stretched by up to 50%, else 30 s doubling to 15 min, each
/// scaled by `jitter` (clamped to 0.5-1.0).
pub fn team_scope_rate_limit_delay(
    retry_after: Option<Duration>,
    streak: u32,
    jitter: f64,
) -> Duration {
    let ceiling = Duration::from_secs(15 * 60);
    let spread = jitter.clamp(0.5, 1.0);
    if let Some(retry_after) = retry_after {
        let base = retry_after.clamp(Duration::from_secs(1), ceiling);
        return base.mul_f64(0.5 + spread).min(ceiling);
    }
    let exponent = streak.saturating_sub(1).min(5);
    let seconds = (30.0 * f64::from(1u32 << exponent)).min(900.0) * spread;
    // Swift truncates to whole milliseconds.
    Duration::from_millis(f64_trunc_to_u64(seconds * 1000.0))
}

#[cfg(test)]
mod perf_unit_tests {
    use super::*;

    #[test]
    fn f64_trunc_to_u64_matches_saturating_cast_across_extremes() {
        let cases: &[(f64, u64)] = &[
            (f64::NAN, 0),
            (f64::NEG_INFINITY, 0),
            (-1e20, 0),
            (-1.0, 0),
            (-0.0, 0),
            (0.0, 0),
            (0.9999, 0),
            (1.0, 1),
            (1.999, 1),
            (42.5, 42),
            (15_000.9, 15_000),
            (900_000.0, 900_000),
            (4_503_599_627_370_496.0, 1u64 << 52),
            (9_007_199_254_740_992.0, 1u64 << 53),
            (9_223_372_036_854_775_808.0, 1u64 << 63),
            (18_446_744_073_709_551_616.0, u64::MAX),
            (f64::MAX, u64::MAX),
            (f64::INFINITY, u64::MAX),
        ];
        for &(v, expected) in cases {
            assert_eq!(f64_trunc_to_u64(v), expected, "mismatch for {v:?}");
        }
    }

    #[test]
    fn phase_damper_bitmask_supersede_and_expiry_multi_phase() {
        let mut d = PhaseDamper::new(Duration::from_secs(30));
        let p1 = AuthPhase::VerifyCode;
        let p2 = AuthPhase::ListTeams;
        let p3 = AuthPhase::ValidateSession;

        // Begin p1(1), p2(1), p3(1); concurrent begin on p1 is refused
        assert!(d.begin(p1, 1, 0));
        assert!(!d.begin(p1, 2, 0));
        assert!(d.begin(p2, 1, 0));
        assert!(d.begin(p3, 1, 0));

        // Time out p1 and p2; p3 remains live (not timed out)
        d.mark_timed_out(p1, 1, 10);
        d.mark_timed_out(p2, 1, 20);
        // Unknown id does not mark timed out
        d.mark_timed_out(p3, 999, 25);
        assert!(!d.can_begin(p1, 15));
        assert!(!d.can_begin(p2, 25));
        assert!(!d.can_begin(p3, 25));

        // supersede_timed_out reclaims p1 and p2 via bitmask, but keeps live p3 blocked
        d.supersede_timed_out();
        assert!(d.can_begin(p1, 30));
        assert!(d.can_begin(p2, 30));
        assert!(!d.can_begin(p3, 30));
        // Second call is a fast no-op
        d.supersede_timed_out();
        assert!(!d.can_begin(p3, 30));

        // Expiry clears timed-out slot once now >= expires_at
        assert!(d.begin(p1, 2, 100));
        d.mark_timed_out(p1, 2, 100);
        assert!(!d.can_begin(p1, 100 + 29_999_999_999));
        assert!(d.can_begin(p1, 100 + 30_000_000_000));

        // End releases live p3
        d.end(p3, 1);
        assert!(d.can_begin(p3, 200));
    }
}
