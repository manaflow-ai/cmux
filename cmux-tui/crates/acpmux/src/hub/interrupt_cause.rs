//! Part of `Hub`; see `cut_cause.rs`. What an interruption acpmux causes or sees names as its
//! cause, for every kind, never one kind for all (Leo, 2026-12-09, on the note's "(429 model pool
//! exhausted)" example: "it's not... all 429s, right? sometimes there are other
//! signals/interruptions").
//!
//! An API error the harness kept retrying is read for what it says ([`ApiTrouble::of`]): a rate or
//! usage limit (429), a provider or gateway out of capacity (503, 529, overloaded), another server
//! error (5xx), a dropped connection, a chat past its context window, a refused sign-in, a refused
//! request (4xx), a model route that never answered, or words acpmux cannot read, which it says
//! plainly. The process of the agent ending on its own mid-turn names its exit and its last words
//! ([`harness_exited`]). Each reads after "came from" in `cut_cause::note`, which says no person
//! asked the agent to stop. A 429 is named only when the words say one.
//!
//! The other causes have their own words: a model silent past acpmux's bound
//! (`cut_cause::stalled`), the remote-control policy (`cut_cause::remote_floor`), and a step
//! stopped to deliver a steer sent now (`claude_stdio/steer_batch.rs` `STEP_STOPPED_NOTE`).

use crate::turn_errors;

/// The longest run of the harness's own words a note quotes.
const WORDS_MAX: usize = 240;

/// What an API error's words say happened to the model request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::hub) enum ApiTrouble {
    /// The chat outgrew its model's context window.
    ContextFull,
    /// The provider or the gateway had no capacity: 503, 529, overloaded, a spent pool.
    Overloaded,
    /// A rate or usage limit: 429, "rate limit", a usage window.
    RateLimited,
    /// The model API refused the agent's sign-in.
    SignIn,
    /// Another server or gateway error (5xx).
    ServerError,
    /// The connection to the model dropped or never opened.
    Network,
    /// The agent's model route never answered.
    NoAnswer,
    /// The model API refused the request itself (4xx).
    Refused,
    /// Words acpmux cannot read as any of the above.
    Unknown,
}

impl ApiTrouble {
    /// Reads `error` (the harness's words). The more specific reading goes first: a context
    /// overflow is also a 400, a spent pool may carry a 429, a refused sign-in may carry a 5xx's
    /// words about the route.
    pub(in crate::hub) fn of(error: &str) -> Self {
        let m = error.to_lowercase();
        if turn_errors::is_context_overflow(error) {
            Self::ContextFull
        } else if turn_errors::is_capacity_error(error) {
            Self::Overloaded
        } else if turn_errors::is_usage_limit_error(error) {
            Self::RateLimited
        } else if crate::recovery::auth_kind(error).is_some()
            || turn_errors::is_route_account_signed_out(error)
            || turn_errors::has_status(&m, "401")
            || m.contains("sign-in")
            || m.contains("not logged in")
        {
            Self::SignIn
        } else if status(error).is_some_and(|s| (500..=599).contains(&s)) {
            Self::ServerError
        } else if turn_errors::says_connection_dropped(error) {
            Self::Network
        } else if m.contains("isn't answering") || m.contains("not answering") {
            Self::NoAnswer
        } else if turn_errors::is_refused_request(error) {
            Self::Refused
        } else {
            Self::Unknown
        }
    }

    /// What happened, as it reads after "came from".
    fn what(self) -> &'static str {
        match self {
            Self::ContextFull => "the chat outgrowing its model's context window",
            Self::Overloaded => "the model provider or gateway being out of capacity",
            Self::RateLimited => "a rate or usage limit on the model API",
            Self::SignIn => "the model API refusing the agent's sign-in",
            Self::ServerError => "a server error on the model API",
            Self::Network => "the connection to the model API dropping",
            Self::NoAnswer => "the agent's model route not answering",
            Self::Refused => "the model API refusing the request",
            Self::Unknown => "an API error acpmux could not identify",
        }
    }
}

/// The HTTP status (400 to 599) `error` names as a number of its own, if any.
pub(in crate::hub) fn status(error: &str) -> Option<u16> {
    let m = error.to_lowercase();
    (400..=599).find(|code: &u16| turn_errors::has_status(&m, &code.to_string()))
}

/// `error`'s trouble with its status: "a rate or usage limit on the model API (HTTP 429)".
fn named(error: &str) -> String {
    let trouble = ApiTrouble::of(error);
    match status(error) {
        Some(code) => format!("{} (HTTP {code})", trouble.what()),
        None => trouble.what().to_owned(),
    }
}

/// At most [`WORDS_MAX`] characters of `words`, on one line.
fn quoted(words: &str) -> String {
    let line = words.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.chars().count() <= WORDS_MAX {
        return line;
    }
    let mut cut: String = line.chars().take(WORDS_MAX).collect();
    cut.push_str("...");
    cut
}

/// The cause of a turn acpmux ended because the harness kept retrying `error` (its words).
pub(in crate::hub) fn api_error(error: &str) -> String {
    let error = error.trim();
    if error.is_empty() {
        return "an error the harness gave no words for, so acpmux cannot say what it was: acpmux \
                stopped waiting out the harness's retries"
            .to_owned();
    }
    format!(
        "{} (its words: \"{}\"): acpmux stopped waiting out the harness's retries",
        named(error),
        quoted(error)
    )
}

/// The cause of a turn whose agent process ended on its own mid-turn: its exit `code`, and its
/// last stderr line that could say why (`exit_reason.rs` `explains_exit`), read as an API error
/// when it is one.
pub(in crate::hub) fn harness_exited(code: Option<i32>, last: Option<&str>) -> String {
    let code = match code {
        Some(code) => format!("exit code {code}"),
        None => "no exit code".to_owned(),
    };
    match last.map(str::trim).filter(|l| !l.is_empty()) {
        Some(line) => {
            let after = match ApiTrouble::of(line) {
                ApiTrouble::Unknown => String::new(),
                _ => format!(", after {}", named(line)),
            };
            format!(
                "the agent's process ending on its own mid-turn ({code}{after}; its last words: \
                 \"{}\")",
                quoted(line)
            )
        }
        None => format!(
            "the agent's process ending on its own mid-turn ({code}; acpmux has no line from it \
             that says why, so it cannot say what made it end)"
        ),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "interrupt_cause_tests.rs"]
mod tests;
