//! A write budget per record kind for an append-only log on disk: the registry journal and
//! acpmux's event logs. It warns when one kind writes more than its budget in an hour, or when
//! most of a kind's records repeat one of the two before it (a ping-pong between two states).
//!
//! The class it catches: a writer that persists state it already persisted, or liveness that
//! belongs in memory. On Leo's Mac (2026-11-08) one such kind, `personal.session.put`, was 96.6%
//! of a 59 GB registry, and Claude Code's whole `system/init`, re-logged each turn, was ~99 MB a
//! day of acpmux's. Each fix is the same: write only on a real change (compare the canonical
//! value), coalesce bursts, keep liveness (last used, task status, counters) in memory, and fix
//! two writers that undo each other at their source.
//!
//! It only warns, once per kind and hour, and only where [`WriteBudget::enabled`]: debug builds
//! and tests, or `CMUX_WRITE_BUDGET=1`. A release build never counts.

use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Mutex, OnceLock};

/// One hour, the budget's window.
const WINDOW_MS: u64 = 60 * 60 * 1000;

/// What a kind may write in an hour.
#[derive(Clone, Copy, Debug)]
pub struct WriteLimits {
    /// Bytes of its records.
    pub bytes: u64,
    /// Records.
    pub records: u64,
    /// The share (percent) of its records that repeat one of the two before it, counted once
    /// the kind wrote `repeat_floor` records in the window.
    pub repeat_percent: u64,
    pub repeat_floor: u64,
}

/// The counts of one kind in its current window.
#[derive(Default)]
struct Window {
    start_ms: u64,
    bytes: u64,
    records: u64,
    repeats: u64,
    last: [Option<u64>; 2],
    warned: bool,
}

/// A log's budget: its name in the warning, its limits, and each kind's window.
pub struct WriteBudget {
    log: &'static str,
    limits: WriteLimits,
    kinds: Mutex<HashMap<String, Window>>,
}

impl WriteBudget {
    pub fn new(log: &'static str, limits: WriteLimits) -> Self {
        Self { log, limits, kinds: Mutex::new(HashMap::new()) }
    }

    /// Whether budgets count here: debug builds and tests, or `CMUX_WRITE_BUDGET=1`.
    pub fn enabled() -> bool {
        static ENABLED: OnceLock<bool> = OnceLock::new();
        *ENABLED.get_or_init(|| {
            cfg!(debug_assertions)
                || std::env::var_os("CMUX_WRITE_BUDGET").is_some_and(|v| v == "1")
        })
    }

    /// Counts a record of `kind`, `bytes` long, whose content is `payload` (compared without its
    /// `volatile` fields), written at `now_ms`. The warning to log when this record takes the
    /// kind over a limit for the first time in its window.
    pub fn note(
        &self,
        kind: &str,
        bytes: usize,
        payload: &serde_json::Value,
        now_ms: u64,
    ) -> Option<String> {
        let mut hasher = DefaultHasher::new();
        fingerprint(payload, &mut hasher);
        let hash = hasher.finish();
        let mut kinds = self.kinds.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let window = if let Some(window) = kinds.get_mut(kind) {
            window
        } else {
            kinds.entry(kind.to_owned()).or_default()
        };
        if now_ms.saturating_sub(window.start_ms) >= WINDOW_MS {
            *window = Window { start_ms: now_ms, last: window.last, ..Window::default() };
        }
        window.bytes = window.bytes.saturating_add(bytes as u64);
        window.records = window.records.saturating_add(1);
        if window.last.contains(&Some(hash)) {
            window.repeats = window.repeats.saturating_add(1);
        }
        let [_, prev] = window.last;
        window.last = [prev, Some(hash)];
        if window.warned {
            return None;
        }
        let limits = self.limits;
        let over_bytes = window.bytes > limits.bytes;
        let over_records = window.records > limits.records;
        let repeating = window.records >= limits.repeat_floor
            && window.repeats.saturating_mul(100)
                >= window.records.saturating_mul(limits.repeat_percent);
        if !(over_bytes || over_records || repeating) {
            return None;
        }
        window.warned = true;
        Some(format!(
            "[cmux write budget] {log}: kind {kind} wrote {bytes} bytes in {records} records within \
             an hour (budget {budget_bytes} bytes, {budget_records} records); {repeats} of them \
             repeated one of the two before. Write only on a real change, coalesce bursts, keep \
             liveness in memory (cmux-tui-platform write_budget.rs).",
            log = self.log,
            bytes = window.bytes,
            records = window.records,
            budget_bytes = limits.bytes,
            budget_records = limits.records,
            repeats = window.repeats,
        ))
    }
}

/// Whether a field is bookkeeping that changes on every write whatever the state: a revision, a
/// time, an id of the write itself. Two writes of the same state differ only in these.
fn volatile(key: &str) -> bool {
    key.ends_with("revision")
        || key.ends_with("_ms")
        || key.ends_with("At")
        || key.ends_with("_at")
        || matches!(key, "uuid" | "user_message_uuids" | "event_id" | "seq" | "idempotency_key")
}

/// Hashes `value` without its [`volatile`] fields, at any depth, so a record that repeats a state
/// with a new revision or time counts as a repeat.
fn fingerprint(value: &serde_json::Value, hasher: &mut DefaultHasher) {
    use serde_json::Value;
    match value {
        Value::Object(fields) => {
            b'{'.hash(hasher);
            // Workspace serde_json keeps Map sorted (BTreeMap, no preserve_order);
            // verify ascending order in O(N) zero-alloc so we stay order-independent
            // even if a downstream crate ever enables preserve_order.
            let mut sorted = true;
            let mut prev: Option<&str> = None;
            let mut count = 0usize;
            for key in fields.keys() {
                if !volatile(key) {
                    if let Some(last) = prev
                        && key.as_str() < last
                    {
                        sorted = false;
                        break;
                    }
                    prev = Some(key.as_str());
                    count = count.saturating_add(1);
                }
            }
            if sorted {
                count.hash(hasher);
                for (key, val) in fields {
                    if !volatile(key) {
                        key.hash(hasher);
                        fingerprint(val, hasher);
                    }
                }
            } else {
                let mut entries: Vec<(&str, &Value)> = fields
                    .iter()
                    .filter(|(k, _)| !volatile(k))
                    .map(|(k, v)| (k.as_str(), v))
                    .collect();
                entries.sort_unstable_by_key(|(k, _)| *k);
                entries.len().hash(hasher);
                for (key, val) in entries {
                    key.hash(hasher);
                    fingerprint(val, hasher);
                }
            }
            b'}'.hash(hasher);
        }
        Value::Array(items) => {
            b'['.hash(hasher);
            items.len().hash(hasher);
            for item in items {
                fingerprint(item, hasher);
            }
        }
        Value::Null => 0u8.hash(hasher),
        Value::Bool(b) => {
            1u8.hash(hasher);
            b.hash(hasher);
        }
        Value::Number(n) => {
            2u8.hash(hasher);
            if let Some(v) = n.as_u64() {
                0u8.hash(hasher);
                v.hash(hasher);
            } else if let Some(v) = n.as_i64() {
                1u8.hash(hasher);
                v.hash(hasher);
            } else if let Some(v) = n.as_f64() {
                2u8.hash(hasher);
                v.to_bits().hash(hasher);
            } else {
                3u8.hash(hasher);
                n.to_string().hash(hasher);
            }
        }
        Value::String(s) => {
            3u8.hash(hasher);
            s.hash(hasher);
        }
    }
}

#[cfg(test)]
#[path = "write_budget_tests.rs"]
mod tests;
