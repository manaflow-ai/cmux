//! Part of `Hub`; see `hub/mod.rs`. A size cap on the store: the disk it lives on never fills
//! from it.
//!
//! Leo, 2026-11-24: "/home/cmux/.acpmux is full and 24 turns just died on it. clear disk
//! aggressively and make sure it can't fill up again". The retention pass (`retention.rs`) only
//! ever looked at age (closed 14 days) and ran every 6 h; the cold archive (`cold_archive.rs`) is
//! off by default. Nothing looked at size, so a lane VM with hundreds of chats closed this week
//! filled its disk and every turn on it failed `disk.full` (`store/journal_store/space.rs`).
//!
//! The retention worker now checks the store every [`CHECK_EVERY`] (one `statvfs`, and, when a cap
//! is set, the store's bytes from a recent walk of the sessions folder's file sizes, below): it is
//! under pressure when the sessions
//! folder holds more than `store.maxBytes` (default a quarter of its disk) or the disk has less
//! than `store.minFreePercent` free (default 15). Under pressure, whatever the 6 h spacing and the
//! chats' ages, it:
//!
//! 1. compacts every closed chat's log as the retention pass does (raw harness lines and long
//!    tool output go; every message stays, `store/compact.rs`), with the same holds: an agent,
//!    a client, a turn, a queue, a move or an import keep a chat whole;
//! 2. when pressure rises, cold-archives closed chats oldest first (`store/cold.rs`: one zstd
//!    file, rehydrated byte for byte on the next read), with a cooldown between attempts.
//!
//! A wake (every chat that closes wakes the worker) and the check every [`CHECK_EVERY`] cost one
//! `statvfs`, no walk, while the store is clearly under its cap ([`Hub::relieve_store_pressure`]):
//! the last walk, at most [`WALK_TRUSTED`] old, plus what the disk filled since, estimates the
//! store (capped by the disk's used bytes when those are under the relief line). It is an upper
//! bound unless other files on the disk shrank since the walk (the disk's floor is always read
//! fresh, so only the store's own cap can be seen late); the walk every [`WALK_TRUSTED`] puts that
//! right, and covers a compressing filesystem, whose logical bytes can pass its used ones. Only
//! an estimate over the cap, or no walk in [`WALK_TRUSTED`], walks again. The last walk is kept
//! with the pass clock ([`CLOCK_FILE`]), so a daemon that takes over walks only when the one
//! before it would have. Before (NIGHTLY 4619889819901, 2026-11-28), each measurement walked the
//! whole store: a daemon taking over 646 chats spent most of a core walking 20 000 files.
//!
//! Austin's Mac, 2026-12-16 (cmux#85724): a store of 2,937 chats is 55k files in 22k folders, a
//! 10 s walk of 3 s system CPU on a busy Mac. With the walk trusted for only [`CHECK_EVERY`] and
//! kept in memory, an idle daemon under its cap walked every 5 minutes, and again at each start:
//! NIGHTLY's daemon is taken over about every 40 minutes, and each new one walked within its first
//! minute, beside every other start-up scan.
//!
//! Nothing is deleted: every chat still opens, lists and resumes. Open and idle chats are never
//! touched. It stops when the store is back under [`RELIEF`] of its cap and the disk has the
//! floor plus [`MARGIN_PERCENT`] free (no pass every check at the edge), or when no chat is left
//! to take. One log line per pass, with the bytes before and after.

use super::*;
use cmux_tui_util::sort::SliceSortErased as _;
use std::time::{Duration, Instant};

/// How often the worker measures the store when nothing woke it.
pub(super) const CHECK_EVERY: std::time::Duration = std::time::Duration::from_secs(5 * 60);
/// The least time between two measurements a wake (a chat closed) asks for.
pub(super) const WAKE_GAP: std::time::Duration = std::time::Duration::from_secs(60);
/// A pass ends once the store is under this fraction of its cap (numerator over 10).
const RELIEF: u64 = 9;
/// A pass ends once the disk has this many percent more free than the floor.
const MARGIN_PERCENT: u64 = 5;
/// The cold archive pass measures the disk again after this many chats.
const MEASURE_EVERY_CHATS: u64 = 16;
/// The longest a store stuck over its limits waits between passes ([`PressureClock`]).
pub(super) const STUCK_CHECK_MAX: std::time::Duration = std::time::Duration::from_secs(60 * 60);
/// How long a walk of the store bounds it for (module docs): a store under its cap is walked at
/// most this often, across daemon starts.
pub(super) const WALK_TRUSTED: std::time::Duration = STUCK_CHECK_MAX;
/// Ignore small disk and store fluctuations between cold archive passes.
const ARCHIVE_RISE_MAX_BYTES: u64 = 64 * 1024 * 1024;
/// A losing or failed archive can already have scanned the whole log for its preview.
const ARCHIVE_RETRY_GAP: Duration = Duration::from_secs(15 * 60);
/// The least a pass must shrink the store to count as freeing something ([`pass_freed`]). Compacting
/// closed chats again moves the store by a few MB either way; that churn must not reset the stuck
/// backoff ([`PressureClock`]).
const FREED_MIN_BYTES: u64 = 256 * 1024 * 1024;

/// One walk of the sessions folder: when, its bytes, and the disk's free bytes then.
pub(super) type Walk = (std::time::Instant, u64, u64);

/// The store pressure check's last walk of the sessions folder.
#[derive(Debug, Default)]
pub(crate) struct Memo {
    /// The last walk, this daemon's or the one before it's ([`PressureClock::walk`]).
    pub(super) walk: Option<Walk>,
    /// Walks of the sessions folder, for tests.
    pub(super) walks: u64,
}

/// The store's size and its disk's room, measured once.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Pressure {
    pub free: u64,
    pub total: u64,
    /// The sessions folder's bytes; None when no cap is set (not walked).
    pub store_bytes: Option<u64>,
    pub cap: Option<u64>,
    pub floor_percent: Option<u8>,
}

impl Pressure {
    fn floor_bytes(&self, extra_percent: u64) -> Option<u64> {
        self.floor_percent.map(|p| self.total / 100 * (u64::from(p) + extra_percent))
    }

    fn store_excess(&self) -> u64 {
        self.store_bytes.zip(self.cap).map_or(0, |(bytes, cap)| bytes.saturating_sub(cap))
    }

    fn disk_deficit(&self) -> u64 {
        self.floor_bytes(0).unwrap_or(0).saturating_sub(self.free)
    }

    /// Over the cap, or under the free floor.
    pub(super) fn over(&self) -> bool {
        self.store_excess() > 0 || self.disk_deficit() > 0
    }

    /// Back with room to spare: a pass may stop.
    pub(super) fn relieved(&self) -> bool {
        let cap_ok = match (self.store_bytes, self.cap) {
            (Some(b), Some(c)) => b <= c / 10 * RELIEF,
            _ => true,
        };
        let floor_ok = self.floor_bytes(MARGIN_PERCENT).is_none_or(|floor| self.free >= floor);
        cap_ok && floor_ok
    }

    /// `freed` bytes later, without measuring again: the store shrank, and the disk gained them.
    fn after_freeing(mut self, freed: u64) -> Self {
        self.free = self.free.saturating_add(freed);
        self.store_bytes = self.store_bytes.map(|b| b.saturating_sub(freed));
        self
    }

    fn json(&self) -> Value {
        json!({"freeBytes": self.free, "totalBytes": self.total, "storeBytes": self.store_bytes,
               "capBytes": self.cap, "minFreePercent": self.floor_percent})
    }
}

/// The pressure left by the last cold archive pass and the chats it recently tried.
#[derive(Default)]
pub(super) struct ArchivePressure {
    store_excess: u64,
    disk_deficit: u64,
    last_pass: Option<Instant>,
    attempts: std::collections::HashMap<String, Instant>,
}

impl ArchivePressure {
    fn rose(&self, now: Pressure) -> bool {
        let rose = |current: u64, previous: u64, limit: u64| {
            let step = (limit / 100).clamp(1, ARCHIVE_RISE_MAX_BYTES);
            current > previous && (previous == 0 || current - previous >= step)
        };
        rose(now.store_excess(), self.store_excess, now.cap.unwrap_or(0))
            || rose(now.disk_deficit(), self.disk_deficit, now.floor_bytes(0).unwrap_or(0))
    }

    /// Even at steady pressure, holds can clear or transient archive errors can recover.
    /// Recheck at the existing maximum stuck-pass interval, never on every wake.
    fn due(&self, pressure: Pressure, now: Instant) -> bool {
        self.rose(pressure)
            || self.last_pass.is_some_and(|at| now.saturating_duration_since(at) >= STUCK_CHECK_MAX)
    }

    // Recovery resets each limit independently, even while the other remains breached.
    fn observe(&mut self, pressure: Pressure, archive_ran: bool) {
        let store_excess = pressure.store_excess();
        let disk_deficit = pressure.disk_deficit();
        if archive_ran || store_excess == 0 {
            self.store_excess = store_excess;
        }
        if archive_ran || disk_deficit == 0 {
            self.disk_deficit = disk_deficit;
        }
    }

    fn expire_attempts(&mut self, now: Instant) {
        self.attempts.retain(|_, at| now.saturating_duration_since(*at) < ARCHIVE_RETRY_GAP);
    }

    fn start_attempt(&mut self, id: &str, now: Instant) -> bool {
        if self
            .attempts
            .get(id)
            .is_some_and(|at| now.saturating_duration_since(*at) < ARCHIVE_RETRY_GAP)
        {
            return false;
        }
        self.attempts.insert(id.to_owned(), now);
        true
    }
}

/// When the retention worker measures the store next. A wake measures at once, but never sooner
/// than [`WAKE_GAP`] after the last measurement; after a pass that left the store still over
/// (nothing more acpmux may take), only [`CHECK_EVERY`] brings the next one.
///
/// Lawrence's laptop, 2026-12-02: its 4 TB disk had 478 GB free, under the 15% floor because of
/// files acpmux does not hold (its store was 22.8 GB). Every chat that closed (one every few
/// seconds with short-lived agent sessions) woke the worker, and each wake ran a whole pass:
/// three walks of all 4,096 chat folders that freed nothing. 1,269 passes in 3 days, one every
/// 2-3 s at the end, and the daemon at 120-240% CPU.
///
/// Austin's Mac, 2026-12-04 (cmux#74402): the disk sat under the floor (13-15% free of 2 TB) from
/// other programs' files while acpmux's own store was 29 GB of a 499 GB cap. Every 5 minutes a pass
/// walked the store, compacted every closed chat again and archived none: 2,400 passes, freeing
/// nothing, each 1-240 s of disk walking on a Mac already at 100% CPU. A pass that leaves the store
/// stuck (still over, nothing freed) doubles the wait for the next one, up to [`STUCK_CHECK_MAX`];
/// a pass that frees something, or a measurement with no pressure, starts over at [`CHECK_EVERY`].
#[derive(Debug, Default)]
pub(super) struct PressureClock {
    last: Option<std::time::Instant>,
    still_over: bool,
    /// Passes in a row that left the store over and freed nothing.
    stuck: u32,
    /// The store's last walk ([`Memo::walk`]), kept with the clock so the next daemon bounds the
    /// store from it instead of walking at its start.
    pub(super) walk: Option<Walk>,
}

impl PressureClock {
    fn gap(&self) -> std::time::Duration {
        if !self.still_over {
            return WAKE_GAP;
        }
        let doublings = self.stuck.saturating_sub(1).min(16);
        CHECK_EVERY.saturating_mul(1 << doublings).min(STUCK_CHECK_MAX)
    }

    /// Whether a measurement may run at `now`.
    pub(super) fn due(&self, now: std::time::Instant) -> bool {
        self.last.is_none_or(|at| now.saturating_duration_since(at) >= self.gap())
    }

    /// A measurement ran at `now`; `still_over` when its pass left the store over, or the pass
    /// failed (a panic): either way, another pass before [`CHECK_EVERY`] would only walk again.
    /// `freed` when the pass took something (a chat archived, the store smaller): a pass still
    /// over that freed nothing is stuck, and each stuck one in a row doubles the next wait.
    pub(super) fn measured(&mut self, now: std::time::Instant, still_over: bool, freed: bool) {
        self.last = Some(now);
        self.still_over = still_over;
        self.stuck = if still_over && !freed { self.stuck.saturating_add(1) } else { 0 };
    }

    /// How long the worker waits for a wake: until the next measurement is due when a wake
    /// came too soon (`deferred`), else [`CHECK_EVERY`].
    pub(super) fn wait(&self, now: std::time::Instant, deferred: bool) -> std::time::Duration {
        match self.last {
            Some(at) if deferred => self.gap().saturating_sub(now.saturating_duration_since(at)),
            _ => CHECK_EVERY,
        }
    }
}

/// The file in the acpmux home that keeps [`PressureClock`] across daemon starts.
pub(super) const CLOCK_FILE: &str = "store-pressure-clock.json";

impl PressureClock {
    /// The clock as it goes to disk at `now` (`now_ms` the same moment in ms since the epoch):
    /// the last measurement as a wall-clock time, and the stuck count.
    pub(super) fn saved(&self, now: std::time::Instant, now_ms: u64) -> Value {
        let wall = |at: std::time::Instant| {
            let ago =
                u64::try_from(now.saturating_duration_since(at).as_millis()).unwrap_or(u64::MAX);
            now_ms.saturating_sub(ago)
        };
        let walk = self
            .walk
            .map(|(at, bytes, free)| json!({"atMs": wall(at), "bytes": bytes, "freeBytes": free}));
        json!({"lastMs": self.last.map(wall), "stillOver": self.still_over, "stuck": self.stuck,
               "walk": walk})
    }

    /// The clock [`Self::saved`] wrote, read back at `now` (`now_ms`). A time in the future (a
    /// clock set back) counts as now; anything unreadable is a fresh clock.
    pub(super) fn restored(saved: &Value, now: std::time::Instant, now_ms: u64) -> Self {
        let mut clock = Self::default();
        let at = |ms: u64| {
            let ago = std::time::Duration::from_millis(now_ms.saturating_sub(ms));
            now.checked_sub(ago).unwrap_or(now)
        };
        // A walk dated in the future (a clock set back) is dropped, not taken as made now: it
        // would bound the store for a whole WALK_TRUSTED more.
        let walk = &saved["walk"];
        clock.walk = walk["atMs"]
            .as_u64()
            .filter(|at_ms| *at_ms <= now_ms)
            .zip(walk["bytes"].as_u64())
            .zip(walk["freeBytes"].as_u64())
            .map(|((at_ms, bytes), free)| (at(at_ms), bytes, free));
        let Some(last_ms) = saved["lastMs"].as_u64() else { return clock };
        clock.last = Some(at(last_ms));
        clock.still_over = saved["stillOver"].as_bool().unwrap_or(false);
        clock.stuck = saved["stuck"].as_u64().and_then(|n| u32::try_from(n).ok()).unwrap_or(0);
        clock
    }

    /// The clock in `path`, or a fresh one.
    pub(super) fn load(path: &std::path::Path) -> Self {
        let saved = std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .unwrap_or(Value::Null);
        Self::restored(&saved, std::time::Instant::now(), now_ms())
    }

    /// Writes the clock to `path` (a temp file renamed over it). A failed write is logged once
    /// per call and changes nothing else: the next start measures at once, as before.
    pub(super) fn save(&self, path: &std::path::Path) {
        let text = self.saved(std::time::Instant::now(), now_ms()).to_string();
        let tmp = path.with_extension("json.tmp");
        if let Err(e) =
            crate::home_fs::write(&tmp, text).and_then(|()| crate::home_fs::rename(&tmp, path))
        {
            tracing::warn!("store pressure: keep the pass clock: {e}");
        }
    }
}

/// Whether a pass's report (`store_pressure_pass`) freed anything: a chat archived, or the store
/// at least [`FREED_MIN_BYTES`] smaller after than before.
///
/// Austin's Mac, 2026-12-15: the disk 146 GB under its 15% floor from other programs' files, the
/// store 17.6 GB of a 499 GB cap. Each pass recompacted closed chats and the store came out a few
/// MB smaller (17.520 GB to 17.459 GB), which counted as freed: the stuck count went back to 0
/// every pass, so the backoff never grew and a 10-170 s walk ran every 5-10 minutes (692 passes,
/// 4.4 h of directory walking) on a Mac already at 100% CPU.
pub(super) fn pass_freed(report: &Value) -> bool {
    let archived = report["coldArchived"].as_u64().unwrap_or(0) > 0;
    let before = report["before"]["storeBytes"].as_u64();
    let after = report["after"]["storeBytes"].as_u64();
    let shrank =
        matches!((before, after), (Some(b), Some(a)) if b.saturating_sub(a) >= FREED_MIN_BYTES);
    archived || shrank
}

/// Every regular file's size under `dir`, symlinks not followed. A folder that does not read is
/// left out (a chat being moved), never the reason for no answer.
fn dir_bytes(dir: &std::path::Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(at) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&at) else { continue };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                stack.push(entry.path());
            } else if kind.is_file()
                && let Ok(meta) = entry.metadata()
            {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

/// Tests: [`dir_bytes`].
#[cfg(test)]
pub(super) fn tests_dir_bytes(dir: &std::path::Path) -> u64 {
    dir_bytes(dir)
}

impl Hub {
    /// The store's sessions folder, when it has one on disk.
    fn store_root(&self) -> Option<PathBuf> {
        self.store.session_path("_").and_then(|p| p.parent().map(std::path::Path::to_path_buf))
    }

    /// Where [`PressureClock`] is kept: beside the sessions folder, so each store (and each
    /// test's) has its own. None for a store with no folder.
    pub(super) fn pressure_clock_path(&self) -> Option<PathBuf> {
        Some(self.store_root()?.parent()?.join(CLOCK_FILE))
    }

    /// Takes the walk the daemon before this one kept (`clock`, read from [`CLOCK_FILE`]) as this
    /// daemon's last walk, unless this daemon walked already: no walk at its start while that one
    /// still bounds the store (module docs).
    pub(super) fn adopt_kept_walk(&self, clock: &PressureClock) {
        let mut memo = self.store_pressure_memo.lock().unwrap_or_else(|e| e.into_inner());
        memo.walk = memo.walk.or(clock.walk);
    }

    /// Puts this daemon's last walk in `clock`, to be saved with it for the next daemon.
    pub(super) fn keep_walk(&self, clock: &mut PressureClock) {
        clock.walk = self.store_pressure_memo.lock().unwrap_or_else(|e| e.into_inner()).walk;
    }

    /// Measures the store now (blocking: a `statvfs` and, with a cap, a walk). None for a store
    /// with no folder (memory) or a disk that does not answer.
    pub(super) fn store_pressure(&self, store: &crate::config::StoreConfig) -> Option<Pressure> {
        let root = self.store_root()?;
        let mut pressure = self.store_space(store, None)?;
        pressure.store_bytes = pressure.cap.map(|_| {
            let bytes = dir_bytes(&root);
            let mut memo = self.store_pressure_memo.lock().unwrap_or_else(|e| e.into_inner());
            memo.walk = Some((std::time::Instant::now(), bytes, pressure.free));
            memo.walks += 1;
            bytes
        });
        Some(pressure)
    }

    /// A wake's measure (module docs): one `statvfs`, and the store's bytes estimated with no walk
    /// (an upper bound unless other files on the disk shrank since the walk): by the disk's used
    /// bytes when those are under the relief line, else by the last walk (at most [`WALK_TRUSTED`]
    /// old) plus what the disk filled since. None: no store to measure, or the estimate needs a
    /// walk (none recent, or it is over the cap).
    fn store_pressure_bound(&self, store: &crate::config::StoreConfig) -> Option<Pressure> {
        let mut space = self.store_space(store, None)?;
        let Some(cap) = space.cap else { return Some(space) };
        let used = space.total.saturating_sub(space.free);
        let walked = self.store_pressure_memo.lock().unwrap_or_else(|e| e.into_inner()).walk;
        // A walk at least every WALK_TRUSTED, whatever the bound: on a compressing filesystem
        // (btrfs zstd, ZFS lz4) or with clones the store's logical bytes can pass the disk's
        // used bytes.
        let (_, bytes, free) = walked.filter(|w| w.0.elapsed() < WALK_TRUSTED)?;
        let grown = bytes.saturating_add(free.saturating_sub(space.free));
        let bound = if used <= cap / 10 * RELIEF { grown.min(used) } else { grown };
        if bound > cap {
            return None;
        }
        space.store_bytes = Some(bound);
        Some(space)
    }

    /// The disk's room now (one `statvfs`) with `store_bytes` as given: no walk.
    fn store_space(
        &self,
        store: &crate::config::StoreConfig,
        store_bytes: Option<u64>,
    ) -> Option<Pressure> {
        let root = self.store_root()?;
        let space = crate::recovery::space(&root)?;
        let cap = store.store_cap(space.total);
        Some(Pressure {
            free: space.free,
            total: space.total,
            store_bytes: cap.and(store_bytes),
            cap,
            floor_percent: store.free_floor_percent(),
        })
    }

    /// Measures the store and, under pressure, frees room in it (module docs). Blocking. The
    /// pass's report, or None when there was no pressure (or no store to measure).
    pub(super) fn relieve_store_pressure(
        self: &Arc<Self>,
        store: &crate::config::StoreConfig,
        archive: &mut ArchivePressure,
    ) -> Option<Value> {
        // Under its limits by a bound from the last walk: no walk (module docs). A bound over
        // the real bytes that is still under the cap leaves no excess, as a walk would.
        if let Some(bound) = self.store_pressure_bound(store)
            && !bound.over()
        {
            archive.expire_attempts(Instant::now());
            archive.observe(bound, false);
            return None;
        }
        let before = self.store_pressure(store)?;
        archive.expire_attempts(Instant::now());
        archive.observe(before, false);
        if !before.over() {
            return None;
        }
        // Under its cap, and the disk short of its floor by more than the whole store: even
        // taking every byte acpmux holds cannot reach the floor, so a pass only walks and
        // recompacts for nothing. Report it stuck (nothing freed) so the clock backs off to
        // [`STUCK_CHECK_MAX`] instead of passing every [`CHECK_EVERY`].
        if before.store_excess() == 0
            && before.store_bytes.is_some_and(|bytes| before.disk_deficit() > bytes)
        {
            tracing::info!(
                free = before.free,
                store = ?before.store_bytes,
                deficit = before.disk_deficit(),
                "store pressure: disk under its floor from files acpmux does not hold; no pass"
            );
            return Some(json!({
                "before": before.json(),
                "after": before.json(),
                "skipped": "disk deficit exceeds the whole store",
                "coldArchiveRan": false,
                "coldArchived": 0,
                "coldArchivedFreedBytes": 0,
                "stillOver": true,
            }));
        }
        Some(self.store_pressure_pass(store, before, archive))
    }

    fn store_pressure_pass(
        self: &Arc<Self>,
        store: &crate::config::StoreConfig,
        before: Pressure,
        archive: &mut ArchivePressure,
    ) -> Value {
        let started = std::time::Instant::now();
        // 1. Compact every closed chat, any age (one pass at a time with `_acpmux/retention`).
        let compacted = if self.retention_running.swap(true, Ordering::SeqCst) {
            json!({"skipped": "a log retention pass is already running"})
        } else {
            let _running = PressureRelease(self.retention_running.clone());
            match self.retain_logs_any_age() {
                Ok(report) => report,
                Err(e) => json!({"error": e.message}),
            }
        };
        // 2. Cold-archive closed chats, oldest first, when pressure rises or the bounded recheck is due.
        let mut now = self.store_pressure(store).unwrap_or(before);
        let mut archived = 0u64;
        let mut archived_freed = 0u64;
        let archive_due = !now.relieved() && archive.due(before, Instant::now());
        if archive_due {
            let hosted = Self::live_host_sessions();
            let mut sessions: Vec<_> = self
                .sessions()
                .into_iter()
                .filter(|s| s.read_meta(|m| m.status) == SessionStatus::Closed)
                .collect();
            sessions.sort_by_key_erased(|s| s.read_meta(|m| m.updated_at));
            let mut since_measure = 0u64;
            for session in sessions {
                if self.shutting_down() || now.relieved() {
                    break;
                }
                // `cold_archive_chat` takes Idle chats too: only closed ones go here.
                if session.read_meta(|m| m.status) != SessionStatus::Closed {
                    continue;
                }
                // Brought back lately: a read wants it; archiving it again only churns
                // (`cold_archive.rs` `Recent`).
                if self.rehydrated_lately(&session) {
                    continue;
                }
                if !archive.start_attempt(&session.id, Instant::now()) {
                    continue;
                }
                let Ok(preview) = self.cold_archive_chat(&session, None, &hosted) else {
                    continue;
                };
                let freed = preview.bytes_before.saturating_sub(preview.bytes_after);
                archived += 1;
                archived_freed += freed;
                now = now.after_freeing(freed);
                since_measure += 1;
                if since_measure >= MEASURE_EVERY_CHATS {
                    since_measure = 0;
                    // The disk again (one `statvfs`), the store's bytes as freed: a walk of the
                    // whole store each 16 chats was most of a pass's time on Leo's Mac.
                    if let Some(measured) = self.store_space(store, now.store_bytes) {
                        now = measured;
                    }
                }
            }
        }
        // 3. Still under pressure: the logs of open chats nothing is using this instant (an open
        // chat is never closed, so steps 1 and 2 never see it). Its long tool output and raw
        // harness lines go as for a closed chat; every message stays.
        let mut live_compacted = json!({"skipped": "relieved"});
        if !now.relieved() && !self.shutting_down() {
            live_compacted = if self.retention_running.swap(true, Ordering::SeqCst) {
                json!({"skipped": "a log retention pass is already running"})
            } else {
                let _running = PressureRelease(self.retention_running.clone());
                match self.retain_logs_live_idle() {
                    Ok(report) => report,
                    Err(e) => json!({"error": e.message}),
                }
            };
            now = self.store_pressure(store).unwrap_or(now);
        }
        let after = self.store_pressure(store).unwrap_or(now);
        if archive_due {
            archive.last_pass = Some(Instant::now());
        }
        archive.observe(after, archive_due);
        tracing::warn!(
            free_before = before.free,
            free_after = after.free,
            store_before = ?before.store_bytes,
            store_after = ?after.store_bytes,
            cap = ?before.cap,
            archive_due,
            archived,
            "store pressure: compacted closed chats and cold-archived {archived} in {} ms{}",
            started.elapsed().as_millis(),
            if after.over() { "; still over" } else { "" }
        );
        json!({
            "before": before.json(),
            "after": after.json(),
            "compacted": compacted,
            "liveCompacted": live_compacted,
            "coldArchiveRan": archive_due,
            "coldArchived": archived,
            "coldArchivedFreedBytes": archived_freed,
            "stillOver": after.over(),
        })
    }
}

/// Ends the pass's hold on `Hub::retention_running` however it ends.
struct PressureRelease(Arc<AtomicBool>);

impl Drop for PressureRelease {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "store_pressure_tests.rs"]
mod tests;
