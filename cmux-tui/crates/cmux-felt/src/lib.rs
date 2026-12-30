//! The net graph of cmux: what a person feels, as numbers (hq docs/design/game-patterns-for-cmux.md
//! item 6).
//!
//! Leo, 2026-11-24: "huh. speaking of game stuff. i feel like we are probably not using as many
//! gigabrain optimizations and even regular brain optimizations and patterns that they have wrt
//! ergo and connectivity and sync and de-lagging and maybe more other stuff". Every shipped game
//! engine keeps a net graph and frame-time histograms, so a felt regression shows in the running
//! game and not only in a lab harness. This is that: one histogram per [`Metric`], read by
//! `felt.snapshot` as p50/p90/p99, count and max, over the last minute and since start.
//!
//! Cost: a record is one clock read and four relaxed atomic operations (the bucket is arithmetic
//! on the value), no allocation, no lock, constant memory (about 60 KB for every metric, static).
//! Buckets are log-linear: exact below 4 µs, then four per power of two, so a reported percentile
//! (its bucket's upper bound, capped at the maximum seen) is at most 25 % above the true one.
//!
//! The last minute is six 10 s slots, each tagged with the 10 s epoch it holds. A record into a
//! slot of an older epoch claims it (one compare-and-swap) and clears it; a record that races the
//! clear of its own slot may be dropped, at most a few samples once per 10 s per metric. Reads
//! skip slots older than the window. Nothing runs on a timer.
//!
//! Metrics are names and numbers only: no prompt, path, key or terminal text is ever passed in.
#![deny(clippy::indexing_slicing, clippy::expect_used, clippy::unwrap_used)]

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Map, Number, Value};

/// What is timed. The set is small and fixed: it is the histogram's index.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
#[repr(u8)]
pub enum Metric {
    /// A typed key to its echo from the remote shell (the prediction engine's samples).
    TerminalEcho,
    /// A prompt from the request reaching the daemon to the chat taking it (the ack).
    PromptSendToAck,
    /// A prompt from the request to the agent's first token of its turn.
    PromptSendToFirstToken,
    /// Time between two presented frames of a terminal surface.
    FrameIntervalTerminal,
    /// Time between two presented frames of a chat surface.
    FrameIntervalChat,
    /// Time between two presented frames of a browser surface.
    FrameIntervalBrowser,
}

/// Every metric, in index order.
pub const METRICS: [Metric; 6] = [
    Metric::TerminalEcho,
    Metric::PromptSendToAck,
    Metric::PromptSendToFirstToken,
    Metric::FrameIntervalTerminal,
    Metric::FrameIntervalChat,
    Metric::FrameIntervalBrowser,
];

/// Metrics ordered alphabetically by [`Metric::name`] so `serde_json::Map` (BTreeMap) inserts
/// append in sorted order without tree rebalancing.
const METRICS_BY_NAME: [Metric; 6] = [
    Metric::FrameIntervalBrowser,
    Metric::FrameIntervalChat,
    Metric::FrameIntervalTerminal,
    Metric::PromptSendToAck,
    Metric::PromptSendToFirstToken,
    Metric::TerminalEcho,
];

impl Metric {
    /// The stable name `felt.snapshot` reports it under.
    pub const fn name(self) -> &'static str {
        match self {
            Self::TerminalEcho => "terminal_echo",
            Self::PromptSendToAck => "prompt_send_to_ack",
            Self::PromptSendToFirstToken => "prompt_send_to_first_token",
            Self::FrameIntervalTerminal => "frame_interval_terminal",
            Self::FrameIntervalChat => "frame_interval_chat",
            Self::FrameIntervalBrowser => "frame_interval_browser",
        }
    }

    const fn index(self) -> usize {
        self as usize
    }
}

/// Buckets: values 0 to 3 µs are one each; then four per power of two up to 2^36 µs (about 19
/// hours); the last bucket holds anything above.
pub const BUCKETS: usize = 141;
const BUCKETS_U8: u8 = 141;
const SUB_BITS: u32 = 2;
const SUBS: u64 = 1 << SUB_BITS;
/// The top power of two with its own buckets.
const TOP_POWER: u32 = 35;

/// Slots in the window, and how long each is held.
const SLOTS: usize = 6;
const SLOTS_U64: u64 = SLOTS as u64;
const SLOT_MS: u64 = 10_000;
/// The window `felt.snapshot` calls "last_60s".
pub const WINDOW_MS: u64 = SLOTS_U64 * SLOT_MS;

#[allow(clippy::indexing_slicing, reason = "compile-time LUT init: i < BUCKETS - 1 < BUCKETS")]
const fn make_bucket_upper() -> [u64; BUCKETS] {
    let mut table = [u64::MAX; BUCKETS];
    let last = BUCKETS_U8.saturating_sub(1);
    let mut i: u8 = 0;
    while i < last {
        let idx = i as u64;
        let upper = if idx < SUBS {
            idx
        } else {
            let power = ((i >> SUB_BITS) as u32).saturating_add(1);
            let sub = idx & SUBS.saturating_sub(1);
            let step = 1u64 << power.saturating_sub(SUB_BITS);
            (1u64 << power)
                .saturating_add(step.saturating_mul(sub.saturating_add(1)))
                .saturating_sub(1)
        };
        table[i as usize] = upper;
        i = i.saturating_add(1);
    }
    table
}

/// Precomputed upper bound for each bucket index (`u64::MAX` for the overflow bucket).
const BUCKET_UPPER: [u64; BUCKETS] = make_bucket_upper();

/// The bucket of `micros`.
#[inline]
pub fn bucket_of(micros: u64) -> usize {
    if micros < SUBS {
        return usize::try_from(micros).unwrap_or(0);
    }
    let power = 63u32.saturating_sub(micros.leading_zeros());
    if power > TOP_POWER {
        return BUCKETS.saturating_sub(1);
    }
    let sub = (micros >> power.saturating_sub(SUB_BITS)) & SUBS.saturating_sub(1);
    let index = (u64::from(power.saturating_sub(1)) << SUB_BITS) | sub;
    usize::try_from(index).unwrap_or(0)
}

/// The largest value the bucket holds (`u64::MAX` for the last).
#[inline]
pub fn bucket_upper(index: usize) -> u64 {
    BUCKET_UPPER.get(index).copied().unwrap_or(u64::MAX)
}

struct Counts {
    buckets: [AtomicU64; BUCKETS],
    max_us: AtomicU64,
}

impl Counts {
    const fn new() -> Self {
        Self { buckets: [const { AtomicU64::new(0) }; BUCKETS], max_us: AtomicU64::new(0) }
    }

    #[inline]
    fn add_bucket(&self, bucket: usize, micros: u64) {
        if let Some(count) = self.buckets.get(bucket) {
            count.fetch_add(1, Ordering::Relaxed);
        }
        // A read first: the maximum rarely moves, and a read-modify-write on one shared word is
        // what 8 threads would queue on.
        if micros > self.max_us.load(Ordering::Relaxed) {
            self.max_us.fetch_max(micros, Ordering::Relaxed);
        }
    }

    fn clear(&self) {
        for count in &self.buckets {
            count.store(0, Ordering::Relaxed);
        }
        self.max_us.store(0, Ordering::Relaxed);
    }
}

struct Slot {
    /// The epoch (`now_ms / SLOT_MS`) plus one this slot holds; 0 for never used.
    epoch: AtomicU64,
    counts: Counts,
}

struct One {
    total: Counts,
    slots: [Slot; SLOTS],
}

impl One {
    const fn new() -> Self {
        Self {
            total: Counts::new(),
            slots: [const { Slot { epoch: AtomicU64::new(0), counts: Counts::new() } }; SLOTS],
        }
    }
}

/// A set of histograms, one per [`Metric`]. The process has one ([`record`], [`snapshot`]); tests
/// make their own.
pub struct Felt {
    metrics: [One; 6],
}

impl Default for Felt {
    fn default() -> Self {
        Self::new()
    }
}

impl Felt {
    pub const fn new() -> Self {
        Self { metrics: [const { One::new() }; 6] }
    }

    /// Records one sample of `metric` at `now_ms` (any monotonic clock, in milliseconds).
    #[inline]
    pub fn record_at(&self, metric: Metric, micros: u64, now_ms: u64) {
        let Some(one) = self.metrics.get(metric.index()) else { return };
        let bucket = bucket_of(micros);
        one.total.add_bucket(bucket, micros);
        let epoch = (now_ms / SLOT_MS).saturating_add(1);
        let Some(slot) = epoch
            .checked_rem(SLOTS_U64)
            .and_then(|i| usize::try_from(i).ok())
            .and_then(|i| one.slots.get(i))
        else {
            return;
        };
        let held = slot.epoch.load(Ordering::Acquire);
        if held != epoch {
            // A sample for an older epoch than the slot holds (a clock read before a newer
            // record) is dropped from the window; the total keeps it.
            if held > epoch {
                return;
            }
            if slot.epoch.compare_exchange(held, epoch, Ordering::AcqRel, Ordering::Acquire).is_ok()
            {
                slot.counts.clear();
            }
        }
        slot.counts.add_bucket(bucket, micros);
    }

    /// Records one sample of `metric` now.
    #[inline]
    pub fn record(&self, metric: Metric, elapsed: Duration) {
        let micros = elapsed
            .as_secs()
            .saturating_mul(1_000_000)
            .saturating_add(u64::from(elapsed.subsec_micros()));
        self.record_at(metric, micros, now_ms());
    }

    /// Every metric as JSON: `{windowMs, metrics: {NAME: {since_start, last_60s}}}`, each with
    /// `count`, `p50_us`, `p90_us`, `p99_us` and `max_us` (null percentiles with no samples).
    pub fn snapshot_at(&self, now_ms: u64) -> Value {
        let epoch = (now_ms / SLOT_MS).saturating_add(1);
        let oldest = epoch.saturating_sub(SLOTS_U64).saturating_add(1);
        let mut metrics = Map::new();
        for metric in METRICS_BY_NAME {
            let Some(one) = self.metrics.get(metric.index()) else { continue };
            let since_start = read_single(&one.total);
            let window = read_window(&one.slots, oldest, epoch);
            let mut entry = Map::new();
            entry.insert(String::from("last_60s"), window);
            entry.insert(String::from("since_start"), since_start);
            metrics.insert(String::from(metric.name()), Value::Object(entry));
        }
        let mut root = Map::new();
        root.insert(String::from("metrics"), Value::Object(metrics));
        root.insert(String::from("windowMs"), Value::Number(Number::from(WINDOW_MS)));
        Value::Object(root)
    }

    /// [`Felt::snapshot_at`] now.
    pub fn snapshot(&self) -> Value {
        self.snapshot_at(now_ms())
    }
}

#[inline]
fn empty_stats() -> Value {
    let mut map = Map::new();
    map.insert(String::from("count"), Value::Number(Number::from(0u64)));
    map.insert(String::from("max_us"), Value::Null);
    map.insert(String::from("p50_us"), Value::Null);
    map.insert(String::from("p90_us"), Value::Null);
    map.insert(String::from("p99_us"), Value::Null);
    Value::Object(map)
}

#[inline]
fn stats_value(count: u64, p50: u64, p90: u64, p99: u64, max_us: u64) -> Value {
    let mut map = Map::new();
    map.insert(String::from("count"), Value::Number(Number::from(count)));
    map.insert(String::from("max_us"), Value::Number(Number::from(max_us)));
    map.insert(String::from("p50_us"), Value::Number(Number::from(p50)));
    map.insert(String::from("p90_us"), Value::Number(Number::from(p90)));
    map.insert(String::from("p99_us"), Value::Number(Number::from(p99)));
    Value::Object(map)
}

/// Computes `(p50, p90, p99)` in a single scan of `merged[..=last_nonzero]`.
#[inline]
fn percentiles_50_90_99(
    merged: &[u64; BUCKETS],
    last_nonzero: usize,
    total: u64,
    max_us: u64,
) -> (u64, u64, u64) {
    let r50 = total.saturating_mul(50).div_ceil(100).max(1);
    let r90 = total.saturating_mul(90).div_ceil(100).max(1);
    let r99 = total.saturating_mul(99).div_ceil(100).max(1);
    let mut p50 = max_us;
    let mut p90 = max_us;
    let mut p99 = max_us;
    let mut have_50 = false;
    let mut have_90 = false;
    let mut seen = 0u64;
    let end = last_nonzero.saturating_add(1);
    let slice = merged.get(..end).unwrap_or(merged);
    for (index, &bucket_count) in slice.iter().enumerate() {
        if bucket_count == 0 {
            continue;
        }
        seen = seen.saturating_add(bucket_count);
        if !have_50 && seen >= r50 {
            p50 = bucket_upper(index).min(max_us);
            have_50 = true;
        }
        if !have_90 && seen >= r90 {
            p90 = bucket_upper(index).min(max_us);
            have_90 = true;
        }
        if seen >= r99 {
            p99 = bucket_upper(index).min(max_us);
            break;
        }
    }
    (p50, p90, p99)
}

/// Reads a single `Counts` without zero-initializing and accumulating an empty staging buffer.
fn read_single(one: &Counts) -> Value {
    let mut merged = [0u64; BUCKETS];
    let mut total = 0u64;
    let mut last_nonzero = 0usize;
    for (index, (into, from)) in merged.iter_mut().zip(&one.buckets).enumerate() {
        let value = from.load(Ordering::Relaxed);
        *into = value;
        if value != 0 {
            total = total.saturating_add(value);
            last_nonzero = index;
        }
    }
    if total == 0 {
        return empty_stats();
    }
    let max_us = one.max_us.load(Ordering::Relaxed);
    let (p50, p90, p99) = percentiles_50_90_99(&merged, last_nonzero, total, max_us);
    stats_value(total, p50, p90, p99, max_us)
}

/// Merges active slots in `[oldest, epoch]` and reads their percentiles in one pass.
fn read_window(slots: &[Slot; SLOTS], oldest: u64, epoch: u64) -> Value {
    let mut active: [Option<&Counts>; SLOTS] = [None; SLOTS];
    let mut active_len = 0usize;
    for slot in slots {
        let held = slot.epoch.load(Ordering::Acquire);
        if held >= oldest && held <= epoch {
            if let Some(dst) = active.get_mut(active_len) {
                *dst = Some(&slot.counts);
            }
            active_len = active_len.saturating_add(1);
        }
    }
    let Some(first) = active.first().and_then(|s| *s) else {
        return empty_stats();
    };
    if active_len == 1 {
        return read_single(first);
    }
    let mut merged = [0u64; BUCKETS];
    for (into, from) in merged.iter_mut().zip(&first.buckets) {
        *into = from.load(Ordering::Relaxed);
    }
    let mut max_us = first.max_us.load(Ordering::Relaxed);
    let rest = active.get(1..active_len).unwrap_or(&[]);
    let mut total = 0u64;
    let mut last_nonzero = 0usize;
    for (pos, slot) in rest.iter().enumerate() {
        let Some(one) = *slot else { continue };
        max_us = max_us.max(one.max_us.load(Ordering::Relaxed));
        if pos.saturating_add(1) == rest.len() {
            for (index, (into, from)) in merged.iter_mut().zip(&one.buckets).enumerate() {
                let sum = into.saturating_add(from.load(Ordering::Relaxed));
                *into = sum;
                if sum != 0 {
                    total = total.saturating_add(sum);
                    last_nonzero = index;
                }
            }
        } else {
            for (into, from) in merged.iter_mut().zip(&one.buckets) {
                *into = into.saturating_add(from.load(Ordering::Relaxed));
            }
        }
    }
    if total == 0 {
        return empty_stats();
    }
    let (p50, p90, p99) = percentiles_50_90_99(&merged, last_nonzero, total, max_us);
    stats_value(total, p50, p90, p99, max_us)
}

/// The `percent`th percentile (nearest rank) of `counts`, as its bucket's upper bound capped at
/// `max_us`; `None` with no samples.
pub fn percentile_us(counts: &[u64], max_us: u64, percent: u64) -> Option<u64> {
    if percent == 0 {
        for (index, &count) in counts.iter().enumerate() {
            if count != 0 {
                return Some(bucket_upper(index).min(max_us));
            }
        }
        return None;
    }
    if percent >= 100 {
        for (index, &count) in counts.iter().enumerate().rev() {
            if count != 0 {
                return Some(bucket_upper(index).min(max_us));
            }
        }
        return None;
    }
    let total: u64 = counts.iter().sum();
    if total == 0 {
        return None;
    }
    let rank = percent.saturating_mul(total).div_ceil(100).max(1);
    let mut seen = 0u64;
    for (index, &count) in counts.iter().enumerate() {
        seen = seen.saturating_add(count);
        if seen >= rank {
            return Some(bucket_upper(index).min(max_us));
        }
    }
    Some(max_us)
}

static GLOBAL: Felt = Felt::new();
static START: OnceLock<Instant> = OnceLock::new();

/// Milliseconds on this process's monotonic clock.
#[inline]
fn now_ms() -> u64 {
    let elapsed = START.get_or_init(Instant::now).elapsed();
    elapsed.as_secs().saturating_mul(1_000).saturating_add(u64::from(elapsed.subsec_millis()))
}

/// Records one sample of `metric` in the process's histograms.
#[inline]
pub fn record(metric: Metric, elapsed: Duration) {
    GLOBAL.record(metric, elapsed);
}

/// The process's histograms, as `felt.snapshot` reports them.
pub fn snapshot() -> Value {
    GLOBAL.snapshot()
}

#[cfg(test)]
mod tests;
