//! Dedicated `_acpmux/prompt_index` endpoint: a parallel, streaming, two-level cached index of
//! every user prompt across a chat's full trajectory (adopted `events-index` + unadopted native
//! Claude Code transcripts across compactions and resumed session chains).
//!
//! Design invariants:
//! 1. **Constant-memory streaming:** every native JSONL worker reads through a fixed 64 KiB
//!    [`BufReader`] and never loads a multi-hundred-MB transcript into memory.
//! 2. **SIMD pre-filtering:** raw lines are screened with [`memchr::memmem::Finder`] before
//!    invoking `serde_json::from_slice`, discarding ~99% of assistant/progress/tool-result lines
//!    without allocation while preserving prompts that mention `"tool_result"` in prose.
//! 3. **Byte-range parallelism:** files above [`PARALLEL_THRESHOLD_BYTES`] are partitioned on exact
//!    newline boundaries and scanned concurrently across cores via [`std::thread::scope`];
//!    multi-file transcript chains and `events-index` run concurrently as well. Merging chunks in
//!    order propagates compaction boundaries deterministically so parallel output is bit-for-bit
//!    identical to a single-threaded scan.
//! 4. **Reuse at every layer:**
//!    - Process-wide singleflight coalescing shares one in-flight scan across concurrent callers.
//!    - Bounded in-memory cache returns exact `(session_id, fingerprint)` hits in microseconds.
//!    - Atomic on-disk sidecar cache (`native-prompt-index.v1.json` in `session_dir`) verifies
//!      `(dev, ino, scanned_len, tail_hash)` for <1 ms warm hits and incremental append-only tail
//!      scans when a transcript grows.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use memchr::memmem::Finder;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::{Semaphore, watch};

use super::native_history::{file_identity, transcript};
use super::native_history_chain as chain;
use super::paging::PROMPT_INDEX_TEXT_CHARS;
use super::{Hub, Session};
use crate::adopt_replay::{self, PAGE_MAX_BYTES};
use crate::rpc::RpcError;

/// The `initialize` feature advertised by daemons that serve `_acpmux/prompt_index`.
pub const FEATURE: &str = "promptIndexEndpoint";

/// Cache schema version; bump if `NativePromptEntry` semantics change.
const CACHE_SCHEMA: u32 = 1;
const CACHE_FILENAME: &str = "native-prompt-index.v1.json";

/// Fixed per-worker streaming buffer (64 KiB) so memory stays O(workers) regardless of file size.
const STREAM_BUF_BYTES: usize = 64 << 10;
/// Only fan out across chunks when a byte range exceeds 4 MiB.
const PARALLEL_THRESHOLD_BYTES: u64 = 4 << 20;
/// Minimum chunk size per worker so thread overhead never dominates.
const MIN_CHUNK_BYTES: u64 = 2 << 20;
/// Cap worker threads per scan to stay polite under concurrent opens.
const MAX_WORKERS: usize = 8;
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
/// Upper bound on a worker's reusable JSONL line buffer; oversized lines (e.g. base64 images) are
/// released immediately after scanning so peak heap never stays pinned across the rest of a file.
const MAX_RETAINED_LINE_BYTES: usize = 256 << 10;
/// Maximum initial event records scanned when locating a session's `native_history` seed record.
const SEED_SCAN_SEQ_LIMIT: u64 = 64;

/// A single user prompt extracted from a native transcript JSONL file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct NativePromptEntry {
    /// Byte offset of the start of this prompt's JSONL line.
    pub offset: u64,
    /// Byte offset immediately after this prompt's JSONL line (newline included when present).
    pub end: u64,
    /// Timestamp in epoch ms (0 when missing).
    pub at: u64,
    /// Truncated prompt preview (`<= PROMPT_INDEX_TEXT_CHARS` chars).
    pub text: String,
    /// Whether a Claude Code compaction summary preceded this prompt.
    #[serde(default, skip_serializing_if = "is_false")]
    pub after_compaction: bool,
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CachedNativeFile {
    schema: u32,
    dev: u64,
    ino: u64,
    scanned_len: u64,
    tail_hash: String,
    entries: Vec<NativePromptEntry>,
    #[serde(default)]
    ended_after_compaction: bool,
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
    native_files: Vec<(u32, u64, u64, u64)>, // (depth, dev, ino, target_len)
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
        let expired = self
            .entries
            .get(session_id)
            .is_some_and(|(_, _, expires_at)| now >= *expires_at);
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
        self.memory
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_id(session_id);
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
                    let has_more = !memory.lock().unwrap_or_else(|e| e.into_inner()).entries.is_empty();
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
        if let Some(hit) = self
            .memory
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&session_id, &fingerprint, Instant::now())
        {
            return Ok(hit);
        }

        let key = SingleflightKey { session_id: session_id.clone(), fingerprint: fingerprint.clone() };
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

        let tx = leader_tx.expect("leader channel exists when not a follower");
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

/// One native transcript file segment to index (`[0 .. target_len)`).
#[derive(Debug, Clone)]
struct NativeSourceSpec {
    cache_key: String,
    depth: u32,
    path: PathBuf,
    dev: u64,
    ino: u64,
    target_len: u64,
}

#[derive(Debug, Default)]
struct NativeFileOutcome {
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
    let meta = session.meta();
    let last_seq = meta.last_seq;
    let seed_before = find_native_seed_before(hub, &session.id);

    // Resolve all native transcript files for this session (depth 0 up to `seed_before`, plus any
    // chained earlier transcripts from `previous_agent_session_ids`).
    let native_sources = resolve_native_sources(hub, &session, &meta, seed_before).await;
    let fingerprint = IndexFingerprint {
        last_seq,
        native_seed_before: seed_before,
        native_files: native_sources
            .iter()
            .map(|s| (s.depth, s.dev, s.ino, s.target_len))
            .collect(),
    };

    let hub_ref = Arc::clone(hub);
    let session_id = session.id.clone();

    if cold {
        let _permit = INDEX_SCANS
            .acquire()
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let sid = session_id.clone();
        let value = tokio::task::spawn_blocking(move || {
            build_prompt_index(&hub_ref, &sid, session_dir.as_deref(), &native_sources, true)
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
        let arc = Arc::new(value);
        hub.prompt_index_service
            .memory
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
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
            let _permit = INDEX_SCANS
                .acquire()
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?;
            tokio::task::spawn_blocking(move || {
                build_prompt_index(&hub_ref, &session_id, session_dir.as_deref(), &native_sources, false)
            })
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
        })
        .await?;

    Ok((*result).clone())
}

/// Reads the session's initial `native_history` seed cursor in O(1) (always written near seq 1..64).
fn find_native_seed_before(hub: &Hub, session_id: &str) -> Option<u64> {
    let mut found = None;
    let _ = hub.store.scan(session_id, 0, &mut |rec| {
        if rec.dir == "mux" && rec.kind == "native_history" {
            found = rec.msg.get("before").and_then(Value::as_u64).filter(|&b| b > 0);
            return false;
        }
        rec.seq < SEED_SCAN_SEQ_LIMIT
    });
    found
}

/// Resolves the ordered list of native transcript segments to index, oldest first (`depth = N..0`).
async fn resolve_native_sources(
    hub: &Arc<Hub>,
    session: &Session,
    meta: &crate::store::SessionMeta,
    seed_before: Option<u64>,
) -> Vec<NativeSourceSpec> {
    let Some(seed_before) = seed_before else {
        return Vec::new();
    };
    let mut specs = Vec::new();
    let home = super::subagent_transcript::claude_home(hub, meta).await;
    let watched = meta.watching.as_ref().is_some_and(|w| w.family == "claude");
    let seed_id = if watched {
        None
    } else {
        meta.agent_session_id
            .clone()
            .filter(|_| meta.agent_session_family.as_deref().is_none_or(|f| f == "claude"))
    };

    // Depth 0: seeded transcript up to `seed_before`.
    if let Some(path) = transcript(hub, session).await
        && let Ok(fs_meta) = std::fs::metadata(&path)
    {
        let (dev, ino) = file_identity(&fs_meta);
        let target_len = seed_before.min(fs_meta.len());
        if target_len > 0 {
            let cache_key = seed_id
                .clone()
                .unwrap_or_else(|| format!("watched:{dev}:{ino}"));
            specs.push(NativeSourceSpec {
                cache_key,
                depth: 0,
                path,
                dev,
                ino,
                target_len,
            });
        }
    }

    // Depth 1..N: earlier chained Claude transcripts (resolved on blocking pool if `home` exists).
    let older_ids = chain::older_ids(meta, seed_id.as_deref());
    if let Some(home) = home
        && !older_ids.is_empty()
    {
        let chained = tokio::task::spawn_blocking(move || {
            let mut out = Vec::new();
            for (idx, id) in older_ids.into_iter().enumerate() {
                let depth = (idx + 1) as u32;
                if depth > chain::MAX_DEPTH || !super::subagent_transcript::plain_id(&id) {
                    break;
                }
                let Some(path) = crate::adopt::find_claude(&home, &id) else {
                    continue;
                };
                let Ok(fs_meta) = std::fs::metadata(&path) else {
                    continue;
                };
                let len = fs_meta.len();
                if len == 0 {
                    continue;
                }
                let (dev, ino) = file_identity(&fs_meta);
                out.push(NativeSourceSpec {
                    cache_key: id,
                    depth,
                    path,
                    dev,
                    ino,
                    target_len: len,
                });
            }
            out
        })
        .await
        .unwrap_or_default();
        specs.extend(chained);
    }

    // Oldest transcript first (highest depth down to depth 0).
    specs.sort_by(|a, b| b.depth.cmp(&a.depth));
    specs
}

fn build_prompt_index(
    hub: &Hub,
    session_id: &str,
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

    // Run native file scans AND `events-index` read concurrently!
    let (native_outcomes, events_res) = std::thread::scope(|scope| {
        let events_handle = scope.spawn(|| {
            hub.prompt_index_with_options(session_id, None, usize::MAX, None, false)
        });

        let file_handles: Vec<_> = native_sources
            .iter()
            .map(|spec| {
                let cached = disk_cache.files.get(&spec.cache_key).cloned();
                scope.spawn(move || index_native_source(spec, cached.as_ref()))
            })
            .collect();

        let outcomes: Vec<NativeFileOutcome> = file_handles
            .into_iter()
            .filter_map(|h| h.join().ok())
            .collect();
        let events = events_handle
            .join()
            .map_err(|_| RpcError::internal("events prompt index worker panicked"))?;
        Ok::<_, RpcError>((outcomes, events))
    })?;

    let event_page = events_res.map_err(|e| RpcError::internal(e.to_string()))?;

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
        let entries = outcome.entries;
        for (i, entry) in entries.iter().enumerate() {
            // Jump cursor: byte right before the next prompt (or segment end), capped at one
            // native_history page past this prompt so clicking jumps directly to this turn.
            let next_offset = entries.get(i + 1).map_or(outcome.target_len, |next| next.offset);
            let jump_before =
                next_offset.min(entry.end.saturating_add(PAGE_MAX_BYTES)).min(outcome.target_len);
            let seq = chain::seq(outcome.depth, entry.end, 0);
            let mut obj = serde_json::Map::with_capacity(7);
            obj.insert("source".into(), json!("native"));
            obj.insert("seq".into(), json!(seq));
            obj.insert("at".into(), json!(entry.at));
            obj.insert("text".into(), json!(entry.text));
            if entry.after_compaction {
                obj.insert("afterCompaction".into(), json!(true));
            }
            obj.insert(
                "native".into(),
                json!({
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

    // Append adopted + live prompts from `events-index`, deduplicating by `promptId` (newest wins).
    let mut seen_pids: HashSet<String> = HashSet::new();
    let mut deduped_events = Vec::with_capacity(event_page.events.len());
    for rec in event_page.events.into_iter().rev() {
        if let Some(pid) =
            rec.msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
            && !seen_pids.insert(pid.to_owned())
        {
            continue;
        }
        deduped_events.push(rec);
    }
    deduped_events.reverse();

    for rec in deduped_events {
        let mut obj = serde_json::Map::with_capacity(7);
        obj.insert("source".into(), json!("event"));
        obj.insert("seq".into(), json!(rec.seq));
        obj.insert("at".into(), json!(rec.at));
        obj.insert(
            "text".into(),
            json!(rec.msg.get("text").and_then(Value::as_str).unwrap_or("")),
        );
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
        prompts.push(Value::Object(obj));
    }

    let duration_ms = started.elapsed().as_millis() as u64;
    Ok(json!({
        "sessionId": session_id,
        "complete": true,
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

/// Indexes `[0 .. spec.target_len)` of one native JSONL file, reusing the cached prefix when
/// `(dev, ino, tail_hash)` still matches.
fn index_native_source(
    spec: &NativeSourceSpec,
    cached: Option<&CachedNativeFile>,
) -> NativeFileOutcome {
    let Ok(mut file) = File::open(&spec.path) else {
        return NativeFileOutcome { depth: spec.depth, target_len: spec.target_len, ..Default::default() };
    };

    // Fast path 1: exact warm cache hit.
    if let Some(hit) = cached
        && hit.schema == CACHE_SCHEMA
        && hit.dev == spec.dev
        && hit.ino == spec.ino
        && hit.scanned_len == spec.target_len
        && boundary_hash(&mut file, hit.scanned_len).as_deref() == Some(hit.tail_hash.as_str())
    {
        return NativeFileOutcome {
            depth: spec.depth,
            target_len: spec.target_len,
            entries: hit.entries.clone(),
            bytes_scanned: 0,
            cache_hit: true,
            updated_cache: None,
        };
    }

    // Fast path 2: incremental append hit — reuse `[0 .. hit.scanned_len)` and scan only the tail.
    let (mut entries, scan_from, initial_compaction) = if let Some(hit) = cached
        && hit.schema == CACHE_SCHEMA
        && hit.dev == spec.dev
        && hit.ino == spec.ino
        && hit.scanned_len > 0
        && hit.scanned_len < spec.target_len
        && boundary_hash(&mut file, hit.scanned_len).as_deref() == Some(hit.tail_hash.as_str())
    {
        (hit.entries.clone(), hit.scanned_len, hit.ended_after_compaction)
    } else {
        (Vec::new(), 0, false)
    };

    let bytes_to_scan = spec.target_len.saturating_sub(scan_from);
    let tail = scan_native_range(&spec.path, scan_from, spec.target_len, initial_compaction);
    entries.extend(tail.entries);

    let updated_cache = boundary_hash(&mut file, spec.target_len).map(|tail_hash| {
        (
            spec.cache_key.clone(),
            CachedNativeFile {
                schema: CACHE_SCHEMA,
                dev: spec.dev,
                ino: spec.ino,
                scanned_len: spec.target_len,
                tail_hash,
                entries: entries.clone(),
                ended_after_compaction: tail.trailing_compaction,
            },
        )
    });

    NativeFileOutcome {
        depth: spec.depth,
        target_len: spec.target_len,
        entries,
        bytes_scanned: bytes_to_scan,
        cache_hit: false,
        updated_cache,
    }
}

#[derive(Debug, Default)]
struct ChunkScanResult {
    entries: Vec<NativePromptEntry>,
    trailing_compaction: bool,
}

/// Scans `[start .. end)` of a Claude JSONL transcript, automatically fanning out across newline-
/// aligned parallel chunks for large ranges while keeping O(1) streaming memory per worker.
fn scan_native_range(
    path: &Path,
    start: u64,
    end: u64,
    initial_compaction: bool,
) -> ChunkScanResult {
    if end <= start {
        return ChunkScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }
    let len = end - start;
    let workers = if len < PARALLEL_THRESHOLD_BYTES {
        1
    } else {
        let cores = std::thread::available_parallelism().map(usize::from).unwrap_or(4);
        let by_size = (len / MIN_CHUNK_BYTES) as usize;
        cores.min(MAX_WORKERS).min(by_size.max(1)).max(1)
    };
    scan_native_range_with_workers(path, start, end, initial_compaction, workers)
}

/// Exposed to unit tests to assert bit-for-bit equivalence between `workers = 1` and `workers > 1`.
fn scan_native_range_with_workers(
    path: &Path,
    start: u64,
    end: u64,
    initial_compaction: bool,
    workers: usize,
) -> ChunkScanResult {
    if end <= start {
        return ChunkScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }
    let ranges = partition_newline_ranges(path, start, end, workers.max(1));
    if ranges.len() <= 1 {
        let Some(&(s, e)) = ranges.first() else {
            return ChunkScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
        };
        return scan_chunk(path, s, e, initial_compaction);
    }

    let chunks: Vec<ChunkScanResult> = std::thread::scope(|scope| {
        let handles: Vec<_> = ranges
            .into_iter()
            .enumerate()
            .map(|(idx, (s, e))| {
                let init = if idx == 0 { initial_compaction } else { false };
                scope.spawn(move || scan_chunk(path, s, e, init))
            })
            .collect();
        handles.into_iter().filter_map(|h| h.join().ok()).collect()
    });

    // Deterministic merge: propagate `trailing_compaction` across chunk boundaries onto the first
    // prompt of the next non-empty chunk.
    let total_entries: usize = chunks.iter().map(|c| c.entries.len()).sum();
    let mut merged = Vec::with_capacity(total_entries);
    let mut carry_compaction = false;
    for mut chunk in chunks {
        if carry_compaction {
            if let Some(first) = chunk.entries.first_mut() {
                first.after_compaction = true;
                carry_compaction = false;
            }
        }
        merged.extend(chunk.entries);
        carry_compaction |= chunk.trailing_compaction;
    }

    ChunkScanResult { entries: merged, trailing_compaction: carry_compaction }
}

/// Splits `[start .. end)` into `<= workers` exact newline-aligned disjoint byte ranges.
fn partition_newline_ranges(path: &Path, start: u64, end: u64, workers: usize) -> Vec<(u64, u64)> {
    if end <= start {
        return Vec::new();
    }
    if workers <= 1 {
        return vec![(start, end)];
    }
    let Ok(mut file) = File::open(path) else {
        return vec![(start, end)];
    };
    let len = end - start;
    let step = len / (workers as u64);
    if step == 0 {
        return vec![(start, end)];
    }

    let mut boundaries = Vec::with_capacity(workers + 1);
    boundaries.push(start);
    let mut buf = [0u8; 4096];

    for i in 1..workers {
        let target = start + (i as u64) * step;
        if target >= end {
            break;
        }
        let last = *boundaries.last().unwrap_or(&start);
        if target <= last {
            continue;
        }
        let aligned = find_next_newline(&mut file, target, end, &mut buf);
        if aligned > last && aligned < end {
            boundaries.push(aligned);
        }
    }
    boundaries.push(end);

    boundaries.windows(2).map(|w| (w[0], w[1])).filter(|(s, e)| e > s).collect()
}

/// Advances from `from` to the byte immediately following the next `b'\n'`, clamped to `end`.
fn find_next_newline(file: &mut File, mut pos: u64, end: u64, buf: &mut [u8]) -> u64 {
    if file.seek(SeekFrom::Start(pos)).is_err() {
        return end;
    }
    while pos < end {
        let want = ((end - pos) as usize).min(buf.len());
        match file.read(&mut buf[..want]) {
            Ok(0) | Err(_) => return end,
            Ok(n) => {
                if let Some(rel) = memchr::memchr(b'\n', &buf[..n]) {
                    return pos + (rel as u64) + 1;
                }
                pos += n as u64;
            }
        }
    }
    end
}

/// Streams a single newline-aligned byte slice `[start .. end)` in O(1) memory using SIMD
/// pre-filtering before invoking `serde_json`.
fn scan_chunk(path: &Path, start: u64, end: u64, initial_compaction: bool) -> ChunkScanResult {
    let Ok(mut file) = File::open(path) else {
        return ChunkScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    };
    if file.seek(SeekFrom::Start(start)).is_err() {
        return ChunkScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }

    let mut reader = BufReader::with_capacity(STREAM_BUF_BYTES, file.take(end - start));
    let mut line = Vec::with_capacity(4096);
    let mut offset = start;
    let mut entries = Vec::new();
    let mut pending_compaction = initial_compaction;

    // Precompiled SIMD substring finders (reused for every line in this worker).
    let find_user = Finder::new(b"\"user\"");
    let find_compact = Finder::new(b"\"isCompactSummary\"");
    // Match JSON block discriminator rather than bare `"tool_result"` so a user prompt that
    // mentions the words "tool_result" in prose is never falsely skipped.
    let find_tool_result_tight = Finder::new(b"\"type\":\"tool_result\"");
    let find_tool_result_spaced = Finder::new(b"\"type\": \"tool_result\"");

    loop {
        if line.capacity() > MAX_RETAINED_LINE_BYTES {
            line = Vec::with_capacity(4096);
        } else {
            line.clear();
        }
        let n = match reader.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        let line_start = offset;
        offset += n as u64;

        let slice = trim_crlf(&line);
        if slice.is_empty() {
            continue;
        }

        let has_compact = find_compact.find(slice).is_some();
        if !has_compact {
            if find_user.find(slice).is_none() {
                continue;
            }
            if find_tool_result_tight.find(slice).is_some()
                || find_tool_result_spaced.find(slice).is_some()
            {
                continue;
            }
        }

        let Ok(record) = serde_json::from_slice::<Value>(slice) else {
            continue;
        };
        if record.get("isCompactSummary").and_then(Value::as_bool) == Some(true) {
            pending_compaction = true;
            continue;
        }
        let Some(prompt_text) = adopt_replay::claude_prompt_line(&record) else {
            continue;
        };
        let cut: String = prompt_text.chars().take(PROMPT_INDEX_TEXT_CHARS).collect();
        let at = adopt_replay::record_time(&record).unwrap_or(0);
        entries.push(NativePromptEntry {
            offset: line_start,
            end: offset,
            at,
            text: cut,
            after_compaction: std::mem::take(&mut pending_compaction),
        });
    }

    ChunkScanResult { entries, trailing_compaction: pending_compaction }
}

fn trim_crlf(bytes: &[u8]) -> &[u8] {
    let mut end = bytes.len();
    if end > 0 && bytes[end - 1] == b'\n' {
        end -= 1;
    }
    if end > 0 && bytes[end - 1] == b'\r' {
        end -= 1;
    }
    &bytes[..end]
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
mod tests {
    use super::*;
    use std::io::Write;
    use std::sync::atomic::AtomicUsize;

    fn user_line(text: &str, ts: &str) -> String {
        json!({
            "type": "user",
            "timestamp": ts,
            "message": { "role": "user", "content": text }
        })
        .to_string()
    }

    fn tool_result_line(ts: &str) -> String {
        json!({
            "type": "user",
            "timestamp": ts,
            "message": {
                "role": "user",
                "content": [{ "type": "tool_result", "tool_use_id": "t1", "content": "ok" }]
            }
        })
        .to_string()
    }

    fn assistant_line(text: &str, ts: &str) -> String {
        json!({
            "type": "assistant",
            "timestamp": ts,
            "message": { "role": "assistant", "content": [{ "type": "text", "text": text }] }
        })
        .to_string()
    }

    fn compaction_line(ts: &str) -> String {
        json!({
            "type": "user",
            "isCompactSummary": true,
            "timestamp": ts,
            "message": { "role": "user", "content": "Summary of earlier context" }
        })
        .to_string()
    }

    #[test]
    fn parallel_scan_matches_sequential_across_chunk_boundaries_and_compactions() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("transcript.jsonl");
        let mut f = File::create(&path).unwrap();

        for i in 0..80 {
            if i == 25 || i == 55 {
                writeln!(f, "{}", compaction_line("2026-12-07T01:00:00.000Z")).unwrap();
            }
            let prompt = if i == 10 {
                // Must NOT be dropped by SIMD pre-filter even though prose mentions tool_result!
                "why did the tool_result parser fail on line 42?"
            } else {
                &format!("user prompt number {i} with unicode café 日本語")
            };
            writeln!(f, "{}", user_line(prompt, "2026-12-07T01:00:01.000Z")).unwrap();
            // Heavy noise between prompts
            for j in 0..5 {
                writeln!(f, "{}", assistant_line(&format!("reply {i}-{j}"), "2026-12-07T01:00:02.000Z")).unwrap();
                writeln!(f, "{}", tool_result_line("2026-12-07T01:00:03.000Z")).unwrap();
            }
        }
        f.flush().unwrap();
        let len = f.metadata().unwrap().len();

        let seq = scan_native_range_with_workers(&path, 0, len, false, 1);
        assert_eq!(seq.entries.len(), 80);
        assert_eq!(seq.entries[10].text, "why did the tool_result parser fail on line 42?");
        assert!(seq.entries[25].after_compaction);
        assert!(seq.entries[55].after_compaction);
        assert!(!seq.entries[24].after_compaction);
        assert!(!seq.entries[26].after_compaction);

        for workers in [2, 3, 4, 7, 8] {
            let par = scan_native_range_with_workers(&path, 0, len, false, workers);
            assert_eq!(
                par.entries, seq.entries,
                "parallel scan with {workers} workers diverged from sequential scan"
            );
            assert_eq!(par.trailing_compaction, seq.trailing_compaction);
        }
    }

    #[test]
    fn disk_cache_warm_hit_incremental_append_and_truncation_invalidation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("session.jsonl");
        let cache_path = dir.path().join(CACHE_FILENAME);

        {
            let mut f = File::create(&path).unwrap();
            writeln!(f, "{}", user_line("first prompt", "2026-12-07T01:00:00.000Z")).unwrap();
            writeln!(f, "{}", user_line("second prompt", "2026-12-07T01:01:00.000Z")).unwrap();
            writeln!(f, "{}", compaction_line("2026-12-07T01:02:00.000Z")).unwrap();
        }
        let meta1 = std::fs::metadata(&path).unwrap();
        let (dev, ino) = file_identity(&meta1);
        let len1 = meta1.len();

        let spec1 = NativeSourceSpec {
            cache_key: "s1".into(),
            depth: 0,
            path: path.clone(),
            dev,
            ino,
            target_len: len1,
        };

        // 1. Cold scan
        let out1 = index_native_source(&spec1, None);
        assert!(!out1.cache_hit);
        assert_eq!(out1.bytes_scanned, len1);
        assert_eq!(out1.entries.len(), 2);
        let (_, cached1) = out1.updated_cache.clone().expect("cache entry emitted");
        assert!(cached1.ended_after_compaction);

        // Persist and reload atomically
        let mut disk = DiskPromptCache { schema: CACHE_SCHEMA, files: HashMap::new() };
        disk.files.insert("s1".into(), cached1.clone());
        save_disk_cache_atomic(&cache_path, &disk);
        let reloaded = load_disk_cache(&cache_path).expect("reloaded cache");

        // 2. Warm hit: 0 bytes scanned
        let out2 = index_native_source(&spec1, reloaded.files.get("s1"));
        assert!(out2.cache_hit);
        assert_eq!(out2.bytes_scanned, 0);
        assert_eq!(out2.entries, out1.entries);

        // 3. Incremental append: only scan appended bytes, carrying trailing compaction forward!
        {
            let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
            writeln!(f, "{}", user_line("third after compaction", "2026-12-07T01:03:00.000Z"))
                .unwrap();
        }
        let len2 = std::fs::metadata(&path).unwrap().len();
        let spec2 = NativeSourceSpec { target_len: len2, ..spec1.clone() };
        let out3 = index_native_source(&spec2, reloaded.files.get("s1"));
        assert!(!out3.cache_hit);
        assert_eq!(out3.bytes_scanned, len2 - len1);
        assert_eq!(out3.entries.len(), 3);
        assert_eq!(out3.entries[2].text, "third after compaction");
        assert!(out3.entries[2].after_compaction);

        // 4. Truncation / rewrite invalidates cache and rescans cleanly
        {
            let mut f = File::create(&path).unwrap();
            writeln!(f, "{}", user_line("brand new", "2026-12-07T02:00:00.000Z")).unwrap();
        }
        let meta3 = std::fs::metadata(&path).unwrap();
        let (dev3, ino3) = file_identity(&meta3);
        let spec3 = NativeSourceSpec {
            dev: dev3,
            ino: ino3,
            target_len: meta3.len(),
            ..spec1
        };
        let out4 = index_native_source(&spec3, Some(&cached1));
        assert!(!out4.cache_hit);
        assert_eq!(out4.entries.len(), 1);
        assert_eq!(out4.entries[0].text, "brand new");
    }

    #[tokio::test]
    async fn singleflight_coalesces_concurrent_callers_into_one_build() {
        let svc = Arc::new(PromptIndexService::default());
        let builds = Arc::new(AtomicUsize::new(0));
        let fp = IndexFingerprint {
            last_seq: 42,
            native_seed_before: Some(1024),
            native_files: vec![(0, 1, 2, 1024)],
        };

        let mut tasks = Vec::new();
        for _ in 0..8 {
            let svc = Arc::clone(&svc);
            let builds = Arc::clone(&builds);
            let fp = fp.clone();
            tasks.push(tokio::spawn(async move {
                svc.get_or_build("sess-1".into(), fp, move || async move {
                    builds.fetch_add(1, Ordering::SeqCst);
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                    Ok(json!({"complete": true, "prompts": []}))
                })
                .await
            }));
        }

        for t in tasks {
            let val = t.await.unwrap().unwrap();
            assert_eq!(val["complete"], json!(true));
        }
        assert_eq!(builds.load(Ordering::SeqCst), 1, "expected singleflight coalescing");

        // Second wave hits memory cache directly (still 1 build total).
        let cached = svc
            .get_or_build("sess-1".into(), fp, || async {
                builds.fetch_add(1, Ordering::SeqCst);
                Ok(json!({"complete": true}))
            })
            .await
            .unwrap();
        assert_eq!(cached["complete"], json!(true));
        assert_eq!(builds.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn memory_cache_expires_idle_entries_and_reclaims_capacity() {
        let mut cache = MemoryCache::default();
        let fp = IndexFingerprint {
            last_seq: 10,
            native_seed_before: None,
            native_files: Vec::new(),
        };
        let t0 = Instant::now();
        cache.insert(
            "sess-idle".into(),
            fp.clone(),
            Arc::new(json!({"complete": true})),
            t0,
            Duration::from_secs(5),
        );
        assert!(cache.get("sess-idle", &fp, t0 + Duration::from_secs(1)).is_some());
        // After TTL passes without access, eviction drops the entry and shrinks maps to 0 capacity.
        let after_ttl = t0 + Duration::from_secs(1) + MEMORY_CACHE_IDLE_TTL + Duration::from_secs(1);
        assert!(cache.evict_expired(after_ttl).is_none());
        assert!(cache.entries.is_empty());
        assert_eq!(cache.entries.capacity(), 0);
        assert_eq!(cache.order.capacity(), 0);
    }
}
