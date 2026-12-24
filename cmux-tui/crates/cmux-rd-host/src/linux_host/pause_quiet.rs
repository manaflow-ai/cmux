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
//! (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`). The host watches `/run` (and its
//! identity/consent dirs) via Linux `inotify` multiplexed with the hub WebSocket in `poll(2)`,
//! falling back to [`LOOK_EVERY`] only if `inotify` cannot be initialized; a mark newer than the
//! one it last saw closes the socket, and the host opens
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
pub(crate) const LOOK_EVERY: Duration = Duration::from_millis(50);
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

/// Which watched filesystem locations received an `inotify` event since the last drain.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(super) struct WatchEvents {
    pub pause: bool,
    pub dir: bool,
    pub join: bool,
}

const PAUSE_MASK: u32 = libc::IN_CREATE
    | libc::IN_CLOSE_WRITE
    | libc::IN_MOVED_TO
    | libc::IN_ATTRIB
    | libc::IN_MODIFY
    | libc::IN_DELETE_SELF
    | libc::IN_MOVE_SELF;

const DIR_MASK: u32 = PAUSE_MASK | libc::IN_MOVED_FROM | libc::IN_DELETE;

/// Linux `inotify` watcher for the pausing mark (`/run`), desktop identity/consent directory,
/// and optional joined `acpmux` home. Multiplexed with the hub WebSocket via `recv_or_wake` so an
/// idle host sleeps until the next keepalive ping instead of polling at 20 Hz.
pub(super) struct HostWatch {
    fd: Option<std::os::fd::OwnedFd>,
    pause_dir: Option<std::path::PathBuf>,
    pause_name: Vec<u8>,
    pause_wd: Option<libc::c_int>,
    dir: std::path::PathBuf,
    dir_wd: Option<libc::c_int>,
    join_dir: Option<std::path::PathBuf>,
    join_wd: Option<libc::c_int>,
}

fn add_watch(fd: libc::c_int, dir: &Path, mask: u32) -> Option<libc::c_int> {
    use std::os::unix::ffi::OsStrExt as _;
    let cstr = std::ffi::CString::new(dir.as_os_str().as_bytes()).ok()?;
    // SAFETY: `fd` is a valid inotify descriptor and `cstr` is NUL-terminated.
    let wd = unsafe { libc::inotify_add_watch(fd, cstr.as_ptr(), mask) };
    (wd >= 0).then_some(wd)
}

impl HostWatch {
    pub(super) fn new(pausing: &Path, dir: &Path, join_dir: Option<&Path>) -> Self {
        use std::os::fd::FromRawFd as _;
        use std::os::unix::ffi::OsStrExt as _;
        let pause_dir =
            pausing.parent().filter(|p| !p.as_os_str().is_empty()).map(Path::to_path_buf);
        let pause_name = pausing.file_name().map(|n| n.as_bytes().to_vec()).unwrap_or_default();
        // SAFETY: valid flags; returns a fresh fd or -1.
        let raw = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if raw < 0 {
            return Self {
                fd: None,
                pause_dir,
                pause_name,
                pause_wd: None,
                dir: dir.to_path_buf(),
                dir_wd: None,
                join_dir: join_dir.map(Path::to_path_buf),
                join_wd: None,
            };
        }
        // SAFETY: `raw` is a newly created fd owned exclusively by this struct.
        let fd = unsafe { std::os::fd::OwnedFd::from_raw_fd(raw) };
        let pause_wd = pause_dir.as_deref().and_then(|d| add_watch(raw, d, PAUSE_MASK));
        let dir_wd = add_watch(raw, dir, DIR_MASK);
        let join_wd = join_dir.and_then(|d| add_watch(raw, d, DIR_MASK));
        Self {
            fd: Some(fd),
            pause_dir,
            pause_name,
            pause_wd,
            dir: dir.to_path_buf(),
            dir_wd,
            join_dir: join_dir.map(Path::to_path_buf),
            join_wd,
        }
    }

    pub(super) fn raw_fd(&self) -> Option<std::os::fd::RawFd> {
        use std::os::fd::AsRawFd as _;
        if self.pause_wd.is_none() && self.dir_wd.is_none() && self.join_wd.is_none() {
            return None;
        }
        self.fd.as_ref().map(|f| f.as_raw_fd())
    }

    pub(super) fn watches_pause(&self) -> bool {
        self.pause_wd.is_some()
    }

    pub(super) fn watches_identity(&self) -> bool {
        self.dir_wd.is_some() && (self.join_dir.is_none() || self.join_wd.is_some())
    }

    pub(super) fn identity_every(&self, fallback: Duration, sweep: Duration) -> Duration {
        if self.watches_identity() {
            sweep
        } else {
            fallback
        }
    }

    /// How long `hold_socket` can sleep waiting on the hub WebSocket + inotify descriptor.
    pub(super) fn next_timeout(
        &self,
        serving: bool,
        until_ping: Duration,
        until_identity: Duration,
        until_consent: Duration,
    ) -> Duration {
        let mut wait = until_ping;
        if !self.watches_identity() {
            wait = wait.min(until_identity);
        }
        if serving {
            wait = wait.min(until_consent);
        }
        if !self.watches_pause() {
            wait = wait.min(LOOK_EVERY);
        }
        wait
    }

    /// Drains all queued `inotify` events without blocking and re-arms any replaced directory.
    pub(super) fn drain(&mut self) -> WatchEvents {
        use std::os::fd::AsRawFd as _;
        let Some(fd) = self.fd.as_ref().map(|f| f.as_raw_fd()) else {
            return WatchEvents::default();
        };
        #[repr(C, align(8))]
        struct Buf([u8; 4096]);
        let mut buf = Buf([0u8; 4096]);
        let mut events = WatchEvents::default();
        let mut rearm_pause = false;
        let mut rearm_dir = false;
        let mut rearm_join = false;
        let header_size = std::mem::size_of::<libc::inotify_event>();
        loop {
            // SAFETY: `fd` is our live non-blocking inotify fd and `buf` is valid for writes.
            let n = unsafe { libc::read(fd, buf.0.as_mut_ptr().cast(), buf.0.len()) };
            if n <= 0 {
                break;
            }
            let len = n as usize;
            let mut offset = 0usize;
            while offset + header_size <= len {
                // SAFETY: `offset + header_size <= len` and `read_unaligned` handles any alignment.
                let ev = unsafe {
                    std::ptr::read_unaligned(
                        buf.0.as_ptr().add(offset).cast::<libc::inotify_event>(),
                    )
                };
                let name_len = ev.len as usize;
                let step = header_size.saturating_add(name_len);
                if offset.saturating_add(step) > len {
                    break;
                }
                if (ev.mask & libc::IN_Q_OVERFLOW) != 0 {
                    events = WatchEvents { pause: true, dir: true, join: true };
                    offset += step;
                    continue;
                }
                let self_gone =
                    (ev.mask & (libc::IN_DELETE_SELF | libc::IN_MOVE_SELF | libc::IN_IGNORED)) != 0;
                if self.pause_wd == Some(ev.wd) {
                    let name_bytes =
                        buf.0.get(offset + header_size..offset + step).unwrap_or_default();
                    let name_end =
                        name_bytes.iter().position(|&b| b == 0).unwrap_or(name_bytes.len());
                    let matched =
                        name_bytes.get(..name_end).is_some_and(|n| n == self.pause_name.as_slice());
                    if matched || self_gone {
                        events.pause = true;
                    }
                    if self_gone {
                        rearm_pause = true;
                    }
                } else if self.dir_wd == Some(ev.wd) {
                    events.dir = true;
                    if self_gone {
                        rearm_dir = true;
                    }
                } else if self.join_wd == Some(ev.wd) {
                    events.join = true;
                    if self_gone {
                        rearm_join = true;
                    }
                }
                offset += step;
            }
        }
        if rearm_pause {
            self.pause_wd = self.pause_dir.as_deref().and_then(|d| add_watch(fd, d, PAUSE_MASK));
        }
        if rearm_dir {
            self.dir_wd = add_watch(fd, &self.dir, DIR_MASK);
        }
        if rearm_join {
            self.join_wd = self.join_dir.as_deref().and_then(|d| add_watch(fd, d, DIR_MASK));
        }
        events
    }
}

/// Tracks the `hold_socket` wake schedule alongside [`HostWatch`] so an idle host sleeps the
/// full keepalive interval instead of polling at 20 Hz.
pub(super) struct HostLoop {
    watch: HostWatch,
    events: WatchEvents,
    last_ping: Instant,
    last_consent: Instant,
    last_identity: Instant,
    ping_every: Duration,
    consent_every: Duration,
    identity_fallback: Duration,
}

impl HostLoop {
    pub(super) fn new(
        pausing: &Path,
        dir: &Path,
        join_dir: Option<&Path>,
        ping_every: Duration,
        consent_every: Duration,
        identity_fallback: Duration,
    ) -> Self {
        let now = Instant::now();
        Self {
            watch: HostWatch::new(pausing, dir, join_dir),
            events: WatchEvents { pause: true, dir: false, join: false },
            last_ping: now,
            last_consent: now,
            last_identity: now,
            ping_every,
            consent_every,
            identity_fallback,
        }
    }

    pub(super) fn identity_due(&mut self) -> bool {
        let every = self.watch.identity_every(self.identity_fallback, self.ping_every);
        if self.events.dir || self.events.join || self.last_identity.elapsed() >= every {
            self.last_identity = Instant::now();
            true
        } else {
            false
        }
    }

    pub(super) fn consent_due(&mut self, serving: bool) -> bool {
        if serving && (self.events.dir || self.last_consent.elapsed() >= self.consent_every) {
            self.last_consent = Instant::now();
            true
        } else {
            false
        }
    }

    pub(super) fn pause_due(&self) -> bool {
        self.events.pause
            || !self.watch.watches_pause()
            || self.last_ping.elapsed() >= self.ping_every
    }

    pub(super) fn ping_due(&mut self) -> bool {
        if self.last_ping.elapsed() >= self.ping_every {
            self.last_ping = Instant::now();
            true
        } else {
            false
        }
    }

    pub(super) fn recv(
        &mut self,
        ws: &mut cmux_hub_host::net::WebSocket,
        serving: bool,
    ) -> crate::Res<Option<cmux_hub_host::net::Message>> {
        let id_every = self.watch.identity_every(self.identity_fallback, self.ping_every);
        let wait = self.watch.next_timeout(
            serving,
            self.ping_every.saturating_sub(self.last_ping.elapsed()),
            id_every.saturating_sub(self.last_identity.elapsed()),
            self.consent_every.saturating_sub(self.last_consent.elapsed()),
        );
        let msg = match self.watch.raw_fd() {
            Some(fd) => ws.recv_or_wake(wait, fd)?,
            None => ws.recv(wait)?,
        };
        self.events = self.watch.drain();
        Ok(msg)
    }
}

#[cfg(test)]
#[path = "pause_quiet_tests.rs"]
mod tests;
