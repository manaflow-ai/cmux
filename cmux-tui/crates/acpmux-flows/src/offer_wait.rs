//! Sign-in: waiting for an agent CLI's sign-in page (`codex login --device-auth`, `grok login`,
//! `claude auth login`, ...), as a pure machine. acpmux's `agent_login.rs` runs the CLI, reads
//! its output as it comes and parses it (`agent_login/parse.rs`); this decides, at each read,
//! whether the page is here, whether to keep waiting and for how long, and which refusal a start
//! answers when no page came: update Claude Code, the device flow's own stop (off, declined,
//! lapsed), or "did not show a sign-in link". The sign-in card the person sees then follows
//! `account::next` (`signingIn` until it expires, then what the files say).
//!
//! `tests/login.rs` plays each CLI answer (a page at once, a refusal, nothing, garbage, a CLI
//! that exits, a page that comes late) through it on a virtual clock.

use std::time::Duration;

/// What a start does after reading the CLI's output so far.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Next<O> {
    /// The page (and code) is here: answer it.
    Offer(O),
    /// No page, and none can come: the CLI closed its output, or the wait ran out.
    GiveUp,
    /// Wait for more output, at most this long.
    Wait(Duration),
}

/// The wait for one start's sign-in page, `limit` from the CLI's start (acpmux: `URL_WAIT`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OfferWait {
    pub limit: Duration,
}

impl OfferWait {
    pub fn new(limit: Duration) -> Self {
        Self { limit }
    }

    /// At `elapsed` since the CLI started, with `found` the page its output offers so far (if
    /// complete) and `closed` whether both of its output pipes ended.
    pub fn next<O>(&self, elapsed: Duration, found: Option<O>, closed: bool) -> Next<O> {
        if let Some(offer) = found {
            return Next::Offer(offer);
        }
        if closed || elapsed >= self.limit {
            return Next::GiveUp;
        }
        Next::Wait(self.limit - elapsed)
    }
}

/// Why a start that showed no page is refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoOffer<S> {
    /// A Claude Code below the minimum refused the sign-in command: update it.
    UpdateClaude,
    /// The device flow said why it stopped (`agent_login/device_flow.rs` `DeviceStop`).
    Stopped(S),
    /// Nothing usable: "did not show a sign-in link".
    NoLink,
}

/// The refusal of a start whose CLI showed no page: `update_claude` (an old Claude Code refused
/// the command) first, then the device flow's own `stop`, else no link.
pub fn no_offer<S>(update_claude: bool, stop: Option<S>) -> NoOffer<S> {
    if update_claude {
        return NoOffer::UpdateClaude;
    }
    match stop {
        Some(stop) => NoOffer::Stopped(stop),
        None => NoOffer::NoLink,
    }
}
