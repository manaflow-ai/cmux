//! The chat outbox's windows and retry waits ([`super::PromptOutbox`]).

use std::time::Duration;

/// The quiet window of a prompt: how long it may go with no progress at all (nothing heard from
/// the Mac, no write taken, no upload chunk) before it comes back to the composer. Each progress
/// starts it over, so it bounds a stall, never a send that is moving (Leo, 2026-11-24: "10s
/// timeout for messages being sendsble is a shame. if it's making good progress, it shiukd be
/// allowed to keep going?"). 30 s as on the Mac, where the same window was 10 s.
pub const DEFAULT_HOLD: Duration = Duration::from_secs(30);

/// The first wait before a prompt goes again after the Mac said "not now" (busy, starting,
/// restarting, ...), doubling to [`REFUSAL_RETRY_CAP`]; the Mac's own `_cmux/prompt_resend`
/// outbox uses the same 1 s to 30 s.
pub const REFUSAL_RETRY_FIRST: Duration = Duration::from_secs(1);

/// The longest wait between retries after a "not now".
pub const REFUSAL_RETRY_CAP: Duration = Duration::from_secs(30);

/// How long a prompt is retried through "not now" answers before the last one is taken as final:
/// a Mac that is still busy after this is not coming back soon, and its own words go to the
/// person.
pub const REFUSAL_PATIENCE: Duration = Duration::from_secs(300);

/// The first retry's wait after a failed write or a lost answer (the chat's old
/// single 500 ms re-flush). Each further failure doubles it.
pub const RETRY_FIRST: Duration = Duration::from_millis(500);

/// The longest wait between retries.
pub const RETRY_CAP: Duration = Duration::from_secs(8);

/// How long a prompt goes unwritten before it looks
/// [`PromptLook::Retrying`](super::PromptLook::Retrying): below it a blip is
/// invisible (Leo: "they dont need to know that it's updating before they KNOW it's updating").
pub const RETRYING_AFTER: Duration = Duration::from_secs(2);

/// Prompts that gave up whose [`PromptLook::Failed`](super::PromptLook::Failed) is remembered
/// (oldest forgotten first).
pub const FAILED_MEMORY: usize = 64;

/// The wait before retry number `attempt` (1 = the first retry), jittered by `unit` in `[0, 1]`:
/// uniform in `[d/2, d]` where `d = RETRY_FIRST * 2^(attempt-1)`, capped at [`RETRY_CAP`]. The
/// jitter keeps many chats that lost one link from writing to the next one in lockstep.
pub fn retry_delay(attempt: u32, unit: f64) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    let full = RETRY_FIRST.saturating_mul(1u32 << doublings).min(RETRY_CAP);
    let unit = if unit.is_finite() { unit.clamp(0.0, 1.0) } else { 0.0 };
    full / 2 + (full / 2).mul_f64(unit)
}

/// The wait before retry number `attempt` (1 = the first) after a "not now": 1 s, 2 s, 4 s ... up
/// to 30 s. Not jittered: the person is told this wait
/// ([`PromptOutbox::retry_in`](super::PromptOutbox::retry_in)).
pub fn refusal_delay(attempt: u32) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    REFUSAL_RETRY_FIRST.saturating_mul(1u32 << doublings).min(REFUSAL_RETRY_CAP)
}

/// Whether an error answer to a prompt only says "not now" (a just-restarted acpmux, a busy or
/// draining one, the host's own wait, a timeout) and never "no": it is retried, not given back.
/// Anything the daemon itself marks `origin: native` is the host or transport talking, not
/// acpmux refusing the prompt. The markers match those of the Mac's prompt outbox
/// (`AgentPanePromptRelay.transient`).
pub fn is_transient_refusal(
    origin: Option<&str>,
    code: Option<&str>,
    reason: Option<&str>,
) -> bool {
    const MARKERS: [&str; 13] = [
        "busy",
        "unproven",
        "starting",
        "not_ready",
        "notready",
        "restarting",
        "unavailable",
        "loading",
        "timed_out",
        "timeout",
        "not_connected",
        "draining",
        "retry",
    ];
    if origin == Some("native") {
        return true;
    }
    [reason, code].into_iter().flatten().any(|word| {
        let word = word.to_lowercase();
        MARKERS.iter().any(|marker| word.contains(marker))
    })
}
