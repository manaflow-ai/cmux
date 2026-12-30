//! Bounded weak interning and static sentinels for [`super::PeerRow`].
//!
//! A daemon linked to many peers mirrors thousands of session rows (`Hub::remote_sessions`), and
//! rows from the same harness/peer share identical `tools` JSON payloads (often 15-40 KiB each),
//! `composerStatus` JSON, `peerState`, `stale`/`toolsMutable` booleans, and `Hot` metadata strings
//! (`status`, `peer`, `family`, `harness`). Interning those immutable `Arc<str>` values cuts
//! steady-state RAM, avoids repeated heap allocations on `PeerRow::new`, and enables O(1)
//! `Arc::ptr_eq` short-circuits in `PeerRow::eq`.
//!
//! Dynamic entries are held only as `Weak<str>` in bounded pools, so payloads from closed or
//! disconnected peers are freed as soon as their last `PeerRow` drops.

use parking_lot::RwLock;
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, LazyLock, Weak};

/// Bounded bookkeeping for distinct serialized `tools` arrays across active harnesses/peers.
pub(super) const MAX_TOOLS_POOL: usize = 256;
/// Bounded bookkeeping for distinct short repeated strings (`peer`, `status`, `family`,
/// `harness`, `composerStatus`, `peerState`).
pub(super) const MAX_SHORT_POOL: usize = 2048;

// test-hook-allow: immutable empty string sentinel, never a test hook
static EMPTY_STR: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from(""));
// test-hook-allow: immutable JSON boolean sentinel, never a test hook
static JSON_TRUE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("true"));
// test-hook-allow: immutable JSON boolean sentinel, never a test hook
static JSON_FALSE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("false"));
// test-hook-allow: immutable empty JSON object sentinel, never a test hook
static JSON_EMPTY_OBJ: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("{}"));
// test-hook-allow: immutable empty JSON array sentinel, never a test hook
static JSON_EMPTY_ARR: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("[]"));

// test-hook-allow: immutable common peerState JSON sentinels, never a test hook
static PEER_CONNECTED: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("\"connected\""));
// test-hook-allow: immutable common peerState JSON sentinels, never a test hook
static PEER_STALE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("\"stale\""));
// test-hook-allow: immutable common peerState JSON sentinels, never a test hook
static PEER_CONNECTING: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("\"connecting\""));
// test-hook-allow: immutable common peerState JSON sentinels, never a test hook
static PEER_DISCONNECTED: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("\"disconnected\""));
// test-hook-allow: immutable common peerState JSON sentinels, never a test hook
static PEER_UNREACHABLE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("\"unreachable\""));

// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_IDLE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("idle"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_READY: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("ready"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_RUNNING: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("running"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_WAITING: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("waiting"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_CLOSED: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("closed"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_DISCONNECTED: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("disconnected"));
// test-hook-allow: immutable common session status sentinels, never a test hook
static STATUS_UNREACHABLE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("unreachable"));

// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_CLAUDE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("claude"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_CLAUDE_CODE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("claude-code"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_CODEX: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("codex"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_ANTIGRAVITY: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("antigravity"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_GEMINI: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("gemini"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_OPENCODE: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("opencode"));
// test-hook-allow: immutable common harness/family sentinels, never a test hook
static HARNESS_PI: LazyLock<Arc<str>> = LazyLock::new(|| Arc::from("pi"));

// test-hook-allow: bounded weak interner storing only Arc<str> tools JSON payloads, never a hook
static TOOLS_POOL: LazyLock<RwLock<HashMap<u64, Weak<str>>>> = LazyLock::new(RwLock::default);
// test-hook-allow: bounded weak interner storing only Arc<str> short peer-row strings, never a hook
static SHORT_POOL: LazyLock<RwLock<HashMap<u64, Weak<str>>>> = LazyLock::new(RwLock::default);

pub(super) fn empty_str() -> Arc<str> {
    Arc::clone(&EMPTY_STR)
}

pub(super) fn json_bool(value: bool) -> Arc<str> {
    if value { Arc::clone(&JSON_TRUE) } else { Arc::clone(&JSON_FALSE) }
}

pub(super) fn json_empty_obj() -> Arc<str> {
    Arc::clone(&JSON_EMPTY_OBJ)
}

pub(super) fn json_empty_arr() -> Arc<str> {
    Arc::clone(&JSON_EMPTY_ARR)
}

pub(super) fn peer_state_json(state: &str) -> Option<Arc<str>> {
    Some(match state {
        "connected" => Arc::clone(&PEER_CONNECTED),
        "stale" => Arc::clone(&PEER_STALE),
        "connecting" => Arc::clone(&PEER_CONNECTING),
        "disconnected" => Arc::clone(&PEER_DISCONNECTED),
        "unreachable" => Arc::clone(&PEER_UNREACHABLE),
        _ => return None,
    })
}

pub(super) fn status(value: &str) -> Arc<str> {
    match value {
        "idle" => Arc::clone(&STATUS_IDLE),
        "ready" => Arc::clone(&STATUS_READY),
        "running" => Arc::clone(&STATUS_RUNNING),
        "waiting" => Arc::clone(&STATUS_WAITING),
        "closed" => Arc::clone(&STATUS_CLOSED),
        "disconnected" => Arc::clone(&STATUS_DISCONNECTED),
        "unreachable" => Arc::clone(&STATUS_UNREACHABLE),
        other => intern_in(&SHORT_POOL, MAX_SHORT_POOL, other),
    }
}

pub(super) fn harness(value: &str) -> Arc<str> {
    match value {
        "claude" => Arc::clone(&HARNESS_CLAUDE),
        "claude-code" => Arc::clone(&HARNESS_CLAUDE_CODE),
        "codex" => Arc::clone(&HARNESS_CODEX),
        "antigravity" => Arc::clone(&HARNESS_ANTIGRAVITY),
        "gemini" => Arc::clone(&HARNESS_GEMINI),
        "opencode" => Arc::clone(&HARNESS_OPENCODE),
        "pi" => Arc::clone(&HARNESS_PI),
        other => intern_in(&SHORT_POOL, MAX_SHORT_POOL, other),
    }
}

pub(super) fn short(value: &str) -> Arc<str> {
    match value {
        "" => Arc::clone(&EMPTY_STR),
        "true" => Arc::clone(&JSON_TRUE),
        "false" => Arc::clone(&JSON_FALSE),
        "{}" => Arc::clone(&JSON_EMPTY_OBJ),
        "[]" => Arc::clone(&JSON_EMPTY_ARR),
        other => intern_in(&SHORT_POOL, MAX_SHORT_POOL, other),
    }
}

pub(super) fn tools(value: &str) -> Arc<str> {
    if value == "[]" {
        return Arc::clone(&JSON_EMPTY_ARR);
    }
    intern_in(&TOOLS_POOL, MAX_TOOLS_POOL, value)
}

fn hash_str(s: &str) -> u64 {
    let mut h = DefaultHasher::new();
    s.len().hash(&mut h);
    s.hash(&mut h);
    h.finish()
}

fn intern_in(pool: &RwLock<HashMap<u64, Weak<str>>>, limit: usize, text: &str) -> Arc<str> {
    let hash = hash_str(text);
    {
        let guard = pool.read();
        if let Some(existing) =
            guard.get(&hash).and_then(Weak::upgrade).filter(|existing| existing.as_ref() == text)
        {
            return existing;
        }
    }
    let arc: Arc<str> = Arc::from(text);
    let mut guard = pool.write();
    if let Some(existing) =
        guard.get(&hash).and_then(Weak::upgrade).filter(|existing| existing.as_ref() == text)
    {
        return existing;
    }
    if guard.len() >= limit && !guard.contains_key(&hash) {
        guard.retain(|_, weak| weak.strong_count() != 0);
        if guard.len() >= limit
            && let Some(evict) = guard.keys().next().copied()
        {
            guard.remove(&evict);
        }
    }
    // Preserve an unrelated live entry on theoretical hash collision instead of clobbering it.
    let replace = guard.get(&hash).is_none_or(|weak| weak.strong_count() == 0);
    if replace {
        guard.insert(hash, Arc::downgrade(&arc));
    }
    arc
}

#[cfg(test)]
pub(super) fn pool_counts() -> (usize, usize) {
    (TOOLS_POOL.read().len(), SHORT_POOL.read().len())
}
