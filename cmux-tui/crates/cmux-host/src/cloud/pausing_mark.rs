//! The cmux host's own look at the platform's pausing mark.
//!
//! The platform writes [`PAUSING_FILE`] as root just before it asks the provider to pause
//! (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`). Until now the host heard of a
//! pause only from acpmux's `{"pausing":true}` line on the Auto mode socket; a guest whose acpmux
//! was down, busy or old kept the host's keep-alives open, and the far end's answer or idle close
//! woke the paused VM (cmuxterm-hq machine-resume-intact `wake_sockets`: `cmux/17604` to
//! `104.21.x.1:443`). This thread checks the mark every [`LOOK_EVERY`]; a mark newer than the last
//! one it saw, and fresh, runs the same hook the socket line runs ([`super::role::PAUSE_HOOK`]):
//! every Cloud poster's idle connection closes and none dials until the resume
//! (`HostEvent::Resumed`, `cloud_http::resumed`) or the gate's own bound.
//!
//! Leo, 2026-12-04: "be able to hang on to those network requests een with pause and stuff".

use std::path::{Path, PathBuf};
use std::sync::Once;
use std::time::{Duration, SystemTime};

/// The platform's pausing mark (root's `/run`, gone at reboot): its modification time is when
/// the pause was asked for.
pub const PAUSING_FILE: &str = "/run/cmux-pausing";
/// How often the thread looks at the mark.
pub const LOOK_EVERY: Duration = Duration::from_millis(250);
/// A mark older than this when first seen is an old pause's, not this one's.
pub const FRESH: Duration = Duration::from_secs(30);

/// The mark's time, if there is one.
fn mark_at(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Which marks were seen: a pause is acted on once.
#[derive(Debug, Default)]
pub struct MarkWatch {
    seen: Option<SystemTime>,
}

impl MarkWatch {
    /// Starts past the mark already at `path`: a mark from before this process is no pause of its.
    pub fn new(path: &Path) -> MarkWatch {
        MarkWatch { seen: mark_at(path) }
    }

    /// Whether `mark` is a pause to act on at `now`: newer than the last one seen, and fresh.
    pub fn fresh(&mut self, mark: Option<SystemTime>, now: SystemTime) -> bool {
        let Some(mark) = mark else { return false };
        if self.seen.is_some_and(|seen| mark <= seen) {
            return false;
        }
        self.seen = Some(mark);
        now.duration_since(mark).map_or(true, |age| age <= FRESH)
    }
}

static WATCH: Once = Once::new();

/// Starts the thread that runs `hook` on each fresh mark, once per process.
pub fn watch_once(hook: fn()) {
    WATCH.call_once(|| {
        let path = PathBuf::from(PAUSING_FILE);
        let spawned =
            std::thread::Builder::new().name("cmux-host-pausing-mark".to_owned()).spawn(move || {
                let mut watch = MarkWatch::new(&path);
                loop {
                    std::thread::sleep(LOOK_EVERY);
                    if watch.fresh(mark_at(&path), SystemTime::now()) {
                        eprintln!("cmux-host: cloud: pausing mark seen; Cloud links closed");
                        hook();
                    }
                }
            });
        if let Err(e) = spawned {
            eprintln!("cmux-host: cloud: pausing mark thread: {e}");
        }
    });
}
