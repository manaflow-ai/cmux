//! Memory stall shaped as PSI where the kernel's PSI is off (cmuxterm-hq RFD 0182 B1).
//!
//! Freestyle guests boot with `CONFIG_PSI_DEFAULT_DISABLED`, so `/proc/pressure/memory` is
//! absent and AutoSize's PSI rule never fires there (RFD 0133, RFD 0182 S4). Every kernel still
//! counts reclaim in `/proc/vmstat` ([`Reclaim`]). This module reads those counters once a
//! second and folds them into the shape PSI prints, `some` and `full` with `avg10`, `avg60` and
//! `avg300` in percent, so one rule reads either source:
//!
//! - a second is a `some` second when an allocation stalled on direct reclaim (an
//!   `allocstall_*` rise) or evicted pages were read back at [`REFAULT_PAGES_PER_SEC`] or more:
//!   the same test as `acpmux machine load --watch`'s `reclaim` event;
//! - a second is a `full` second when both happened: tasks stalled freeing memory while the
//!   working set thrashed, the state RFD 0182 T4 watched sit ~540 s with MemAvailable flat.
//!
//! The averages decay as the kernel's do (`kernel/sched/psi.c` `calc_avgs`): each update moves
//! the average toward the share of the elapsed time that stalled by `1 - exp(-dt / window)`.
//! It is an estimate: PSI counts the time tasks wait, these count seconds in which some did.
//!
//! Where the kernel has PSI (`/proc/pressure/memory` reads), its own numbers win and the
//! estimate is not used: on a 48-core host a single direct-reclaim stall somewhere in a second
//! marks the whole second stalled, so 2026-12-01 03:23Z a 48-core dedicated host read `some avg10` 96.6% here while
//! the kernel's PSI read 9.24% (RAM 78.6% available). Leo: "what full memory?"
//!
//! [`StallAverages`] is the whole estimate and is pure; [`start_global`] owns the one thread
//! (Linux only; one `/proc/pressure/memory` or `/proc/vmstat` read a second, tens of microseconds).

use crate::Reclaim;
use serde::{Deserialize, Serialize};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

/// How often the thread reads `/proc/vmstat`.
pub const INTERVAL: Duration = Duration::from_secs(1);
/// Refaults per second that count as a stalled second: 10 MiB of 4 KiB pages, as the watch's.
pub const REFAULT_PAGES_PER_SEC: u64 = 2560;
/// A gap longer than this between readings (a suspended VM, a stopped thread) is not folded in:
/// the next reading is a new baseline.
pub const MAX_GAP: Duration = Duration::from_secs(30);
/// PSI's windows, in seconds.
const WINDOWS: [f64; 3] = [10.0, 60.0, 300.0];

/// One line of PSI's shape, in percent of time (0..100).
#[derive(Debug, Default, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Avgs {
    pub avg10: f64,
    pub avg60: f64,
    pub avg300: f64,
}

impl Avgs {
    fn fold(&mut self, stalled_share: f64, dt_secs: f64) {
        let pct = stalled_share.clamp(0.0, 1.0) * 100.0;
        for (avg, window) in
            [&mut self.avg10, &mut self.avg60, &mut self.avg300].into_iter().zip(WINDOWS)
        {
            let keep = (-dt_secs / window).exp();
            *avg = *avg * keep + pct * (1.0 - keep);
        }
    }

    fn rounded(self) -> Self {
        let r = |v: f64| (v * 100.0).round() / 100.0;
        Self { avg10: r(self.avg10), avg60: r(self.avg60), avg300: r(self.avg300) }
    }
}

/// The estimate as `acpmux machine load --json` (`memStall`) and `daemon status` print it.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemStall {
    pub source: Source,
    pub some: Avgs,
    pub full: Avgs,
    /// Seconds of readings folded in since the thread started: `avg300` means little under 300.
    pub covered_secs: u64,
}

/// Where the estimate came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    /// The kernel's own PSI (`/proc/pressure/memory`).
    Psi,
    /// Estimated from `/proc/vmstat`'s reclaim counters, not the kernel's PSI.
    Vmstat,
}

fn parse_psi_line(line: &str) -> Option<Avgs> {
    let mut avg10: Option<f64> = None;
    let mut avg60: Option<f64> = None;
    let mut avg300: Option<f64> = None;
    for w in line.split_whitespace().skip(1) {
        let Some(rest) = w.strip_prefix("avg") else { continue };
        if avg10.is_none()
            && let Some(val) = rest.strip_prefix("10=")
            && let Ok(v) = val.parse::<f64>()
            && v.is_finite()
            && (0.0..=100.0).contains(&v)
        {
            avg10 = Some(v);
        } else if avg60.is_none()
            && let Some(val) = rest.strip_prefix("60=")
            && let Ok(v) = val.parse::<f64>()
            && v.is_finite()
            && (0.0..=100.0).contains(&v)
        {
            avg60 = Some(v);
        } else if avg300.is_none()
            && let Some(val) = rest.strip_prefix("300=")
            && let Ok(v) = val.parse::<f64>()
            && v.is_finite()
            && (0.0..=100.0).contains(&v)
        {
            avg300 = Some(v);
        }
        if avg10.is_some() && avg60.is_some() && avg300.is_some() {
            break;
        }
    }
    Some(Avgs { avg10: avg10?, avg60: avg60?, avg300: avg300? })
}

/// `/proc/pressure/memory` as a [`MemStall`] (`Source::Psi`): its `some` and `full` lines' avg10,
/// avg60 and avg300, already percent. None when either line is missing or malformed.
pub fn parse_psi(text: &str, covered_secs: u64) -> Option<MemStall> {
    let mut some: Option<Avgs> = None;
    let mut full: Option<Avgs> = None;
    for l in text.lines() {
        let first = l.split_whitespace().next();
        if some.is_none() && first == Some("some") {
            some = Some(parse_psi_line(l)?);
        } else if full.is_none() && first == Some("full") {
            full = Some(parse_psi_line(l)?);
        }
        if some.is_some() && full.is_some() {
            break;
        }
    }
    Some(MemStall { source: Source::Psi, some: some?, full: full?, covered_secs })
}

/// The pure estimator: feed it `(when, counters)` readings; read [`StallAverages::get`].
#[derive(Debug, Default, Clone, PartialEq)]
pub struct StallAverages {
    /// The kernel's PSI, when it reads: reported instead of the estimate.
    psi: Option<MemStall>,
    last: Option<(Instant, Reclaim)>,
    some: Avgs,
    full: Avgs,
    covered: Duration,
}

impl StallAverages {
    /// Folds in a reading taken at `at`. The first reading, one after a gap over [`MAX_GAP`] and
    /// one whose counters went down (a new boot) are baselines and change no average.
    pub fn push(&mut self, at: Instant, now: Reclaim) {
        let before = self.last.replace((at, now));
        let Some((then, before)) = before else { return };
        let dt = at.saturating_duration_since(then);
        if dt.is_zero()
            || dt > MAX_GAP
            || now.alloc_stalls < before.alloc_stalls
            || now.refaults < before.refaults
        {
            return;
        }
        let secs = dt.as_secs_f64();
        let stalled = now.alloc_stalls > before.alloc_stalls;
        let refaults_per_sec = now.refaults.saturating_sub(before.refaults) as f64 / secs;
        let thrashing = refaults_per_sec >= REFAULT_PAGES_PER_SEC as f64;
        self.some.fold(f64::from(u8::from(stalled || thrashing)), secs);
        self.full.fold(f64::from(u8::from(stalled && thrashing)), secs);
        self.covered = self.covered.saturating_add(dt);
    }

    /// Records the kernel's PSI reading; from then on [`StallAverages::get`] reports it.
    pub fn push_psi(&mut self, psi: MemStall) {
        self.psi = Some(psi);
    }

    /// The kernel's PSI when it was read, else the estimate; none before two readings a gap apart.
    pub fn get(&self) -> Option<MemStall> {
        if let Some(psi) = self.psi {
            return Some(psi);
        }
        (!self.covered.is_zero()).then(|| MemStall {
            source: Source::Vmstat,
            some: self.some.rounded(),
            full: self.full.rounded(),
            covered_secs: self.covered.as_secs(),
        })
    }
}

static GLOBAL: OnceLock<Mutex<StallAverages>> = OnceLock::new();

/// Starts the process's one reader thread (once; Linux only, elsewhere a no-op). The daemon
/// calls it at start so the averages are warm when `acpmux machine load` asks.
pub fn start_global() {
    #[cfg(target_os = "linux")]
    {
        let mut first = false;
        GLOBAL.get_or_init(|| {
            first = true;
            Mutex::new(StallAverages::default())
        });
        if first {
            let started = std::thread::Builder::new().name("cmux-mem-stall".into()).spawn(|| {
                use std::io::Read as _;
                let t0 = Instant::now();
                let mut psi_buf = [0u8; 512];
                let mut vmstat_buf: Vec<u8> = Vec::new();
                loop {
                    let psi = std::fs::File::open("/proc/pressure/memory")
                        .ok()
                        .and_then(|mut f| f.read(&mut psi_buf).ok())
                        .and_then(|n| psi_buf.get(..n))
                        .and_then(|b| std::str::from_utf8(b).ok())
                        .and_then(|s| parse_psi(s, t0.elapsed().as_secs()));
                    if let Some(psi) = psi {
                        if let Some(g) = GLOBAL.get() {
                            g.lock().unwrap_or_else(PoisonError::into_inner).push_psi(psi);
                        }
                        std::thread::sleep(INTERVAL);
                        continue;
                    }
                    let ok = std::fs::File::open("/proc/vmstat").ok().and_then(|mut f| {
                        vmstat_buf.clear();
                        if vmstat_buf.capacity() < 24 * 1024 {
                            vmstat_buf.reserve(24 * 1024 - vmstat_buf.capacity());
                        }
                        f.read_to_end(&mut vmstat_buf).ok()
                    });
                    if ok.is_none() {
                        // No `/proc/vmstat`: nothing will ever be read here.
                        return;
                    }
                    if let Ok(text) = std::str::from_utf8(&vmstat_buf)
                        && let Some(r) = crate::parse_vmstat_reclaim(text)
                        && let Some(g) = GLOBAL.get()
                    {
                        g.lock().unwrap_or_else(PoisonError::into_inner).push(Instant::now(), r);
                    }
                    std::thread::sleep(INTERVAL);
                }
            });
            drop(started);
        }
    }
}

/// The process's estimate; none when [`start_global`] never ran or has under two readings.
pub fn global() -> Option<MemStall> {
    GLOBAL.get()?.lock().unwrap_or_else(PoisonError::into_inner).get()
}

#[cfg(test)]
#[path = "mem_stall_tests.rs"]
mod tests;
