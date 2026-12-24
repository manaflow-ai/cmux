//! Contract: the model picker's load of one harness. Each probe answer (models, a sign-in refusal,
//! a timeout, garbage, no network, a timeout then models) is played through the real retry reducer
//! (`acpmux_flows::probe_retry`) on a virtual clock, and the test asserts what the picker shows:
//! the models, Log In, Checking, or Unavailable. Retries are bounded and Checking always ends.
//!
//! The sign-in rule here is a stand-in with the same shape as acpmux's
//! (`recovery::probe_needs_person`, whose words have their own tests in acpmux); this file is the
//! contract of what the picker shows once a failure is or is not one.

use std::time::Duration;

use acpmux_flows::harness::{Canned, FakeTransport, VirtualClock, every_case};
use acpmux_flows::probe_retry::{
    AfterFailure, PROBE_RETRY_DELAYS, ProbeKind, ProbeOrigin, ProbeState,
};

/// acpmux's probe bound (`hub/model_probe.rs`: a probe that lists nothing in 60 s failed).
const PROBE_TIMEOUT: Duration = Duration::from_secs(60);
const HARNESS: &str = "cursor";
const SIGNED_OUT: &str = "Authentication required (code -32000)";

/// Stand-in for `recovery::probe_needs_person`.
fn needs_person(words: &str) -> bool {
    let lower = words.to_ascii_lowercase();
    !lower.contains("econnrefused") && lower.contains("authentication required")
}

/// What the picker's tab for the harness shows.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Shown {
    Models(Vec<String>),
    /// "Checking…": a retry is pending or a probe runs after a failure.
    Checking,
    /// The Log In row: a failure only the person's sign-in clears.
    LogIn,
    /// Unavailable, with the reason (the picker's "Couldn't reach" / refresh row).
    Unavailable(String),
    /// "No models yet": nothing failed, nothing listed.
    NoModelsYet,
}

/// The picker's reading of the daemon's view (`probeChecking`, `probeError`, `probeSignIn`).
fn shown(state: &ProbeState, models: &[String]) -> Shown {
    let (reason, _settled, checking) = state.view(HARNESS);
    if checking {
        // The daemon publishes no reason while a retry is pending: Unavailable never shows then.
        assert!(reason.is_none(), "a reason is published while Checking: {reason:?}");
        return Shown::Checking;
    }
    match reason {
        Some(reason) if needs_person(&reason) => Shown::LogIn,
        Some(reason) => Shown::Unavailable(reason),
        None if models.is_empty() => Shown::NoModelsYet,
        None => Shown::Models(models.to_vec()),
    }
}

/// One picker load: a fresh probe, then every retry the reducer schedules, each answered by the
/// transport. Returns what the picker showed after each step and what it shows at the end.
struct Load {
    trail: Vec<(Duration, Shown)>,
    end: Shown,
    clock: VirtualClock,
    requests: usize,
}

fn load(transport: &mut FakeTransport<Vec<&'static str>>) -> Load {
    load_into(&mut ProbeState::new(needs_person), &mut Vec::new(), transport)
}

fn load_into(
    state: &mut ProbeState,
    models: &mut Vec<String>,
    transport: &mut FakeTransport<Vec<&'static str>>,
) -> Load {
    let mut clock = VirtualClock::new();
    let mut trail = Vec::new();
    let mut origin = ProbeOrigin::Fresh;
    for _ in 0..16 {
        let (_, generation) = state.started_with_generation(HARNESS, ProbeKind::Acp, origin);
        trail.push((clock.now(), shown(state, models)));
        let reason = match transport.request(&mut clock) {
            Canned::Ok(listed) => {
                state.answered_for_generation(HARNESS, ProbeKind::Acp, generation);
                *models = listed.into_iter().map(str::to_owned).collect();
                None
            }
            Canned::Unauthenticated(words) => Some(words),
            Canned::Status(code, body) => Some(format!("HTTP {code}: {body}")),
            Canned::Timeout => {
                clock.advance(PROBE_TIMEOUT);
                Some("the model probe timed out after 60 s".to_owned())
            }
            Canned::Malformed(body) => Some(format!("session/new answered no model list: {body}")),
            Canned::Offline => Some("connect ECONNREFUSED 127.0.0.1:443".to_owned()),
            Canned::Slow(..) => unreachable!("settled by the transport"),
        };
        let after = reason.map(|reason| {
            state.failed_for_generation(HARNESS, ProbeKind::Acp, generation, &reason)
        });
        state.ended(HARNESS, ProbeKind::Acp);
        trail.push((clock.now(), shown(state, models)));
        let Some(Some(AfterFailure::Retry { n, token, .. })) = after else { break };
        clock.advance(PROBE_RETRY_DELAYS[n]);
        if !state.fire(HARNESS, ProbeKind::Acp, token) {
            break;
        }
        origin = ProbeOrigin::Retry(token);
    }
    let end = shown(state, models);
    Load { trail, end, clock, requests: transport.requests() }
}

fn listed() -> Vec<&'static str> {
    vec!["claude-opus-5-5", "gpt-6"]
}

fn models() -> Shown {
    Shown::Models(listed().into_iter().map(str::to_owned).collect())
}

#[test]
fn models_listed_at_once() {
    let run = load(&mut FakeTransport::new([Canned::Ok(listed())]));
    assert_eq!(run.end, models());
    assert_eq!(run.requests, 1);
    assert_eq!(run.clock.now(), Duration::ZERO);
}

#[test]
fn a_signed_out_harness_shows_log_in_at_once_and_is_not_retried() {
    let run = load(&mut FakeTransport::new([Canned::Unauthenticated(SIGNED_OUT.to_owned())]));
    assert_eq!(run.end, Shown::LogIn, "never 'No models yet', never Checking: {:?}", run.trail);
    assert_eq!(run.requests, 1, "a sign-in refusal answers every try the same way");
    assert!(!run.trail.iter().skip(1).any(|(_, s)| *s == Shown::Checking), "{:?}", run.trail);
}

#[test]
fn a_harness_that_lists_nothing_says_no_models_yet() {
    let run = load(&mut FakeTransport::new([Canned::Ok(vec![])]));
    assert_eq!(run.end, Shown::NoModelsYet);
}

#[test]
fn a_timeout_is_retried_twice_then_stands_and_checking_ends() {
    let run = load(&mut FakeTransport::new([Canned::Timeout]));
    assert_eq!(run.requests, 1 + PROBE_RETRY_DELAYS.len(), "bounded: {:?}", run.trail);
    assert!(
        matches!(run.end, Shown::Unavailable(ref r) if r.contains("timed out")),
        "{:?}",
        run.end
    );
    // 60 s per try plus the 10 s and 30 s waits: Checking ends by then, never later.
    assert_eq!(run.clock.now(), PROBE_TIMEOUT * 3 + PROBE_RETRY_DELAYS.iter().sum::<Duration>());
    let shown_while_retrying: Vec<_> = run.trail[1..run.trail.len() - 1].iter().collect();
    assert!(
        shown_while_retrying.iter().all(|(_, s)| *s == Shown::Checking),
        "Unavailable while a retry is pending: {:?}",
        run.trail
    );
}

#[test]
fn malformed_and_offline_stand_as_unavailable_after_the_retries() {
    for reply in [Canned::Malformed("{\"models\":".to_owned()), Canned::Offline] {
        let run = load(&mut FakeTransport::new([reply.clone()]));
        assert_eq!(run.requests, 3, "{reply:?}");
        assert!(matches!(run.end, Shown::Unavailable(_)), "{reply:?}: {:?}", run.end);
        assert_ne!(run.end, Shown::LogIn, "no network is no sign-in: {reply:?}");
    }
}

#[test]
fn a_timeout_then_models_shows_the_models() {
    let run = load(&mut FakeTransport::new([Canned::Timeout, Canned::Ok(listed())]));
    assert_eq!(run.end, models());
    assert_eq!(run.requests, 2);
    assert_eq!(run.clock.now(), PROBE_TIMEOUT + PROBE_RETRY_DELAYS[0]);
}

#[test]
fn a_slow_answer_inside_the_bound_is_models() {
    let run = load(&mut FakeTransport::new([Canned::slow(
        Duration::from_secs(45),
        Canned::Ok(listed()),
    )]));
    assert_eq!(run.end, models());
    assert_eq!(run.requests, 1);
}

#[test]
fn signing_in_in_a_terminal_turns_log_in_into_models_on_the_next_load() {
    let mut state = ProbeState::new(needs_person);
    let mut kept = Vec::new();
    let first = load_into(
        &mut state,
        &mut kept,
        &mut FakeTransport::new([Canned::Unauthenticated(SIGNED_OUT.to_owned())]),
    );
    assert_eq!(first.end, Shown::LogIn);
    let again = load_into(&mut state, &mut kept, &mut FakeTransport::new([Canned::Ok(listed())]));
    assert_eq!(again.end, models());
}

#[test]
fn every_answer_ends_in_a_settled_state_within_its_bound() {
    for (case, reply) in every_case(listed(), SIGNED_OUT) {
        let run = load(&mut FakeTransport::new([reply]));
        assert_ne!(run.end, Shown::Checking, "{case}: Checking never ends: {:?}", run.trail);
        assert!(run.requests <= 1 + PROBE_RETRY_DELAYS.len(), "{case}: {} tries", run.requests);
        assert!(run.clock.now() <= Duration::from_secs(300), "{case}: {:?}", run.clock.now());
        let expected = match case {
            "ok" | "slow then ok" => models(),
            "unauthenticated" => Shown::LogIn,
            _ => run.end.clone(),
        };
        assert_eq!(run.end, expected, "{case}");
    }
}
