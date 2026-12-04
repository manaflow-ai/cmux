//! The platform's pausing mark, for every relay registration this process runs.
//!
//! `_acpmux/watchdog_hold` tells the registrations of the acpmux process itself
//! ([`super::announce_registrations_pausing`]); another process that registers on the relay
//! (cmux-tui's server, the cmux host) hears no call. The platform touches [`PAUSING_FILE`] as root
//! just before it asks for the pause (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`),
//! so the first registration of a process starts one watcher that reads it every [`LOOK_EVERY`]
//! and, on a mark newer than the last, tells this process's registrations the same way.
//!
//! Leo, 2026-12-04: "be able to hang on to those network requests een with pause and stuff".

use std::path::Path;
use std::time::{Duration, SystemTime};

/// The platform's pausing mark (root's `/run`, gone at reboot): its modification time is when
/// the pause was asked for.
pub(super) const PAUSING_FILE: &str = "/run/cmux-pausing";
/// How often the watcher looks at the mark.
pub(super) const LOOK_EVERY: Duration = Duration::from_millis(250);
/// A mark older than this when first seen is an old pause's, not this one's.
pub(super) const FRESH: Duration = Duration::from_secs(30);
/// How long the watcher waits for the relay to answer each registration's pausing Ping.
const ANNOUNCE_BOUND: Duration = Duration::from_secs(2);

fn mark_at(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Remembers the last mark acted on, so each pause is announced once.
pub(super) struct MarkWatch {
    seen: Option<SystemTime>,
}

impl MarkWatch {
    /// Starts past whatever mark is there now: a mark from before this process is no pause of its.
    pub(super) fn starting_at(seen: Option<SystemTime>) -> Self {
        Self { seen }
    }

    /// Whether `mark` (read at `now`) is a pause asked for since the last one acted on.
    pub(super) fn fresh(&mut self, mark: Option<SystemTime>, now: SystemTime) -> bool {
        let Some(mark) = mark else { return false };
        if self.seen.is_some_and(|seen| mark <= seen) {
            return false;
        }
        self.seen = Some(mark);
        now.duration_since(mark).map_or(true, |age| age <= FRESH)
    }
}

/// Starts this process's watcher once, on the current tokio runtime (none: nothing to start).
pub(super) fn watch_once() {
    // test-hook-allow: not a test hook; one watcher per process, started by its first registration
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        runtime.spawn(async {
            let path = Path::new(PAUSING_FILE);
            let mut watch = MarkWatch::starting_at(mark_at(path));
            loop {
                tokio::time::sleep(LOOK_EVERY).await;
                if watch.fresh(mark_at(path), SystemTime::now()) {
                    let told = super::announce_registrations_pausing(ANNOUNCE_BOUND).await;
                    tracing::info!(
                        told,
                        "relay registrations: the pausing mark; told them the VM pauses"
                    );
                }
            }
        });
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: fn(u64) -> Duration = Duration::from_secs;

    #[test]
    fn each_new_mark_is_announced_once_and_an_old_one_never() {
        let t0 = SystemTime::UNIX_EPOCH + S(1_000_000);
        let mut watch = MarkWatch::starting_at(Some(t0));
        assert!(!watch.fresh(Some(t0), t0 + S(1)));
        assert!(!watch.fresh(None, t0 + S(1)));
        assert!(watch.fresh(Some(t0 + S(10)), t0 + S(10)));
        assert!(!watch.fresh(Some(t0 + S(10)), t0 + S(11)));
        assert!(!watch.fresh(Some(t0 + S(20)), t0 + S(20) + FRESH + S(1)));
        assert!(watch.fresh(Some(t0 + S(100)), t0 + S(100)));
        assert!(MarkWatch::starting_at(None).fresh(Some(t0), t0));
    }
}
