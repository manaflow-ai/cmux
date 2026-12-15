//! Contract: connecting a provider with a device code (Settings > Models: GitHub Copilot,
//! SuperGrok, Kimi Code). After the code shows, acpmux polls the provider's token endpoint; each
//! endpoint answer (a token, a 401 refusal, a timeout, garbage, no network, a slow token) is played
//! through the real poll machine (`acpmux_flows::device_poll`) on a virtual clock, and the test
//! asserts how the connect ends: connected, or the failure code Settings words (`network` is the
//! one that reads "Couldn't reach"). Every poll ends by the code's expiry, with a bounded number
//! of requests.

use std::time::Duration;

use acpmux_flows::device_poll::{Poll, Reply, Step, TokenAnswer, Wait};
use acpmux_flows::harness::{Canned, FakeTransport, VirtualClock, every_case};

/// A typical device code: 15 minutes, a 5 s interval (GitHub's).
const EXPIRES: Duration = Duration::from_secs(900);
const INTERVAL: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Outcome {
    Connected,
    Failed(&'static str),
}

fn token() -> TokenAnswer {
    TokenAnswer { error: None, interval: None }
}

fn says(error: &str) -> TokenAnswer {
    TokenAnswer { error: Some(error.to_owned()), interval: None }
}

fn pending() -> Canned<TokenAnswer> {
    Canned::Ok(says("authorization_pending"))
}

/// The endpoint's answer as the poll reads it (`subscriptions/oauth.rs`).
fn reply(canned: Canned<TokenAnswer>) -> Reply {
    match canned {
        Canned::Ok(answer) => Reply::Answered { status: 200, body: Some(answer) },
        Canned::Unauthenticated(error) => Reply::Answered {
            status: 401,
            body: Some(TokenAnswer { error: Some(error), interval: None }),
        },
        Canned::Status(status, _) => Reply::Answered { status, body: None },
        // A timed-out request and a refused connection both read as "try again later".
        Canned::Timeout | Canned::Offline => Reply::Unanswered { retryable: true },
        Canned::Malformed(_) => Reply::Answered { status: 200, body: None },
        Canned::Slow(..) => unreachable!("settled by the transport"),
    }
}

struct Run {
    outcome: Outcome,
    clock: VirtualClock,
    requests: usize,
    times: Vec<Duration>,
}

fn connect(copilot: bool, transport: &mut FakeTransport<TokenAnswer>) -> Run {
    let mut clock = VirtualClock::new();
    let mut poll = Poll::new(INTERVAL, copilot);
    let outcome = loop {
        assert!(transport.requests() < 10_000, "the poll never ends");
        let until_deadline = EXPIRES.saturating_sub(clock.now());
        let seconds_left = until_deadline.as_secs();
        match poll.next_wait(until_deadline, seconds_left) {
            Wait::ThenExpire(wait) => {
                clock.advance(wait);
                break Outcome::Failed("expired_token");
            }
            Wait::ThenSend(wait) => clock.advance(wait),
        }
        if clock.now() >= EXPIRES {
            break Outcome::Failed("expired_token");
        }
        match poll.on_reply(&reply(transport.request(&mut clock))) {
            Step::Continue => {}
            Step::Done => break Outcome::Connected,
            Step::Fail(code) => break Outcome::Failed(code),
        }
    };
    Run {
        outcome,
        clock,
        requests: transport.requests(),
        times: transport.request_times().to_vec(),
    }
}

#[test]
fn approved_after_two_pending_answers_connects() {
    let run = connect(true, &mut FakeTransport::new([pending(), pending(), Canned::Ok(token())]));
    assert_eq!(run.outcome, Outcome::Connected);
    assert_eq!(run.times, [5, 10, 15].map(Duration::from_secs));
}

#[test]
fn a_401_refusal_stops_at_once_and_never_reads_as_couldnt_reach() {
    let run =
        connect(true, &mut FakeTransport::new([Canned::Unauthenticated("access_denied".into())]));
    assert_eq!(run.outcome, Outcome::Failed("access_denied"));
    assert_eq!(run.requests, 1);
    let run = connect(
        true,
        &mut FakeTransport::new([Canned::Unauthenticated("bad_verification_code".into())]),
    );
    assert_eq!(run.outcome, Outcome::Failed("provider_error"));
    assert_ne!(run.outcome, Outcome::Failed("network"));
}

#[test]
fn timeouts_back_off_and_a_later_token_connects() {
    let run = connect(
        true,
        &mut FakeTransport::new([Canned::Timeout, Canned::Timeout, Canned::Ok(token())]),
    );
    assert_eq!(run.outcome, Outcome::Connected);
    // 5 s, then twice the wait after each timeout: 10 s, 20 s.
    assert_eq!(run.times, [5, 15, 35].map(Duration::from_secs));
}

#[test]
fn a_malformed_body_is_retried_once_then_stands_as_bad_reply() {
    let garbage = || Canned::Malformed("<html>".to_owned());
    let run = connect(true, &mut FakeTransport::new([garbage(), Canned::Ok(token())]));
    assert_eq!(run.outcome, Outcome::Connected);
    let run = connect(true, &mut FakeTransport::new([garbage(), garbage()]));
    assert_eq!(run.outcome, Outcome::Failed("bad_reply"));
    assert_eq!(run.requests, 2);
}

#[test]
fn offline_keeps_trying_with_a_growing_wait_and_ends_when_the_code_expires() {
    let run = connect(true, &mut FakeTransport::new([Canned::Offline]));
    assert_eq!(run.outcome, Outcome::Failed("expired_token"));
    assert_eq!(run.clock.now(), EXPIRES, "it ends exactly when the code lapses");
    // 5, 10, 20, 40, 80, 160, 320 s waits: 7 requests in 15 minutes, never a busy loop.
    assert_eq!(run.requests, 7, "{:?}", run.times);
}

#[test]
fn a_slow_token_connects() {
    let run = connect(
        false,
        &mut FakeTransport::new([Canned::slow(Duration::from_secs(19), Canned::Ok(token()))]),
    );
    assert_eq!(run.outcome, Outcome::Connected);
    assert_eq!(run.clock.now(), Duration::from_secs(24));
}

#[test]
fn server_errors_double_the_wait_and_429_and_slow_down_add_five_seconds() {
    let status = |code| Canned::Status(code, String::new());
    let run =
        connect(true, &mut FakeTransport::new([status(503), status(429), Canned::Ok(token())]));
    assert_eq!(run.times, [5, 15, 30].map(Duration::from_secs));
    let slow = Canned::Ok(TokenAnswer { error: Some("slow_down".into()), interval: Some(30) });
    let run = connect(
        true,
        &mut FakeTransport::new([Canned::Ok(says("slow_down")), slow, Canned::Ok(token())]),
    );
    // 5 s, then 10 s (5 + 5), then the 30 s the provider asks.
    assert_eq!(run.times, [5, 15, 45].map(Duration::from_secs));
}

#[test]
fn an_enterprise_server_is_its_own_failure_only_for_copilot() {
    let enterprise = || Canned::Ok(says("github_enterprise_server"));
    assert_eq!(
        connect(true, &mut FakeTransport::new([enterprise()])).outcome,
        Outcome::Failed("enterprise_server")
    );
    assert_eq!(
        connect(false, &mut FakeTransport::new([enterprise()])).outcome,
        Outcome::Failed("provider_error")
    );
}

#[test]
fn a_non_2xx_without_an_error_is_a_provider_error_and_an_expired_code_says_so() {
    let run = connect(true, &mut FakeTransport::new([Canned::Status(404, "{}".into())])).outcome;
    // A 404's body is not the token reply: retried once as a malformed answer, then bad_reply.
    assert_eq!(run, Outcome::Failed("bad_reply"));
    let run = connect(true, &mut FakeTransport::new([Canned::Ok(says("expired_token"))]));
    assert_eq!(run.outcome, Outcome::Failed("expired_token"));
}

#[test]
fn the_code_lapses_by_this_machines_clock_even_when_the_provider_says_more_time_is_left() {
    let poll = Poll::new(INTERVAL, true);
    // A wait that reaches the deadline expires there instead of sending once more.
    assert_eq!(poll.next_wait(INTERVAL, 600), Wait::ThenExpire(INTERVAL));
    assert_eq!(poll.next_wait(INTERVAL * 2, 600), Wait::ThenSend(INTERVAL));
    // The provider's own expiry shortens the wait.
    assert_eq!(poll.next_wait(EXPIRES, 3), Wait::ThenSend(Duration::from_secs(3)));
}

#[test]
fn every_answer_ends_by_the_codes_expiry() {
    for (case, answer) in every_case(token(), "access_denied") {
        let run = connect(true, &mut FakeTransport::new([answer]));
        assert!(run.clock.now() <= EXPIRES, "{case}: {:?}", run.clock.now());
        assert!(run.requests <= 200, "{case}: {} requests", run.requests);
        let expected = match case {
            "ok" | "slow then ok" => Outcome::Connected,
            "unauthenticated" => Outcome::Failed("access_denied"),
            "malformed" => Outcome::Failed("bad_reply"),
            _ => Outcome::Failed("expired_token"),
        };
        assert_eq!(run.outcome, expected, "{case}");
    }
}
