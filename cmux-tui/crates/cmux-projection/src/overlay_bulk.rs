//! Background bulk copy (RFD 0065 piece 11): once a projected start is serving, the rest of the
//! tree comes down behind it, at low priority, so the folder ends up local and reads stop
//! costing a round trip. It rides the seams the other pieces built: the batched, packed answers
//! of the wire (a path-ordered run of files per request, [`wire::MAX_BATCH`] and
//! [`BATCH_BYTES`] at most), the disk cache and its content store, and [`Overlay::replay_batch`]'s
//! claim of in-flight files, so a fault on a file in a batch waits for it and never fetches it twice.
//!
//! - It walks the listing in id order (path order within a folder) and skips what is already
//!   local: cached, in the content store, copied up, kept, or deleted. A file over one chunk is
//!   fetched chunk by chunk.
//! - It keeps [`BulkOptions::inflight`] asks in flight at once (the Mac answers
//!   [`crate::link::ANSWER_WORKERS`] at once, and a link with any delay sat idle between one
//!   answer and the next ask), so it moves at the link's rate, not one round trip per batch. What
//!   it holds in memory is bounded by that many answers, each at most [`BATCH_BYTES`] or a chunk.
//! - It fills the disk, not the cache. With a content store (the default) the bytes go there
//!   only, not into `cache/`, so the copy takes no room from the agent's cached reads, and it
//!   stops at the first file that would take the disk under the store's floor and
//!   [`BulkOptions::disk_reserve`], and at [`disk_cap`] of the disk whatever room is left. Without
//!   one it fills [`BulkOptions::fill`] of the cache's cap.
//! - It never evicts. A tree that does not fit stays a projection past what was copied, with the
//!   cache, replay prefetch and sparse materialisation (RFD 0065, "Where a projection stops").
//! - It stays out of the way: a pause after every ask, ten times longer when the mount faulted
//!   remote reads since the last one; it stops when the Mac is away, and when `stop` is set.

use std::sync::atomic::AtomicBool;
use std::sync::mpsc::sync_channel;

use super::*;
use crate::wire;

/// The most bytes in one bulk batch.
pub const BATCH_BYTES: u64 = 16 * 1024 * 1024;
/// The fewest bytes a batch is cut down to, and the size of the first ones, before the copy has
/// measured the link.
pub const BATCH_FLOOR: u64 = 256 * 1024;
/// The link time one round of asks in flight may take by default. The Mac writes each answer
/// whole, so a read the agent waits on sits behind the answers already on the link: at 16 MiB a
/// batch and four in flight that was 64 MiB, five seconds of a 100 Mbit uplink and half a minute
/// of a 20 Mbit one, and a link that dropped more often than that never finished a batch.
pub const BATCH_WINDOW: Duration = Duration::from_millis(750);

/// The most bytes in the next batch: what a link moving `rate` bytes a second carries in
/// `window`, split between the `inflight` asks, never under [`BATCH_FLOOR`] or over
/// [`BATCH_BYTES`]. No window is the fixed [`BATCH_BYTES`].
#[must_use]
pub fn batch_cap(rate: u64, inflight: usize, window: Option<Duration>) -> u64 {
    let Some(window) = window else { return BATCH_BYTES };
    let millis = u64::try_from(window.as_millis()).unwrap_or(u64::MAX);
    let round = rate.saturating_mul(millis) / 1000;
    round
        .checked_div(u64::try_from(inflight.max(1)).unwrap_or(u64::MAX))
        .unwrap_or(0)
        .clamp(BATCH_FLOOR, BATCH_BYTES)
}
/// Bulk asks in flight at once by default: half the Mac's answer workers, so the agent's faults
/// always find one free.
pub const DEFAULT_INFLIGHT: usize = 4;
/// Free disk the copy leaves above the content store's floor by default.
pub const DEFAULT_DISK_RESERVE: u64 = 2 * 1024 * 1024 * 1024;
/// The share of the machine's disk, out of 100, the copy may fill by default: the other half stays
/// for what the chat itself writes (builds, dependencies, the upper layer, which is never evicted),
/// which the copy never makes room for.
pub const DEFAULT_DISK_SHARE: u64 = 50;
/// The most bytes the copy fills by default, whatever the disk: past it the rest of a big folder
/// stays a projection read on demand. A chat at a folder of many checkouts pulled about 40 GB in
/// 2.17 million reads behind its mount while its link kept dropping; 16 GiB is more than an
/// ordinary repository with its history, and a few minutes of a fast uplink.
pub const DEFAULT_DISK_CEILING: u64 = 16 * 1024 * 1024 * 1024;

/// The most bytes a copy that fills the disk keeps there: `share` (out of 100) of a disk of `total`
/// bytes, at most `ceiling`.
#[must_use]
pub fn disk_cap(total: u64, share: u64, ceiling: u64) -> u64 {
    // In u128, multiplied first: dividing first lost up to 99 bytes a percent.
    let share = u128::from(total).saturating_mul(u128::from(share.min(100))) / 100;
    u64::try_from(share).unwrap_or(u64::MAX).min(ceiling)
}

/// How a bulk copy behaves.
#[derive(Clone, Copy, Debug)]
pub struct BulkOptions {
    /// The share of the cache's cap the copy may fill, out of 100, when it has no content store
    /// (or `to_disk` is off).
    pub fill: u64,
    /// The wait after each ask.
    pub pause: Duration,
    /// Asks in flight at once (at least one).
    pub inflight: usize,
    /// Fill the content store, up to its floor and `disk_reserve`, instead of the cache.
    pub to_disk: bool,
    /// The free disk the copy leaves above the content store's floor.
    pub disk_reserve: u64,
    /// The share of the disk, out of 100, and the most bytes, the copy fills ([`disk_cap`]).
    pub disk_share: u64,
    pub disk_ceiling: u64,
    /// The link time one round of asks in flight may take ([`batch_cap`]); none sends every
    /// batch at [`BATCH_BYTES`].
    pub window: Option<Duration>,
}

impl Default for BulkOptions {
    fn default() -> Self {
        Self {
            fill: 75,
            pause: Duration::from_millis(50),
            inflight: DEFAULT_INFLIGHT,
            to_disk: true,
            disk_reserve: DEFAULT_DISK_RESERVE,
            disk_share: DEFAULT_DISK_SHARE,
            disk_ceiling: DEFAULT_DISK_CEILING,
            window: Some(BATCH_WINDOW),
        }
    }
}

/// What a bulk copy did.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BulkReport {
    /// Files fetched (a chunk of a big file counts once, with its file).
    pub files: u64,
    /// Bytes fetched.
    pub bytes: u64,
    /// Batches and chunks asked.
    pub requests: u64,
    /// Every file in the tree is local.
    pub complete: bool,
    /// It stopped because the Mac was away.
    pub away: bool,
    /// It stopped because the rest does not fit its budget (the disk, or the cache).
    pub full: bool,
    /// That budget was [`disk_cap`], not the disk's room: the disk had room for more.
    pub capped: bool,
}

/// One ask of the copy.
enum Job {
    /// Small files, in id order.
    Batch(Vec<u32>),
    /// One chunk of a big file; `first` is the file's first chunk this copy asks.
    Chunk { index: u32, chunk: u32, len: u64, first: bool },
}

/// What the workers share with the walk.
struct Run<'a> {
    options: &'a BulkOptions,
    to_disk: bool,
    report: Mutex<BulkReport>,
    /// Set by a worker that must stop the copy: the Mac is away, or the disk is full.
    halt: AtomicBool,
    seen: AtomicU64,
}

impl Overlay {
    /// Copies the tree's files the machine lacks, in path order, until it is all local, the
    /// budget is spent, the Mac goes away, or `stop` is set. Run it on its own thread after the
    /// mount ([`bulk::lower_priority`] first).
    pub fn bulk_copy(&self, options: &BulkOptions, stop: &AtomicBool) -> BulkReport {
        if !self.fetch.cache() {
            return BulkReport::default();
        }
        let (limit, capped) = self.bulk_limit_capped(options);
        self.sync.bulk.start(limit, Instant::now());
        let mut report = self.bulk_copy_to(limit, options, stop);
        report.capped = report.full && capped;
        self.sync.bulk.end(crate::sync_status::CopyEnd {
            complete: report.complete,
            away: report.away,
            full: report.full,
        });
        report
    }

    /// Whether the bulk copy stopped because the Mac was away and nothing has resumed it yet:
    /// true once per stop ([`crate::sync_status::Progress::resume_after_away`]). The caller then
    /// runs [`Overlay::bulk_copy`] again; it skips what is already local.
    #[must_use]
    pub fn bulk_resume_after_away(&self) -> bool {
        self.sync.bulk.resume_after_away()
    }

    fn bulk_to_disk(&self, options: &BulkOptions) -> bool {
        options.to_disk && self.content.is_some()
    }

    /// The bytes the machine may hold for this tree's copy with `options`: what the content store
    /// holds and the room it has left above its floor and the reserve, at most [`disk_cap`] of
    /// its disk; or the cache's share. And whether [`disk_cap`] is what holds it.
    pub(super) fn bulk_limit_capped(&self, options: &BulkOptions) -> (u64, bool) {
        match self.content.as_ref().filter(|_| options.to_disk) {
            Some(content) => {
                let room = content
                    .bytes()
                    .saturating_add(content.room().saturating_sub(options.disk_reserve));
                let cap = disk_cap(content.disk_total(), options.disk_share, options.disk_ceiling);
                (room.min(cap), cap < room)
            }
            None => ((self.cache_max / 100).saturating_mul(options.fill.min(100)), false),
        }
    }

    /// The bytes held against [`Overlay::bulk_limit`] now (the default options').
    pub(super) fn bulk_held(&self) -> u64 {
        match &self.content {
            Some(content) if BulkOptions::default().to_disk => content.bytes(),
            _ => self.cache_bytes(),
        }
    }

    fn bulk_copy_to(&self, limit: u64, options: &BulkOptions, stop: &AtomicBool) -> BulkReport {
        let run = Run {
            options,
            to_disk: self.bulk_to_disk(options),
            report: Mutex::new(BulkReport::default()),
            halt: AtomicBool::new(false),
            seen: AtomicU64::new(self.remote_reads.load(Ordering::Relaxed)),
        };
        let workers = options.inflight.max(1);
        // A job waits in the queue only while every worker is busy: memory stays bounded by the
        // answers in flight.
        let (jobs, queue) = sync_channel::<Job>(0);
        let queue = Mutex::new(queue);
        let (walked, full) = std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| {
                    loop {
                        let next = queue.lock().unwrap_or_else(PoisonError::into_inner).recv();
                        let Ok(job) = next else { return };
                        if run.halt.load(Ordering::Relaxed) || stop.load(Ordering::Relaxed) {
                            continue;
                        }
                        self.bulk_job(job, &run);
                        self.bulk_pause(&run);
                    }
                });
            }
            let walked = self.bulk_walk(limit, &run, stop, &jobs);
            drop(jobs);
            walked
        });
        let mut report = run.report.into_inner().unwrap_or_else(PoisonError::into_inner);
        report.full |= full;
        report.complete = walked && !report.full && !report.away;
        report
    }

    /// Sends the walk's jobs; returns whether it got to the end, and whether it stopped at the
    /// budget.
    fn bulk_walk(
        &self,
        limit: u64,
        run: &Run<'_>,
        stop: &AtomicBool,
        jobs: &std::sync::mpsc::SyncSender<Job>,
    ) -> (bool, bool) {
        let halted = || run.halt.load(Ordering::Relaxed) || stop.load(Ordering::Relaxed);
        let send = |job: Job| !halted() && jobs.send(job).is_ok();
        let (mut batch, mut batch_bytes) = (Vec::new(), 0u64);
        let mut projected = if run.to_disk { self.bulk_held() } else { self.cache_bytes() };
        for index in 0..u32::try_from(self.manifest.len()).unwrap_or(u32::MAX) {
            if halted() {
                return (false, false);
            }
            let Some(entry) = self.manifest.entry(index) else { continue };
            if entry.kind != Kind::File || self.manifest.kept(index).is_some() {
                continue;
            }
            let path = self.manifest.path_of(index);
            if Self::hidden(&self.lock(), &path) || self.upper.stat(&path).is_ok() {
                continue;
            }
            if entry.size > CHUNK {
                // Send the small files first, so the asks go in path order.
                if !batch.is_empty() && !send(Job::Batch(std::mem::take(&mut batch))) {
                    return (false, false);
                }
                batch_bytes = 0;
                let mut first = true;
                for chunk in 0..entry.size.div_ceil(CHUNK) {
                    let Ok(chunk) = u32::try_from(chunk) else { break };
                    let key = (index, chunk);
                    if self.cache_path(key).exists() || self.in_content(key) {
                        continue;
                    }
                    let len = CHUNK
                        .min(entry.size.saturating_sub(u64::from(chunk).saturating_mul(CHUNK)));
                    if projected.saturating_add(len) > limit {
                        return (false, true);
                    }
                    projected = projected.saturating_add(len);
                    if !send(Job::Chunk { index, chunk, len, first }) {
                        return (false, false);
                    }
                    first = false;
                }
                continue;
            }
            if self.cache_path((index, WHOLE)).exists() || self.in_content((index, WHOLE)) {
                continue;
            }
            if projected.saturating_add(entry.size) > limit {
                if !batch.is_empty() {
                    send(Job::Batch(batch));
                }
                return (false, true);
            }
            let cap = batch_cap(
                self.sync.bulk.rate_bytes_per_s(),
                run.options.inflight,
                run.options.window,
            );
            if batch.len() >= wire::MAX_BATCH as usize
                || (!batch.is_empty() && batch_bytes.saturating_add(entry.size) > cap)
            {
                if !send(Job::Batch(std::mem::take(&mut batch))) {
                    return (false, false);
                }
                batch_bytes = 0;
            }
            projected = projected.saturating_add(entry.size);
            batch_bytes = batch_bytes.saturating_add(entry.size);
            batch.push(index);
        }
        if !batch.is_empty() && !send(Job::Batch(batch)) {
            return (false, false);
        }
        (true, false)
    }

    /// Keeps the bytes of `key` the copy fetched; false when the disk has no room for them.
    fn bulk_keep(&self, run: &Run<'_>, key: Key, bytes: &[u8], generation: u64) -> bool {
        if !run.to_disk {
            self.store(key, bytes, generation);
            return true;
        }
        // A key with no content name (no hash in the listing) has nowhere to go on the disk.
        let (Some(content), Some(name)) = (self.content.as_ref(), self.content_name(key)) else {
            return false;
        };
        // Checked first: the store's own put makes room by evicting, and the copy never does.
        let needed = (bytes.len() as u64).saturating_add(run.options.disk_reserve);
        if content.room() < needed || content.put(name, bytes).is_none() {
            run.report.lock().unwrap_or_else(PoisonError::into_inner).full = true;
            run.halt.store(true, Ordering::Relaxed);
            return false;
        }
        true
    }

    fn bulk_job(&self, job: Job, run: &Run<'_>) {
        match job {
            Job::Batch(batch) => {
                let mut sent = replay::ReplayReport::default();
                let keep =
                    |key, bytes: &[u8], generation| self.bulk_keep(run, key, bytes, generation);
                let live = self.replay_batch_with(batch, &mut sent, &keep);
                self.sync.bulk.moved(sent.bytes, Instant::now());
                let mut report = run.report.lock().unwrap_or_else(PoisonError::into_inner);
                report.files = report.files.saturating_add(sent.fetched);
                report.bytes = report.bytes.saturating_add(sent.bytes);
                report.requests = report.requests.saturating_add(sent.batches);
                report.away |= sent.away;
                if !live {
                    run.halt.store(true, Ordering::Relaxed);
                }
            }
            Job::Chunk { index, chunk, len, first } => {
                self.bulk_chunk(index, chunk, len, first, run);
            }
        }
    }

    /// Fetches chunk `chunk` (`len` bytes) of big file `index`, unless another thread has it.
    fn bulk_chunk(&self, index: u32, chunk: u32, len: u64, first: bool, run: &Run<'_>) {
        let key = (index, chunk);
        // Not `chunk`: a failure here must not mark the path away for the agent.
        let _claim = self.claim(key);
        if self.cache_path(key).exists() || self.in_content(key) {
            return;
        }
        let at = u64::from(chunk) * CHUNK;
        let generation = self.generation_of(index);
        match self.fetch.read(index, at, u32::try_from(len).unwrap_or(0)) {
            Ok(bytes) if bytes.len() as u64 == len => {
                self.count(len);
                let kept = self.bulk_keep(run, key, &bytes, generation);
                let mut report = run.report.lock().unwrap_or_else(PoisonError::into_inner);
                report.requests = report.requests.saturating_add(1);
                if kept {
                    report.bytes = report.bytes.saturating_add(len);
                    report.files = report.files.saturating_add(u64::from(first));
                    drop(report);
                    self.sync.bulk.moved(len, Instant::now());
                }
            }
            Err(FetchError::Away) => {
                run.report.lock().unwrap_or_else(PoisonError::into_inner).away = true;
                run.halt.store(true, Ordering::Relaxed);
            }
            // The file changed under the listing: leave it to the read that finds out.
            _ => {}
        }
    }

    /// The wait after an ask: longer when the agent's reads went remote since the last one.
    fn bulk_pause(&self, run: &Run<'_>) {
        let now = self.remote_reads.load(Ordering::Relaxed);
        let before = run.seen.swap(now, Ordering::Relaxed);
        let busy = now.saturating_sub(before) > 0;
        let pause = run.options.pause;
        std::thread::sleep(if busy { pause.saturating_mul(10) } else { pause });
    }
}

/// Lowers the calling thread's CPU priority (best effort, Linux): the copy yields to the agent.
pub fn lower_priority() {
    #[cfg(target_os = "linux")]
    // SAFETY: gettid and setpriority take and return plain integers.
    unsafe {
        let tid = libc::syscall(libc::SYS_gettid);
        if let Ok(tid) = libc::id_t::try_from(tid) {
            libc::setpriority(libc::PRIO_PROCESS, tid, 19);
        }
    }
}

#[cfg(test)]
#[path = "overlay_bulk_tests.rs"]
pub(super) mod tests;
