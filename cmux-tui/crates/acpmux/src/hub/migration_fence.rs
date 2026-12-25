//! Split-brain ownership-epoch fencing and `afterHash` delta sync for live Home migrations.

use super::{Hub, Session};
use crate::rpc::RpcError;
use crate::store::EventRecord;
use anyhow::Result;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::fmt::{self, Write as _};
#[cfg(test)]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

/// Raw SHA-256 chain digest of an empty session log (`seq == 0`).
pub const GENESIS_DIGEST: [u8; 32] = [0u8; 32];

/// Hex-encoded SHA-256 chain digest of an empty session log (`seq == 0`).
pub const GENESIS_HASH: &str = "0000000000000000000000000000000000000000000000000000000000000000";

const MAX_CACHED_SESSIONS: usize = 256;
const MAX_RECENT_DIGESTS: usize = 2048;

const UNSUPPORTED_DELTA_PARAMS: &[&str] = &[
    "kinds",
    "subagent",
    "match",
    "beforeSeq",
    "turns",
    "cursor",
    "recordMaxBytes",
    "toolOutputMaxBytes",
    "includeReplies",
];

const UNSUPPORTED_DELTA_FLAGS: &[&str] =
    &["sinceSeen", "promptIndex", "turnOpener", "joinChunks", "lean"];

/// Structured error returned when an operation carries a stale `ownership_epoch`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StaleEpochError {
    pub current_epoch: u64,
    pub incoming_epoch: u64,
}

impl fmt::Display for StaleEpochError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "stale_ownership_epoch: incoming epoch {} < current epoch {}",
            self.incoming_epoch, self.current_epoch
        )
    }
}

impl std::error::Error for StaleEpochError {}

/// Fail-closed error returned by per-session ownership-epoch fencing operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EpochFenceError {
    Stale(StaleEpochError),
    Invalid,
    Saturated,
}

impl EpochFenceError {
    pub fn into_rpc_error(self) -> RpcError {
        let (msg, data) = match self {
            Self::Stale(e) => (
                e.to_string(),
                json!({"reason": "stale_ownership_epoch", "currentEpoch": e.current_epoch, "incomingEpoch": e.incoming_epoch}),
            ),
            Self::Invalid => (
                "ownership_epoch_invalid: session ownership history is unreadable".to_owned(),
                json!({"reason": "ownership_epoch_invalid"}),
            ),
            Self::Saturated => (
                "ownership_epoch_saturated: ownership epoch is at u64::MAX".to_owned(),
                json!({"reason": "ownership_epoch_saturated"}),
            ),
        };
        RpcError::new(-32000, msg).with_data(data)
    }
}

impl fmt::Display for EpochFenceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Stale(err) => err.fmt(f),
            Self::Invalid => f.write_str("ownership_epoch_invalid"),
            Self::Saturated => f.write_str("ownership_epoch_saturated"),
        }
    }
}

impl std::error::Error for EpochFenceError {}

/// Client or peer delta-sync cursor carrying the last synced sequence number and raw chain digest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeltaSyncCursor {
    pub after_seq: u64,
    pub after_hash: [u8; 32],
}

/// Fail-closed reason a delta sync cannot splice onto the caller's cursor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeltaResetReason {
    HashMismatch,
    Pruned,
    Oversized,
}

impl DeltaResetReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HashMismatch => "hash_mismatch",
            Self::Pruned => "pruned",
            Self::Oversized => "oversized",
        }
    }
}

/// Outcome of verifying a [`DeltaSyncCursor`] against a session's ordered event log.
#[derive(Debug, Clone)]
pub enum DeltaResult {
    InSync {
        head_seq: u64,
        head_hash: String,
    },
    Delta {
        from_seq: u64,
        events: Vec<EventRecord>,
        page_through: u64,
        page_hash: String,
        head_seq: u64,
        head_hash: String,
        has_more: bool,
    },
    ResetRequired {
        reason: DeltaResetReason,
        head_seq: u64,
        head_hash: String,
    },
}

/// Delta sync result paired with the exact `log_stamp` under which it was verified.
#[derive(Debug, Clone)]
pub struct DeltaPage {
    pub result: DeltaResult,
    pub log_stamp: Option<u64>,
}

fn reset(reason: DeltaResetReason, head_seq: u64, head_hash: String) -> DeltaResult {
    DeltaResult::ResetRequired { reason, head_seq, head_hash }
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(byte.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(byte.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

/// Parses a 64-character hex SHA-256 digest into 32 raw bytes.
pub fn parse_hex_digest(hex: &str) -> Option<[u8; 32]> {
    let bytes = hex.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    let mut chunks = bytes.chunks_exact(2);
    for slot in &mut out {
        let pair = chunks.next()?;
        *slot = (hex_nibble(*pair.first()?)? << 4) | hex_nibble(*pair.get(1)?)?;
    }
    Some(out)
}

fn constant_time_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let diff = a.iter().zip(b.iter()).fold(0u8, |acc, (x, y)| acc | (*x ^ *y));
    std::hint::black_box(diff) == 0
}

/// Strictly parses optional `ownershipEpoch` RPC parameter (`null` or absent -> `Ok(None)`).
pub fn parse_ownership_epoch_param(params: &Value) -> Result<Option<u64>, RpcError> {
    match params.get("ownershipEpoch") {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v
            .as_u64()
            .map(Some)
            .ok_or_else(|| RpcError::invalid_params("ownershipEpoch must be an unsigned integer")),
    }
}

/// Strictly parses optional `afterHash` RPC parameter (`null` or absent -> `Ok(None)`).
pub fn parse_after_hash_param(params: &Value) -> Result<Option<[u8; 32]>, RpcError> {
    match params.get("afterHash") {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_str().and_then(parse_hex_digest).map(Some).ok_or_else(|| {
            RpcError::invalid_params("afterHash must be a 64-character hex SHA-256 digest")
        }),
    }
}

fn parse_pos_u64(params: &Value, key: &str) -> Result<Option<u64>, RpcError> {
    let Some(v) = params.get(key).filter(|v| !v.is_null()) else { return Ok(None) };
    let n = v
        .as_u64()
        .ok_or_else(|| RpcError::invalid_params(format!("{key} must be an unsigned integer")))?;
    if n == 0 {
        return Err(RpcError::invalid_params(format!("{key} must be at least 1")));
    }
    Ok(Some(n))
}

/// Rejects unsupported filter/shaping/window params and strictly parses `(after_seq, limit, max_bytes)`.
pub fn validate_delta_params(params: &Value) -> Result<(u64, usize, usize), RpcError> {
    for key in UNSUPPORTED_DELTA_PARAMS {
        if params.get(*key).is_some_and(|v| !v.is_null()) {
            return Err(RpcError::invalid_params(format!(
                "afterHash cannot be combined with {key}"
            )));
        }
    }
    for key in UNSUPPORTED_DELTA_FLAGS {
        if !matches!(params.get(*key), None | Some(Value::Null | Value::Bool(false))) {
            return Err(RpcError::invalid_params(format!(
                "afterHash cannot be combined with {key}"
            )));
        }
    }
    let after_seq = match params.get("afterSeq") {
        None | Some(Value::Null) => 0,
        Some(v) => v
            .as_u64()
            .ok_or_else(|| RpcError::invalid_params("afterSeq must be an unsigned integer"))?,
    };
    let limit =
        parse_pos_u64(params, "limit")?.map_or(5000, |n| usize::try_from(n).unwrap_or(usize::MAX));
    let _ = parse_pos_u64(params, "maxBytes")?;
    Ok((after_seq, limit, super::page_bytes(params)))
}

fn chain_step(prev: &[u8; 32], event: &EventRecord) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(prev);
    hasher.update(event.seq.to_be_bytes());
    for bytes in [event.dir.as_bytes(), event.kind.as_bytes()] {
        hasher.update(u64::try_from(bytes.len()).unwrap_or(u64::MAX).to_be_bytes());
        hasher.update(bytes);
    }
    if let Ok(payload) = serde_json::to_vec(&event.msg) {
        hasher.update(u64::try_from(payload.len()).unwrap_or(u64::MAX).to_be_bytes());
        hasher.update(&payload);
    }
    hasher.finalize().into()
}

fn encode_hex(digest: &[u8; 32]) -> String {
    let mut out = String::with_capacity(64);
    for byte in digest {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// Computes the deterministic SHA-256 chain digest over an ordered slice of events.
pub fn chain_hash_of(events: &[EventRecord]) -> String {
    if events.is_empty() {
        return GENESIS_HASH.to_owned();
    }
    encode_hex(&events.iter().fold(GENESIS_DIGEST, |acc, ev| chain_step(&acc, ev)))
}

/// Checks empty-log, pruned-prefix, future-cursor, and exact-head cases shared by pure & Hub paths.
fn check_head_or_empty(
    first_seq: u64,
    head_seq: u64,
    head_digest: &[u8; 32],
    head_hash: &str,
    cursor: &DeltaSyncCursor,
) -> Option<DeltaResult> {
    let hh = || head_hash.to_owned();
    if (head_seq > 0 && first_seq > 1) || cursor.after_seq > head_seq {
        return Some(reset(DeltaResetReason::Pruned, head_seq, hh()));
    }
    if cursor.after_seq == head_seq {
        let expected = if head_seq == 0 { &GENESIS_DIGEST } else { head_digest };
        return Some(if constant_time_eq_32(&cursor.after_hash, expected) {
            DeltaResult::InSync { head_seq, head_hash: hh() }
        } else {
            reset(DeltaResetReason::HashMismatch, head_seq, hh())
        });
    }
    None
}

#[derive(Debug, Clone)]
struct SessionHashState {
    log_stamp: Option<u64>,
    first_seq: u64,
    head_seq: u64,
    head_digest: [u8; 32],
    recent: VecDeque<(u64, [u8; 32])>,
}

impl SessionHashState {
    fn empty(log_stamp: Option<u64>) -> Self {
        Self {
            log_stamp,
            first_seq: 0,
            head_seq: 0,
            head_digest: GENESIS_DIGEST,
            recent: VecDeque::new(),
        }
    }

    fn push_record(&mut self, rec: &EventRecord) {
        if self.first_seq == 0 {
            self.first_seq = rec.seq;
        }
        self.head_digest = chain_step(&self.head_digest, rec);
        self.head_seq = rec.seq;
        if self.recent.len() >= MAX_RECENT_DIGESTS {
            self.recent.pop_front();
        }
        self.recent.push_back((rec.seq, self.head_digest));
    }

    fn lookup_recent(&self, seq: u64) -> Option<[u8; 32]> {
        self.recent
            .binary_search_by_key(&seq, |(s, _)| *s)
            .ok()
            .and_then(|idx| self.recent.get(idx))
            .map(|(_, digest)| *digest)
    }
}

#[derive(Debug, Default)]
struct DeltaHashCacheInner {
    tick: u64,
    sessions: HashMap<String, (Arc<SessionHashState>, u64)>,
}

/// Bounded per-session rolling prefix-hash cache invalidated on `log_stamp` changes.
#[derive(Debug, Default)]
pub(crate) struct DeltaHashCache {
    inner: Mutex<DeltaHashCacheInner>,
    #[cfg(test)]
    pub(crate) full_rebuilds: AtomicU64,
    #[cfg(test)]
    pub(crate) incremental_advances: AtomicU64,
    #[cfg(test)]
    pub(crate) cache_hits: AtomicU64,
}

impl DeltaHashCache {
    fn get_if_valid(&self, id: &str, stamp: u64, target_seq: u64) -> Option<Arc<SessionHashState>> {
        let mut guard = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.tick = guard.tick.saturating_add(1);
        let tick = guard.tick;
        let (state, last_used) = guard.sessions.get_mut(id)?;
        if state.log_stamp == Some(stamp) && state.head_seq <= target_seq {
            *last_used = tick;
            Some(Arc::clone(state))
        } else {
            None
        }
    }

    fn put(&self, id: &str, state: Arc<SessionHashState>) {
        let mut guard = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some((existing, _)) = guard.sessions.get(id)
            && existing.log_stamp == state.log_stamp
            && existing.head_seq > state.head_seq
        {
            return;
        }
        guard.tick = guard.tick.saturating_add(1);
        let tick = guard.tick;
        if !guard.sessions.contains_key(id)
            && guard.sessions.len() >= MAX_CACHED_SESSIONS
            && let Some(key) =
                guard.sessions.iter().min_by_key(|(_, (_, u))| *u).map(|(k, _)| k.clone())
        {
            guard.sessions.remove(&key);
        }
        guard.sessions.insert(id.to_owned(), (state, tick));
    }

    fn invalidate(&self, id: &str) {
        self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner).sessions.remove(id);
    }
}

struct PageBuilder {
    limit: usize,
    max_bytes: usize,
    page: Vec<EventRecord>,
    used_bytes: usize,
    page_digest: [u8; 32],
    page_through: u64,
    has_more: bool,
    oversized: bool,
}

impl PageBuilder {
    fn new(page_digest: [u8; 32], limit: usize, max_bytes: usize) -> Self {
        Self {
            limit: limit.max(1),
            max_bytes,
            page: Vec::new(),
            used_bytes: 0,
            page_digest,
            page_through: 0,
            has_more: false,
            oversized: false,
        }
    }

    fn push(&mut self, rec: EventRecord) -> bool {
        let rec_bytes = super::paging::record_bytes(&rec);
        if self.page.is_empty() && rec_bytes > super::paging::MAX_RECORD_BYTES {
            self.oversized = true;
            return false;
        }
        if self.page.len() >= self.limit
            || (!self.page.is_empty() && self.used_bytes.saturating_add(rec_bytes) > self.max_bytes)
        {
            self.has_more = true;
            return false;
        }
        self.page_digest = chain_step(&self.page_digest, &rec);
        self.page_through = rec.seq;
        self.used_bytes = self.used_bytes.saturating_add(rec_bytes);
        self.page.push(rec);
        true
    }

    fn finish(self, head_seq: u64, head_hash: String) -> DeltaResult {
        if self.oversized {
            return reset(DeltaResetReason::Oversized, head_seq, head_hash);
        }
        let Some(first) = self.page.first() else {
            return reset(DeltaResetReason::Pruned, head_seq, head_hash);
        };
        DeltaResult::Delta {
            from_seq: first.seq,
            events: self.page,
            page_through: self.page_through,
            page_hash: encode_hex(&self.page_digest),
            head_seq,
            head_hash,
            has_more: self.has_more,
        }
    }
}

/// Computes a bounded delta page between `events` (in ascending `seq` order) and `cursor`.
pub fn compute_delta_page(
    events: &[EventRecord],
    cursor: &DeltaSyncCursor,
    limit: usize,
    max_bytes: usize,
) -> DeltaResult {
    let first_seq = events.first().map_or(0, |e| e.seq);
    let head_seq = events.last().map_or(0, |e| e.seq);
    let mut digest = GENESIS_DIGEST;
    let mut matched: Option<(usize, [u8; 32])> = None;
    for (idx, event) in events.iter().enumerate() {
        digest = chain_step(&digest, event);
        if event.seq == cursor.after_seq {
            matched = Some((idx, digest));
        }
    }
    let head_hash = encode_hex(&digest);
    if let Some(early) = check_head_or_empty(first_seq, head_seq, &digest, &head_hash, cursor) {
        return early;
    }
    let (skip_count, anchor_digest) = if cursor.after_seq == 0 {
        if !constant_time_eq_32(&cursor.after_hash, &GENESIS_DIGEST) {
            return reset(DeltaResetReason::HashMismatch, head_seq, head_hash);
        }
        (0, GENESIS_DIGEST)
    } else {
        let Some((matched_idx, matched_digest)) = matched else {
            return reset(DeltaResetReason::Pruned, head_seq, head_hash);
        };
        if !constant_time_eq_32(&matched_digest, &cursor.after_hash) {
            return reset(DeltaResetReason::HashMismatch, head_seq, head_hash);
        }
        (matched_idx.saturating_add(1), matched_digest)
    };
    let mut builder = PageBuilder::new(anchor_digest, limit, max_bytes);
    for event in events.iter().skip(skip_count) {
        if !builder.push(event.clone()) {
            break;
        }
    }
    builder.finish(head_seq, head_hash)
}

/// Increments `session.ownership_epoch` under `session.append_lock`, failing closed at `u64::MAX`.
pub(super) fn bump_session_epoch_locked(session: &Session) -> Result<u64, EpochFenceError> {
    let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if !session.ownership_epoch_is_valid() {
        return Err(EpochFenceError::Invalid);
    }
    session
        .ownership_epoch
        .fetch_update(Ordering::AcqRel, Ordering::Acquire, |cur| cur.checked_add(1))
        .ok()
        .and_then(|prev| prev.checked_add(1))
        .ok_or(EpochFenceError::Saturated)
}

impl Hub {
    /// Returns the session's authoritative ownership epoch, failing closed if unreadable.
    pub fn session_ownership_epoch(&self, session: &Session) -> Result<u64, EpochFenceError> {
        if !self.session_log_loaded(session) || !session.ownership_epoch_is_valid() {
            return Err(EpochFenceError::Invalid);
        }
        Ok(session.ownership_epoch())
    }

    /// Validates `incoming_epoch` against the session's authoritative ownership epoch.
    pub fn validate_session_ownership_epoch(
        &self,
        session: &Session,
        incoming_epoch: u64,
    ) -> Result<u64, EpochFenceError> {
        let current = self.session_ownership_epoch(session)?;
        if incoming_epoch < current {
            return Err(EpochFenceError::Stale(StaleEpochError {
                current_epoch: current,
                incoming_epoch,
            }));
        }
        Ok(current)
    }

    /// Advances the session's authoritative ownership epoch under `session.append_lock`,
    /// linearizing epoch transitions against concurrent fenced appends.
    pub fn advance_session_ownership_epoch(
        &self,
        session: &Session,
        new_epoch: u64,
    ) -> Result<u64, EpochFenceError> {
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !self.session_log_loaded(session) || !session.ownership_epoch_is_valid() {
            return Err(EpochFenceError::Invalid);
        }
        match session.ownership_epoch.fetch_update(Ordering::AcqRel, Ordering::Acquire, |cur| {
            (new_epoch >= cur).then_some(new_epoch)
        }) {
            Ok(_) => Ok(new_epoch),
            Err(current_epoch) => Err(EpochFenceError::Stale(StaleEpochError {
                current_epoch,
                incoming_epoch: new_epoch,
            })),
        }
    }

    /// Increments the session's ownership epoch under `session.append_lock` (fails closed at `u64::MAX`).
    pub fn bump_session_ownership_epoch(&self, session: &Session) -> Result<u64, EpochFenceError> {
        if !self.session_log_loaded(session) {
            return Err(EpochFenceError::Invalid);
        }
        bump_session_epoch_locked(session)
    }

    /// Appends an event only if `incoming_epoch >= session.ownership_epoch()`, checking the
    /// authoritative session epoch under `session.append_lock` so no stale writer can commit
    /// after an epoch advance returns.
    pub fn append_fenced(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        incoming_epoch: u64,
    ) -> Result<EventRecord, EpochFenceError> {
        self.validate_session_ownership_epoch(session, incoming_epoch)?;
        let mut msg = msg;
        super::tool_paths::add_canonical_paths(session, kind, &mut msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.validate_session_ownership_epoch(session, incoming_epoch)?;
        super::turn_frames::record(&session.id, kind, &msg);
        super::best_of_n::record(&session.id, kind, &msg);
        super::turn_artifacts::record(&session.id, kind, &msg);
        self.catch_up_locked(session, false);
        let (record, _stored) =
            self.append_at_locked(session, dir, kind, msg, None, None, false, true);
        Ok(Arc::unwrap_or_clone(record))
    }

    fn load_hash_state(
        &self,
        session: &Session,
        target_seq: u64,
    ) -> Result<(Arc<SessionHashState>, bool)> {
        let stamp = self.page_log_stamp(&session.id);
        let cached = stamp.and_then(|s| self.delta_hashes.get_if_valid(&session.id, s, target_seq));
        let state = match cached {
            Some(mut existing) => {
                if existing.head_seq == target_seq {
                    #[cfg(test)]
                    self.delta_hashes.cache_hits.fetch_add(1, Ordering::Relaxed);
                    return Ok((existing, false));
                }
                let resume_after = existing.head_seq;
                let s = Arc::make_mut(&mut existing);
                self.store.scan(&session.id, resume_after, &mut |rec| {
                    if rec.seq > target_seq {
                        return false;
                    }
                    s.push_record(&rec);
                    true
                })?;
                #[cfg(test)]
                self.delta_hashes.incremental_advances.fetch_add(1, Ordering::Relaxed);
                existing
            }
            None => {
                let mut fresh = SessionHashState::empty(stamp);
                self.store.scan(&session.id, 0, &mut |rec| {
                    if rec.seq > target_seq {
                        return false;
                    }
                    fresh.push_record(&rec);
                    true
                })?;
                #[cfg(test)]
                self.delta_hashes.full_rebuilds.fetch_add(1, Ordering::Relaxed);
                Arc::new(fresh)
            }
        };
        let stamp_after = self.page_log_stamp(&session.id);
        if stamp_after != stamp {
            return Ok((state, true));
        }
        if stamp.is_some() {
            self.delta_hashes.put(&session.id, Arc::clone(&state));
        }
        Ok((state, false))
    }

    fn resolve_anchor_digest(
        &self,
        session_id: &str,
        state: &SessionHashState,
        after_seq: u64,
    ) -> Result<Option<[u8; 32]>> {
        if after_seq == 0 {
            return Ok(Some(GENESIS_DIGEST));
        }
        if let Some(digest) = state.lookup_recent(after_seq) {
            return Ok(Some(digest));
        }
        if state.recent.front().is_some_and(|(oldest, _)| after_seq >= *oldest) {
            return Ok(None);
        }
        let mut digest = GENESIS_DIGEST;
        let mut matched = None;
        self.store.scan(session_id, 0, &mut |rec| {
            if rec.seq > after_seq {
                return false;
            }
            digest = chain_step(&digest, &rec);
            if rec.seq == after_seq {
                matched = Some(digest);
                return false;
            }
            true
        })?;
        Ok(matched)
    }

    /// Computes a paginated, byte-bounded `afterHash` delta sync against `session`, re-verifying
    /// `log_stamp` after anchor lookup and tail scan so concurrent rewrites never yield torn hashes.
    pub fn delta_events_page(
        &self,
        session: &Session,
        cursor: &DeltaSyncCursor,
        limit: usize,
        max_bytes: usize,
    ) -> Result<DeltaPage> {
        let mut last = (0u64, GENESIS_HASH.to_owned(), None);
        for attempt in 0..2u8 {
            self.catch_up_tail(session);
            let target_seq = session.read_meta(|m| m.last_seq);
            let (state, load_raced) = self.load_hash_state(session, target_seq)?;
            let head_seq = state.head_seq;
            let head_hash = encode_hex(&state.head_digest);
            let result = if load_raced {
                None
            } else if let Some(early) = check_head_or_empty(
                state.first_seq,
                head_seq,
                &state.head_digest,
                &head_hash,
                cursor,
            ) {
                Some(early)
            } else {
                match self.resolve_anchor_digest(&session.id, &state, cursor.after_seq)? {
                    None => Some(reset(DeltaResetReason::Pruned, head_seq, head_hash.clone())),
                    Some(anchor) if !constant_time_eq_32(&anchor, &cursor.after_hash) => {
                        Some(reset(DeltaResetReason::HashMismatch, head_seq, head_hash.clone()))
                    }
                    Some(anchor) => {
                        let mut builder = PageBuilder::new(anchor, limit, max_bytes);
                        self.store.scan(&session.id, cursor.after_seq, &mut |rec| {
                            if rec.seq > head_seq {
                                return false;
                            }
                            builder.push(rec)
                        })?;
                        Some(builder.finish(head_seq, head_hash.clone()))
                    }
                }
            };
            let stamp_after = self.page_log_stamp(&session.id);
            if let Some(res) = result
                && stamp_after == state.log_stamp
            {
                return Ok(DeltaPage { result: res, log_stamp: state.log_stamp });
            }
            self.delta_hashes.invalidate(&session.id);
            last = (head_seq, head_hash, stamp_after);
            if attempt == 1 {
                break;
            }
        }
        Ok(DeltaPage { result: reset(DeltaResetReason::Pruned, last.0, last.1), log_stamp: last.2 })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "migration_fence_tests.rs"]
mod tests;
