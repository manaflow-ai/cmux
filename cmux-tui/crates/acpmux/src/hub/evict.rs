//! Part of `Hub`; see `hub/mod.rs`. An idle chat is a row, not a session in memory (Leo
//! 2026-11-14: "memory and cpu staying flat on infinite chats ... the dream of never ever
//! needing to close a tab or workspace or anything").
//!
//! A chat with no agent (hibernated, `idle.rs`, or closed), no client attached, no turn, nothing
//! queued, asked or running below it, nothing unwritten, and no use for `ACPMUX_EVICT_IDLE_SECS`
//! leaves the session map: its `Session` (channels, locks, the meta writer's saved copy, the
//! context snapshot) is dropped, and the tier keeps an [`Evicted`] row: its metadata, for the
//! whole-set reads (names, adoption, keys), and its list row's bytes in both forms, for a list
//! page. Anything that reads it by id goes through [`Hub::session_get`], which reads its
//! metadata from the store and makes the session again as a daemon start does
//! (`install_stored_session`); its log is read when a reader asks for it, as after a start.
//!
//! A chat leaves only when the map's entry is the one handle anybody holds (checked under the map
//! lock after the list order lets go of its own), so no request that already holds it can change
//! a copy nobody sees again. On by default: a chat idle [`DEFAULT_EVICT_IDLE_SECS`] leaves;
//! `ACPMUX_EVICT_IDLE_SECS` sets another period, 0 turns it off (Leo 2026-10-21: "Fix it in small
//! PRs, defaulting to aggressive savings."). At n=1,000 it took the whole app from 0.362 to 0.230
//! MB a chat (acpmux 233.5 to 190.3 MB).

use super::*;
use cmux_tui_util::sort::SliceSortErased as _;

#[path = "evict_index.rs"]
mod index;

/// The env var that sets eviction's period: seconds of no use after which an idle chat leaves
/// memory (0: off; unset or unreadable: [`DEFAULT_EVICT_IDLE_SECS`]).
pub(crate) const EVICT_IDLE_ENV: &str = "ACPMUX_EVICT_IDLE_SECS";

/// How long a chat stays in memory idle when `ACPMUX_EVICT_IDLE_SECS` is unset: ten minutes, five
/// times the agent's own idle period (`ACPMUX_IDLE_CHILD_SECS`, 2 min), so a chat put down and
/// picked up again within a few minutes never reads back from disk.
pub(crate) const DEFAULT_EVICT_IDLE_SECS: u64 = 600;

/// Eviction's period in seconds from `ACPMUX_EVICT_IDLE_SECS`'s value: 0 is off, unset or not a
/// number is the default.
pub(crate) fn evict_idle_secs(value: Option<&str>) -> u64 {
    value.and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(DEFAULT_EVICT_IDLE_SECS)
}

/// The env var that caps the chats in memory: past it the reaper evicts the least recently used
/// chats that may leave, however recently they were used (0 or unset: no cap).
pub(crate) const RESIDENT_CAP_ENV: &str = "ACPMUX_RESIDENT_CAP";

/// How often the reaper looks at the resident count while a cap is set: a chat made or read back
/// anywhere can push the count over it, and no one place sees them all.
const CAP_LOOK: std::time::Duration = std::time::Duration::from_secs(5);

/// How many rehydrate times the tier keeps for `status` (the newest).
const REHYDRATE_SAMPLES: usize = 4096;

/// How many chats one pass evicts at most, so a pass after a long sleep stays short.
const EVICT_AT_ONCE: usize = 256;

/// One evicted chat: what the whole-set reads and a list page need without its session, about
/// 1 kB. Its whole metadata stays in the store: a chat's is ~11 kB (most of it the cmux guidance
/// every chat carries), and kept here it cost about what the session it replaced did (dhat,
/// n=1,000: 27 kB a row against 30 kB a session).
pub(crate) struct Evicted {
    pub(super) keys: EvictedKeys,
    /// Its list row (no tools) and full row (with tools), serialized when it left.
    list: PackedRow,
    full: PackedRow,
}

/// What a whole-set read or a create's check matches an evicted chat by: the fields of its
/// metadata they read, nothing else.
#[derive(Clone)]
pub(crate) struct EvictedKeys {
    pub(super) id: String,
    pub(super) name: String,
    pub(super) status: SessionStatus,
    pub(super) updated_at: u64,
    /// Its `session.alias` tag's value.
    pub(super) alias: Option<String>,
    pub(super) handle: Option<String>,
    pub(super) former_names: Vec<String>,
    pub(super) create_key: Option<String>,
    pub(super) agent_session_id: Option<String>,
    /// Its summary's `hasDraft` ([`super::views::has_draft`]) when it left: a census's
    /// `activeOnly` keeps it by this, unbuilt (an evicted chat has no work below).
    pub(super) has_draft: bool,
}

impl EvictedKeys {
    pub(super) fn of(m: &SessionMeta) -> Self {
        Self {
            id: m.id.clone(),
            name: m.name.clone(),
            status: m.status,
            updated_at: m.updated_at,
            alias: m.tags.get("session.alias").map(|tag| tag.value.clone()),
            handle: m.handle.clone(),
            former_names: m.former_names.clone(),
            create_key: m.create_key.clone(),
            agent_session_id: m.agent_session_id.clone(),
            has_draft: super::views::has_draft(m),
        }
    }
}

/// A list row's bytes, packed against the tier's shared row ([`Tier::row_dict`]): rows have the
/// same keys and mostly the same values, so each keeps little more than what differs (a 3.5 kB
/// row is a few hundred bytes). Unpacked when a list page reads it.
enum PackedRow {
    Packed {
        dict: Arc<RowDict>,
        len: u32,
        bytes: Box<[u8]>,
    },
    /// Kept as it is when packing failed, or did not make it smaller.
    Plain(Arc<str>),
}

/// The zstd level rows are packed at: an eviction packs two rows, a list page unpacks them.
const ROW_LEVEL: i32 = 3;

/// The shared row, prepared once for packing and for unpacking: a list page unpacks every
/// evicted row it shows, and loading the raw row into each unpack cost more than the unpack.
pub(crate) struct RowDict {
    pack: zstd::dict::EncoderDictionary<'static>,
    unpack: zstd::dict::DecoderDictionary<'static>,
}

impl RowDict {
    fn new(row: &[u8]) -> Self {
        Self {
            pack: zstd::dict::EncoderDictionary::copy(row, ROW_LEVEL),
            unpack: zstd::dict::DecoderDictionary::copy(row),
        }
    }
}

impl PackedRow {
    fn pack(text: Arc<str>, dict: &Arc<RowDict>) -> Self {
        let packed = u32::try_from(text.len()).ok().and_then(|len| {
            let mut packer = zstd::bulk::Compressor::with_prepared_dictionary(&dict.pack).ok()?;
            let bytes = packer.compress(text.as_bytes()).ok()?;
            (bytes.len() < text.len()).then_some((len, bytes))
        });
        match packed {
            Some((len, bytes)) => {
                Self::Packed { dict: dict.clone(), len, bytes: bytes.into_boxed_slice() }
            }
            None => Self::Plain(text),
        }
    }

    fn text(&self) -> Arc<str> {
        match self {
            Self::Plain(text) => text.clone(),
            Self::Packed { dict, len, bytes } => {
                let unpacked = zstd::bulk::Decompressor::with_prepared_dictionary(&dict.unpack)
                    .and_then(|mut d| d.decompress(bytes, *len as usize))
                    .ok()
                    .and_then(|raw| String::from_utf8(raw).ok());
                // It packed bytes that were a string; nothing else can come back.
                unpacked.map(Into::into).unwrap_or_else(|| "null".into())
            }
        }
    }

    /// Bytes it holds besides the shared row.
    #[cfg(test)]
    fn held(&self) -> usize {
        match self {
            Self::Plain(text) => text.len(),
            Self::Packed { bytes, .. } => bytes.len(),
        }
    }
}

impl Evicted {
    pub(super) fn id(&self) -> &str {
        &self.keys.id
    }

    pub(super) fn updated_at(&self) -> u64 {
        self.keys.updated_at
    }

    pub(super) fn status(&self) -> SessionStatus {
        self.keys.status
    }

    pub(super) fn row_text(&self, with_tools: bool) -> Arc<str> {
        if with_tools { self.full.text() } else { self.list.text() }
    }

    /// Bytes its rows hold besides the shared row.
    #[cfg(test)]
    pub(super) fn rows_held(&self) -> usize {
        self.list.held() + self.full.held()
    }

    #[cfg(test)]
    pub(super) fn from_keys_for_test(keys: EvictedKeys) -> Self {
        let empty: Arc<str> = Arc::from("{}");
        Self { keys, list: PackedRow::Plain(empty.clone()), full: PackedRow::Plain(empty) }
    }
}

/// The evicted chats, by id.
pub(crate) struct Tier {
    rows: StdMutex<index::EvictedIndex>,
    /// Idle period after which a chat leaves, in hub clock nanoseconds; 0: never.
    after_ns: AtomicU64,
    pub(super) evictions: AtomicU64,
    pub(super) rehydrations: AtomicU64,
    /// The most chats left in memory ([`RESIDENT_CAP_ENV`]); 0: no cap.
    cap: std::sync::atomic::AtomicUsize,
    /// How long the newest rehydrates took, in microseconds (a ring of [`REHYDRATE_SAMPLES`]).
    rehydrate_us: StdMutex<std::collections::VecDeque<u64>>,
    /// The last pass stopped at [`EVICT_AT_ONCE`]: due chats remain that nothing kept.
    pub(super) more_due: AtomicBool,
    /// A partial pass left candidates it never tried. Allow a bounded pause before continuing.
    overflow_retry: AtomicBool,
    /// The row every evicted row is packed against ([`PackedRow`]): the first one evicted.
    row_dict: StdMutex<Option<Arc<RowDict>>>,
}

impl Default for Tier {
    fn default() -> Self {
        // A unit test's hub starts with eviction off and turns it on itself (`set_after`): a test
        // that moves the hub clock past ten minutes would otherwise see its chats leave.
        let secs = if cfg!(test) {
            0
        } else {
            evict_idle_secs(std::env::var(EVICT_IDLE_ENV).ok().as_deref())
        };
        Self {
            rows: Default::default(),
            after_ns: AtomicU64::new(secs.saturating_mul(1_000_000_000)),
            evictions: AtomicU64::new(0),
            rehydrations: AtomicU64::new(0),
            cap: std::sync::atomic::AtomicUsize::new(
                std::env::var(RESIDENT_CAP_ENV)
                    .ok()
                    .and_then(|v| v.trim().parse().ok())
                    .unwrap_or(0),
            ),
            rehydrate_us: Default::default(),
            more_due: AtomicBool::new(false),
            overflow_retry: AtomicBool::new(false),
            row_dict: StdMutex::new(None),
        }
    }
}

impl Tier {
    fn lock(&self) -> std::sync::MutexGuard<'_, index::EvictedIndex> {
        self.rows.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(super) fn after(&self) -> Option<std::time::Duration> {
        let ns = self.after_ns.load(Ordering::Relaxed);
        (ns != 0).then(|| std::time::Duration::from_nanos(ns))
    }

    #[cfg(test)]
    pub(crate) fn set_after(&self, after: Option<std::time::Duration>) {
        let ns = after.map_or(0, |d| u64::try_from(d.as_nanos()).unwrap_or(u64::MAX).max(1));
        self.after_ns.store(ns, Ordering::Relaxed);
    }

    pub(super) fn len(&self) -> usize {
        self.lock().len()
    }

    /// The most chats the reaper leaves in memory, None when no cap is set.
    pub(super) fn cap(&self) -> Option<usize> {
        Some(self.cap.load(Ordering::Relaxed)).filter(|c| *c != 0)
    }

    #[cfg(test)]
    pub(crate) fn set_cap(&self, cap: Option<usize>) {
        self.cap.store(cap.unwrap_or(0), Ordering::Relaxed);
    }

    fn note_rehydrate(&self, took: std::time::Duration) {
        let mut ring = self.rehydrate_us.lock().unwrap_or_else(|e| e.into_inner());
        if ring.len() == REHYDRATE_SAMPLES {
            ring.pop_front();
        }
        ring.push_back(u64::try_from(took.as_micros()).unwrap_or(u64::MAX));
    }

    /// (samples, p50, p99) of the newest rehydrate times in microseconds; zeros when none.
    pub(crate) fn rehydrate_quantiles(&self) -> (usize, u64, u64) {
        let mut v: Vec<u64> =
            self.rehydrate_us.lock().unwrap_or_else(|e| e.into_inner()).iter().copied().collect();
        if v.is_empty() {
            return (0, 0, 0);
        }
        v.sort_unstable();
        let last = v.len().saturating_sub(1);
        let at = |q: f64| {
            let rank = ((last as f64) * q).round() as usize;
            v.get(rank.min(last)).copied().unwrap_or(0)
        };
        (v.len(), at(0.5), at(0.99))
    }

    /// The shared row rows are packed against, `first` when there is none yet.
    fn row_dict(&self, first: &str) -> Arc<RowDict> {
        let mut dict = self.row_dict.lock().unwrap_or_else(|e| e.into_inner());
        dict.get_or_insert_with(|| Arc::new(RowDict::new(first.as_bytes()))).clone()
    }

    /// `session`'s row for this tier: its keys and both list rows, packed.
    fn row_of(&self, meta: &SessionMeta, list: Arc<str>, full: Arc<str>) -> Evicted {
        let dict = self.row_dict(&list);
        Evicted {
            keys: EvictedKeys::of(meta),
            list: PackedRow::pack(list, &dict),
            full: PackedRow::pack(full, &dict),
        }
    }

    /// How many evicted chats are not closed: they count as live, as they did in memory (`O(1)`).
    pub(super) fn live_len(&self) -> usize {
        self.lock().live_len()
    }

    pub(super) fn contains(&self, id: &str) -> bool {
        self.lock().contains_key(id)
    }

    pub(super) fn get(&self, id: &str) -> Option<Arc<Evicted>> {
        self.lock().get(id).cloned()
    }

    /// Whether any evicted chat carries exact `name` (`O(log N)`).
    pub(super) fn has_name(&self, name: &str) -> bool {
        self.lock().has_name(name)
    }

    /// Every evicted row, in no order.
    pub(super) fn rows(&self) -> Vec<Arc<Evicted>> {
        self.lock().rows()
    }

    /// Every non-closed evicted row, newest first (`O(K)`).
    pub(super) fn open_rows(&self) -> Vec<Arc<Evicted>> {
        self.lock().open_rows()
    }

    /// Up to `most` non-closed evicted rows with `updated_at <= from`, newest first (`O(log K + most)`).
    pub(super) fn open_rows_from(&self, from: Option<u64>, most: usize) -> Vec<Arc<Evicted>> {
        self.lock().open_rows_from(from, most)
    }

    /// Every evicted chat's name: used for not-found close-match suggestions.
    pub(super) fn names(&self) -> Vec<String> {
        self.lock().names()
    }

    /// First unused `agent` or `agent-N` across `resident` and evicted names (single lock, zero `names()` clone).
    pub(super) fn first_free_agent_name(
        &self,
        resident: &std::collections::HashSet<String>,
        agent: &str,
    ) -> String {
        self.lock().first_free_agent_name(resident, agent)
    }

    /// `name` if unused across `resident` and evicted names, else first unused `name-N` (single lock).
    pub(super) fn first_free_suffixed_name(
        &self,
        resident: &std::collections::HashSet<String>,
        name: &str,
    ) -> String {
        self.lock().first_free_suffixed_name(resident, name)
    }
}

impl Hub {
    /// Session `id`, from the map or, when it was evicted, made again from the store: every read
    /// by id that may meet an evicted chat goes through here.
    pub(crate) fn session_get(&self, id: &str) -> Option<Arc<Session>> {
        if let Some(session) = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id) {
            return Some(session.clone());
        }
        self.rehydrate(id)
    }

    /// Makes evicted chat `id` a session in the map again, from its stored metadata. None when it
    /// is not evicted (or the store no longer has it).
    pub(super) fn rehydrate(&self, id: &str) -> Option<Arc<Session>> {
        if !self.evicted.contains(id) {
            return None;
        }
        let began = std::time::Instant::now();
        // One rehydrate per chat at once: the map lock is held from the check to the insert by
        // `install_stored_session`, and the tier row goes only after the session is in the map,
        // so a reader between them finds one or the other.
        let meta = match self.store.load_startup(id) {
            Ok(Some(meta)) if meta.id == id => meta,
            other => {
                tracing::warn!(session = %id, ok = other.is_ok(), "evicted chat not in the store");
                return None;
            }
        };
        self.install_stored_session_quiet(meta);
        let session = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned();
        if session.is_some() && self.evicted.lock().remove(id).is_some() {
            self.evicted.rehydrations.fetch_add(1, Ordering::Relaxed);
            self.evicted.note_rehydrate(began.elapsed());
            tracing::debug!(session = %id, took_us = began.elapsed().as_micros() as u64, "rehydrated");
        }
        session
    }

    /// Brings back every evicted chat `key` may name (its id or qualified id, whole name, alias,
    /// last name segments, or a prefix of id, name or alias), so a resolve by key picks among the
    /// same chats it did before any left memory (`Hub::resolve_here` and the other name reads).
    pub(super) fn rehydrate_named(&self, key: &str) {
        if key.is_empty() {
            return;
        }
        let qualified = SessionReceipt::split_qualified_id(key)
            .filter(|(host, _)| *host == LOCAL_HOST_ID)
            .map(|(_, id)| id);
        let ids = self.evicted.lock().ids_matching_named(key, qualified);
        for id in ids {
            self.rehydrate(&id);
        }
    }

    /// Brings back any evicted chat created under `key` (`O(1)` via `by_create_key`).
    pub(super) fn rehydrate_by_create_key(&self, key: &str) {
        let ids = self.evicted.lock().ids_by_create_key(key);
        for id in ids {
            self.rehydrate(&id);
        }
    }

    /// Brings back any evicted chat that `session/new` may collide with by `id`, `create_key`,
    /// `name`, or adopted `agent_session_id` (`O(1)` / `O(log N)` across exact indexes).
    pub(super) fn rehydrate_for_create(
        &self,
        id: &str,
        create_key: Option<&str>,
        name: Option<&str>,
        agent_session_id: Option<&str>,
    ) {
        let ids = self.evicted.lock().ids_for_create(id, create_key, name, agent_session_id);
        for id in ids {
            self.rehydrate(&id);
        }
    }

    /// Whether `session` may leave memory now (`now`: hub clock, `after`: its idle period).
    fn evictable(&self, session: &Session, now: u64, after: u64) -> bool {
        self.kept_because(session, now, after).is_none()
    }

    /// Why `session` stays in memory now, or None when it may leave.
    pub(super) fn kept_because(
        &self,
        session: &Session,
        now: u64,
        after: u64,
    ) -> Option<&'static str> {
        let checks: [(&'static str, &dyn Fn() -> bool); 25] = [
            ("recently active", &|| {
                let last = session.last_active.load(Ordering::SeqCst);
                last != 0 && last.saturating_add(after) > now
            }),
            ("loading logs", &|| !self.logs_loaded()),
            ("awake", &|| !matches!(session.status(), SessionStatus::Closed | SessionStatus::Idle)),
            ("hub stopping", &|| self.stopping.load(Ordering::SeqCst)),
            ("has an agent", &|| !session.child.try_lock().is_ok_and(|c| c.is_none())),
            ("attached", &|| session.attached.load(Ordering::SeqCst) != 0),
            ("in a turn", &|| session.turn().is_some()),
            ("harness turn", &|| session.harness_turn.load(Ordering::SeqCst)),
            ("queued", &|| session.queued() != 0),
            // Its inbound loop holds it only weakly between items: an item queued, or a sender
            // beside its own (an agent, a reader), still has work for it.
            // A chat that never made its channel has nothing inbound (read, not made, here).
            ("inbound", &|| {
                session.inbound.get().is_some_and(|ch| {
                    ch.tx.strong_count() > 1 || ch.tx.capacity() < ch.tx.max_capacity()
                })
            }),
            ("asks in flight", &|| session.asks_in_flight.load(Ordering::SeqCst) != 0),
            ("agent requests", &|| session.agent_requests.load(Ordering::SeqCst) != 0),
            ("permissions pending", &|| !session.pending_permissions().is_empty()),
            ("secret wait", &|| self.secrets.waiting_in(&session.id)),
            ("work below", &|| self.holds_work_below_read(session)),
            ("continuation", &|| self.continuation_pending(session)),
            ("moving", &|| {
                let marked = !session.moving.lock().is_ok_and(|m| m.is_none());
                // A committed move closed the session and recorded `moved_to`; rehydration
                // restores the `MOVED_AWAY` freeze from metadata (`hub/install.rs`).
                marked
                    && !(session.status() == SessionStatus::Closed
                        && session.read_meta(|m| m.moved_to.is_some()))
            }),
            ("loading", &|| session.loading.load(Ordering::SeqCst)),
            ("restoring", &|| session.restoring.load(Ordering::SeqCst)),
            ("closing", &|| session.closing.load(Ordering::SeqCst)),
            ("purging", &|| session.purging.load(Ordering::SeqCst)),
            ("unflushed", &|| !session.unflushed.lock().is_ok_and(|u| u.is_empty())),
            ("parked", &|| !session.parked.lock().is_ok_and(|p| p.is_none())),
            ("watching", &|| {
                // `watch_tick` never watches closed sessions (`hub/watch_tick.rs`).
                session.read_meta(|m| m.status != SessionStatus::Closed && m.watching.is_some())
            }),
            ("tag expiry", &|| {
                session.read_meta(|m| views::next_tag_expiry(m, crate::store::now_ms()).is_some())
            }),
        ];
        checks.iter().find(|(_, kept)| kept()).map(|(why, _)| *why)
    }

    /// When the first resident chat's eviction falls due, on the hub clock (the idle reaper sleeps
    /// until then). None when eviction is off or no chat is a candidate.
    ///
    /// A chat already past its deadline that is still here was kept (`kept_because`, another
    /// holder, a failed barrier): it is tried again one `after` later, not now, or the reaper wakes
    /// at once, finds it kept and sleeps until the same past deadline, in a loop (98% CPU and 330
    /// wakeups/s idle in the n=100 bench). Only when the last pass stopped at [`EVICT_AT_ONCE`] do
    /// past deadlines wake it at once.
    pub(super) fn next_evict_deadline(&self) -> Option<std::time::Duration> {
        let now_ns = self.clock_now();
        let now = std::time::Duration::from_nanos(now_ns);
        // With a cap set, look at the count every [`CAP_LOOK`].
        let cap_look = self.evicted.cap().map(|_| now + CAP_LOOK);
        if !self.logs_loaded() {
            return cap_look;
        }
        let Some(after) = self.evicted.after() else { return cap_look };
        let after_ns = u64::try_from(after.as_nanos()).unwrap_or(u64::MAX);
        let overflow_retry = self.evicted.overflow_retry.load(Ordering::Relaxed);
        let retry = if self.evicted.more_due.load(Ordering::Relaxed) {
            now
        } else if overflow_retry {
            now + after.min(CAP_LOOK)
        } else {
            now + after
        };
        self.session_handles()
            .iter()
            .filter(|s| s.child.try_lock().is_ok_and(|c| c.is_none()))
            .filter(|s| s.attached.load(Ordering::Relaxed) == 0)
            .map(|s| {
                let since = s.last_active.load(Ordering::Relaxed);
                let tried = s.evict_tried_at.load(Ordering::Relaxed);
                if since == 0 && tried == 0 {
                    // Untried startup-stale sessions leave immediately once evictable, without
                    // spinning on kept sessions (e.g. open watches) or bypassing overflow pacing.
                    if !overflow_retry && self.evictable(s, now_ns, after_ns) { now } else { retry }
                } else {
                    let due = std::time::Duration::from_nanos(since.max(tried)) + after;
                    if due > now { due } else { retry }
                }
            })
            .chain(cap_look)
            .min()
    }

    /// One pass of the resident cap: while more chats are in memory than the cap, the least
    /// recently used chat that may leave does, whatever its idle time. A chat `kept_because` keeps
    /// (a turn, an inbound item, a client attached, ...) is never taken, so the count can stay
    /// over the cap while those hold. Returns how many left.
    pub(super) fn evict_over_cap(&self) -> usize {
        let Some(cap) = self.evicted.cap() else { return 0 };
        let resident = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len();
        let Some(mut over) = resident.checked_sub(cap).filter(|o| *o > 0) else { return 0 };
        let now = self.clock_now();
        // After 0: its idle period does not keep a chat, only what `kept_because` finds in it.
        let mut due: Vec<Arc<Session>> =
            self.session_handles().into_iter().filter(|s| self.evictable(s, now, 0)).collect();
        due.sort_by_key_erased(|s| s.last_active.load(Ordering::Relaxed));
        let mut left = 0;
        // Each handle moves into `evict` (see `evict_idle_chats`).
        for s in due {
            if over == 0 {
                break;
            }
            let id = s.id.clone();
            match self.evict(s, now, 0) {
                Ok(()) => {
                    left += 1;
                    over -= 1;
                }
                Err(why) => tracing::debug!(session = %id, %why, "kept in memory over the cap"),
            }
        }
        left
    }

    /// One pass of the idle reaper: every chat due leaves memory (at most [`EVICT_AT_ONCE`]).
    pub(super) fn evict_idle_chats(&self) -> usize {
        crate::usage_stats::prune_transcript_index(crate::store::now_ms());
        let Some(after) = self.evicted.after() else { return 0 };
        let after = u64::try_from(after.as_nanos()).unwrap_or(u64::MAX);
        let now = self.clock_now();
        // A chat this reaper tried within the last idle period and could not evict waits out that
        // period: else the same kept chats fill every batch, `more_due` stays set and the reaper
        // runs pass after pass at once (98.8% CPU, 374 wakeups/s idle at n=1,000).
        let mut due: Vec<Arc<Session>> = self
            .session_handles()
            .into_iter()
            .filter(|s| {
                let tried = s.evict_tried_at.load(Ordering::Relaxed);
                tried == 0 || tried.saturating_add(after) <= now
            })
            .filter(|s| self.evictable(s, now, after))
            .collect();
        // The least recently tried go first (never tried: 0), so more than a batch of kept
        // chats cannot take every batch from the chats behind them in the map's order.
        let overflow = due.len() > EVICT_AT_ONCE;
        if overflow {
            due.select_nth_unstable_by_key(EVICT_AT_ONCE, |s| {
                s.evict_tried_at.load(Ordering::Relaxed)
            });
            due.truncate(EVICT_AT_ONCE);
        }
        // Each handle moves into `evict`: a clone kept here would count as a third holder. Each
        // is marked tried first; one that leaves takes the mark with it.
        let evicted = due
            .into_iter()
            .map(|s| {
                s.evict_tried_at.store(now.max(1), Ordering::Relaxed);
                let id = s.id.clone();
                self.evict(s, now, after)
                    .inspect_err(|why| tracing::debug!(session = %id, %why, "kept in memory"))
            })
            .filter(Result::is_ok)
            .count();
        // A held handle should delay its own retry by the idle period, without imposing
        // that delay on untried chats. Only drain immediately when the entire batch left.
        let drained = evicted == EVICT_AT_ONCE;
        self.evicted.more_due.store(overflow && drained, Ordering::Relaxed);
        self.evicted.overflow_retry.store(overflow && !drained, Ordering::Relaxed);
        evicted
    }

    /// `session` leaves the map for a tier row, when nothing else holds it.
    pub(super) fn evict(&self, session: Arc<Session>, now: u64, after: u64) -> Result<(), String> {
        // Everything it changed is on disk first: its rehydrate reads the store.
        self.meta_barrier(&session).map_err(|e| format!("meta barrier: {}", e.message))?;
        let list = self.own_row_text(&session, false);
        let full = self.own_row_text(&session, true);
        let row = Arc::new(session.read_meta(|m| self.evicted.row_of(m, list, full)));
        let id = session.id.clone();
        // The other long-lived handles let go first: the chat activity's (rebuilt on its next read).
        self.chat_activity_cache.drop_built();
        let mut order = self.list_order_lock();
        let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        // Read again under the map lock: a request may have used it meanwhile.
        let held = sessions.get(&id).is_some_and(|s| Arc::ptr_eq(s, &session));
        if !held {
            return Err("not the map's session".into());
        }
        if let Some(why) = self.kept_because(&session, now, after) {
            return Err(why.into());
        }
        let in_order = Self::order_evict(&mut order, &id, &row);
        // The map's handle and this one: nobody else may still write to it.
        let count = Arc::strong_count(&session);
        if count != 2 {
            if in_order {
                Self::order_restore(&mut order, &id, &session);
            }
            return Err(format!("held elsewhere ({} handles)", count));
        }
        self.evicted.lock().insert(id.clone(), row);
        sessions.remove(&id);
        // Clear per-session static caches while `sessions` is still locked so a concurrent
        // rehydration of `id` cannot insert fresh state that this eviction would then delete.
        forget_evicted_session_caches(&id);
        drop(sessions);
        drop(order);
        self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
        self.agent_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
        self.forget_read_profile(&id);
        self.store.forget_evicted(&id);
        self.chat_activity_cache.invalidate();
        // Evicted rows are served from the packed `Evicted` tier; drop any uncompressed list/full
        // copies `own_row_text` cached in `closed_summary_cache` / `live_row_cache`.
        self.remove_cached_closed_summary(&id);
        self.evicted.evictions.fetch_add(1, Ordering::Relaxed);
        tracing::debug!(session = %id, "evicted: an idle chat is a row");
        Ok(())
    }

    /// Evicted chat `id`'s rows with `stats` as their `usageStats` (none: without it), packed
    /// again and placed where its row was; whether it was replaced. A pass that reads an evicted
    /// chat's usage tells its row here (`usage_view.rs`): a chat that left memory before any pass
    /// read it kept a row with no `usageStats` for good, and one that left with stats kept them
    /// as of that hour. Its row's other fields stay as it left: nothing else of it changed.
    pub(super) fn set_evicted_usage(
        &self,
        id: &str,
        stats: Option<&crate::protocol::session::UsageStats>,
    ) -> bool {
        let Some(old) = self.evicted.lock().get(id).cloned() else { return false };
        let value = match stats.map(serde_json::to_string) {
            Some(Ok(text)) => Some(text),
            Some(Err(_)) => return false,
            None => None,
        };
        let (Some(list), Some(full)) = (
            with_usage_field(&old.list.text(), value.as_deref()),
            with_usage_field(&old.full.text(), value.as_deref()),
        ) else {
            return false;
        };
        let dict = self.evicted.row_dict(&list);
        let row = Arc::new(Evicted {
            keys: old.keys.clone(),
            list: PackedRow::pack(list.into(), &dict),
            full: PackedRow::pack(full.into(), &dict),
        });
        // Lock order as an eviction takes them: the order, then the tier.
        let mut order = self.list_order_lock();
        let mut rows = self.evicted.lock();
        // A rehydrate or another eviction since leaves this row as it is.
        if !rows.get(id).is_some_and(|now| Arc::ptr_eq(now, &old)) {
            return false;
        }
        Self::order_evict(&mut order, id, &row);
        rows.replace_same_keys(id, row);
        true
    }

    /// Evicted chat `id`'s row, as the tier holds it.
    #[cfg(test)]
    pub(crate) fn evicted_row_for_test(&self, id: &str) -> Option<Arc<Evicted>> {
        self.evicted.lock().get(id).cloned()
    }

    /// Why chat `id` would not leave memory now (None when it would, and then it has left): what
    /// a test reads when an eviction it expects does not happen.
    #[cfg(test)]
    pub(crate) fn evict_now_for_test(&self, id: &str) -> Option<String> {
        let after = u64::try_from(self.evicted.after()?.as_nanos()).unwrap_or(u64::MAX);
        let session = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned()?;
        self.evict(session, self.clock_now(), after).err()
    }

    /// How many chats are evicted now, and how many were evicted and rehydrated since the start.
    pub(crate) fn eviction_counts(&self) -> (usize, u64, u64) {
        (
            self.evicted.len(),
            self.evicted.evictions.load(Ordering::Relaxed),
            self.evicted.rehydrations.load(Ordering::Relaxed),
        )
    }
}

/// Row `text` (a JSON object) with `usageStats` set to `stats` (JSON text), or taken out when
/// `stats` is none; its other fields kept as written, in their order. None when it is no object.
pub(super) fn with_usage_field(text: &str, stats: Option<&str>) -> Option<String> {
    use serde::de::{Deserializer, MapAccess, Visitor};
    use serde_json::value::RawValue;
    struct Fields<'a>(Vec<(String, &'a RawValue)>);
    impl<'de> serde::Deserialize<'de> for Fields<'de> {
        fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct Each;
            impl<'de> Visitor<'de> for Each {
                type Value = Fields<'de>;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("a row object")
                }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                    let mut fields = Vec::new();
                    while let Some(entry) = map.next_entry::<String, &'de RawValue>()? {
                        fields.push(entry);
                    }
                    Ok(Fields(fields))
                }
            }
            d.deserialize_map(Each)
        }
    }
    const KEY: &str = "usageStats";
    let Fields(fields) = serde_json::from_str(text).ok()?;
    let mut out = String::with_capacity(text.len() + stats.map_or(0, str::len) + 16);
    out.push('{');
    let mut put = |key: &str, value: &str| {
        if out.len() > 1 {
            out.push(',');
        }
        out.push_str(&serde_json::to_string(key).unwrap_or_default());
        out.push(':');
        out.push_str(value);
    };
    let mut placed = false;
    for (key, value) in &fields {
        if key == KEY {
            if let Some(stats) = stats {
                put(key, stats);
            }
            placed = true;
        } else {
            put(key, value.get());
        }
    }
    if let (false, Some(stats)) = (placed, stats) {
        put(KEY, stats);
    }
    out.push('}');
    Some(out)
}

/// Releases all per-session static in-memory caches when a chat closes.
pub(super) fn forget_session_caches(session_id: &str) {
    super::bridge::forget_delivered_ids(session_id);
    super::cache_alarm::forget(session_id);
    super::sidecars::forget(session_id);
    super::sidecars_turn::forget(session_id);
    super::stalled_turn::forget(session_id);
    super::plan_first::forget(session_id);
    super::turn_frames::shape::forget(session_id);
}

/// Releases per-session static caches on idle eviction while preserving any queued
/// `sidecars_turn` reminders owed to the chat's next prompt.
fn forget_evicted_session_caches(session_id: &str) {
    super::bridge::forget_delivered_ids(session_id);
    super::cache_alarm::forget(session_id);
    super::sidecars::forget(session_id);
    super::sidecars_turn::forget_if_no_pending(session_id);
    super::stalled_turn::forget(session_id);
    super::plan_first::forget(session_id);
    super::turn_frames::shape::forget(session_id);
    super::spend_burn::forget(session_id);
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "evict_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "evict_ivm_tests.rs"]
mod ivm_tests;
