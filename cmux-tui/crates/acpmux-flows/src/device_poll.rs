//! Connect: a provider's device-code sign-in poll (GitHub Copilot, SuperGrok, Kimi Code), as a pure
//! machine. acpmux's `subscriptions/oauth.rs` sleeps, sends each token request and parses its body;
//! this decides how long to wait before the next one, what each answer means, and which failure
//! code stands (`network`, `bad_reply`, `access_denied`, `expired_token`, `enterprise_server`,
//! `provider_error`). Settings words each code; `network` is the one that reads "Couldn't reach".
//!
//! `tests/connect.rs` plays each answer (ok, 401, timeout, malformed, offline, slow then ok)
//! through it on a virtual clock.

use std::time::Duration;

/// The longest wait between two token requests, whatever the provider asks.
pub const MAX_INTERVAL: Duration = Duration::from_secs(900);

/// What the token endpoint said, as far as the poll needs it (the rest of the body stays with the
/// caller, who reads the token from it on [`Step::Done`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TokenAnswer {
    /// The OAuth `error` (`authorization_pending`, `slow_down`, ...), if any.
    pub error: Option<String>,
    /// The `interval` a `slow_down` names, in seconds.
    pub interval: Option<u64>,
}

/// One token request's outcome.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    /// The request never got an answer: timed out or refused (`retryable`: a timeout or a connect
    /// failure, which waits longer and asks again), or failed otherwise (not `retryable`).
    Unanswered { retryable: bool },
    /// An HTTP answer: its status and its JSON body, `None` when the body is not the token reply
    /// (not JSON, or not read: a 5xx or a 429 is decided on its status alone).
    Answered { status: u16, body: Option<TokenAnswer> },
}

/// What the poll does after a reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    /// Ask again after the next wait ([`Poll::next_wait`]).
    Continue,
    /// The provider answered with a token: the caller reads it from the body it kept.
    Done,
    /// The sign-in stopped with this code.
    Fail(&'static str),
}

/// Before each request: wait this long, then send, or wait this long and give up (`expired_token`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wait {
    ThenSend(Duration),
    ThenExpire(Duration),
}

/// One device-code poll's state: its wait and whether a body that was not JSON was already retried.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Poll {
    pub interval: Duration,
    retried_non_json: bool,
    copilot: bool,
}

impl Poll {
    /// A poll that waits `interval` between requests at first. `copilot`: GitHub Copilot's own
    /// refusal of an enterprise server is a failure of its own.
    pub fn new(interval: Duration, copilot: bool) -> Self {
        Self { interval, retried_non_json: false, copilot }
    }

    /// The wait before the next request, `until_deadline` before the code lapses on this machine's
    /// clock and `seconds_left` before it lapses by the provider's `expires_in`.
    pub fn next_wait(&self, until_deadline: Duration, seconds_left: u64) -> Wait {
        let wait = self.interval.min(Duration::from_secs(seconds_left));
        if wait >= until_deadline { Wait::ThenExpire(until_deadline) } else { Wait::ThenSend(wait) }
    }

    /// What `reply` means, and the wait it leaves for the next request.
    pub fn on_reply(&mut self, reply: &Reply) -> Step {
        let (status, body) = match reply {
            Reply::Unanswered { retryable: true } => {
                self.interval = (self.interval * 2).min(MAX_INTERVAL);
                return Step::Continue;
            }
            Reply::Unanswered { retryable: false } => return Step::Fail("network"),
            Reply::Answered { status, body } => (*status, body),
        };
        if (500..600).contains(&status) {
            self.interval = (self.interval * 2).min(MAX_INTERVAL);
            return Step::Continue;
        }
        if status == 429 {
            self.interval = (self.interval + Duration::from_secs(5)).min(MAX_INTERVAL);
            return Step::Continue;
        }
        let Some(token) = body else {
            if !self.retried_non_json {
                self.retried_non_json = true;
                return Step::Continue;
            }
            return Step::Fail("bad_reply");
        };
        self.retried_non_json = false;
        match token.error.as_deref() {
            Some("authorization_pending") => Step::Continue,
            Some("slow_down") => {
                self.interval = (self.interval + Duration::from_secs(5))
                    .max(Duration::from_secs(token.interval.unwrap_or(0).min(900)));
                Step::Continue
            }
            Some("access_denied") => Step::Fail("access_denied"),
            Some("enterprise_server" | "github_enterprise_server") if self.copilot => {
                Step::Fail("enterprise_server")
            }
            Some("expired_token") => Step::Fail("expired_token"),
            Some(_) => Step::Fail("provider_error"),
            None if (200..300).contains(&status) => Step::Done,
            None => Step::Fail("provider_error"),
        }
    }
}
