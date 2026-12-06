//! What keeps `cmux-rd linux-host`'s hub socket quiet across a VM pause.
//!
//! Freestyle resumes a paused VM on any inbound packet, and while the guest is frozen only the
//! far side can send. The host holds one WebSocket to the device hub (`hold_socket`) and pings it
//! every 30 s; left open over a pause, the hub's pushes, or the edge closing the idle socket, land
//! mid-pause and resume the VM. The cmuxterm-hq machine-resume-intact probe's `wake_sockets`
//! watcher named `cmux-rd` among the waking sockets (run 47012955718, 2026-12-03 01:59:26Z,
//! `[2606:4700:3030::6815:1001]:443 cmux-rd`), next to acpmux, cmux-tui and the cmux host.
//!
//! The platform writes [`PAUSING_FILE`] as root just before it asks the provider to pause
//! (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`). The host checks it every
//! [`LOOK_EVERY`]; a mark newer than the one it last saw closes the socket, and the host opens
//! none until it sees the machine resumed (a clock gap past [`RESUME_SLACK`] across one
//! [`RESUME_LOOK`] wait), or [`QUIET_BOUND`] passes with none (a pause that never came). Then it
//! dials again at once, with no backoff. A session being served is never cut for it.
//!
//! Leo, 2026-12-04: "be able to hang on to those network requests een with pause and stuff".

use std::path::Path;
use std::time::{Duration, Instant, SystemTime};

/// The platform's pausing mark (root's `/run`, gone at reboot): its modification time is when
/// the pause was asked for.
pub(crate) const PAUSING_FILE: &str = "/run/cmux-pausing";
/// How often the hub loop looks at the mark (its socket read timeout).
pub(crate) const LOOK_EVERY: Duration = Duration::from_millis(250);
/// A mark older than this when first seen is an old pause's, not this one's.
pub(crate) const FRESH: Duration = Duration::from_secs(30);
/// How long the socket stays closed with no resume seen.
pub(crate) const QUIET_BOUND: Duration = Duration::from_secs(5 * 60);
/// How often the quiet reads the clocks.
pub(crate) const RESUME_LOOK: Duration = Duration::from_secs(1);
/// A clock gap this long across one [`RESUME_LOOK`] is a resume.
pub(crate) const RESUME_SLACK: Duration = Duration::from_secs(5);

/// How a hub socket ended without an error.
pub(super) enum Link {
    /// It closed, or this desktop's identity changed (`run` reads which).
    Ended,
    /// This process closed it for a VM pause.
    Paused,
}

/// The mark's time, if there is one.
pub(crate) fn mark_at(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Remembers the last mark acted on, so each pause closes the socket once.
pub(crate) struct PauseWatch {
    seen: Option<SystemTime>,
}

impl PauseWatch {
    /// Starts past whatever mark is there now: a mark from before this process is no pause of its.
    pub(crate) fn new(path: &Path) -> Self {
        Self { seen: mark_at(path) }
    }

    /// Whether `mark` (read at `now`) is a pause asked for since the last one acted on.
    pub(crate) fn fresh(&mut self, mark: Option<SystemTime>, now: SystemTime) -> bool {
        let Some(mark) = mark else { return false };
        if self.seen.is_some_and(|seen| mark <= seen) {
            return false;
        }
        self.seen = Some(mark);
        now.duration_since(mark).map_or(true, |age| age <= FRESH)
    }

    /// Whether the hub socket closes now: a new mark at `path`, and no session being served (the
    /// app and its viewer are live; a pause would not be asked for under it).
    pub(crate) fn closes(&mut self, path: &Path, serving: bool) -> bool {
        !serving && self.fresh(mark_at(path), SystemTime::now())
    }
}

/// The socket is closed for a pause: waits for the resume (or the bound), then says so.
pub(crate) fn sit_out() {
    let held = wait_resume();
    eprintln!("linux-host: hub link closed for a pause; dialing again after {}s", held.as_secs());
}

/// Whether the quiet goes on after one look that asked for `look` and took `took` on the
/// monotonic clock and `wall` on the wall clock, `held` into the quiet.
pub(crate) fn still_quiet(look: Duration, took: Duration, wall: Duration, held: Duration) -> bool {
    if held >= QUIET_BOUND {
        return false;
    }
    let gap = took.max(wall);
    gap < look + RESUME_SLACK
}

/// Blocks until the machine resumed or [`QUIET_BOUND`] passed. How long it held.
pub(crate) fn wait_resume() -> Duration {
    let since = Instant::now();
    loop {
        let (mono, wall) = (Instant::now(), SystemTime::now());
        std::thread::sleep(RESUME_LOOK);
        let took = mono.elapsed();
        let wall = SystemTime::now().duration_since(wall).unwrap_or_default();
        if !still_quiet(RESUME_LOOK, took, wall, since.elapsed()) {
            return since.elapsed();
        }
    }
}

#[cfg(test)]
#[path = "pause_quiet_tests.rs"]
mod tests;
