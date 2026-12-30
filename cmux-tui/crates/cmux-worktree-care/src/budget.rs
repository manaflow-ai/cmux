//! The disk budget: keep the home volume under [`TARGET`] used. Pure math
//! and one small file.
//!
//! - A sample (used bytes, total bytes, time) is recorded per pass and on a
//!   cheap tick into a bounded ring file in the store folder.
//! - The fill rate is a least-squares slope of used bytes over the last
//!   day of samples, given only once they span [`MIN_SPAN_MS`] and only
//!   while the disk still rises over the last [`RECENT_MS`].
//! - The forecast is the hours until the disk crosses the budget and the
//!   critical share at that rate. A crossing of the budget within one pass
//!   spacing counts as pressure now: act before trouble.
//! - A pass under budget pressure keeps removing, largest first, until the
//!   projected usage is under the share where pressure starts
//!   ([`Projection`]), then stops.

use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::policy::{Pressure, Settings};

const MINUTE_MS: u64 = 60 * 1000;
const HOUR_MS: u64 = 60 * MINUTE_MS;

/// The share of the volume the budget keeps free of use: under 75% used.
pub const TARGET: f64 = 0.75;
/// Samples kept: a week at one every five minutes.
pub const MAX_SAMPLES: usize = 2016;
/// The window the fill rate looks at.
pub const WINDOW_MS: u64 = 24 * HOUR_MS;
/// Fewer samples than this, or a span shorter than [`MIN_SPAN_MS`], give no rate.
const MIN_SAMPLES: usize = 3;
/// A rate needs hours of samples, not one write burst. 2026-11-29: the
/// disk-pressure reds' writer rates (4.8, 6.1, 15 GB/day) came from fits
/// over 2 or 3 points a few hours apart.
const MIN_SPAN_MS: u64 = 6 * HOUR_MS;
/// A disk whose used bytes have not risen over this last stretch is flat
/// now, whatever the day's slope says: no rate.
const RECENT_MS: u64 = 6 * HOUR_MS;
const FILE: &str = "disk-samples.jsonl";

/// One reading of the volume.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Sample {
    pub at_ms: u64,
    pub used: u64,
    pub total: u64,
}

impl Sample {
    pub fn fraction(&self) -> f64 {
        if self.total == 0 { 0.0 } else { self.used as f64 / self.total as f64 }
    }
}

/// The ring file of samples in the store folder.
#[derive(Debug, Clone)]
pub struct Samples {
    path: PathBuf,
}

impl Samples {
    pub fn in_dir(dir: &Path) -> Self {
        Self { path: dir.join(FILE) }
    }

    /// Every sample on file, oldest first. A line that does not parse is skipped.
    pub fn load(&self) -> Vec<Sample> {
        let Ok(text) = std::fs::read_to_string(&self.path) else { return Vec::new() };
        let mut samples: Vec<Sample> =
            text.lines().filter_map(|line| serde_json::from_str(line).ok()).collect();
        samples.sort_by_key(|s| s.at_ms);
        samples
    }

    /// Appends `sample`; past twice [`MAX_SAMPLES`] lines the file is
    /// rewritten with the newest [`MAX_SAMPLES`]. A sample less than a
    /// minute after the last is not kept (a tick and a pass together).
    pub fn record(&self, sample: Sample) -> Result<(), String> {
        let mut samples = self.load();
        if samples.last().is_some_and(|last| sample.at_ms.saturating_sub(last.at_ms) < MINUTE_MS)
            && samples.last().is_some_and(|last| last.at_ms <= sample.at_ms)
        {
            return Ok(());
        }
        if samples.len() >= 2 * MAX_SAMPLES {
            samples.push(sample);
            let keep = samples.len().saturating_sub(MAX_SAMPLES);
            let kept = samples.get(keep..).unwrap_or_default();
            let mut buf = Vec::with_capacity(kept.len().saturating_mul(64));
            for s in kept {
                if serde_json::to_writer(&mut buf, s).is_ok() {
                    buf.push(b'\n');
                }
            }
            let temporary = self.path.with_extension("tmp");
            std::fs::write(&temporary, &buf)
                .map_err(|e| format!("{}: {e}", temporary.display()))?;
            return std::fs::rename(&temporary, &self.path)
                .map_err(|e| format!("{}: {e}", self.path.display()));
        }
        let line = serde_json::to_string(&sample).map_err(|e| e.to_string())?;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .map_err(|e| format!("{}: {e}", self.path.display()))?;
        writeln!(file, "{line}").map_err(|e| format!("{}: {e}", self.path.display()))
    }
}

/// How fast the volume fills, and when it crosses the lines.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Forecast {
    /// Bytes per hour; `None` without enough samples. Never negative.
    pub fill_bytes_per_hour: Option<f64>,
    /// Hours until the budget share is used (0 when it already is); `None`
    /// when the disk is not filling.
    pub hours_to_target: Option<f64>,
    /// Hours until 90% is used.
    pub hours_to_critical: Option<f64>,
    pub samples: usize,
}

/// Bytes per hour the volume fills, from the samples in the last
/// [`WINDOW_MS`] before `now_ms`: the least-squares slope of used bytes.
/// `None` for fewer than 3 samples, under [`MIN_SPAN_MS`] of them, or a
/// disk whose slope over the last [`RECENT_MS`] is not rising (flat now).
///
/// The slope is of used bytes, drops included. Before 2026-11-29 it was of
/// the running sum of rises, so a disk the pressure pass kept level (fill
/// 15 GB, pass frees 15 GB) read as filling at its gross write rate. Over
/// that day's NOW host_disk samples (99 hosts, ~30 min apart) the old fit
/// raised budget pressure ("predicted") 149 times, 78 of them on a disk
/// that did not cross 75% within the next 6 h, and forecast 90% within a
/// day 595 times (335 false); this fit: 13 (6) and 54 (18).
pub fn fill_rate(samples: &[Sample], now_ms: u64) -> Option<f64> {
    let rate = slope(samples, now_ms.saturating_sub(WINDOW_MS), now_ms, MIN_SPAN_MS)?;
    let recent = slope(samples, now_ms.saturating_sub(RECENT_MS), now_ms, RECENT_MS / 2)?;
    (recent > 0.0).then_some(rate.max(0.0))
}

/// Least-squares slope, bytes per hour, of the samples in `start..=end`;
/// `None` under [`MIN_SAMPLES`] or a span under `min_span_ms`.
fn slope(samples: &[Sample], start: u64, end: u64, min_span_ms: u64) -> Option<f64> {
    let mut first_at: Option<u64> = None;
    let mut last_at = 0u64;
    let mut count = 0usize;
    let mut sum_x = 0.0f64;
    let mut sum_y = 0.0f64;
    for s in samples {
        if s.at_ms < start || s.at_ms > end {
            continue;
        }
        let t0 = *first_at.get_or_insert(s.at_ms);
        last_at = s.at_ms;
        count += 1;
        sum_x += s.at_ms.saturating_sub(t0) as f64 / (HOUR_MS as f64);
        sum_y += s.used as f64;
    }
    let t0 = first_at?;
    if count < MIN_SAMPLES || last_at.saturating_sub(t0) < min_span_ms {
        return None;
    }
    let n = count as f64;
    let mean_x = sum_x / n;
    let mean_y = sum_y / n;
    let mut variance = 0.0f64;
    let mut covariance = 0.0f64;
    for s in samples {
        if s.at_ms < start || s.at_ms > end {
            continue;
        }
        let dx = s.at_ms.saturating_sub(t0) as f64 / (HOUR_MS as f64) - mean_x;
        let dy = s.used as f64 - mean_y;
        variance += dx * dx;
        covariance += dx * dy;
    }
    if variance <= f64::EPSILON {
        return None;
    }
    Some(covariance / variance)
}

/// Hours until `fraction` of `total` is used, given `used` now and a fill
/// rate: 0 when already there, `None` when the disk is not filling.
pub fn hours_until(fraction: f64, used: u64, total: u64, rate: Option<f64>) -> Option<f64> {
    let line = fraction * total as f64;
    if used as f64 >= line {
        return Some(0.0);
    }
    let rate = rate.filter(|rate| *rate > 0.0)?;
    Some((line - used as f64) / rate)
}

/// The forecast at `now`: the newest sample stands for the volume now.
pub fn forecast(samples: &[Sample], now_ms: u64, used: u64, total: u64) -> Forecast {
    let rate = fill_rate(samples, now_ms);
    Forecast {
        fill_bytes_per_hour: rate,
        hours_to_target: hours_until(TARGET, used, total, rate),
        hours_to_critical: hours_until(0.90, used, total, rate),
        samples: samples.len(),
    }
}

/// The least time between two automatic passes at `used_fraction`: 6 hours
/// under 70%, 30 minutes from 70%, 10 minutes from 80%, 3 minutes from 90%.
pub fn spacing_ms(used_fraction: f64) -> u64 {
    if used_fraction >= 0.90 {
        3 * MINUTE_MS
    } else if used_fraction >= 0.80 {
        10 * MINUTE_MS
    } else if used_fraction >= 0.70 {
        30 * MINUTE_MS
    } else {
        6 * HOUR_MS
    }
}

/// Whether an automatic pass waits for the host: its 1-minute load is at or over its cores
/// (`overloaded`) and the disk is under 90% used. A pass reads every worktree on the machine
/// (`git status`, `ls-files --others --ignored`, `rev-list`, `merge-tree` per folder: about five
/// git processes a second over 1,215 worktrees), so at 87% used its 10-minute spacing kept one
/// running back to back on a person's Mac at load 50-90 (2026-12-04), with git at 200% CPU. It
/// is tried again at the next look (a tick or a session going idle), so it runs once the host
/// is under its cores; from 90% the disk outranks the load and it runs regardless.
pub fn waits_for_load(overloaded: bool, used_fraction: f64) -> bool {
    overloaded && used_fraction < 0.90
}

/// What a running automatic pass asks before each git it runs: whether it gives way to the host
/// now. `None` outside an automatic pass (a clean someone asked for never waits).
type GiveWay = std::sync::Arc<dyn Fn() -> bool + Send + Sync>;
/// The running pass's hook and the instant past which it never gives way.
static GIVE_WAY: std::sync::Mutex<Option<(GiveWay, std::time::Instant)>> =
    std::sync::Mutex::new(None);

/// How long a pass that gives way sleeps before it asks again.
const GIVE_WAY_NAP: std::time::Duration = std::time::Duration::from_secs(5);

/// While held, every git the pass runs first waits while `gives_way` says so, never past the
/// pass's [`crate::pass::BUDGET`] from now (one wall-clock end that all of the pass's workers
/// share). [`waits_for_load`] gated only a pass's start: one started on a quiet host kept reading
/// every worktree for hours while the load climbed past the cores, git the host's top
/// system-time user, and it freed nothing.
#[must_use = "the pass stops giving way when the guard is dropped"]
pub struct GivingWay(());

impl Drop for GivingWay {
    fn drop(&mut self) {
        *GIVE_WAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }
}

/// Makes the pass now running give way while `gives_way` is true; ends when the guard drops.
pub fn give_way_while(gives_way: impl Fn() -> bool + Send + Sync + 'static) -> GivingWay {
    give_way_until(gives_way, crate::inventory_fs::deadline_after(crate::pass::BUDGET))
}

fn give_way_until(
    gives_way: impl Fn() -> bool + Send + Sync + 'static,
    until: std::time::Instant,
) -> GivingWay {
    *GIVE_WAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
        Some((std::sync::Arc::new(gives_way), until));
    GivingWay(())
}

/// Held by every test that installs or reads the process-wide hook, so they never overlap.
#[cfg(test)]
pub(crate) static HOOK_TESTS: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn current_hook() -> Option<(GiveWay, std::time::Instant)> {
    GIVE_WAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
}

/// Waits while the running pass gives way, never past its end or after its guard drops. Returns
/// how many naps it took.
pub(crate) fn give_way() -> u32 {
    let Some((gives_way, until)) = current_hook() else { return 0 };
    let still_held = || {
        current_hook().is_some_and(|(now_held, _)| std::sync::Arc::ptr_eq(&now_held, &gives_way))
    };
    wait_while(&*gives_way, &still_held, until, GIVE_WAY_NAP)
}

/// Naps `nap` at a time while the guard is `still_held`, `gives_way` says so and `until` is ahead.
fn wait_while(
    gives_way: &dyn Fn() -> bool,
    still_held: &dyn Fn() -> bool,
    until: std::time::Instant,
    nap: std::time::Duration,
) -> u32 {
    let mut naps = 0;
    loop {
        let left = until.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() || !still_held() || !gives_way() {
            return naps;
        }
        std::thread::sleep(nap.min(left));
        naps = naps.saturating_add(1);
    }
}

/// What the numbers say about the next pass.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    pub used_fraction: f64,
    /// The pressure the ages are taken at: the disk's, raised to at least
    /// `High` by a predicted crossing of the budget.
    pub pressure: Pressure,
    pub spacing_ms: u64,
    /// The volume is at or over the budget.
    pub over_budget: bool,
    /// It is not yet, but the forecast crosses it within `spacing_ms`.
    pub predicted: bool,
}

impl Plan {
    /// A pass removes until the projection is under budget (and then stops).
    pub fn budget_pressure(&self) -> bool {
        self.over_budget || self.predicted || self.pressure != Pressure::Normal
    }
}

/// The plan for a volume `used_fraction` full with `forecast`.
pub fn plan(settings: &Settings, used_fraction: f64, forecast: &Forecast) -> Plan {
    let spacing = spacing_ms(used_fraction);
    let over_budget = used_fraction >= TARGET;
    let predicted = !over_budget
        && forecast.hours_to_target.is_some_and(|hours| hours * (HOUR_MS as f64) <= spacing as f64);
    let mut pressure = settings.pressure(used_fraction);
    if predicted && pressure == Pressure::Normal {
        pressure = Pressure::High;
    }
    // Acting early shortens the wait for the next look too.
    let spacing = if predicted { spacing.min(spacing_ms(settings.high)) } else { spacing };
    Plan { used_fraction, pressure, spacing_ms: spacing, over_budget, predicted }
}

/// The running total of a pass under budget pressure: how much it has
/// freed, and whether the projected usage is already under the line.
#[derive(Debug, Clone, Copy)]
pub struct Projection {
    pub used: u64,
    pub total: u64,
    /// Stop when the projected share is under this (where pressure starts).
    pub stop_below: f64,
    pub freed: u64,
}

impl Projection {
    pub fn new(used: u64, total: u64, stop_below: f64) -> Self {
        Self { used, total, stop_below, freed: 0 }
    }

    pub fn add(&mut self, freed: u64) {
        self.freed = self.freed.saturating_add(freed);
    }

    /// The projected used share after what was freed.
    pub fn fraction(&self) -> f64 {
        if self.total == 0 {
            return 0.0;
        }
        self.used.saturating_sub(self.freed) as f64 / self.total as f64
    }

    pub fn done(&self) -> bool {
        self.fraction() < self.stop_below
    }
}

#[cfg(test)]
#[path = "budget_tests.rs"]
mod tests;
