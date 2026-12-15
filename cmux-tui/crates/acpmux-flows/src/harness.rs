//! The contract-test kit: a [`FakeTransport`] that answers from a script of [`Canned`] replies and
//! a [`VirtualClock`] that waits by moving a number, so a flow's timeouts and retries play out in
//! microseconds with no sleep, no network and no app.
//!
//! A flow's contract test (`tests/<flow>.rs`) owns a small driver: it asks the flow's machine what
//! to do next, advances the clock by the wait the machine asks for, takes the transport's next
//! reply, maps it to the machine's own event, and finally asserts what the person sees. To add a
//! canned case: push it on the transport (`FakeTransport::new([Canned::Offline, Canned::Ok(..)])`)
//! and assert the shown state the driver returns. To add a flow: see `tests/README.md`.

use std::collections::VecDeque;
use std::time::Duration;

/// A clock that only moves when told. Every flow machine takes elapsed time as an argument; the
/// driver passes `clock.now()` and calls [`VirtualClock::advance`] for each wait the machine asks.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct VirtualClock {
    now: Duration,
}

impl VirtualClock {
    pub fn new() -> Self {
        Self::default()
    }

    /// Time since the clock started.
    pub fn now(&self) -> Duration {
        self.now
    }

    /// [`Self::now`] in milliseconds, for machines that read wall-clock milliseconds.
    pub fn now_ms(&self) -> u64 {
        u64::try_from(self.now.as_millis()).unwrap_or(u64::MAX)
    }

    /// Moves the clock on by `by` (a sleep, a timeout, a retry's wait).
    pub fn advance(&mut self, by: Duration) {
        self.now += by;
    }

    /// Moves the clock to `at`, if that is later.
    pub fn advance_to(&mut self, at: Duration) {
        self.now = self.now.max(at);
    }
}

/// One answer a server or a CLI gives a request, in the words every flow understands. A flow's
/// driver maps each to its machine's own event (an HTTP status, a probe error's words, a CLI's
/// output).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Canned<T> {
    /// A good answer.
    Ok(T),
    /// Refused for the sign-in: HTTP 401, or a CLI or agent that says it is signed out, in these
    /// words.
    Unauthenticated(String),
    /// Another HTTP status, with this body.
    Status(u16, String),
    /// No answer within the caller's own bound.
    Timeout,
    /// An answer that is not what the caller reads (not JSON, cut off, wrong shape).
    Malformed(String),
    /// Nothing listens: no network, `ECONNREFUSED`.
    Offline,
    /// The inner answer, after `Duration` (the clock advances by it before the reply lands).
    Slow(Duration, Box<Canned<T>>),
}

impl<T> Canned<T> {
    /// `answer`, after `delay`.
    pub fn slow(delay: Duration, answer: Canned<T>) -> Self {
        Canned::Slow(delay, Box::new(answer))
    }

    /// The answer without its delay, and the delay (zero unless [`Canned::Slow`]).
    pub fn settle(self) -> (Duration, Canned<T>) {
        match self {
            Canned::Slow(delay, inner) => {
                let (more, answer) = inner.settle();
                (delay + more, answer)
            }
            answer => (Duration::ZERO, answer),
        }
    }
}

/// A server or CLI that answers each request with the next scripted [`Canned`] reply, then repeats
/// its last one (a server that stays down stays down). It records when each request came.
#[derive(Debug, Clone)]
pub struct FakeTransport<T> {
    script: VecDeque<Canned<T>>,
    last: Option<Canned<T>>,
    requests: Vec<Duration>,
}

impl<T: Clone> FakeTransport<T> {
    /// A transport that answers with `script`, in order, then its last reply again and again
    /// (an empty script answers `Offline`).
    pub fn new(script: impl IntoIterator<Item = Canned<T>>) -> Self {
        Self { script: script.into_iter().collect(), last: None, requests: Vec::new() }
    }

    /// Adds `reply` to the end of the script.
    pub fn then(mut self, reply: Canned<T>) -> Self {
        self.script.push_back(reply);
        self
    }

    /// The answer to a request sent at `clock`'s now: the clock advances by a slow reply's delay,
    /// and the reply comes back without it.
    pub fn request(&mut self, clock: &mut VirtualClock) -> Canned<T> {
        self.requests.push(clock.now());
        // An empty script is a transport that never reached anyone: it reads as offline.
        let next = self.script.pop_front().or_else(|| self.last.clone()).unwrap_or(Canned::Offline);
        self.last = Some(next.clone());
        let (delay, answer) = next.settle();
        clock.advance(delay);
        answer
    }

    /// How many requests it answered.
    pub fn requests(&self) -> usize {
        self.requests.len()
    }

    /// When each request came, by the virtual clock.
    pub fn request_times(&self) -> &[Duration] {
        &self.requests
    }
}

/// Every canned case once, with `ok` as the good answer: the table a contract test loops over so a
/// flow is checked against each kind of answer.
pub fn every_case<T: Clone>(ok: T, unauthenticated: &str) -> Vec<(&'static str, Canned<T>)> {
    vec![
        ("ok", Canned::Ok(ok.clone())),
        ("unauthenticated", Canned::Unauthenticated(unauthenticated.to_owned())),
        ("timeout", Canned::Timeout),
        ("malformed", Canned::Malformed("<html>502 Bad Gateway</html>".to_owned())),
        ("offline", Canned::Offline),
        ("slow then ok", Canned::slow(Duration::from_secs(5), Canned::Ok(ok))),
    ]
}
