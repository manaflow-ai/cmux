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
/// Critical: half the cap. The app raises its banner.
pub const CRITICAL: u64 = 150_000;
/// How often a read starts.
pub const READ_EVERY: Duration = Duration::from_secs(600);

/// launchd's count from `top -l 1 -stats pid,ports -pid 1`: the row whose pid is
/// 1, without top's `+` or `-` growth mark.
pub fn parse_top(text: &str) -> Option<u64> {
    text.lines().find_map(|line| {
        let mut fields = line.split_whitespace();
        if fields.next()? != "1" {
            return None;
        }
        fields.next()?.trim_end_matches(['+', '-']).parse().ok()
    })
}

/// The phrase the verdict's `over` gets.
pub fn reason(ports: u64) -> String {
    format!("launchd Mach ports {ports} >= {OVER} (macOS panics at {PORT_CAP})")
}

#[derive(Debug, Default)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
struct State {
    value: Option<u64>,
    read_at: Option<Instant>,
    reading: bool,
}

/// The last reading and when the next one is due. Only macOS reads one; other
/// platforms build it for its tests.
#[derive(Debug, Default)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) struct Cache(Mutex<State>);

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
impl Cache {
    pub(crate) const fn new() -> Self {
        Self(Mutex::new(State { value: None, read_at: None, reading: false }))
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(crate) fn value(&self) -> Option<u64> {
        self.lock().value
    }

    /// True when a read is due at `now` and none runs; the caller then reads and
    /// calls [`Cache::store`].
    pub(crate) fn claim(&self, now: Instant) -> bool {
        let mut state = self.lock();
        let due = state.read_at.is_none_or(|at| now.saturating_duration_since(at) >= READ_EVERY);
        if state.reading || !due {
            return false;
        }
        state.reading = true;
        true
    }

    /// Ends a read; a failed read (`None`) keeps the last value.
    pub(crate) fn store(&self, value: Option<u64>, now: Instant) {
        let mut state = self.lock();
        state.reading = false;
        state.read_at = Some(now);
        if value.is_some() {
            state.value = value;
        }
    }
}

/// The last reading of launchd's port count, starting a read when one is due;
/// `None` before the first read ends and where the platform has none.
pub fn current() -> Option<u64> {
    #[cfg(target_os = "macos")]
    {
        static CACHE: Cache = Cache::new();
        if CACHE.claim(Instant::now()) {
            let started = std::thread::Builder::new()
                .name("launchd-ports".into())
                .spawn(|| CACHE.store(read_top(), Instant::now()));
            if started.is_err() {
                CACHE.store(None, Instant::now());
            }
        }
        CACHE.value()
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

#[cfg(target_os = "macos")]
fn read_top() -> Option<u64> {
    let out = std::process::Command::new("/usr/bin/top")
        .args(["-l", "1", "-stats", "pid,ports", "-pid", "1"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| parse_top(&String::from_utf8_lossy(&out.stdout)))?
}

#[cfg(test)]
#[path = "launchd_ports_tests.rs"]
mod tests;
