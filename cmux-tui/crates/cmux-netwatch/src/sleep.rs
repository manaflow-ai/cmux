//! A wake from sleep, seen by two clocks: one counts the time this computer sleeps, one does
//! not. The difference is the time it has slept since it booted. The watch thread reads it each
//! time it wakes for any reason (a kernel message, a settle or hold timeout, the Linux wake
//! clock). When it grew, the computer slept in between: a change, whatever the addresses are.
//! No timer and no polling: a wake on macOS almost always brings kernel network events (Wi-Fi's
//! link comes up), and the thread reads the clocks then.

use std::time::Duration;

use super::{Read, Source};

/// How much longer the time asleep must be than at the last look to count as a sleep. The two
/// clocks are read one after the other, so the difference moves by a few microseconds without
/// any sleep; no connection dies in a sleep shorter than this.
pub const SLEPT: Duration = Duration::from_secs(1);

/// The time asleep at the last look, to tell a sleep since.
#[derive(Debug)]
pub struct Sleep {
    last: Option<Duration>,
}

impl Sleep {
    pub fn new(asleep: Option<Duration>) -> Self {
        Self { last: asleep }
    }

    /// Whether the computer slept since the last look: `asleep` (read now) is more than
    /// [`SLEPT`] past the last reading. Each look moves the baseline, so one sleep counts once.
    pub fn slept(&mut self, asleep: Option<Duration>) -> bool {
        let slept = matches!(
            (self.last, asleep),
            (Some(last), Some(now)) if now.saturating_sub(last) > SLEPT
        );
        if asleep.is_some() {
            self.last = asleep;
        }
        slept
    }
}

/// The time this computer has slept since it booted: macOS `CLOCK_MONOTONIC_RAW` (counts sleep)
/// less `CLOCK_UPTIME_RAW` (does not); Linux `CLOCK_BOOTTIME` less `CLOCK_MONOTONIC`. None when a
/// clock cannot be read, or on another system.
pub fn asleep() -> Option<Duration> {
    #[cfg(target_os = "macos")]
    let (counts, skips) = (libc::CLOCK_MONOTONIC_RAW, libc::CLOCK_UPTIME_RAW);
    #[cfg(target_os = "linux")]
    let (counts, skips) = (libc::CLOCK_BOOTTIME, libc::CLOCK_MONOTONIC);
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        Some(clock(counts)?.saturating_sub(clock(skips)?))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn clock(id: libc::clockid_t) -> Option<Duration> {
    let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `now` is a valid out pointer for one timespec.
    if unsafe { libc::clock_gettime(id, &mut now) } != 0 {
        return None;
    }
    Some(Duration::new(u64::try_from(now.tv_sec).ok()?, u32::try_from(now.tv_nsec).ok()?))
}

/// A source for [`super::NetworkWatch::replay_time_asleep`]: each reading after the first is one
/// wake of the watch thread with nothing to read; it ends when the readings run out.
pub struct Replay<I: Iterator<Item = Duration>> {
    readings: std::iter::Peekable<I>,
}

impl<I: Iterator<Item = Duration>> Replay<I> {
    pub fn new(readings: I) -> Self {
        Self { readings: readings.peekable() }
    }
}

impl<I: Iterator<Item = Duration>> Source for Replay<I> {
    fn read(&mut self, _: &mut [u8], _: Option<Duration>) -> Read {
        if self.readings.peek().is_some() { Read::Quiet } else { Read::Ended }
    }

    fn asleep(&mut self) -> Option<Duration> {
        self.readings.next()
    }
}
