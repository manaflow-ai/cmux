//! Self-observation for the session daemon.
//!
//! The daemon should be able to say where its time goes without an operator
//! sampling it from outside. This module holds the counters that
//! `server-stats` reports: log-linear latency histograms, registry lock
//! contention with holder attribution, journal writer batch metrics, and
//! connection admission. Recording is lock-free except for the holder table,
//! which is held for nanoseconds, so the overhead stays far below the
//! millisecond-scale critical sections it measures.

use std::collections::HashMap;
use std::panic::Location;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde::Serialize;

/// The writer lane a journal ingress event uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JournalLane {
    Terminal,
    Durable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JournalSensitivity {
    Public,
    Metadata,
    Sensitive,
    Secret,
}

impl JournalSensitivity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Public => "public",
            Self::Metadata => "metadata",
            Self::Sensitive => "sensitive",
            Self::Secret => "secret",
        }
    }
}

/// One journal follower in [`JournalFollowersSnapshot`].
#[derive(Clone, Debug, serde::Serialize)]
pub struct JournalFollowerSnapshot {
    pub client: u64,
    pub stream_id: String,
    pub remote: bool,
    /// The kind filter as sent; empty for every kind.
    pub kinds: Vec<String>,
    /// `None`: no limit.
    pub max_sensitivity: Option<JournalSensitivity>,
    pub connected_ms: u64,
    /// `None` while the stream is live; else how long ago it ended (it still
    /// keeps rows until the grace is over).
    pub left_ms: Option<u64>,
    /// It is sent the hook rows (`agent.state.changed`, `sensitive`), so
    /// every hook report is a row.
    pub keeps_hook_rows: bool,
    /// It is sent `agent.report` rows, so every plugin report is a row.
    pub keeps_report_rows: bool,
}

/// The `journal_followers` section of `server-stats`: who follows the journal
/// live, and why a report that changes nothing is still a row.
#[derive(Clone, Debug, serde::Serialize)]
pub struct JournalFollowersSnapshot {
    pub grace_ms: u64,
    /// What is left of the time in which every row is kept, whatever its
    /// kind (after the daemon became ready); 0 when it is over.
    pub keep_all_ms: u64,
    /// An enabled journal hook's kind filter matches a row left out at rest.
    /// `None`: not read since the daemon started or the hooks changed (the
    /// next report reads it; this section never reads the registry).
    pub journal_hook_keeps_rows: Option<bool>,
    /// Every hook report is a row now.
    pub hook_rows_kept: bool,
    /// Every plugin report is a row now (a follower of the plugin's own kind
    /// keeps them too; it shows in `followers` with its `kinds`).
    pub report_rows_kept: bool,
    pub followers: Vec<JournalFollowerSnapshot>,
}

mod resource_projection;
pub use resource_projection::{
    CommitSpans, ProjectionSpans, ResourceProjectionSnapshot, ResourceProjectionStats,
};
mod command_stats;
pub use command_stats::{ClientKind, CommandStats, ConnectionKind, answered_later, line_is_named};
pub use command_stats::{CommandConnections, CommandRow, CommandStatsSnapshot};
mod connection_leases;
pub mod disk_usage;
mod long_connections;
mod terminal_lane;
mod terminal_seats;
pub use connection_leases::{ConnectionLease, PeerClosed};
pub use disk_usage::{
    CheckpointDiskSnapshot, DEFAULT_JOURNAL_KIND_BUDGET, DiskUsageCache, DiskUsageSnapshot,
    JOURNAL_CHECKPOINT_BYTES_BUDGET, JOURNAL_CHECKPOINT_BYTES_EACH, JOURNAL_CHECKPOINT_SLOTS,
    JOURNAL_KIND_BUDGETS, REGISTRY_BYTES_PER_SESSION_PER_DAY, bytes_per_day, journal_kind_budget,
    read_disk_usage,
};
#[cfg(any(test, feature = "test-support"))]
pub use disk_usage::{journal_bytes_by_kind, read_segments_for_test};
pub use long_connections::LongConnectionsFull;
pub use terminal_seats::{
    HostSeat, HostSeating, KeptHost, KeptHostSeat, KeptSeatClass, KeptSeatClassNow, SeatedTerminal,
    TerminalSeat,
};
mod hook_queue;
pub mod request_log;
mod write_path;
pub use hook_queue::{
    HOOK_SPOOL_DIR, HOOK_SPOOL_DROPPED_EVENTS, HOOK_SPOOL_UNDELIVERABLE_EVENTS, HookQueueSnapshot,
    JOURNAL_APPEND_LONGEST_WAIT, add_undeliverable_hook_events, drop_session_hook_queues,
    hook_spool_dir, names_this_file, open_spool_file, queue_prefix, spool_name_part,
};
pub use write_path::writer_took_registry_lock;
pub use write_path::{WritePathSnapshot, WritePathStats};

/// Sub-buckets per power of two. Four keeps the reported percentile within
/// 25% above the true value while costing 256 counters per histogram.
const SUB_BUCKETS_LOG2: u32 = 2;
const SUB_BUCKETS: usize = 1 << SUB_BUCKETS_LOG2;
const BUCKETS: usize = 64 * SUB_BUCKETS;

/// A waiter that spent this long on a lock is reported as a stall with the
/// site that held the lock when the wait began.
pub const LOCK_STALL_THRESHOLD: Duration = Duration::from_millis(100);
/// Acquisitions that waited at least this long count as contended.
const LOCK_CONTENDED_THRESHOLD: Duration = Duration::from_millis(1);
const TOP_SITES: usize = 8;

/// Log-linear histogram over `u64` samples. Each power of two is split into
/// four linear sub-buckets, so any percentile it reports is the upper bound
/// of a bucket at most 25% above the true sample.
pub struct LogLinearHistogram {
    buckets: Box<[AtomicU64]>,
    count: AtomicU64,
    sum: AtomicU64,
    max: AtomicU64,
}

impl Default for LogLinearHistogram {
    fn default() -> Self {
        Self::new()
    }
}

impl LogLinearHistogram {
    pub fn new() -> Self {
        Self {
            buckets: (0..BUCKETS).map(|_| AtomicU64::new(0)).collect(),
            count: AtomicU64::new(0),
            sum: AtomicU64::new(0),
            max: AtomicU64::new(0),
        }
    }

    fn bucket_index(value: u64) -> usize {
        if value < SUB_BUCKETS as u64 {
            return value as usize;
        }
        let octave = 63 - value.leading_zeros();
        let sub = (value >> (octave - SUB_BUCKETS_LOG2)) & (SUB_BUCKETS as u64 - 1);
        octave as usize * SUB_BUCKETS + sub as usize
    }

    /// Largest value that lands in `index`.
    fn bucket_upper_bound(index: usize) -> u64 {
        if index < SUB_BUCKETS {
            return index as u64;
        }
        let octave = (index / SUB_BUCKETS) as u32;
        let sub = (index % SUB_BUCKETS) as u64;
        let width = 1u64 << (octave - SUB_BUCKETS_LOG2);
        // Written so the top bucket lands exactly on `u64::MAX` without
        // overflowing: (2^o - 1) + 4 * 2^(o-2) = 2^(o+1) - 1.
        ((1u64 << octave) - 1) + (sub + 1) * width
    }

    pub fn record(&self, value: u64) {
        if let Some(bucket) = self.buckets.get(Self::bucket_index(value)) {
            bucket.fetch_add(1, Ordering::Relaxed);
        }
        self.count.fetch_add(1, Ordering::Relaxed);
        let _ = self.sum.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |sum| {
            Some(sum.saturating_add(value))
        });
        self.max.fetch_max(value, Ordering::Relaxed);
    }

    pub fn record_duration(&self, duration: Duration) {
        self.record(u64::try_from(duration.as_micros()).unwrap_or(u64::MAX));
    }

    pub fn snapshot(&self) -> HistogramSnapshot {
        let counts: Vec<u64> = self.buckets.iter().map(|b| b.load(Ordering::Relaxed)).collect();
        let count: u64 = counts.iter().sum();
        let percentile = |fraction: f64| -> u64 {
            if count == 0 {
                return 0;
            }
            let rank = ((count as f64) * fraction).ceil().max(1.0) as u64;
            let mut seen = 0;
            for (index, bucket) in counts.iter().enumerate() {
                seen += bucket;
                if seen >= rank {
                    return Self::bucket_upper_bound(index);
                }
            }
            Self::bucket_upper_bound(BUCKETS - 1)
        };
        HistogramSnapshot {
            count,
            mean: self.sum.load(Ordering::Relaxed).checked_div(count).unwrap_or(0),
            max: self.max.load(Ordering::Relaxed),
            p50: percentile(0.50),
            p90: percentile(0.90),
            p99: percentile(0.99),
        }
    }
}

/// Percentiles are bucket upper bounds; see [`LogLinearHistogram`]. Units are
/// whatever the recorder used, microseconds for every latency histogram here.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct HistogramSnapshot {
    pub count: u64,
    pub mean: u64,
    pub max: u64,
    pub p50: u64,
    pub p90: u64,
    pub p99: u64,
}

/// A source location that acquired a lock, rendered as `file:line`.
pub type LockSite = &'static Location<'static>;

fn site_label(site: LockSite) -> String {
    format!("{}:{}", site.file(), site.line())
}

#[derive(Clone, Copy)]
struct Holder {
    site: LockSite,
    since: Instant,
}

/// Octave buckets of a per-site histogram: bucket `i` (i > 0) holds samples
/// from 2^(i-1) to 2^i - 1 us, the last one everything above.
const SITE_OCTAVES: usize = 32;

/// Sites each `locks` list of `server-stats` reports.
const DETAIL_SITES: usize = 20;

/// Power-of-two histogram of one site: 256 bytes, updated under the
/// `sites` table lock that the release already takes, so a site costs no
/// allocation after its first acquisition.
#[derive(Clone, Copy, Default)]
struct OctaveHistogram {
    counts: [u64; SITE_OCTAVES],
    total_us: u64,
    max_us: u64,
}

impl OctaveHistogram {
    fn record(&mut self, value_us: u64) {
        // Bucket i > 0 holds 2^(i-1)..2^i - 1; the last one everything above.
        let octave = u64::BITS.saturating_sub(value_us.leading_zeros()) as usize;
        if let Some(count) = self.counts.get_mut(octave.min(SITE_OCTAVES.saturating_sub(1))) {
            *count = count.saturating_add(1);
        }
        self.total_us = self.total_us.saturating_add(value_us);
        self.max_us = self.max_us.max(value_us);
    }

    /// The upper bound of the bucket that holds the 99th percentile sample,
    /// at most twice the true value and never above the largest sample.
    fn p99_us(&self) -> u64 {
        let count = self.counts.iter().fold(0u64, |sum, bucket| sum.saturating_add(*bucket));
        if count == 0 {
            return 0;
        }
        let rank = count.saturating_mul(99).div_ceil(100).max(1);
        let mut seen = 0u64;
        for (octave, bucket) in self.counts.iter().enumerate() {
            seen = seen.saturating_add(*bucket);
            if seen >= rank {
                let upper = 1u64
                    .checked_shl(u32::try_from(octave).unwrap_or(u32::MAX))
                    .map_or(u64::MAX, |bound| bound.saturating_sub(1));
                return upper.min(self.max_us);
            }
        }
        self.max_us
    }
}

#[derive(Clone, Copy, Default)]
struct SiteStats {
    acquisitions: u64,
    hold_total_us: u64,
    hold_max_us: u64,
    hold: OctaveHistogram,
    wait: OctaveHistogram,
}

#[derive(Clone, Copy)]
struct Stall {
    waiter: LockSite,
    blocker: Option<LockSite>,
    waited: Duration,
}

/// Contention record for one mutex: how long acquirers waited, how long
/// holders held, which site holds it now, and which site blocked the longest
/// waiter. Sites come from `#[track_caller]`, so call sites need no labels.
#[derive(Default)]
pub struct LockStats {
    wait: LogLinearHistogram,
    hold: LogLinearHistogram,
    contended: AtomicU64,
    stalls: AtomicU64,
    holder: Mutex<Option<Holder>>,
    last_stall: Mutex<Option<Stall>>,
    sites: Mutex<HashMap<LockSite, SiteStats>>,
    /// The lock's name and the session's slow request log, which gets a line for
    /// each hold of [`LOCK_STALL_THRESHOLD`] or more (`report_long_holds`).
    long_holds: std::sync::OnceLock<(&'static str, std::sync::Arc<request_log::RequestLog>)>,
}

impl LockStats {
    pub fn new() -> Self {
        Self::default()
    }

    /// From now on, a hold of this lock (`name`) of [`LOCK_STALL_THRESHOLD`] or more gets a
    /// line in `log` with the holder's site.
    pub fn report_long_holds(
        &self,
        name: &'static str,
        log: std::sync::Arc<request_log::RequestLog>,
    ) {
        let _ = self.long_holds.set((name, log));
    }

    /// Call before blocking. Returns the site holding the lock at that moment
    /// so a later stall can name it.
    pub fn wait_started(&self) -> Option<LockSite> {
        self.holder.lock().unwrap_or_else(|e| e.into_inner()).map(|holder| holder.site)
    }

    pub fn acquired(&self, site: LockSite, waited: Duration, blocker: Option<LockSite>) {
        self.wait.record_duration(waited);
        if waited >= LOCK_CONTENDED_THRESHOLD {
            request_log::add_lock_wait(waited);
        }
        if waited >= Duration::from_micros(500) {
            crate::debug_spans::mark_with(|| {
                format!("lock.wait {}:{} {}us", site.file(), site.line(), waited.as_micros()).into()
            });
        }
        if waited >= LOCK_CONTENDED_THRESHOLD {
            self.contended.fetch_add(1, Ordering::Relaxed);
        }
        if waited >= LOCK_STALL_THRESHOLD {
            self.stalls.fetch_add(1, Ordering::Relaxed);
            *self.last_stall.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(Stall { waiter: site, blocker, waited });
        }
        *self.holder.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(Holder { site, since: Instant::now() });
    }

    /// Record a wait that ended without acquiring the mutex.
    pub fn wait_failed(&self, site: LockSite, waited: Duration, blocker: Option<LockSite>) {
        self.wait.record_duration(waited);
        if waited >= LOCK_CONTENDED_THRESHOLD {
            self.contended.fetch_add(1, Ordering::Relaxed);
        }
        if waited >= LOCK_STALL_THRESHOLD {
            self.stalls.fetch_add(1, Ordering::Relaxed);
            *self.last_stall.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(Stall { waiter: site, blocker, waited });
        }
    }

    /// Call when the holder at `site` releases, after holding for `held`
    /// and having waited `waited` to acquire.
    pub fn released(&self, site: LockSite, held: Duration, waited: Duration) {
        self.hold.record_duration(held);
        *self.holder.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let held_us = u64::try_from(held.as_micros()).unwrap_or(u64::MAX);
        let waited_us = u64::try_from(waited.as_micros()).unwrap_or(u64::MAX);
        let mut sites = self.sites.lock().unwrap_or_else(|e| e.into_inner());
        let entry = sites.entry(site).or_default();
        entry.acquisitions = entry.acquisitions.saturating_add(1);
        entry.hold_total_us = entry.hold_total_us.saturating_add(held_us);
        entry.hold_max_us = entry.hold_max_us.max(held_us);
        entry.hold.record(held_us);
        entry.wait.record(waited_us);
        drop(sites);
        if held >= LOCK_STALL_THRESHOLD
            && let Some((name, log)) = self.long_holds.get()
        {
            log.long_hold(name, site, held, waited);
        }
    }

    fn holder_snapshot(&self) -> Option<LockHolderSnapshot> {
        self.holder.lock().unwrap_or_else(|e| e.into_inner()).map(|holder| LockHolderSnapshot {
            site: site_label(holder.site),
            held_for_us: u64::try_from(holder.since.elapsed().as_micros()).unwrap_or(u64::MAX),
        })
    }

    fn last_stall_snapshot(&self) -> Option<LockStallSnapshot> {
        self.last_stall.lock().unwrap_or_else(|e| e.into_inner()).map(|stall| LockStallSnapshot {
            waiter: site_label(stall.waiter),
            blocker: stall.blocker.map(site_label),
            waited_us: u64::try_from(stall.waited.as_micros()).unwrap_or(u64::MAX),
        })
    }

    /// Every site's hold and wait record, the `server-stats` `locks`
    /// section: the [`DETAIL_SITES`] sites with the most total hold time,
    /// and the [`DETAIL_SITES`] with the longest 99th percentile hold.
    pub fn detail(&self) -> LockDetailSnapshot {
        // Copy the raw records out, then format the labels after the unlock:
        // every release of this lock takes the `sites` mutex.
        let raw: Vec<(LockSite, SiteStats)> = self
            .sites
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(|(site, stats)| (*site, *stats))
            .collect();
        let all: Vec<LockSiteDetail> = raw
            .iter()
            .map(|(site, stats)| LockSiteDetail {
                site: site_label(site),
                acquisitions: stats.acquisitions,
                hold_total_us: stats.hold_total_us,
                hold_max_us: stats.hold_max_us,
                hold_p99_us: stats.hold.p99_us(),
                wait_total_us: stats.wait.total_us,
                wait_max_us: stats.wait.max_us,
                wait_p99_us: stats.wait.p99_us(),
            })
            .collect();
        let sites = all.len() as u64;
        let mut by_hold_total = all.clone();
        by_hold_total
            .sort_by(|a, b| b.hold_total_us.cmp(&a.hold_total_us).then(a.site.cmp(&b.site)));
        by_hold_total.truncate(DETAIL_SITES);
        let mut by_hold_p99 = all;
        by_hold_p99.sort_by(|a, b| {
            b.hold_p99_us
                .cmp(&a.hold_p99_us)
                .then(b.hold_max_us.cmp(&a.hold_max_us))
                .then(a.site.cmp(&b.site))
        });
        by_hold_p99.truncate(DETAIL_SITES);
        LockDetailSnapshot {
            wait_us: self.wait.snapshot(),
            hold_us: self.hold.snapshot(),
            contended_acquisitions: self.contended.load(Ordering::Relaxed),
            stalls: self.stalls.load(Ordering::Relaxed),
            holder: self.holder_snapshot(),
            last_stall: self.last_stall_snapshot(),
            sites,
            by_hold_total,
            by_hold_p99,
        }
    }

    pub fn snapshot(&self) -> LockStatsSnapshot {
        let holder = self.holder_snapshot();
        let last_stall = self.last_stall_snapshot();
        let mut top_sites: Vec<LockSiteSnapshot> = self
            .sites
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(|(site, stats)| LockSiteSnapshot {
                site: site_label(site),
                acquisitions: stats.acquisitions,
                hold_total_us: stats.hold_total_us,
                hold_max_us: stats.hold_max_us,
            })
            .collect();
        top_sites.sort_by(|a, b| b.hold_total_us.cmp(&a.hold_total_us).then(a.site.cmp(&b.site)));
        top_sites.truncate(TOP_SITES);
        LockStatsSnapshot {
            wait_us: self.wait.snapshot(),
            hold_us: self.hold.snapshot(),
            contended_acquisitions: self.contended.load(Ordering::Relaxed),
            stalls: self.stalls.load(Ordering::Relaxed),
            holder,
            last_stall,
            top_sites,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct LockStatsSnapshot {
    pub wait_us: HistogramSnapshot,
    pub hold_us: HistogramSnapshot,
    /// Acquisitions that waited at least 1 ms.
    pub contended_acquisitions: u64,
    /// Acquisitions that waited at least [`LOCK_STALL_THRESHOLD`].
    pub stalls: u64,
    pub holder: Option<LockHolderSnapshot>,
    pub last_stall: Option<LockStallSnapshot>,
    /// Sites ordered by total hold time, at most eight.
    pub top_sites: Vec<LockSiteSnapshot>,
}

#[derive(Clone, Debug, Serialize)]
pub struct LockHolderSnapshot {
    pub site: String,
    pub held_for_us: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct LockStallSnapshot {
    pub waiter: String,
    pub blocker: Option<String>,
    pub waited_us: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct LockSiteSnapshot {
    pub site: String,
    pub acquisitions: u64,
    pub hold_total_us: u64,
    pub hold_max_us: u64,
}

/// One lock's full site record (`server-stats` `locks`).
#[derive(Clone, Debug, Default, Serialize)]
pub struct LockDetailSnapshot {
    pub wait_us: HistogramSnapshot,
    pub hold_us: HistogramSnapshot,
    /// Acquisitions that waited at least 1 ms.
    pub contended_acquisitions: u64,
    /// Acquisitions that waited at least [`LOCK_STALL_THRESHOLD`].
    pub stalls: u64,
    pub holder: Option<LockHolderSnapshot>,
    pub last_stall: Option<LockStallSnapshot>,
    /// Distinct sites that released the lock since start.
    pub sites: u64,
    /// At most twenty sites, by total hold time.
    pub by_hold_total: Vec<LockSiteDetail>,
    /// At most twenty sites, by 99th percentile hold.
    pub by_hold_p99: Vec<LockSiteDetail>,
}

/// One site's acquisitions of a lock. The p99 values are power-of-two
/// bucket bounds: at most twice the true value, never above the maximum.
#[derive(Clone, Debug, Serialize)]
pub struct LockSiteDetail {
    pub site: String,
    pub acquisitions: u64,
    pub hold_total_us: u64,
    pub hold_max_us: u64,
    pub hold_p99_us: u64,
    pub wait_total_us: u64,
    pub wait_max_us: u64,
    pub wait_p99_us: u64,
}

/// The `server-stats` `locks` section: the workspace registry lock and the
/// mux state lock, each with its top sites.
#[derive(Clone, Debug, Default, Serialize)]
pub struct LocksSnapshot {
    pub registry: LockDetailSnapshot,
    pub state: LockDetailSnapshot,
}

const WRITER_IDLE: u8 = 0;
const WRITER_WAITING_LOCK: u8 = 1;
const WRITER_COMMITTING: u8 = 2;

/// What the journal writer thread is doing right now.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum WriterPhase {
    Idle,
    WaitingLock,
    Committing,
}

/// Journal writer metrics: batch shape, commit cost, lane depth, and how
/// long producers waited for receipts.
pub struct JournalWriterStats {
    batches: AtomicU64,
    terminal_events: AtomicU64,
    durable_events: AtomicU64,
    batch_size: LogLinearHistogram,
    commit_us: LogLinearHistogram,
    commit_lock_wait_us: LogLinearHistogram,
    receipt_wait_us: LogLinearHistogram,
    commit_failures: AtomicU64,
    deadline_expiries: AtomicU64,
    terminal_queued: AtomicUsize,
    durable_queued: AtomicUsize,
    phase: Mutex<WriterPhaseState>,
    /// Set by the first commit that passed its deadline or dropped a record, cleared by the next
    /// committed batch: what went late and since when.
    late_commit: Mutex<Option<(String, Instant)>>,
}

impl Default for JournalWriterStats {
    fn default() -> Self {
        Self {
            batches: AtomicU64::new(0),
            terminal_events: AtomicU64::new(0),
            durable_events: AtomicU64::new(0),
            batch_size: LogLinearHistogram::new(),
            commit_us: LogLinearHistogram::new(),
            commit_lock_wait_us: LogLinearHistogram::new(),
            receipt_wait_us: LogLinearHistogram::new(),
            commit_failures: AtomicU64::new(0),
            deadline_expiries: AtomicU64::new(0),
            terminal_queued: AtomicUsize::new(0),
            durable_queued: AtomicUsize::new(0),
            phase: Mutex::new(WriterPhaseState { code: WRITER_IDLE, since: Instant::now() }),
            late_commit: Mutex::new(None),
        }
    }
}

impl JournalWriterStats {
    fn queued(&self, lane: JournalLane) -> &AtomicUsize {
        match lane {
            JournalLane::Terminal => &self.terminal_queued,
            JournalLane::Durable => &self.durable_queued,
        }
    }

    /// Call before the event becomes visible to the writer, so a drain can
    /// never observe a depth below the events it removes.
    pub fn enqueued(&self, lane: JournalLane) {
        self.queued(lane).fetch_add(1, Ordering::Relaxed);
    }

    /// Events of `lane` that producers queued and the writer has not drained.
    pub fn queued_depth(&self, lane: JournalLane) -> usize {
        self.queued(lane).load(Ordering::Relaxed)
    }

    /// Undo [`Self::enqueued`] when the channel refused the event.
    pub fn enqueue_failed(&self, lane: JournalLane) {
        self.drained(lane, 1);
    }

    pub fn drained(&self, lane: JournalLane, count: usize) {
        // Saturate so a miscounted path degrades to a wrong gauge, never a
        // wrapped one.
        let _ = self.queued(lane).fetch_update(Ordering::Relaxed, Ordering::Relaxed, |depth| {
            Some(depth.saturating_sub(count))
        });
    }

    pub fn batch_committed(&self, terminal_events: usize, durable_events: usize) {
        self.batches.fetch_add(1, Ordering::Relaxed);
        self.terminal_events.fetch_add(terminal_events as u64, Ordering::Relaxed);
        self.durable_events.fetch_add(durable_events as u64, Ordering::Relaxed);
        self.batch_size.record((terminal_events + durable_events) as u64);
        // A batch committed in time: the journal is not late any more.
        self.late_commit.lock().unwrap_or_else(|e| e.into_inner()).take();
    }

    pub fn commit_finished(&self, lock_wait: Duration, commit: Duration) {
        self.commit_lock_wait_us.record_duration(lock_wait);
        self.commit_us.record_duration(commit);
    }

    pub fn commit_failed(&self) {
        self.commit_failures.fetch_add(1, Ordering::Relaxed);
    }

    /// A commit went late (it passed its deadline, or the writer dropped a record). The first one
    /// since the last committed batch is kept.
    pub fn commit_late(&self, detail: String) {
        self.late_commit
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_or_insert_with(|| (detail, Instant::now()));
    }

    pub fn deadline_expired(&self) {
        self.deadline_expiries.fetch_add(1, Ordering::Relaxed);
    }

    pub fn receipt_waited(&self, waited: Duration) {
        self.receipt_wait_us.record_duration(waited);
    }

    pub fn set_phase(&self, phase: WriterPhase) {
        let code = match phase {
            WriterPhase::Idle => WRITER_IDLE,
            WriterPhase::WaitingLock => WRITER_WAITING_LOCK,
            WriterPhase::Committing => WRITER_COMMITTING,
        };
        let mut state = self.phase.lock().unwrap_or_else(|e| e.into_inner());
        *state = WriterPhaseState { code, since: Instant::now() };
    }

    pub fn snapshot(&self) -> JournalWriterSnapshot {
        let phase_state = self.phase.lock().unwrap_or_else(|e| e.into_inner());
        let phase = match phase_state.code {
            WRITER_WAITING_LOCK => WriterPhase::WaitingLock,
            WRITER_COMMITTING => WriterPhase::Committing,
            _ => WriterPhase::Idle,
        };
        let phase_for_us =
            u64::try_from(phase_state.since.elapsed().as_micros()).unwrap_or(u64::MAX);
        drop(phase_state);
        let late_commit = self.late_commit.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(
            |(detail, since)| LateCommitSnapshot {
                detail: detail.clone(),
                for_us: u64::try_from(since.elapsed().as_micros()).unwrap_or(u64::MAX),
            },
        );
        JournalWriterSnapshot {
            batches: self.batches.load(Ordering::Relaxed),
            terminal_events: self.terminal_events.load(Ordering::Relaxed),
            durable_events: self.durable_events.load(Ordering::Relaxed),
            batch_size: self.batch_size.snapshot(),
            commit_us: self.commit_us.snapshot(),
            commit_lock_wait_us: self.commit_lock_wait_us.snapshot(),
            receipt_wait_us: self.receipt_wait_us.snapshot(),
            commit_failures: self.commit_failures.load(Ordering::Relaxed),
            deadline_expiries: self.deadline_expiries.load(Ordering::Relaxed),
            terminal_queued: self.terminal_queued.load(Ordering::Relaxed),
            durable_queued: self.durable_queued.load(Ordering::Relaxed),
            phase,
            phase_for_us,
            late_commit,
        }
    }
}

struct WriterPhaseState {
    code: u8,
    since: Instant,
}

#[derive(Clone, Debug, Serialize)]
pub struct JournalWriterSnapshot {
    pub batches: u64,
    pub terminal_events: u64,
    pub durable_events: u64,
    /// Events per committed batch. A mean near one under load means
    /// producers are being throttled before they reach the queue.
    pub batch_size: HistogramSnapshot,
    /// Transaction time including the fullfsync, excluding lock wait.
    pub commit_us: HistogramSnapshot,
    /// Time the writer waited for the registry lock before each batch.
    pub commit_lock_wait_us: HistogramSnapshot,
    /// Time producers waited from enqueue to receipt.
    pub receipt_wait_us: HistogramSnapshot,
    pub commit_failures: u64,
    pub deadline_expiries: u64,
    pub terminal_queued: usize,
    pub durable_queued: usize,
    pub phase: WriterPhase,
    pub phase_for_us: u64,
    /// The journal is late: a commit passed its deadline (its waiters got a timeout) or the
    /// writer dropped a record. Absent while the last batch committed in time.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub late_commit: Option<LateCommitSnapshot>,
}

/// `server-stats` `journal_writer.late_commit`.
#[derive(Clone, Debug, Serialize)]
pub struct LateCommitSnapshot {
    /// The first late commit's error text.
    pub detail: String,
    /// Microseconds since that commit.
    pub for_us: u64,
}

/// Connection admission on the control socket.
#[derive(Default)]
pub struct ConnectionStats {
    active: AtomicU64,
    peak: AtomicU64,
    refused: AtomicU64,
    accepted: AtomicU64,
    /// Connections whose client hung up while their thread still runs (most
    /// often parked on the registry lock): their slot went back to `active`'s
    /// limit (`connection_leases`), bounded by that same limit.
    hung_up: AtomicU64,
    /// Slots taken back from hung-up clients since start.
    reclaimed: AtomicU64,
    /// The requests by command name and client kind, and the connections by client kind
    /// (`server-stats` section `commands`).
    commands: std::sync::Arc<CommandStats>,
    /// The admitted connections that are open (`open_leases`).
    leases: Mutex<Vec<std::sync::Weak<ConnectionLease>>>,
    /// The process sessions of the session's terminals, and the hosts that
    /// start one (`terminal_seats`).
    terminal_seats: terminal_seats::TerminalSeats,
    /// Of `active`, the connections from processes inside this session's
    /// terminals (agents, their hooks, `cmux` run in a pane), with each
    /// terminal's fair share (`try_claim_terminal`). A hung-up terminal
    /// connection gives this slot back with its main one
    /// (`connection_leases`).
    terminal_lane: terminal_lane::TerminalLane,
    /// The terminals' connections that hold a stream, a wait or a follow.
    /// They are in neither `active` nor `terminal_lane`
    /// (`long_connections`).
    long: long_connections::LongConnections,
    /// The socket these connections come in on, once a server attached the
    /// session to it.
    socket: std::sync::OnceLock<std::path::PathBuf>,
    /// The session's slow request log (`request_log`), once the session's folder is known.
    request_log: std::sync::OnceLock<std::sync::Arc<request_log::RequestLog>>,
}

impl ConnectionStats {
    /// The request counters of the session (`diagnostics/command_stats.rs`).
    pub fn commands(&self) -> &std::sync::Arc<CommandStats> {
        &self.commands
    }

    /// Opens the session's slow request log in `directory`, once, with `clock` as its wall
    /// clock; the log, if there is one.
    pub fn open_request_log(
        &self,
        directory: &std::path::Path,
        clock: request_log::Clock,
    ) -> Option<&std::sync::Arc<request_log::RequestLog>> {
        if self.request_log.get().is_none()
            && let Some(log) = request_log::RequestLog::open(directory, clock)
        {
            let _ = self.request_log.set(log);
        }
        self.request_log.get()
    }

    /// The session's slow request log, when it is open.
    pub fn request_log(&self) -> Option<&std::sync::Arc<request_log::RequestLog>> {
        self.request_log.get()
    }

    /// Counts one connection that already holds a slot as terminal-bound, if
    /// fewer than `limit` terminal-bound connections are active. A refusal
    /// moves the connection from `accepted` to `refused`; the caller gives
    /// the slot back.
    /// At `limit` it first takes back the slots of clients that hung up
    /// (`reclaim_hung_up`, pool bounded by `pool_limit`), as `try_claim` does.
    ///
    /// `client`: the terminal the connection comes from (its process session),
    /// for its fair share of the lane (`TerminalLane::claim`).
    pub fn try_claim_terminal(&self, limit: u64, pool_limit: u64, client: Option<u32>) -> bool {
        let mut claimed = self.terminal_lane.claim(limit, client);
        if !claimed && self.reclaim_hung_up(pool_limit) > 0 {
            claimed = self.terminal_lane.claim(limit, client);
        }
        if !claimed {
            self.accepted.fetch_sub(1, Ordering::Relaxed);
            self.refused.fetch_add(1, Ordering::Relaxed);
        }
        claimed
    }

    pub fn release_terminal(&self, client: Option<u32>) {
        self.terminal_lane.release(client);
    }

    /// Claims a slot if fewer than `limit` connections are active.
    /// At the limit it first takes back the slots of clients that hung up
    /// (`reclaim_hung_up`): a connection thread parked on the registry lock
    /// outlives its client, and those threads held every slot while the app
    /// was refused (#27669).
    pub fn try_claim(&self, limit: u64) -> bool {
        let claim = |count: u64| (count < limit).then_some(count + 1);
        let mut claimed = self.active.fetch_update(Ordering::AcqRel, Ordering::Acquire, claim);
        if claimed.is_err() && self.reclaim_hung_up(limit) > 0 {
            claimed = self.active.fetch_update(Ordering::AcqRel, Ordering::Acquire, claim);
        }
        match claimed {
            Ok(previous) => {
                // Use the count this claim produced, not a later reload: a
                // release in between would under-report the peak.
                self.peak.fetch_max(previous + 1, Ordering::Relaxed);
                self.accepted.fetch_add(1, Ordering::Relaxed);
                true
            }
            Err(_) => {
                self.refused.fetch_add(1, Ordering::Relaxed);
                false
            }
        }
    }

    pub fn release(&self) {
        self.active.fetch_sub(1, Ordering::AcqRel);
    }

    pub fn active(&self) -> u64 {
        self.active.load(Ordering::Acquire)
    }

    /// Records the socket the session serves (the first one wins).
    pub fn note_socket(&self, path: &std::path::Path) {
        let _ = self.socket.set(path.to_path_buf());
    }

    pub fn socket(&self) -> Option<&std::path::Path> {
        self.socket.get().map(std::path::PathBuf::as_path)
    }

    pub fn snapshot(&self, limit: u64) -> ConnectionSnapshot {
        ConnectionSnapshot {
            active: self.active.load(Ordering::Acquire),
            peak: self.peak.load(Ordering::Relaxed),
            limit,
            accepted: self.accepted.load(Ordering::Relaxed),
            refused: self.refused.load(Ordering::Relaxed),
            hung_up: self.hung_up.load(Ordering::Acquire),
            reclaimed: self.reclaimed.load(Ordering::Relaxed),
        }
    }
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct ConnectionSnapshot {
    pub active: u64,
    pub peak: u64,
    pub limit: u64,
    pub accepted: u64,
    /// Connections dropped because `limit` was reached. Any non-zero value
    /// means a client saw a failed connect, which for hooks is a lost event.
    pub refused: u64,
    /// Connections whose client hung up before their thread ended; they hold
    /// no slot of `limit`.
    pub hung_up: u64,
    /// Slots taken back from hung-up clients since start.
    pub reclaimed: u64,
}

/// Everything `server-stats` returns.
#[derive(Clone, Debug, Serialize)]
pub struct ServerStatsSnapshot {
    pub schema: u32,
    pub uptime_ms: u64,
    pub registry_lock: LockStatsSnapshot,
    pub journal_writer: Option<JournalWriterSnapshot>,
    pub connections: ConnectionSnapshot,
    /// Present only when the request names `resource_projection` in
    /// `include`: older SDK decoders refuse unknown result fields.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resource_projection: Option<ResourceProjectionSnapshot>,
    /// Present only when the request names `write_path` in `include`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub write_path: Option<WritePathSnapshot>,
    /// Present only when the request names `locks` in `include`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locks: Option<LocksSnapshot>,
    /// Present only when the request names `hook_queue` in `include` and the
    /// session serves a socket.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hook_queue: Option<HookQueueSnapshot>,
    /// Present only when the request names `disk` in `include` and the
    /// session keeps its registry on disk.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disk: Option<DiskUsageSnapshot>,
    /// Present only when the request names `commands` in `include`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commands: Option<CommandStatsSnapshot>,
    /// Present only when the request names `journal_followers` in `include`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub journal_followers: Option<JournalFollowersSnapshot>,
}

pub const SERVER_STATS_SCHEMA: u32 = 1;
