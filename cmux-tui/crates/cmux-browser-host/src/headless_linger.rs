//! How long an unused shared headless browser stays (browser perf report,
//! root cause R1, 2026-10-08). D3 closed a profile's browser as soon as its
//! last session ended, so every one-shot `cmux browser repl` call (the
//! agent default) launched Chromium again and deleted its profile on exit:
//! about 0.45-0.6 s of each call. An unused browser now stays for
//! [`LINGER`]; a session that starts meanwhile takes it over at once, and
//! a browser still unused at the deadline closes as before.
//!
//! Pure state: the caller passes the time (an injected clock) and owns the
//! one waiting thread, which sleeps on a condition variable until the
//! deadline that [`Linger::wait`] names (no polling).

use std::time::{Duration, Instant};

/// How long an unused browser stays for the next session.
pub const LINGER: Duration = Duration::from_secs(60);

#[derive(Debug, Default)]
pub struct Linger {
    deadline: Option<Instant>,
    waiting: bool,
}

/// What the waiting thread does next.
#[derive(Debug, PartialEq, Eq)]
pub enum Next {
    /// Sleep this long, then ask again.
    Sleep(Duration),
    /// The deadline passed: close the browser if it is still unused.
    Release,
    /// Nothing is due: the thread ends.
    Stop,
}

impl Linger {
    /// The browser's last session ended at `now`. True when the caller must
    /// start the waiting thread (none waits yet); otherwise the waiting
    /// thread sees the later deadline when it wakes.
    pub fn idle(&mut self, now: Instant, linger: Duration) -> bool {
        self.deadline = Some(now.checked_add(linger).unwrap_or(now));
        let start = !self.waiting;
        self.waiting = true;
        start
    }

    /// The waiting thread's next step at `now`.
    pub fn wait(&mut self, now: Instant) -> Next {
        match self.deadline {
            Some(deadline) if now < deadline => {
                Next::Sleep(deadline.saturating_duration_since(now))
            }
            Some(_) => {
                self.deadline = None;
                self.waiting = false;
                Next::Release
            }
            None => {
                self.waiting = false;
                Next::Stop
            }
        }
    }
}

#[cfg(test)]
#[path = "headless_linger_tests.rs"]
mod tests;
