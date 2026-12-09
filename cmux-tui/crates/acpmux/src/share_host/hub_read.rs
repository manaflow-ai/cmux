//! Hub calls the share host repeats when the failure is the network's, not the hub's answer.
//!
//! The hub client is blocking, one request per connection, with a 30 s read bound. On a Mac
//! that bound reads back as `Resource temporarily unavailable (os error 35)` (`SO_RCVTIMEO`'s
//! EAGAIN); a dropped connection as `Operation timed out (os error 60)`, a reset or an early
//! end of file. A Mac's daemon logged one of these for `GET /v1/devices` 5.4 times an hour
//! (a fleet host, 2026-11-29 07:55-11:15Z, 18 reads) and 3.5 an hour (a fleet host) while the hub
//! itself answered every other device. Each one left the device list as it was until the next
//! `devices.changed`, so the host's routing and `peers` read a list one change behind.
//! [`transient`] names these failures, and [`retrying`] repeats a call after them.

use cmux_hub_host::Res;
use cmux_hub_host::hub::HubError;
use std::io;
use std::time::Duration;

/// The waits between the tries of a read off the socket thread: four more tries over 15 s.
pub(crate) const BACKGROUND: &[Duration] = &[
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(4),
    Duration::from_secs(8),
];

/// The waits of a read a decision waits on (a host ticket on the socket thread): one more try.
// timeout: a retry pause for a read a decision waits on (one more try), not a deadline.
pub(crate) const WAITED_ON: &[Duration] = &[Duration::from_millis(500)];

/// Whether `e` is the network's (a timeout, a reset, a cut-off answer) or the hub being briefly
/// unable (5xx, 429), so the same call may succeed when made again. A refusal (4xx) is the hub's
/// answer and is not.
pub(crate) fn transient(e: &(dyn std::error::Error + Send + Sync + 'static)) -> bool {
    if let Some(hub) = e.downcast_ref::<HubError>() {
        return hub.status >= 500 || hub.status == 429;
    }
    if let Some(io) = e.downcast_ref::<io::Error>() {
        return matches!(
            io.kind(),
            io::ErrorKind::WouldBlock
                | io::ErrorKind::TimedOut
                | io::ErrorKind::ConnectionReset
                | io::ErrorKind::ConnectionAborted
                | io::ErrorKind::ConnectionRefused
                | io::ErrorKind::BrokenPipe
                | io::ErrorKind::UnexpectedEof
                | io::ErrorKind::Interrupted
                | io::ErrorKind::NotConnected
        );
    }
    // `net::parse_response`'s words for an answer cut off before its end.
    let text = e.to_string();
    ["no HTTP header", "cut short", "bad chunk", "EOF while parsing"]
        .iter()
        .any(|w| text.contains(w))
}

/// `call` once, then again after each of `waits` while it fails with a [`transient`] error and
/// `stopping` is false. The last error when every try failed, each earlier one logged as `what`.
pub(crate) fn retrying<T>(
    what: &str,
    waits: &[Duration],
    stopping: impl Fn() -> bool,
    sleep: impl Fn(Duration),
    mut call: impl FnMut() -> Res<T>,
) -> Res<T> {
    let mut waits = waits.iter();
    loop {
        match call() {
            Ok(value) => return Ok(value),
            Err(e) if transient(&*e) && !stopping() => {
                let Some(wait) = waits.next() else { return Err(e) };
                tracing::debug!("{}: {what} failed ({e}); trying again in {wait:?}", super::LOG);
                sleep(*wait);
            }
            Err(e) => return Err(e),
        }
    }
}

/// [`retrying`] with a real sleep and no stop.
pub(crate) fn retry<T>(what: &str, waits: &[Duration], call: impl FnMut() -> Res<T>) -> Res<T> {
    retrying(what, waits, || false, std::thread::sleep, call)
}

/// Coalesces device-list reads: at most one runs, and asks that arrive while it runs make one
/// more read after it, not one each. Every read takes a number as it starts; only a read newer
/// than the one last applied replaces the list, so a slow old read never overwrites a newer one.
#[derive(Debug, Default)]
pub(crate) struct DeviceReads {
    running: bool,
    again: bool,
    started: u64,
    applied: u64,
}

impl DeviceReads {
    /// A read is wanted. True when the caller starts the reader; false when one runs and will
    /// read again.
    pub(crate) fn ask(&mut self) -> bool {
        if self.running {
            self.again = true;
            return false;
        }
        self.running = true;
        true
    }

    /// The reader finished one read: true to read again (an ask came meanwhile).
    pub(crate) fn finished(&mut self) -> bool {
        if self.again {
            self.again = false;
            return true;
        }
        self.running = false;
        false
    }

    /// The number of a read starting now.
    pub(crate) fn start(&mut self) -> u64 {
        self.started += 1;
        self.started
    }

    /// Whether read `n`'s list replaces the shown one (newer than the last applied); marks it applied.
    pub(crate) fn apply(&mut self, n: u64) -> bool {
        if n <= self.applied {
            return false;
        }
        self.applied = n;
        true
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_read_tests.rs"]
mod tests;
