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

use serde_json::{Map, Value};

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
}

/// Buckets: values 0 to 3 µs are one each; then four per power of two up to 2^36 µs (about 19
/// hours); the last bucket holds anything above.
pub const BUCKETS: usize = 141;
const SUB_BITS: u32 = 2;
const SUBS: u64 = 1 << SUB_BITS;
/// The top power of two with its own buckets.
const TOP_POWER: u32 = 35;

/// Slots in the window, and how long each is held.
const SLOTS: usize = 6;
const SLOT_MS: u64 = 10_000;
/// The window `felt.snapshot` calls "last_60s".
pub const WINDOW_MS: u64 = (SLOTS as u64).saturating_mul(SLOT_MS);

const fn bucket_upper_const(i: usize) -> u64 {
    let idx = i as u64;
    if idx < SUBS {
        return idx;
    }
    if i >= BUCKETS.saturating_sub(1) {
        return u64::MAX;
    }
    let [low, ..] = (idx >> SUB_BITS).to_le_bytes();
    let power = (low as u32).saturating_add(1);
    let sub = idx & (SUBS.saturating_sub(1));
    let step = 1u64 << power.saturating_sub(SUB_BITS);
    (1u64 << power).saturating_add(step.saturating_mul(sub.saturating_add(1))).saturating_sub(1)
}

macro_rules! bucket_upper_quads {
    ($($q:literal),* $(,)?) => {
        [
            $(
                bucket_upper_const($q << 2),
                bucket_upper_const(($q << 2) | 1),
                bucket_upper_const(($q << 2) | 2),
                bucket_upper_const(($q << 2) | 3),
            )*
            u64::MAX,
        ]
    };
}

/// Compile-time lookup table of each bucket's upper bound in microseconds.
const BUCKET_UPPER: [u64; BUCKETS] = bucket_upper_quads!(
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25,
    26, 27, 28, 29, 30, 31, 32, 33, 34
);

/// The bucket of `micros`.
#[inline]
pub fn bucket_of(micros: u64) -> usize {
    if micros < SUBS {
        let [low, ..] = micros.to_le_bytes();
        return usize::from(low);
    }
    let power = 63u32.saturating_sub(micros.leading_zeros());
    if power > TOP_POWER {
        return BUCKETS.saturating_sub(1);
    }
    let sub = (micros >> power.saturating_sub(SUB_BITS)) & SUBS.saturating_sub(1);
    // `power <= 35`, so `((power - 1) << 2) | sub <= 139 < 256`.
    let index = (u64::from(power.saturating_sub(1)) << SUB_BITS) | sub;
    let [low, ..] = index.to_le_bytes();
    usize::from(low)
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

    #[inline]
    fn slot_for_epoch(&self, epoch: u64) -> &Slot {
        let [s0, s1, s2, s3, s4, s5] = &self.slots;
        match epoch.checked_rem(SLOTS as u64).unwrap_or(0) {
            0 => s0,
            1 => s1,
            2 => s2,
            3 => s3,
            4 => s4,
            _ => s5,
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

    #[inline]
    fn metric_one(&self, metric: Metric) -> &One {
        let [m0, m1, m2, m3, m4, m5] = &self.metrics;
        match metric {
            Metric::TerminalEcho => m0,
            Metric::PromptSendToAck => m1,
            Metric::PromptSendToFirstToken => m2,
            Metric::FrameIntervalTerminal => m3,
            Metric::FrameIntervalChat => m4,
            Metric::FrameIntervalBrowser => m5,
        }
    }

    /// Records one sample of `metric` at `now_ms` (any monotonic clock, in milliseconds).
    #[inline]
    pub fn record_at(&self, metric: Metric, micros: u64, now_ms: u64) {
        let one = self.metric_one(metric);
        let bucket = bucket_of(micros);
        one.total.add_bucket(bucket, micros);
        let epoch = (now_ms / SLOT_MS).saturating_add(1);
        let slot = one.slot_for_epoch(epoch);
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
        let micros = u64::try_from(elapsed.as_micros()).unwrap_or(u64::MAX);
        self.record_at(metric, micros, now_ms());
    }

    /// Every metric as JSON: `{windowMs, metrics: {NAME: {since_start, last_60s}}}`, each with
    /// `count`, `p50_us`, `p90_us`, `p99_us` and `max_us` (null percentiles with no samples).
    pub fn snapshot_at(&self, now_ms: u64) -> Value {
        let epoch = (now_ms / SLOT_MS).saturating_add(1);
        let oldest = epoch.saturating_sub(SLOTS as u64).saturating_add(1);
        let mut out = Map::with_capacity(METRICS.len());
        for metric in METRICS {
            let one = self.metric_one(metric);
            let since_start = read_single(&one.total);
            let window = read_window(&one.slots, oldest, epoch);
            let mut entry = Map::with_capacity(2);
            entry.insert("since_start".to_owned(), since_start);
            entry.insert("last_60s".to_owned(), window);
            out.insert(metric.name().to_owned(), Value::Object(entry));
        }
        let mut root = Map::with_capacity(2);
        root.insert("windowMs".to_owned(), Value::from(WINDOW_MS));
        root.insert("metrics".to_owned(), Value::Object(out));
        Value::Object(root)
    }

    /// [`Felt::snapshot_at`] now.
    pub fn snapshot(&self) -> Value {
        self.snapshot_at(now_ms())
    }
}

fn empty_stats() -> Value {
    let mut map = Map::with_capacity(5);
    map.insert("count".to_owned(), Value::from(0u64));
    map.insert("p50_us".to_owned(), Value::Null);
    map.insert("p90_us".to_owned(), Value::Null);
    map.insert("p99_us".to_owned(), Value::Null);
    map.insert("max_us".to_owned(), Value::Null);
    Value::Object(map)
}

/// Computes `p50_us`, `p90_us`, and `p99_us` in a single forward pass over `merged`, stopping once
/// the 99th-percentile rank is reached.
fn stats_from_merged(merged: &[u64; BUCKETS], total: u64, max_us: u64) -> Value {
    if total == 0 {
        return empty_stats();
    }
    let rank50 = 50u64.saturating_mul(total).div_ceil(100).max(1);
    let rank90 = 90u64.saturating_mul(total).div_ceil(100).max(1);
    let rank99 = 99u64.saturating_mul(total).div_ceil(100).max(1);
    let mut seen = 0u64;
    let mut p50: Option<u64> = None;
    let mut p90: Option<u64> = None;
    let mut p99: Option<u64> = None;
    for (index, &bucket_count) in merged.iter().enumerate() {
        if bucket_count == 0 {
            continue;
        }
        seen = seen.saturating_add(bucket_count);
        if p50.is_none() && seen >= rank50 {
            p50 = Some(bucket_upper(index).min(max_us));
        }
        if p90.is_none() && seen >= rank90 {
            p90 = Some(bucket_upper(index).min(max_us));
        }
        if seen >= rank99 {
            p99 = Some(bucket_upper(index).min(max_us));
            break;
        }
    }
    let mut map = Map::with_capacity(5);
    map.insert("count".to_owned(), Value::from(total));
    map.insert("p50_us".to_owned(), Value::from(p50.unwrap_or(max_us)));
    map.insert("p90_us".to_owned(), Value::from(p90.unwrap_or(max_us)));
    map.insert("p99_us".to_owned(), Value::from(p99.unwrap_or(max_us)));
    map.insert("max_us".to_owned(), Value::from(max_us));
    Value::Object(map)
}

fn read_single(one: &Counts) -> Value {
    let mut merged = [0u64; BUCKETS];
    let mut total = 0u64;
    for (into, from) in merged.iter_mut().zip(&one.buckets) {
        let c = from.load(Ordering::Relaxed);
        *into = c;
        total = total.saturating_add(c);
    }
    if total == 0 {
        return empty_stats();
    }
    let max_us = one.max_us.load(Ordering::Relaxed);
    stats_from_merged(&merged, total, max_us)
}

fn read_window(slots: &[Slot; SLOTS], oldest: u64, epoch: u64) -> Value {
    let mut merged = [0u64; BUCKETS];
    let mut total = 0u64;
    let mut max_us = 0u64;
    let mut any_slot = false;
    for slot in slots {
        let held = slot.epoch.load(Ordering::Acquire);
        if held < oldest || held > epoch {
            continue;
        }
        any_slot = true;
        for (into, from) in merged.iter_mut().zip(&slot.counts.buckets) {
            let c = from.load(Ordering::Relaxed);
            if c != 0 {
                *into = into.saturating_add(c);
                total = total.saturating_add(c);
            }
        }
        max_us = max_us.max(slot.counts.max_us.load(Ordering::Relaxed));
    }
    if !any_slot || total == 0 {
        return empty_stats();
    }
    stats_from_merged(&merged, total, max_us)
}

/// The `percent`th percentile (nearest rank) of `counts`, as its bucket's upper bound capped at
/// `max_us`; `None` with no samples.
pub fn percentile_us(counts: &[u64], max_us: u64, percent: u64) -> Option<u64> {
    let total: u64 = counts.iter().copied().fold(0u64, u64::saturating_add);
    if total == 0 {
        return None;
    }
    let rank = percent.min(100).saturating_mul(total).div_ceil(100).max(1);
    let mut seen = 0u64;
    for (index, &count) in counts.iter().enumerate() {
        if count == 0 {
            continue;
        }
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
fn now_ms() -> u64 {
    let start = START.get_or_init(Instant::now);
    u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX)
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
