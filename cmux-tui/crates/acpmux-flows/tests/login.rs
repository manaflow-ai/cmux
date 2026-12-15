//! Contract: signing in to an agent (a harness's Log In, Add account, the sign-in card). acpmux
//! starts the agent's CLI and waits for its page and code; each CLI answer (a page at once, a
//! refusal, nothing at all, garbage, a CLI that cannot reach its provider, a page that comes late)
//! is played through the real machines (`acpmux_flows::offer_wait` for the start,
//! `acpmux_flows::account` for the card) on a virtual clock, and the test asserts what the person
//! sees: the code, the refusal's reason, or the card ending. A start always answers within its
//! wait, and a card nobody finishes always ends.

use std::time::Duration;

use acpmux_flows::account::{self, ERROR_MS, Event, Mark, SignIn, State, View};
use acpmux_flows::harness::{Canned, FakeTransport, VirtualClock, every_case};
use acpmux_flows::offer_wait::{Next, NoOffer, OfferWait, no_offer};

/// acpmux's `agent_login::URL_WAIT` and `EXPIRY`.
const URL_WAIT: Duration = Duration::from_secs(20);
const EXPIRY: Duration = Duration::from_secs(15 * 60);
/// How often a CLI that prints garbage prints more.
const CHATTER: Duration = Duration::from_secs(1);

/// A page and its device code, as `agent_login/parse.rs` reads it from the CLI.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Page {
    url: &'static str,
    code: &'static str,
}

fn page() -> Page {
    Page { url: "https://auth.openai.com/codex/device", code: "ABCD-1234" }
}

/// The start's answer.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Start {
    Code(Page),
    /// Refused: the device flow's own words (off, declined, lapsed).
    Stopped(String),
    NoLink,
}

/// One start: read the CLI's output as it comes until the machine answers.
fn start(transport: &mut FakeTransport<Page>) -> (Start, Duration) {
    let mut clock = VirtualClock::new();
    let wait = OfferWait::new(URL_WAIT);
    let mut found = None;
    let mut closed = false;
    let mut stop = None;
    // A start that never answers fails here at once, not by hanging the test run.
    for _ in 0..10_000 {
        let left = match wait.next(clock.now(), found.take(), closed) {
            Next::Offer(page) => return (Start::Code(page), clock.now()),
            Next::GiveUp => {
                let answered = clock.now().min(URL_WAIT);
                let start = match no_offer(false, stop) {
                    NoOffer::Stopped(words) => Start::Stopped(words),
                    NoOffer::NoLink | NoOffer::UpdateClaude => Start::NoLink,
                };
                return (start, answered);
            }
            Next::Wait(left) => left,
        };
        let before = clock.now();
        match transport.request(&mut clock) {
            // Output that came after the wait ran out is never read.
            _ if clock.now() - before >= left => clock.advance_to(before + left),
            Canned::Ok(page) => found = Some(page),
            // The device flow says why it stopped and the CLI exits.
            Canned::Unauthenticated(words) => {
                stop = Some(words);
                closed = true;
            }
            // Nothing comes: the wait runs out.
            Canned::Timeout => clock.advance(left),
            // Words that are no page; the CLI keeps running.
            Canned::Malformed(_) | Canned::Status(..) => clock.advance(CHATTER.min(left)),
            // The CLI cannot reach its provider, says so in its own words and exits.
            Canned::Offline => closed = true,
            Canned::Slow(..) => unreachable!("settled by the transport"),
        }
    }
    panic!("the start never answered: {} reads, at {:?}", transport.requests(), clock.now());
}

/// The sign-in card: the account's mark after `event`, shown at `at_ms` over `files`.
fn card(from: Option<&Mark>, event: Event, at_ms: u64, files: bool) -> Mark {
    let state = account::next(from.map_or(State::SignedOut, |m| m.state), &event, files)
        .unwrap_or_else(|refused| panic!("{event:?} refused: {}", refused.reason));
    let sign_in = match &event {
        Event::SignInStarted(sign_in) => Some(sign_in.clone()),
        _ => None,
    };
    let problem = match &event {
        Event::SignInFailed { reason, message } => {
            Some(account::Problem { reason: reason.clone(), message: message.clone(), at_ms })
        }
        _ => None,
    };
    Mark { state, family: "codex".into(), at_ms, sign_in, problem }
}

fn shown(mark: &Mark, files: bool, at_ms: u64) -> View {
    account::effective(files, Some(mark), at_ms, None)
}

fn started(at_ms: u64, page: &Page) -> Event {
    Event::SignInStarted(SignIn {
        login_id: "login-1".into(),
        url: page.url.into(),
        user_code: Some(page.code.into()),
        auto_url: None,
        needs_code: false,
        expires_at_ms: at_ms + EXPIRY.as_millis() as u64,
    })
}

#[test]
fn a_page_with_a_code_shows_the_code_at_once() {
    let (start, at) = start(&mut FakeTransport::new([Canned::Ok(page())]));
    assert_eq!(start, Start::Code(page()));
    assert_eq!(at, Duration::ZERO);
}

#[test]
fn a_refusal_names_its_reason_and_answers_at_once() {
    let off = "Error: device code login is not enabled for this Codex server";
    let (start, at) = start(&mut FakeTransport::new([Canned::Unauthenticated(off.into())]));
    assert_eq!(start, Start::Stopped(off.into()));
    assert_eq!(at, Duration::ZERO, "it does not wait out the 20 s");
}

#[test]
fn a_cli_that_shows_nothing_answers_no_link_at_the_wait() {
    let (start, at) = start(&mut FakeTransport::new([Canned::Timeout]));
    assert_eq!(start, Start::NoLink);
    assert_eq!(at, URL_WAIT);
}

#[test]
fn garbage_output_waits_out_the_limit_then_no_link() {
    let (start, at) =
        start(&mut FakeTransport::new([Canned::Malformed("\u{1b}[2J loading…".into())]));
    assert_eq!(start, Start::NoLink);
    assert_eq!(at, URL_WAIT);
}

#[test]
fn a_cli_that_cannot_reach_its_provider_exits_and_answers_at_once() {
    let (start, at) = start(&mut FakeTransport::new([Canned::Offline]));
    assert_eq!(start, Start::NoLink);
    assert_eq!(at, Duration::ZERO);
}

#[test]
fn a_page_that_comes_late_inside_the_wait_shows_and_one_past_it_does_not() {
    let (late, at) =
        start(&mut FakeTransport::new([Canned::slow(Duration::from_secs(15), Canned::Ok(page()))]));
    assert_eq!(late, Start::Code(page()));
    assert_eq!(at, Duration::from_secs(15));
    let (too_late, at) =
        start(&mut FakeTransport::new([Canned::slow(Duration::from_secs(25), Canned::Ok(page()))]));
    assert_eq!(too_late, Start::NoLink);
    assert_eq!(at, URL_WAIT);
}

#[test]
fn an_old_claude_code_is_told_to_update_before_anything_else() {
    assert_eq!(no_offer(true, Some("declined")), NoOffer::UpdateClaude);
    assert_eq!(no_offer(false, Some("declined")), NoOffer::Stopped("declined"));
    assert_eq!(no_offer::<&str>(false, None), NoOffer::NoLink);
}

#[test]
fn the_card_shows_the_code_until_approved_then_signed_in() {
    let mark = card(None, started(0, &page()), 0, false);
    let view = shown(&mark, false, 60_000);
    assert_eq!(view.state, State::SigningIn);
    assert_eq!(view.sign_in.and_then(|s| s.user_code).as_deref(), Some("ABCD-1234"));
    let done = card(Some(&mark), Event::SignInSucceeded, 90_000, true);
    assert_eq!(shown(&done, true, 90_000).state, State::SignedIn);
}

#[test]
fn a_card_nobody_finishes_ends_at_its_expiry() {
    let mark = card(None, started(0, &page()), 0, false);
    let expiry = EXPIRY.as_millis() as u64;
    assert_eq!(shown(&mark, false, expiry - 1).state, State::SigningIn);
    assert_eq!(shown(&mark, false, expiry).state, State::SignedOut, "the card never hangs");
}

#[test]
fn a_failed_start_shows_its_error_for_ten_minutes_then_the_files() {
    let failed =
        Event::SignInFailed { reason: "agent_login.no_url".into(), message: "no link".into() };
    let mark = card(None, failed, 0, false);
    let view = shown(&mark, false, 1);
    assert_eq!(view.state, State::Error);
    assert_eq!(view.problem.map(|p| p.reason).as_deref(), Some("agent_login.no_url"));
    assert_eq!(shown(&mark, false, ERROR_MS).state, State::SignedOut);
}

#[test]
fn a_finish_with_no_sign_in_running_is_refused() {
    let refused = account::next(State::SignedOut, &Event::SignInSucceeded, true).unwrap_err();
    assert_eq!(refused.reason, "unknownLogin");
}

#[test]
fn every_cli_answer_ends_within_the_wait() {
    for (case, answer) in every_case(page(), "device auth timed out after 15 minutes") {
        let (start, at) = start(&mut FakeTransport::new([answer]));
        assert!(at <= URL_WAIT, "{case}: answered at {at:?}");
        let expected = match case {
            "ok" | "slow then ok" => Start::Code(page()),
            "unauthenticated" => Start::Stopped("device auth timed out after 15 minutes".into()),
            _ => Start::NoLink,
        };
        assert_eq!(start, expected, "{case}");
    }
}
