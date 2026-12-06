//! launchd's Mach port count (macOS), the one host limit that panics the machine
//! instead of slowing it.
//!
//! XNU caps one task's port name table at `CONFIG_IPC_TABLE_ENTRIES_SIZE_MAX`
//! (7 MiB, [`PORT_CAP`] names). When launchd (pid 1) cannot make a port,
//! libxpc aborts it, and an abort of pid 1 is a kernel panic. On 2026-12-05 a
//! Mac (macOS 27.0, 26A428) panicked this way (`launchd + 52324 ... : 0x3`,
//! `KERN_NO_SPACE`): some client made launchd's names grow by about 1,250 a
//! minute for over 3 h 40 min, from 24k to 302,795 three minutes before the
//! panic. A healthy launchd holds 4k-6k. macOS warns about none of it.
//!
//! Only `top` can read another task's port count without root (it holds the
//! private task-ports-read entitlement), and one read costs about 1.6 s of CPU,
//! so a sample never waits for it: [`current`] returns the last value and
//! starts a read on its own thread at most every [`READ_EVERY`]. At the Dec 5
//! rate, [`OVER`] fires more than 3 hours before the cap.

use std::sync::Mutex;
use std::time::{Duration, Instant};

/// The most names one task's port table holds (7 MiB of 24-byte entries).
pub const PORT_CAP: u64 = 305_834;
/// Over budget: about 10 times a healthy launchd's count.
pub const OVER: u64 = 50_000;
/// Critical: half the cap. [`crate::level_for`] calls it critical on its own.
pub const CRITICAL: u64 = 150_000;
/// How often a read starts.
pub const READ_EVERY: Duration = Duration::from_secs(600);
/// A read still running after this is given up and its `top` ended (a read takes about 2 s).
pub const READ_TIMEOUT: Duration = Duration::from_secs(60);
/// A count older than this (three reads in a row failed) is no reading.
pub const STALE_AFTER: Duration = Duration::from_secs(1800);

/// launchd's count from `top -l 1 -stats pid,ports -pid 1`: the row under the
/// `#PORTS` header whose pid is 1, without top's `+` or `-` growth mark. top
/// writes a count that does not fit its column as `302K` or `1M`; those read as
/// the lowest count they can stand for.
pub fn parse_top(text: &str) -> Option<u64> {
    let mut lines = text.lines().skip_while(|line| !line.contains("#PORTS"));
    lines.next()?;
    lines.find_map(|line| {
        let mut fields = line.split_whitespace();
        if fields.next()? != "1" {
            return None;
        }
        count(fields.next()?.trim_end_matches(['+', '-']))
    })
}

fn count(field: &str) -> Option<u64> {
    let (digits, scale) = match field.strip_suffix(['K', 'k']) {
        Some(digits) => (digits, 1_000),
        None => match field.strip_suffix('M') {
            Some(digits) => (digits, 1_000_000),
            None => (field, 1),
        },
    };
    digits.parse::<u64>().ok()?.checked_mul(scale)
}

/// Whether `ports` is critical on its own ([`CRITICAL`]). The one judge of the line:
/// [`crate::level_for`] and the verdict's `launchd_ports_critical` (which the app reads)
/// both ask it.
pub fn is_critical(ports: u64) -> bool {
    ports >= CRITICAL
}

/// The phrase the verdict's `over` gets.
pub fn reason(ports: u64) -> String {
    format!("launchd Mach ports {ports} >= {OVER} (macOS panics at {PORT_CAP})")
}

/// A read in flight: its ticket and when it started.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Read {
    ticket: u64,
    started: Instant,
}

#[derive(Debug, Default)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
struct State {
    /// The last good count and when it was read.
    value: Option<(u64, Instant)>,
    /// When the last read ended, good or not.
    read_at: Option<Instant>,
    reading: Option<Read>,
    next_ticket: u64,
}

/// The last reading and when the next one is due. Only macOS reads one; other
/// platforms build it for its tests.
#[derive(Debug, Default)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) struct Cache(Mutex<State>);

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
impl Cache {
    pub(crate) const fn new() -> Self {
        Self(Mutex::new(State { value: None, read_at: None, reading: None, next_ticket: 0 }))
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The last good count, unless it is older than [`STALE_AFTER`].
    pub(crate) fn value(&self, now: Instant) -> Option<u64> {
        let (ports, at) = self.lock().value?;
        (now.saturating_duration_since(at) < STALE_AFTER).then_some(ports)
    }

    /// The ticket of a read to start at `now`: one is due and none runs. A read
    /// still open past [`READ_TIMEOUT`] is given up, as a failed read at its start
    /// (its own thread already ended its `top`: [`read_top`] waits no longer).
    pub(crate) fn claim(&self, now: Instant) -> Option<u64> {
        let mut state = self.lock();
        if let Some(read) = state.reading {
            if now.saturating_duration_since(read.started) < READ_TIMEOUT {
                return None;
            }
            state.reading = None;
            state.read_at = Some(read.started);
        }
        let due = state.read_at.is_none_or(|at| now.saturating_duration_since(at) >= READ_EVERY);
        if !due {
            return None;
        }
        let ticket = state.next_ticket;
        state.next_ticket = ticket.wrapping_add(1);
        state.reading = Some(Read { ticket, started: now });
        Some(ticket)
    }

    /// Ends read `ticket`; a failed read (`None`) keeps the last value. A read
    /// given up already changes nothing.
    pub(crate) fn store(&self, ticket: u64, value: Option<u64>, now: Instant) {
        let mut state = self.lock();
        if state.reading.is_none_or(|r| r.ticket != ticket) {
            return;
        }
        state.reading = None;
        state.read_at = Some(now);
        if let Some(ports) = value {
            state.value = Some((ports, now));
        }
    }
}

/// The last reading of launchd's port count, starting a read when one is due;
/// `None` before the first read ends, after [`STALE_AFTER`] without a good read,
/// and where the platform has none.
///
/// Each process that samples keeps its own reading (the daemon, and the app when
/// its host-pressure indicator samples), so each runs `top` at most every
/// [`READ_EVERY`].
pub fn current() -> Option<u64> {
    #[cfg(target_os = "macos")]
    {
        static CACHE: Cache = Cache::new();
        if let Some(ticket) = CACHE.claim(Instant::now()) {
            let started = std::thread::Builder::new()
                .name("launchd-ports".into())
                .spawn(move || CACHE.store(ticket, read_top(), Instant::now()));
            if started.is_err() {
                CACHE.store(ticket, None, Instant::now());
            }
        }
        CACHE.value(Instant::now())
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// One `top` read, given up after [`READ_TIMEOUT`]. The `Child` owns `top`: a read
/// given up drops it, which ends and reaps it. `top -l 1` for one pid writes a few
/// hundred bytes, far under a pipe's buffer, so it never blocks on the pipe while
/// this waits for its exit.
#[cfg(target_os = "macos")]
fn read_top() -> Option<u64> {
    use cmux_process::{Command, Stdio};
    use std::io::Read as _;
    let mut child = Command::new("/usr/bin/top")
        .args(["-l", "1", "-stats", "pid,ports", "-pid", "1"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let status = child.wait_timeout(READ_TIMEOUT).ok()??;
    let mut text = String::new();
    child.stdout.take()?.read_to_string(&mut text).ok()?;
    status.success().then(|| parse_top(&text))?
}

#[cfg(test)]
#[path = "launchd_ports_tests.rs"]
mod tests;
