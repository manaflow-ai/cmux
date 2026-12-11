//! Time that goes on while the machine sleeps, for the brain's timers.
//!
//! A std `Instant`, and so `Receiver::recv_timeout`, stands still while the
//! machine sleeps (CLOCK_UPTIME_RAW on macOS, CLOCK_MONOTONIC on Linux). The
//! brain's wakes, follow-ups and automations are wall-clock times, so a wait
//! on an `Instant` ran late by every minute the Mac slept. On 2026-12-02 the
//! Chief called `sleep(300)` at 20:44:21; the lid closed at 20:45:20 and
//! opened at 20:52:26. The wake fired at 20:52:26 only because an input came
//! at wake; with none, the wait had about 4 more minutes of awake time to go.
//! Its note then said "the host was not running", though the host ran the
//! whole time: the Mac was asleep.
//!
//! [`Timer`] is a one-shot timer on the clock that counts sleep (a kqueue
//! timer with NOTE_MACH_CONTINUOUS_TIME on macOS, a CLOCK_BOOTTIME timerfd on
//! Linux): a deadline the machine slept through fires as it wakes. One thread
//! blocks on it and calls the brain back; nothing polls. [`slept_ms`] reads
//! how long the machine has slept since it booted, so a late wake can say
//! why it is late ([`late_reason`]).

use std::io;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// How long the machine has slept since it booted, in ms: the clock that
/// counts sleep less the one that does not. 0 where neither is known.
pub fn slept_ms() -> u64 {
    #[cfg(target_vendor = "apple")]
    let (with_sleep, without) = (libc::CLOCK_MONOTONIC_RAW, libc::CLOCK_UPTIME_RAW);
    #[cfg(target_os = "linux")]
    let (with_sleep, without) = (libc::CLOCK_BOOTTIME, libc::CLOCK_MONOTONIC);
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    {
        // The clock that counts sleep is read first: time between the two
        // reads then makes the difference smaller, never invents sleep.
        let Some(total) = read_ms(with_sleep) else {
            return 0;
        };
        let Some(awake) = read_ms(without) else {
            return 0;
        };
        total.saturating_sub(awake)
    }
    #[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
    0
}

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
fn read_ms(clock: libc::clockid_t) -> Option<u64> {
    let mut time = std::mem::MaybeUninit::<libc::timespec>::uninit();
    // SAFETY: time is a writable timespec; it is read only after the call
    // succeeded and initialized it.
    if unsafe { libc::clock_gettime(clock, time.as_mut_ptr()) } != 0 {
        return None;
    }
    // SAFETY: the successful call initialized time.
    let time = unsafe { time.assume_init() };
    let secs = u64::try_from(time.tv_sec).ok()?;
    let nanos = u64::try_from(time.tv_nsec).ok()?;
    Some(secs.saturating_mul(1000).saturating_add(nanos / 1_000_000))
}

/// The sleeps the brain has seen, as wall-clock spans (ms since the epoch).
/// Each read of the sleep clock that grew by a second or more adds the span
/// that ends at that read; the newest few are kept. The end is the read, not
/// the wake: the brain reads at each input and at its timer's tick, which
/// comes as the Mac wakes when a deadline passed during the sleep, so a span
/// that explains a late wake ends at that wake. Another read may come later
/// than the wake and move its span later by that much.
#[derive(Default)]
pub struct Sleeps {
    /// The sleep clock at the last read; None before the first.
    seen: Option<u64>,
    spans: std::collections::VecDeque<(u64, u64)>,
}

/// The sleep spans kept: enough to explain any wake late across a night.
const SPANS_KEPT: usize = 16;

impl Sleeps {
    /// Reads `slept` (the sleep clock, ms) at wall time `now_ms`. The first
    /// read only sets the base: sleep before the host started is not its.
    pub fn observe(&mut self, slept: u64, now_ms: u64) {
        let before = self.seen;
        self.seen = Some(before.map_or(slept, |b| b.max(slept)));
        let Some(seen) = before else {
            return;
        };
        let grew = slept.saturating_sub(seen);
        if grew < 1000 {
            return;
        }
        self.spans.push_back((now_ms.saturating_sub(grew), now_ms));
        while self.spans.len() > SPANS_KEPT {
            self.spans.pop_front();
        }
    }

    pub fn spans(&self) -> impl Iterator<Item = (u64, u64)> + '_ {
        self.spans.iter().copied()
    }
}

/// Why something due at `due_ms` comes only at `now_ms` (wall clock, ms): the
/// machine slept through most of the delay, or the host started after it was
/// due, or else the host's loop was held up while it ran awake.
pub fn late_reason(
    due_ms: u64,
    now_ms: u64,
    host_started_ms: u64,
    sleeps: impl Iterator<Item = (u64, u64)>,
) -> String {
    let late = now_ms.saturating_sub(due_ms);
    let mut asleep = 0;
    let mut span: Option<(u64, u64)> = None;
    for (from, to) in sleeps {
        let overlap = to.min(now_ms).saturating_sub(from.max(due_ms));
        if overlap == 0 {
            continue;
        }
        asleep += overlap;
        span = Some(match span {
            Some((a, b)) => (a.min(from), b.max(to)),
            None => (from, to),
        });
    }
    match span {
        Some((from, to)) if asleep * 2 >= late => {
            format!("this Mac was asleep from {} to {}", clock(from), clock(to))
        }
        _ if due_ms < host_started_ms => format!(
            "the Chief was not running then (it started at {})",
            clock(host_started_ms)
        ),
        _ => "the Chief was running and the Mac awake, but its loop was held up".to_owned(),
    }
}

/// `20:52`, local time.
fn clock(ms: u64) -> String {
    chrono::DateTime::from_timestamp_millis(ms as i64)
        .map(|t| t.with_timezone(&chrono::Local).format("%H:%M").to_string())
        .unwrap_or_default()
}

/// A one-shot timer on the clock that counts sleep. [`Timer::arm`] replaces
/// the deadline; when it passes (or the machine wakes past it) the timer's
/// thread calls `fire`. Dropping the timer ends the thread.
pub struct Timer {
    inner: Arc<Inner>,
}

struct Inner {
    os: os::Clock,
    stop: AtomicBool,
}

impl Timer {
    /// Starts the timer's thread. `fire` returns false once nobody listens:
    /// the thread ends. Err where the platform has no such clock. `log`
    /// hears when the thread ends on an error (the brain's awake-clock
    /// backstop then keeps its timers going).
    pub fn start(
        fire: impl Fn() -> bool + Send + 'static,
        log: Arc<dyn Fn(&str) + Send + Sync>,
    ) -> io::Result<Timer> {
        let inner = Arc::new(Inner {
            os: os::Clock::new()?,
            stop: AtomicBool::new(false),
        });
        let waiter = inner.clone();
        std::thread::Builder::new()
            .name("chief-sleep-clock".into())
            .spawn(move || {
                loop {
                    let waited = waiter.os.wait();
                    if waiter.stop.load(Ordering::SeqCst) {
                        return;
                    }
                    if let Err(e) = waited {
                        log(&format!(
                            "the timer that counts sleep stopped ({e}): a wake due while the Mac sleeps comes late"
                        ));
                        return;
                    }
                    if !fire() {
                        return;
                    }
                }
            })?;
        Ok(Timer { inner })
    }

    /// Fires once `after` passes on the clock that counts sleep, replacing
    /// any earlier deadline.
    pub fn arm(&self, after: Duration) -> io::Result<()> {
        self.inner.os.arm(after.max(Duration::from_nanos(1)))
    }

    /// No deadline: the timer does not fire until it is armed again.
    pub fn disarm(&self) -> io::Result<()> {
        self.inner.os.disarm()
    }
}

impl Drop for Timer {
    fn drop(&mut self) {
        self.inner.stop.store(true, Ordering::SeqCst);
        // Wakes the thread, which sees `stop` and ends.
        let _ = self.inner.os.arm(Duration::from_nanos(1));
    }
}

#[cfg(target_vendor = "apple")]
mod os {
    use std::io;
    use std::mem::MaybeUninit;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::time::Duration;

    /// A kqueue holding one EVFILT_TIMER (cmux-server's deadline/darwin.rs
    /// uses the same flags for its continuous deadlines).
    pub struct Clock(OwnedFd);

    const IDENT: u64 = 1;

    impl Clock {
        pub fn new() -> io::Result<Self> {
            // SAFETY: no pointers; Darwin makes kqueues close-on-exec.
            let fd = unsafe { libc::kqueue() };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: the successful call returned a new fd this owns alone.
            Ok(Self(unsafe { OwnedFd::from_raw_fd(fd) }))
        }

        fn change(&self, flags: u16, after: Duration) -> io::Result<()> {
            let nanos = i64::try_from(after.as_nanos()).unwrap_or(i64::MAX);
            // NOTE_MACH_CONTINUOUS_TIME: the interval counts time asleep, so
            // a deadline the Mac slept through fires as it wakes.
            let change = libc::kevent64_s {
                ident: IDENT,
                filter: libc::EVFILT_TIMER,
                flags,
                fflags: libc::NOTE_NSECONDS | libc::NOTE_MACH_CONTINUOUS_TIME,
                data: nanos,
                udata: 0,
                ext: [0; 2],
            };
            // SAFETY: one initialized change and no output entries: this
            // registers (or removes) the timer without waiting.
            let result = unsafe {
                libc::kevent64(
                    self.0.as_raw_fd(),
                    &change,
                    1,
                    std::ptr::null_mut(),
                    0,
                    0,
                    std::ptr::null(),
                )
            };
            if result < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(())
            }
        }

        /// EV_ADD on the one ident replaces its deadline.
        pub fn arm(&self, after: Duration) -> io::Result<()> {
            self.change(libc::EV_ADD | libc::EV_ENABLE | libc::EV_ONESHOT, after)
        }

        pub fn disarm(&self) -> io::Result<()> {
            match self.change(libc::EV_DELETE, Duration::ZERO) {
                // Not armed, or it fired already (one-shot).
                Err(e) if e.raw_os_error() == Some(libc::ENOENT) => Ok(()),
                other => other,
            }
        }

        /// Blocks until the timer fires.
        pub fn wait(&self) -> io::Result<()> {
            let mut event = MaybeUninit::<libc::kevent64_s>::uninit();
            loop {
                // SAFETY: one writable event, read only when the call says
                // it wrote one; a null timeout blocks.
                let result = unsafe {
                    libc::kevent64(
                        self.0.as_raw_fd(),
                        std::ptr::null(),
                        0,
                        event.as_mut_ptr(),
                        1,
                        0,
                        std::ptr::null(),
                    )
                };
                if result < 0 {
                    let error = io::Error::last_os_error();
                    if error.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(error);
                }
                if result == 1 {
                    return Ok(());
                }
            }
        }
    }
}

#[cfg(target_os = "linux")]
mod os {
    use std::io;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::time::Duration;

    /// A CLOCK_BOOTTIME timerfd: it counts time suspended.
    pub struct Clock(OwnedFd);

    impl Clock {
        pub fn new() -> io::Result<Self> {
            // SAFETY: no pointers.
            let fd = unsafe { libc::timerfd_create(libc::CLOCK_BOOTTIME, libc::TFD_CLOEXEC) };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: the successful call returned a new fd this owns alone.
            Ok(Self(unsafe { OwnedFd::from_raw_fd(fd) }))
        }

        fn set(&self, after: Duration) -> io::Result<()> {
            let spec = libc::itimerspec {
                it_interval: libc::timespec {
                    tv_sec: 0,
                    tv_nsec: 0,
                },
                it_value: libc::timespec {
                    tv_sec: libc::time_t::try_from(after.as_secs()).unwrap_or(libc::time_t::MAX),
                    tv_nsec: after.subsec_nanos() as _,
                },
            };
            // SAFETY: spec is initialized; the old value is not asked for.
            let result = unsafe {
                libc::timerfd_settime(self.0.as_raw_fd(), 0, &spec, std::ptr::null_mut())
            };
            if result < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(())
            }
        }

        pub fn arm(&self, after: Duration) -> io::Result<()> {
            self.set(after)
        }

        /// A zero value disarms a timerfd.
        pub fn disarm(&self) -> io::Result<()> {
            self.set(Duration::ZERO)
        }

        /// Blocks until the timer fires.
        pub fn wait(&self) -> io::Result<()> {
            let mut count = [0u8; 8];
            loop {
                // SAFETY: count is 8 writable bytes, the size a timerfd read
                // needs.
                let result = unsafe {
                    libc::read(self.0.as_raw_fd(), count.as_mut_ptr().cast(), count.len())
                };
                if result < 0 {
                    let error = io::Error::last_os_error();
                    if error.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(error);
                }
                return Ok(());
            }
        }
    }
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
mod os {
    use std::io;
    use std::time::Duration;

    pub struct Clock;

    impl Clock {
        pub fn new() -> io::Result<Self> {
            Err(io::ErrorKind::Unsupported.into())
        }
        pub fn arm(&self, _: Duration) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }
        pub fn disarm(&self) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }
        pub fn wait(&self) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }
    }
}
