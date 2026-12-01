//! How the serve loop carries a machine's lifecycle call through a failing
//! provider: one rule for Resume, Pause, Delete, Rename and Resize, so every
//! client (the Mac app, the CLI, an agent) sends the call once and gets one
//! bounded answer, with no retry loop of its own.
//!
//! It began as the resume rule (design remote-cloud-durability row F11, fault
//! `pause-vm` + `http 503`); the Mac app then asked a pause or a start again
//! itself on `mutation.indeterminate` (three tries, no wait), and asked a
//! rename, a resize or a delete once. Now each of the five ends one of two
//! ways:
//!
//! - **Transient** (a 503 `cloud.provider.unavailable`, `cloud.machine.busy`,
//!   a 502 `owner.unreachable`, a lost relay answer, `mutation.indeterminate`):
//!   the loop parks the op and runs it again after [`delay`] (0.5 s, doubling,
//!   at most [`MAX_DELAY`]), with the same request and so the same idempotency
//!   key, until it succeeds or the waits would pass [`BOUND`]. The backend
//!   keeps no record of a retryable refusal (cmux-platform ownership engine:
//!   "a retryable reject is not decided"), so each try is evaluated again,
//!   and a call whose outcome is unknown is joined by its key, never run
//!   twice. Past the bound the answer is [`stopped`]: the step, the tries and
//!   the last refusal.
//! - **Final** (a 404 `cloud.machine.not_found`, a plan or quota refusal, a
//!   forbidden machine, a state that does not allow the call): never retried.
//!   The backend records a final refusal under its key, so a same-key retry
//!   could only replay it, and a new key would get the same answer. The
//!   answer is [`refused`]: it names the step; a resume also says why a retry
//!   would not help and, for a 404 whose id is a machine's name, which machine
//!   it names.
//!
//! The policy is pure (no clock, no I/O); `link/park.rs` keeps the timers.

use crate::api::{CloudError, codes};
use crate::ops::Projection;
use std::time::Duration;

/// A machine lifecycle call the loop carries through transient failures.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Verb {
    /// `cloud.machine.start` (Resume, Reconnect on a paused machine, and the
    /// start inside a connect).
    Start,
    Pause,
    Delete,
    Rename,
    Resize,
}

impl Verb {
    /// Every verb, in the order the README lists them.
    pub(crate) const ALL: [Self; 5] =
        [Self::Start, Self::Pause, Self::Delete, Self::Rename, Self::Resize];

    /// The verb of canonical op `name`; `None` for any other op.
    pub(crate) fn of(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|verb| verb.op() == name)
    }

    /// The canonical op.
    pub(crate) fn op(self) -> &'static str {
        match self {
            Self::Start => "cloud.machine.start",
            Self::Pause => "cloud.machine.pause",
            Self::Delete => "cloud.machine.delete",
            Self::Rename => "cloud.machine.rename",
            Self::Resize => "cloud.machine.resize",
        }
    }

    /// The step a call failed at, as its answers name it (`error.step`).
    pub(crate) fn step(self) -> &'static str {
        match self {
            Self::Start => "start",
            Self::Pause => "pause",
            Self::Delete => "delete",
            Self::Rename => "rename",
            Self::Resize => "resize",
        }
    }

    /// The call as a sentence starts with it ("Resuming vm_x …").
    fn doing(self) -> &'static str {
        match self {
            Self::Start => "Resuming",
            Self::Pause => "Pausing",
            Self::Delete => "Deleting",
            Self::Rename => "Renaming",
            Self::Resize => "Resizing",
        }
    }

    /// What asks again after the bound.
    fn again(self) -> &'static str {
        match self {
            Self::Start => "Resume or Reconnect asks again",
            Self::Pause => "Pause asks again",
            Self::Delete => "Delete asks again",
            Self::Rename => "Rename asks again",
            Self::Resize => "Resize asks again",
        }
    }
}

/// The first wait before a retry.
pub(crate) const FIRST_DELAY: Duration = Duration::from_millis(500);

/// The longest wait between two tries.
pub(crate) const MAX_DELAY: Duration = Duration::from_secs(8);

/// The sum of waits a call spends on transient refusals before it answers
/// [`stopped`]: inside the app's 40 s result deadline of a machine action and
/// its 120 s bound on a connect, so the answer reaches the caller.
pub(crate) const BOUND: Duration = Duration::from_secs(30);

/// Refusals that say "not now" but must not be retried on a timer: a person
/// has to act (`approval_pending`), the machine never bound
/// (`not_bound`: delete it), or the sign-in ended.
const NEVER_ON_A_TIMER: &[&str] =
    &[codes::APPROVAL_PENDING, codes::NOT_BOUND, codes::AUTH_REQUIRED, codes::INVALID_ARGS];

/// A call's tries so far.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Tries {
    /// Tries that failed transiently (the first try is 1).
    pub failed: u32,
    /// The waits already spent between them.
    pub waited: Duration,
}

/// Whether `error`, the answer of a lifecycle call, may succeed when asked again.
pub(crate) fn transient(error: &CloudError) -> bool {
    error.retryable && !NEVER_ON_A_TIMER.contains(&error.code)
}

/// The wait before retry `failed` (from 1): 0.5 s, 1 s, 2 s, 4 s, then
/// [`MAX_DELAY`].
pub(crate) fn delay(failed: u32) -> Duration {
    let doublings = failed.saturating_sub(1).min(16);
    FIRST_DELAY.saturating_mul(1 << doublings).min(MAX_DELAY)
}

/// The tries after one more transient failure, with the wait before the
/// next try; `None` when that wait would pass [`BOUND`].
pub(crate) fn next(tries: Tries) -> Option<(Tries, Duration)> {
    let failed = tries.failed + 1;
    let wait = delay(failed);
    let waited = tries.waited + wait;
    (waited <= BOUND).then_some((Tries { failed, waited }, wait))
}

/// A call whose refusal is final: the step and the refusal. A resume also
/// says that the loop did not retry it, and a 404 for an id that is a
/// machine's name says which machine has that name. The other verbs keep the
/// refusal's own sentence (it already says what the machine's state allows).
pub(crate) fn refused(
    verb: Verb,
    machine: &str,
    error: CloudError,
    projection: &Projection,
) -> CloudError {
    let step = Some(verb.step());
    if verb != Verb::Start {
        return CloudError { step, ..error };
    }
    let mut why = format!(
        "Resuming {machine} failed at its start step: {}. Not retried: the same request gets the same answer",
        error.message
    );
    if error.code == codes::NOT_FOUND
        && let Some(named) = projection
            .machines()
            .find(|m| m.id() != machine && m.record.name.as_deref() == Some(machine))
    {
        why.push_str(&format!(
            "; `{machine}` is the name of machine {}: resume it by that id",
            named.id()
        ));
    }
    CloudError { message: why, step, ..error }
}

/// A call that kept failing transiently until its waits reached [`BOUND`]:
/// the step, the tries and the last refusal. Still retryable: the same
/// action asks again.
pub(crate) fn stopped(verb: Verb, machine: &str, error: CloudError, tries: Tries) -> CloudError {
    let message = format!(
        "{} {machine} stopped at its {} step after {} tries in {} s: {}. {}",
        verb.doing(),
        verb.step(),
        tries.failed + 1,
        tries.waited.as_secs(),
        error.message,
        verb.again()
    );
    CloudError { message, step: Some(verb.step()), retryable: true, ..error }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_waits_double_up_to_their_cap_and_stay_inside_the_bound() {
        let delays: Vec<_> = (1..=7).map(delay).collect();
        assert_eq!(
            delays,
            [500, 1000, 2000, 4000, 8000, 8000, 8000].map(Duration::from_millis).to_vec()
        );
        let mut tries = Tries::default();
        let mut waits = Vec::new();
        while let Some((next_tries, wait)) = next(tries) {
            waits.push(wait);
            tries = next_tries;
        }
        assert!(tries.waited <= BOUND, "{tries:?}");
        assert_eq!(waits.len(), 6, "six retries fit in 30 s: {waits:?}");
        assert_eq!(tries.waited, Duration::from_millis(23_500));
    }

    #[test]
    fn only_a_retryable_refusal_that_needs_no_person_is_transient() {
        let busy =
            CloudError { retryable: true, ..CloudError::new(codes::PROVIDER_UNAVAILABLE, "x") };
        assert!(transient(&busy));
        assert!(!transient(&CloudError::new(codes::NOT_FOUND, "gone")));
        let approval =
            CloudError { retryable: true, ..CloudError::new(codes::APPROVAL_PENDING, "x") };
        assert!(!transient(&approval));
        let unbound = CloudError { retryable: true, ..CloudError::new(codes::NOT_BOUND, "x") };
        assert!(!transient(&unbound));
    }

    #[test]
    fn every_verb_names_its_op_and_step_and_only_those_five_are_carried() {
        for verb in Verb::ALL {
            assert_eq!(Verb::of(verb.op()), Some(verb));
            assert_eq!(verb.op(), format!("cloud.machine.{}", verb.step()));
        }
        for other in ["cloud.machine.create", "cloud.machine.keep", "cloud.machine.connect"] {
            assert_eq!(Verb::of(other), None, "{other}");
        }
    }

    #[test]
    fn a_stopped_call_names_its_verb_and_stays_retryable() {
        let last =
            CloudError { retryable: true, ..CloudError::new(codes::INDETERMINATE, "unknown") };
        let tries = Tries { failed: 6, waited: Duration::from_millis(23_500) };
        let stopped = stopped(Verb::Pause, "vm_a", last, tries);
        assert_eq!(stopped.step, Some("pause"));
        assert!(stopped.retryable);
        assert_eq!(
            stopped.message,
            "Pausing vm_a stopped at its pause step after 7 tries in 23 s: unknown. Pause asks again"
        );
    }

    #[test]
    fn a_final_refusal_of_another_verb_keeps_its_own_sentence_and_names_the_step() {
        let refusal = CloudError::new(codes::NOT_RUNNING, "only a running machine can be paused");
        let refused = refused(Verb::Pause, "vm_a", refusal, &Projection::default());
        assert_eq!(refused.step, Some("pause"));
        assert_eq!(refused.message, "only a running machine can be paused");
        assert!(!refused.retryable);
    }
}
