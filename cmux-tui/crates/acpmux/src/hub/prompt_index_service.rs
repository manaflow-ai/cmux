//! Dedicated `_acpmux/prompt_index` endpoint: a parallel, streaming, two-level cached index of
//! every user prompt across a chat's full trajectory (adopted `events-index` + unadopted native
//! Claude Code and Codex transcripts across compactions and resumed session chains).
//!
//! Design invariants:
//! 1. **Constant-memory zero-DOM streaming:** delegated to [`super::prompt_index_scan`], where
//!    every worker reads through a fixed 64 KiB `BufReader` and deserializes only the fields
//!    needed via typed serde probes (`IgnoredAny` drops base64 image payloads without allocation).
//! 2. **100% completeness across harnesses:**
//!    - Locates `native_history` seeds via O(1) `kind_index` (`store.scan_kinds`) with no seq cap.
//!    - Indexes full Claude Code transcript chains (`depth = N..0`) and full Codex rollout JSONL
//!      files even past `adopt_replay`'s 200-turn / 64 MiB adoption cap, deduplicating cleanly
//!      against `events-index`.
//! 3. **Zero idle memory:**
//!    - Process-wide singleflight coalescing shares one in-flight scan across concurrent callers.
//!    - Bounded 8-entry hot cache with 30 s sliding TTL + self-terminating reaper that calls
//!      `shrink_to_fit()` so an idle daemon holds 0 bytes of prompt-index RAM and 0 timers.
//!    - Atomic on-disk sidecar cache (`native-prompt-index.v1.json` in `session_dir`) verifies
//!      `(dev, ino, scanned_len, tail_hash)` for <1 ms warm hits and incremental append-only tail
//!      scans when a transcript grows.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::{Semaphore, watch};

use super::native_history_chain as chain;
#[path = "prompt_index_scan.rs"]
mod prompt_index_scan;
#[path = "prompt_index_sources.rs"]
pub(super) mod sources;
use super::Hub;
use crate::adopt_replay::PAGE_MAX_BYTES;
use crate::rpc::RpcError;
use prompt_index_scan::{
    NativePromptEntry, TranscriptFamily, scan_claude_range, scan_codex_range, scan_codex_zst,
    scan_pi_range,
};
#[cfg(test)]
use prompt_index_scan::{
    read_codex_forked_from_id, read_pi_parent_session, scan_claude_range_with_workers,
    scan_codex_range_with_workers, scan_pi_range_with_workers,
};
use sources::{NativeSourceSpec, resolve_native_sources};

/// The `initialize` feature advertised by daemons that serve `_acpmux/prompt_index`.
pub const FEATURE: &str = "promptIndexEndpoint";

/// Cache schema version; bumped to 4 for Codex dual-emission dedup + auto-resume filtering.
const CACHE_SCHEMA: u32 = 4;
const CACHE_FILENAME: &str = "native-prompt-index.v1.json";

/// Cap concurrent full-index builds daemon-wide.
static INDEX_SCANS: Semaphore = Semaphore::const_new(4);
/// Bytes hashed at the cached scan boundary to validate append-only stability (matches `native_history`).
const TAIL_HASH_BYTES: u64 = 4096;
/// Maximum serialized responses retained in the daemon's short-lived hot cache.
/// Kept tiny because the atomic on-disk cache reloads in <1 ms; idle entries are reaped after
/// [`MEMORY_CACHE_IDLE_TTL`] so an idle daemon holds 0 bytes of prompt-index RAM.
const MEMORY_CACHE_CAP: usize = 8;
/// Idle TTL for in-memory prompt-index cache entries before automatic eviction + capacity reclaim.
const MEMORY_CACHE_IDLE_TTL: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CachedNativeFile {
    schema: u32,
    family: TranscriptFamily,
    dev: u64,
    ino: u64,
    scanned_len: u64,
    tail_hash: String,
    entries: Vec<NativePromptEntry>,
    #[serde(default)]
    ended_after_compaction: bool,
    #[serde(default)]
    codex_has_events: bool,
    #[serde(default)]
    codex_seen_annotated: bool,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiskPromptCache {
    schema: u32,
    files: HashMap<String, CachedNativeFile>,
}

/// Identifies a session's prompt-index inputs so unchanged requests reuse cached results directly.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct IndexFingerprint {
    last_seq: u64,
    native_seed_before: Option<u64>,
    native_files: Vec<(TranscriptFamily, u32, u64, u64, u64)>, // (family, depth, dev, ino, target_len)
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct SingleflightKey {
    session_id: String,
    fingerprint: IndexFingerprint,
}

type InFlightResult = Result<Arc<Value>, String>;
type InFlightRx = watch::Receiver<Option<InFlightResult>>;

#[derive(Default)]
struct MemoryCache {
    order: Vec<String>,
    entries: HashMap<String, (IndexFingerprint, Arc<Value>, Instant)>,
}

impl MemoryCache {
    fn get(&mut self, session_id: &str, fp: &IndexFingerprint, now: Instant) -> Option<Arc<Value>> {
        let expired =
            self.entries.get(session_id).is_some_and(|(_, _, expires_at)| now >= *expires_at);
        if expired {
            self.remove_id(session_id);
            return None;
        }
        let hit = self.entries.get_mut(session_id).filter(|(kept, _, _)| kept == fp)?;
        // Refresh sliding TTL on active reuse; warm re-opens after idle hit the <1 ms disk cache.
        hit.2 = now + MEMORY_CACHE_IDLE_TTL;
        Some(Arc::clone(&hit.1))
    }

    fn insert(
        &mut self,
        session_id: String,
        fp: IndexFingerprint,
        value: Arc<Value>,
        now: Instant,
        ttl: Duration,
    ) {
        self.evict_expired(now);
        if let Some(pos) = self.order.iter().position(|id| id == &session_id) {
            self.order.remove(pos);
        }
        self.order.push(session_id.clone());
        self.entries.insert(session_id, (fp, value, now + ttl));
        while self.order.len() > MEMORY_CACHE_CAP {
            let evicted = self.order.remove(0);
            self.entries.remove(&evicted);
        }
    }

    fn remove_id(&mut self, session_id: &str) {
        self.entries.remove(session_id);
        if let Some(pos) = self.order.iter().position(|id| id == session_id) {
            self.order.remove(pos);
        }
        if self.entries.is_empty() {
            self.entries.shrink_to_fit();
            self.order.shrink_to_fit();
        }
    }

    /// Drops expired entries, reclaims backing storage once empty, and returns the earliest
    /// remaining expiration timestamp (or `None` when completely idle).
    fn evict_expired(&mut self, now: Instant) -> Option<Instant> {
        self.entries.retain(|_, (_, _, expires_at)| now < *expires_at);
        if self.entries.len() != self.order.len() {
            self.order.retain(|id| self.entries.contains_key(id));
        }
        if self.entries.is_empty() {
            self.entries.shrink_to_fit();
            self.order.shrink_to_fit();
            return None;
        }
        self.entries.values().map(|(_, _, exp)| *exp).min()
    }
}

/// Daemon-wide prompt-index coordinator: owns the short-TTL hot cache (0 B idle RAM) and
/// singleflight coalescing table.
#[derive(Default)]
pub(crate) struct PromptIndexService {
    memory: Arc<Mutex<MemoryCache>>,
    reaper_active: Arc<AtomicBool>,
    in_flight: Mutex<HashMap<SingleflightKey, InFlightRx>>,
}

impl PromptIndexService {
    /// Evicts a session's in-memory prompt index entry and reclaims capacity when empty.
    pub(crate) fn evict(&self, session_id: &str) {
        self.memory.lock().unwrap_or_else(|e| e.into_inner()).remove_id(session_id);
    }

    /// Schedules a self-terminating idle reaper task if one is not already active.
    /// Exits completely (0 timers, 0 bytes) as soon as the hot cache drains.
    fn ensure_reaper(&self) {
        if self.reaper_active.swap(true, Ordering::AcqRel) {
            return;
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            self.reaper_active.store(false, Ordering::Release);
            return;
        };
        let memory = Arc::clone(&self.memory);
        let active = Arc::clone(&self.reaper_active);
        handle.spawn(async move {
            loop {
                let next_expiry = {
                    let mut cache = memory.lock().unwrap_or_else(|e| e.into_inner());
                    cache.evict_expired(Instant::now())
                };
                let Some(deadline) = next_expiry else {
                    active.store(false, Ordering::Release);
                    // Guard against a concurrent insert right before clearing `active`.
                    let has_more =
                        !memory.lock().unwrap_or_else(|e| e.into_inner()).entries.is_empty();
                    if has_more && !active.swap(true, Ordering::AcqRel) {
                        continue;
                    }
                    break;
                };
                let wait = deadline.saturating_duration_since(Instant::now());
                tokio::time::sleep(wait.max(Duration::from_millis(50))).await;
            }
        });
    }

    /// Returns a cached or singleflight-coalesced prompt-index response for `(session_id, fp)`.
    async fn get_or_build<F, Fut>(
        &self,
        session_id: String,
        fingerprint: IndexFingerprint,
        build: F,
    ) -> Result<Arc<Value>, RpcError>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<Value, RpcError>>,
    {
        if let Some(hit) = self.memory.lock().unwrap_or_else(|e| e.into_inner()).get(
            &session_id,
            &fingerprint,
            Instant::now(),
        ) {
            return Ok(hit);
        }

        let key =
            SingleflightKey { session_id: session_id.clone(), fingerprint: fingerprint.clone() };
        let (leader_tx, mut follower_rx) = {
            let mut map = self.in_flight.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(rx) = map.get(&key) {
                (None, Some(rx.clone()))
            } else {
                let (tx, rx) = watch::channel::<Option<InFlightResult>>(None);
                map.insert(key.clone(), rx);
                (Some(tx), None)
            }
        };

        if let Some(mut rx) = follower_rx.take() {
            loop {
                if let Some(done) = rx.borrow().clone() {
                    return done.map_err(RpcError::internal);
                }
                if rx.changed().await.is_err() {
                    return Err(RpcError::internal("prompt index scan was cancelled"));
                }
            }
        }

        let Some(tx) = leader_tx else {
            return Err(RpcError::internal("prompt index leader channel missing"));
        };
        // Guard removes the in-flight slot even if this future is cancelled mid-scan and shrinks
        // the map once idle so no hash buckets stay pinned.
        struct FlightGuard<'a> {
            service: &'a PromptIndexService,
            key: SingleflightKey,
        }
        impl Drop for FlightGuard<'_> {
            fn drop(&mut self) {
                let mut map = self.service.in_flight.lock().unwrap_or_else(|e| e.into_inner());
                map.remove(&self.key);
                if map.is_empty() {
                    map.shrink_to_fit();
                }
            }
        }
        let _guard = FlightGuard { service: self, key };

        match build().await {
            Ok(value) => {
                let arc = Arc::new(value);
                self.memory.lock().unwrap_or_else(|e| e.into_inner()).insert(
                    session_id,
                    fingerprint,
                    Arc::clone(&arc),
                    Instant::now(),
                    MEMORY_CACHE_IDLE_TTL,
                );
                self.ensure_reaper();
                let _ = tx.send(Some(Ok(Arc::clone(&arc))));
                Ok(arc)
            }
            Err(err) => {
                let _ = tx.send(Some(Err(err.message.clone())));
                Err(err)
            }
        }
    }
}

/// Deterministic promptId shared between `_acpmux/prompt_index` and O(1) `j1:` native seeks so
/// clicked native ticks bind 1-to-1 with zero fuzzy matching.
pub(super) fn native_prompt_id(family: TranscriptFamily, depth: u32, offset: u64) -> String {
    format!("native-prompt-{}-{depth}-{offset}", family.as_str())
}

#[derive(Debug)]
struct NativeFileOutcome {
    family: TranscriptFamily,
    depth: u32,
    target_len: u64,
    entries: Vec<NativePromptEntry>,
    bytes_scanned: u64,
    cache_hit: bool,
    updated_cache: Option<(String, CachedNativeFile)>,
}

/// RPC handler for `_acpmux/prompt_index`.
/// When `cold: true` is passed, evicts the session's in-memory and on-disk prompt-index caches
/// (plus cached closed summary) and performs a full cold parallel streaming scan.
pub(crate) async fn handle(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(params)?)?;
    if session.purged.load(std::sync::atomic::Ordering::SeqCst) {
        return Err(RpcError::invalid_params("no such chat"));
    }
    let cold = params.get("cold").and_then(Value::as_bool).unwrap_or(false);
    let session_dir = hub.store.session_dir(&session.id);
    if cold {
        hub.prompt_index_service.evict(&session.id);
        hub.remove_cached_closed_summary(&session.id);
        if let Some(dir) = session_dir.as_deref() {
            let _ = std::fs::remove_file(dir.join(CACHE_FILENAME));
        }
    }
    hub.catch_up_tail(&session);
    let meta = session.meta();
    let last_seq = meta.last_seq;
    let seed_before = find_native_seed_before(hub, &session.id);

    // Resolve all native transcript files for this session (Claude depth 0..N or Codex rollout).
    let native_sources = resolve_native_sources(hub, &session, &meta, seed_before).await;
    let fingerprint = IndexFingerprint {
        last_seq,
        native_seed_before: seed_before,
        native_files: native_sources
            .iter()
            .map(|s| (s.family, s.depth, s.dev, s.ino, s.target_len))
            .collect(),
    };

    let hub_ref = Arc::clone(hub);
    let session_id = session.id.clone();

    if cold {
        let _permit = INDEX_SCANS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
        let sid = session_id.clone();
        let value = tokio::task::spawn_blocking(move || {
            build_prompt_index(
                &hub_ref,
                &sid,
                last_seq,
                session_dir.as_deref(),
                &native_sources,
                true,
            )
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
        let arc = Arc::new(value);
        hub.prompt_index_service.memory.lock().unwrap_or_else(|e| e.into_inner()).insert(
            session_id,
            fingerprint,
            Arc::clone(&arc),
            Instant::now(),
            MEMORY_CACHE_IDLE_TTL,
        );
        hub.prompt_index_service.ensure_reaper();
        return Ok((*arc).clone());
    }

    let result = hub
        .prompt_index_service
        .get_or_build(session_id.clone(), fingerprint, move || async move {
            let _permit =
                INDEX_SCANS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
            tokio::task::spawn_blocking(move || {
                build_prompt_index(
                    &hub_ref,
                    &session_id,
                    last_seq,
                    session_dir.as_deref(),
                    &native_sources,
                    false,
                )
            })
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
        })
        .await?;

    Ok((*result).clone())
}

/// Reads the session's `native_history` seed cursor in O(1) via `kind_index` (no seq limit, so
/// sessions with >64 setup/command records before their seed still resolve their full native log).
/// Whether `session` has any native transcript backing (Claude chain, Codex rollout, or Pi file)
/// so negative `native_history_chain::seq` bookmarks can be validated across all families.
pub(crate) async fn has_native_sources(hub: &Arc<Hub>, session: &crate::hub::Session) -> bool {
    if crate::hub::native_history::transcript(hub, session).await.is_some() {
        return true;
    }
    let meta = session.meta();
    let seed_before = find_native_seed_before(hub, &session.id);
    if !resolve_native_sources(hub, session, &meta, seed_before).await.is_empty() {
        return true;
    }
    meta.watching.as_ref().is_some_and(|w| w.family == "pi" && Path::new(&w.file).is_file())
}

pub(super) fn find_native_seed_before(hub: &Hub, session_id: &str) -> Option<u64> {
    let mut found = None;
    let _ = hub.store.scan_kinds(session_id, &["native_history"], &mut |rec| {
        if rec.dir == "mux" && rec.kind == "native_history" {
            found = rec.msg.get("before").and_then(Value::as_u64).filter(|&b| b > 0);
            if found.is_some() {
                return false;
            }
        }
        true
    });
    found
}

/// Strips acpmux's agent-attribution wrapper (`From another agent (...), not the person:\n`) so
/// native Codex rollout text matches `events-index` prompt text even when wrapped.
fn strip_agent_wrapper(text: &str) -> &str {
    let trimmed = text.trim();
    if let Some(rest) = trimmed.strip_prefix("From another agent (") {
        let first_line_end = rest.find('\n').unwrap_or(rest.len());
        let colon =
            [rest.find(":\n"), rest[..first_line_end].find(": ")].into_iter().flatten().min();
        if let Some(colon) = colon
            && rest[..colon].contains("not the ")
        {
            return rest[colon + 2..].trim();
        }
    }
    trimmed
}

fn codex_text_matches(native_text: &str, event_text: &str) -> bool {
    let a = strip_agent_wrapper(native_text);
    let b = strip_agent_wrapper(event_text);
    if a.is_empty() || b.is_empty() {
        return false;
    }
    if a == b {
        return true;
    }
    // Wrapped native text may be truncated earlier at 240 chars than unwrapped event text.
    let min_len = a.len().min(b.len());
    min_len >= 48 && (a.starts_with(b) || b.starts_with(a))
}

/// Finds how many leading Codex native rollout entries are strictly older than the oldest prompt
/// already persisted in `events-index`, preventing duplicates while preserving turns past the
/// 200-turn / 64 MiB adoption cap.
fn codex_native_cutoff(
    native: &[NativePromptEntry],
    first_event_at: u64,
    first_event_text: &str,
    depth: u32,
) -> usize {
    let want = strip_agent_wrapper(first_event_text);
    let first_sec = first_event_at / 1000;
    // 1. Exact text + close timestamp match (search newest -> oldest to land on the replay boundary).
    if !want.is_empty() {
        if first_sec > 0 {
            for (idx, entry) in native.iter().enumerate().rev() {
                if entry.at > 0
                    && (entry.at / 1000).abs_diff(first_sec) <= 5
                    && codex_text_matches(&entry.text, want)
                {
                    return idx;
                }
            }
        }
        // 2. Timestamp-agnostic text match only on depth 0 or entries lacking timestamps so a
        // common prompt ("continue", "yes") in an older ancestor rollout (`depth >= 1`) never
        // truncates the rest of that ancestor file.
        for (idx, entry) in native.iter().enumerate().rev() {
            if (depth == 0 || first_sec == 0 || entry.at == 0)
                && codex_text_matches(&entry.text, want)
            {
                return idx;
            }
        }
    }
    // 3. Strict timestamp boundary fallback (never `>=` so same-second earlier prompts are kept).
    if first_sec > 0 {
        for (idx, entry) in native.iter().enumerate() {
            if entry.at > 0 && (entry.at / 1000) > first_sec {
                return idx;
            }
        }
    }
    // 4. All remaining dated entries are <= first_event_at: keep strictly older entries (and on
    // older ancestor rollouts `depth >= 1`, do not drop entries just because one entry lacks a
    // timestamp).
    if first_sec > 0 {
        native
            .iter()
            .take_while(|e| if e.at == 0 { depth > 0 } else { (e.at / 1000) < first_sec })
            .count()
    } else if depth > 0 {
        native.len()
    } else {
        0
    }
}

fn build_prompt_index(
    hub: &Hub,
    session_id: &str,
    last_seq: u64,
    session_dir: Option<&Path>,
    native_sources: &[NativeSourceSpec],
    cold: bool,
) -> Result<Value, RpcError> {
    let started = Instant::now();
    let cache_path = session_dir.map(|d| d.join(CACHE_FILENAME));
    let mut disk_cache = if cold {
        DiskPromptCache { schema: CACHE_SCHEMA, files: HashMap::new() }
    } else {
        cache_path
            .as_deref()
            .and_then(load_disk_cache)
            .unwrap_or(DiskPromptCache { schema: CACHE_SCHEMA, files: HashMap::new() })
    };

    // Run native file scans AND `events-index` read concurrently.
    let (native_outcomes, events_res) = std::thread::scope(|scope| {
        let events_handle =
            scope.spawn(|| hub.prompt_index_with_options(session_id, None, usize::MAX, None, true));

        let file_handles: Vec<_> = native_sources
            .iter()
            .map(|spec| {
                let cached = disk_cache.files.get(&spec.cache_key).cloned();
                scope.spawn(move || index_native_source(spec, cached.as_ref()))
            })
            .collect();

        let outcomes: Vec<NativeFileOutcome> =
            file_handles.into_iter().filter_map(|h| h.join().ok()).collect();
        let events = events_handle
            .join()
            .map_err(|_| RpcError::internal("events prompt index worker panicked"))?;
        Ok::<_, RpcError>((outcomes, events))
    })?;

    let event_page = events_res.map_err(|e| RpcError::internal(e.to_string()))?;

    // Deduplicate `events-index` records by `promptId` (newest wins) before computing Codex cutoff.
    let mut seen_pids: HashSet<String> = HashSet::new();
    let mut deduped_events = Vec::with_capacity(event_page.events.len());
    for rec in event_page.events.into_iter().rev() {
        if let Some(pid) = rec.msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
            && !seen_pids.insert(pid.to_owned())
        {
            continue;
        }
        deduped_events.push(rec);
    }
    deduped_events.reverse();

    let first_event = deduped_events
        .first()
        .map(|rec| (rec.at, rec.msg.get("text").and_then(Value::as_str).unwrap_or("")));

    let mut total_native_bytes_scanned = 0u64;
    let mut cache_hits = 0usize;
    let mut cache_dirty = false;
    let mut prompts: Vec<Value> = Vec::new();

    for outcome in native_outcomes {
        total_native_bytes_scanned =
            total_native_bytes_scanned.saturating_add(outcome.bytes_scanned);
        if outcome.cache_hit {
            cache_hits += 1;
        }
        if let Some((key, entry)) = outcome.updated_cache {
            disk_cache.files.insert(key, entry);
            cache_dirty = true;
        }

        // Apply Codex cutoff deduplication across EVERY depth in the rollout chain (not just
        // depth 0): ancestor/compaction rollouts (`depth >= 1`) can also overlap adopted
        // `events-index` records and must never re-emit prompts already present in `events-index`.
        let slice_len = match (outcome.family, first_event) {
            (TranscriptFamily::Codex, Some((ev_at, ev_text))) => {
                codex_native_cutoff(&outcome.entries, ev_at, ev_text, outcome.depth)
            }
            _ => outcome.entries.len(),
        };
        let entries = &outcome.entries[..slice_len];
        for (i, entry) in entries.iter().enumerate() {
            let next_offset = entries.get(i + 1).map_or(outcome.target_len, |next| next.offset);
            let jump_before =
                next_offset.min(entry.end.saturating_add(PAGE_MAX_BYTES)).min(outcome.target_len);
            // `turn_records` emits `turn_started` at k=0 and `user_message` at k=1; match k=1 so
            // rail tick `markSeq` and seeked bubble `user-<seq>` share one canonical bookmark seq.
            let seq = chain::seq(outcome.depth, entry.end, 1);
            let mut obj = serde_json::Map::with_capacity(8);
            obj.insert("source".into(), json!("native"));
            obj.insert("seq".into(), json!(seq));
            obj.insert("at".into(), json!(entry.at));
            obj.insert("text".into(), json!(entry.text));
            obj.insert(
                "promptId".into(),
                json!(native_prompt_id(outcome.family, outcome.depth, entry.offset)),
            );
            if entry.after_compaction {
                obj.insert("afterCompaction".into(), json!(true));
            }
            obj.insert(
                "native".into(),
                json!({
                    "family": outcome.family.as_str(),
                    "depth": outcome.depth,
                    "offset": entry.offset,
                    "end": entry.end,
                    "before": jump_before,
                }),
            );
            prompts.push(Value::Object(obj));
        }
    }

    if !native_sources.is_empty() {
        let active_keys: HashSet<&str> =
            native_sources.iter().map(|s| s.cache_key.as_str()).collect();
        let before = disk_cache.files.len();
        disk_cache.files.retain(|k, _| active_keys.contains(k.as_str()));
        if disk_cache.files.len() != before {
            cache_dirty = true;
        }
    }
    if cache_dirty && let Some(path) = cache_path.as_deref() {
        save_disk_cache_atomic(path, &disk_cache);
    }

    for rec in deduped_events {
        let mut obj = serde_json::Map::with_capacity(7);
        obj.insert("source".into(), json!("event"));
        obj.insert("seq".into(), json!(rec.seq));
        obj.insert("at".into(), json!(rec.at));
        obj.insert("text".into(), json!(rec.msg.get("text").and_then(Value::as_str).unwrap_or("")));
        if let Some(pid) = rec.msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
        {
            obj.insert("promptId".into(), json!(pid));
        }
        if rec.msg.get("steer").and_then(Value::as_bool) == Some(true) {
            obj.insert("steer".into(), json!(true));
        }
        if rec.msg.get("others").and_then(Value::as_bool) == Some(true) {
            obj.insert("others".into(), json!(true));
        }
        if let Some(reply) = rec.msg.get("reply").and_then(Value::as_str).filter(|s| !s.is_empty())
        {
            obj.insert("reply".into(), json!(reply));
        }
        prompts.push(Value::Object(obj));
    }

    let duration_ms = started.elapsed().as_millis() as u64;
    Ok(json!({
        "sessionId": session_id,
        "complete": true,
        "lastSeq": last_seq,
        "prompts": prompts,
        "stats": {
            "nativeFiles": native_sources.len(),
            "nativeBytesScanned": total_native_bytes_scanned,
            "cacheHits": cache_hits,
            "durationMs": duration_ms,
            "cold": cold,
        }
    }))
}

/// Indexes `[0 .. spec.target_len)` of one native JSONL file (Claude or Codex), reusing the
/// cached prefix when `(schema, family, dev, ino, tail_hash)` still matches.
fn index_native_source(
    spec: &NativeSourceSpec,
    cached: Option<&CachedNativeFile>,
) -> NativeFileOutcome {
    let Ok(mut file) = File::open(&spec.path) else {
        return NativeFileOutcome {
            family: spec.family,
            depth: spec.depth,
            target_len: spec.target_len,
            entries: Vec::new(),
            bytes_scanned: 0,
            cache_hit: false,
            updated_cache: None,
        };
    };

    // Fast path 1: exact warm cache hit.
    if let Some(hit) = cached
        && hit.schema == CACHE_SCHEMA
        && hit.family == spec.family
        && hit.dev == spec.dev
        && hit.ino == spec.ino
        && hit.scanned_len == spec.target_len
        && boundary_hash(&mut file, hit.scanned_len).as_deref() == Some(hit.tail_hash.as_str())
    {
        return NativeFileOutcome {
            family: spec.family,
            depth: spec.depth,
            target_len: spec.target_len,
            entries: hit.entries.clone(),
            bytes_scanned: 0,
            cache_hit: true,
            updated_cache: None,
        };
    }

    // Fast path 2: incremental append hit — reuse `[0 .. hit.scanned_len)` and scan only the tail.
    let incremental = cached.filter(|hit| {
        hit.schema == CACHE_SCHEMA
            && hit.family == spec.family
            && hit.dev == spec.dev
            && hit.ino == spec.ino
            && hit.scanned_len > 0
            && hit.scanned_len < spec.target_len
            && boundary_hash(&mut file, hit.scanned_len).as_deref() == Some(hit.tail_hash.as_str())
    });

    let (entries, bytes_scanned, ended_after_compaction, codex_has_events, codex_seen_annotated) =
        match spec.family {
            TranscriptFamily::Claude => {
                let (mut entries, scan_from, initial_compaction) = match incremental {
                    Some(hit) => (hit.entries.clone(), hit.scanned_len, hit.ended_after_compaction),
                    None => (Vec::new(), 0, false),
                };
                let bytes = spec.target_len.saturating_sub(scan_from);
                let tail =
                    scan_claude_range(&spec.path, scan_from, spec.target_len, initial_compaction);
                entries.extend(tail.entries);
                (entries, bytes, tail.trailing_compaction, false, false)
            }
            TranscriptFamily::Codex => {
                let is_zst = spec.path.extension().is_some_and(|e| e == "zst");
                if is_zst {
                    let full = scan_codex_zst(&spec.path);
                    (full.entries, spec.target_len, false, full.has_events, full.seen_annotated)
                } else {
                    let (mut entries, scan_from, init_ev, init_ann) = match incremental {
                        Some(hit) => (
                            hit.entries.clone(),
                            hit.scanned_len,
                            hit.codex_has_events,
                            hit.codex_seen_annotated,
                        ),
                        None => (Vec::new(), 0, false, false),
                    };
                    let bytes = spec.target_len.saturating_sub(scan_from);
                    let tail =
                        scan_codex_range(&spec.path, scan_from, spec.target_len, init_ev, init_ann);
                    if tail.needs_full_rescan {
                        let full = scan_codex_range(&spec.path, 0, spec.target_len, false, false);
                        (full.entries, spec.target_len, false, full.has_events, full.seen_annotated)
                    } else {
                        entries.extend(tail.entries);
                        (entries, bytes, false, tail.has_events, tail.seen_annotated)
                    }
                }
            }
            TranscriptFamily::Pi => {
                let (mut entries, scan_from) = match incremental {
                    Some(hit) => (hit.entries.clone(), hit.scanned_len),
                    None => (Vec::new(), 0),
                };
                let bytes = spec.target_len.saturating_sub(scan_from);
                let tail = scan_pi_range(&spec.path, scan_from, spec.target_len);
                entries.extend(tail);
                (entries, bytes, false, false, false)
            }
        };

    let updated_cache = boundary_hash(&mut file, spec.target_len).map(|tail_hash| {
        (
            spec.cache_key.clone(),
            CachedNativeFile {
                schema: CACHE_SCHEMA,
                family: spec.family,
                dev: spec.dev,
                ino: spec.ino,
                scanned_len: spec.target_len,
                tail_hash,
                entries: entries.clone(),
                ended_after_compaction,
                codex_has_events,
                codex_seen_annotated,
            },
        )
    });

    NativeFileOutcome {
        family: spec.family,
        depth: spec.depth,
        target_len: spec.target_len,
        entries,
        bytes_scanned,
        cache_hit: false,
        updated_cache,
    }
}

fn boundary_hash(file: &mut File, len: u64) -> Option<String> {
    if len == 0 {
        return Some(String::new());
    }
    let n = len.min(TAIL_HASH_BYTES);
    file.seek(SeekFrom::Start(len - n)).ok()?;
    let mut bytes = vec![0u8; usize::try_from(n).ok()?];
    file.read_exact(&mut bytes).ok()?;
    Some(format!("{:x}", Sha256::digest(&bytes)))
}

fn load_disk_cache(path: &Path) -> Option<DiskPromptCache> {
    let file = File::open(path).ok()?;
    let parsed: DiskPromptCache = serde_json::from_reader(BufReader::new(file)).ok()?;
    (parsed.schema == CACHE_SCHEMA).then_some(parsed)
}

fn save_disk_cache_atomic(path: &Path, cache: &DiskPromptCache) {
    let Some(dir) = path.parent() else {
        return;
    };
    let Ok(mut tmp) = tempfile::NamedTempFile::new_in(dir) else {
        return;
    };
    if serde_json::to_writer(&mut tmp, cache).is_err() {
        return;
    }
    let _ = tmp.persist(path);
}

#[cfg(test)]
#[path = "prompt_index_service_tests.rs"]
mod tests;
