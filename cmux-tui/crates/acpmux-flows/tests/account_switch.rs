//! Contract: switching the account a harness runs on (the account menu, Settings > Accounts).
//! acpmux marks the account `switching`, writes the new binding and marks the outcome; each answer
//! of that write (done, refused for the sign-in, no answer, garbage, unreachable, slow then done)
//! is played through the real account machine (`acpmux_flows::account`) on a virtual clock, and
//! the test asserts what every surface shows. A switch always ends: done, an error with its
//! reason, or, if nothing ever answers, what the files say after `SWITCH_MS`.

use std::time::Duration;

use acpmux_flows::account::{self, ERROR_MS, Event, Mark, Problem, SWITCH_MS, State};
use acpmux_flows::harness::{Canned, FakeTransport, VirtualClock, every_case};

/// The account's mark after `event` at `at_ms` (acpmux's `Registry::record`, minus the registry).
fn record(from: &Mark, event: Event, at_ms: u64, files: bool) -> Result<Mark, &'static str> {
    let state = account::next(from.state, &event, files).map_err(|refused| refused.reason)?;
    let problem = match &event {
        Event::SwitchFailed { reason, message } | Event::AuthRejected { reason, message } => {
            Some(Problem { reason: reason.clone(), message: message.clone(), at_ms })
        }
        _ => None,
    };
    Ok(Mark { state, family: "claude".into(), at_ms, sign_in: None, problem })
}

fn signed_in() -> Mark {
    Mark { state: State::SignedIn, family: "claude".into(), at_ms: 0, sign_in: None, problem: None }
}

/// One switch: mark it, ask the transport to write the binding, mark the outcome. Returns the
/// mark and what a surface shows at `look` after the switch began.
fn switch(transport: &mut FakeTransport<()>, look: Duration) -> (Mark, State, Option<String>) {
    let mut clock = VirtualClock::new();
    let mut mark = record(&signed_in(), Event::SwitchStarted, clock.now_ms(), true).unwrap();
    let outcome = match transport.request(&mut clock) {
        Canned::Ok(()) => Some(Event::Switched),
        Canned::Unauthenticated(words) => {
            Some(Event::SwitchFailed { reason: "auth.signed_out".into(), message: words })
        }
        Canned::Malformed(body) | Canned::Status(_, body) => {
            Some(Event::SwitchFailed { reason: "accounts.bad_reply".into(), message: body })
        }
        Canned::Offline => Some(Event::SwitchFailed {
            reason: "accounts.unreachable".into(),
            message: "the agent service did not answer".into(),
        }),
        // The write never answers: nothing marks an outcome.
        Canned::Timeout => None,
        Canned::Slow(..) => unreachable!("settled by the transport"),
    };
    if let Some(event) = outcome {
        mark = record(&mark, event, clock.now_ms(), true).unwrap();
    }
    clock.advance_to(look);
    let view = account::effective(true, Some(&mark), clock.now_ms(), None);
    (mark, view.state, view.problem.map(|p| p.reason))
}

#[test]
fn a_switch_shows_switching_then_signed_in() {
    let started = record(&signed_in(), Event::SwitchStarted, 0, true).unwrap();
    assert_eq!(account::effective(true, Some(&started), 1, None).state, State::Switching);
    let (_, state, _) = switch(&mut FakeTransport::new([Canned::Ok(())]), Duration::ZERO);
    assert_eq!(state, State::SignedIn);
}

#[test]
fn a_refused_switch_shows_its_reason_then_the_files_after_ten_minutes() {
    let refused = || Canned::Unauthenticated("Invalid API key · Please run /login".into());
    let (_, state, reason) = switch(&mut FakeTransport::new([refused()]), Duration::from_secs(1));
    assert_eq!(state, State::Error);
    assert_eq!(reason.as_deref(), Some("auth.signed_out"));
    let (_, state, _) =
        switch(&mut FakeTransport::new([refused()]), Duration::from_millis(ERROR_MS));
    assert_eq!(state, State::SignedIn);
}

#[test]
fn a_switch_nothing_answers_ends_after_switch_ms() {
    let just_before = Duration::from_millis(SWITCH_MS - 1);
    assert_eq!(switch(&mut FakeTransport::new([Canned::Timeout]), just_before).1, State::Switching);
    let at = Duration::from_millis(SWITCH_MS);
    assert_eq!(
        switch(&mut FakeTransport::new([Canned::Timeout]), at).1,
        State::SignedIn,
        "never spins for good"
    );
}

#[test]
fn garbage_and_unreachable_are_errors_with_their_own_reasons() {
    let (_, state, reason) =
        switch(&mut FakeTransport::new([Canned::Malformed("{".into())]), Duration::ZERO);
    assert_eq!((state, reason.as_deref()), (State::Error, Some("accounts.bad_reply")));
    let (_, state, reason) = switch(&mut FakeTransport::new([Canned::Offline]), Duration::ZERO);
    assert_eq!((state, reason.as_deref()), (State::Error, Some("accounts.unreachable")));
}

#[test]
fn a_slow_write_still_ends_signed_in() {
    let slow = Canned::slow(Duration::from_secs(10), Canned::Ok(()));
    let (mark, state, _) = switch(&mut FakeTransport::new([slow]), Duration::ZERO);
    assert_eq!(state, State::SignedIn);
    assert_eq!(mark.at_ms, 10_000);
}

#[test]
fn a_switch_while_a_sign_in_runs_is_refused_and_an_unknown_finish_too() {
    let signing_in = Mark { state: State::SigningIn, ..signed_in() };
    assert_eq!(record(&signing_in, Event::SwitchStarted, 0, true).unwrap_err(), "busy");
    assert_eq!(record(&signed_in(), Event::Switched, 0, true).unwrap_err(), "unknownSwitch");
}

#[test]
fn a_rejected_credential_after_a_switch_reads_expired_until_a_newer_one() {
    let (mark, _, _) = switch(&mut FakeTransport::new([Canned::Ok(())]), Duration::ZERO);
    let rejected = Event::AuthRejected { reason: "auth.expired".into(), message: "401".into() };
    let expired = record(&mark, rejected, 5_000, true).unwrap();
    assert_eq!(account::effective(true, Some(&expired), 6_000, Some(4_000)).state, State::Expired);
    assert_eq!(account::effective(true, Some(&expired), 6_000, Some(5_500)).state, State::SignedIn);
    let worked = record(&expired, Event::AuthWorked, 7_000, true).unwrap();
    assert_eq!(worked.state, State::SignedIn);
}

#[test]
fn every_answer_ends_the_switch_within_switch_ms() {
    for (case, answer) in every_case((), "Please run /login") {
        let (_, state, _) =
            switch(&mut FakeTransport::new([answer]), Duration::from_millis(SWITCH_MS));
        assert_ne!(state, State::Switching, "{case}: still switching after SWITCH_MS");
        let expected = match case {
            "ok" | "slow then ok" | "timeout" => State::SignedIn,
            _ => State::Error,
        };
        assert_eq!(state, expected, "{case}");
    }
}
