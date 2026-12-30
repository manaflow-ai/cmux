//! `_acpmux/session_patch`: a chat's row change as only what changed, to a client that asked for
//! it (`initialize` `_meta.acpmux.sessionChangedDelta: true`, capability
//! [`CAPABILITY`]). Every other client hears each change as the whole row in
//! `_acpmux/session_changed`, as before.
//!
//! Why: an attached chat's row carries its time breakdown, up to 512 spans (`time_breakdown.rs`
//! `MAX_SPANS`), its tools and its MCP servers, 37 to 77 KB on a 10,000-message chat, and the
//! whole row went out again on every record of a running turn: about 220 KB a minute to a phone
//! on cellular while one answer streamed (Leo, 2026-11-22: "i should still be getting things fast
//! and responsive and flowing, even on ostensibly infinitely long chats").
//!
//! The contract. Each `session_changed` this connection hears for a local chat carries `rowSeq`,
//! one more than the last row it heard of that chat. After that the connection hears
//! `_acpmux/session_patch {sessionId, patch, rowSeq, baseRowSeq, kind, recordKind, seq, listSeq}`
//! instead, which applies to the row it holds at `baseRowSeq` (the last `session_changed` or
//! `session_patch` of that chat) and makes the row at `rowSeq`. A connection whose row at
//! `baseRowSeq` is gone reads the chat's row with `_acpmux/info`; the daemon sends the whole row
//! again whenever it no longer knows what the connection holds (the row's kind changed with an
//! attach or a detach, or the connection holds more than [`MAX_ROWS`] chats' rows).
//!
//! Version 2 (`sessionChangedDelta: 2`, what a peer daemon's link asks, `peer_row_patch.rs`):
//! a connection that reads text masked (a peer's, `peer_text.rs`) gets patches too, diffed from
//! the masked row, so a patch carries no text its whole row would not; and
//! `_acpmux/session_resync {sessionId}` makes the daemon send a chat's row whole now, with the
//! next `rowSeq` (never a restart, so no patch numbered before it reads as one after it), for
//! a client that missed a row. A daemon before version 2 reads `2` as not asking (it took only
//! `true`) and sends whole rows, so a new link and an old daemon work as before. Before this a peer's link got every change
//! of every attached chat whole: 142 KiB a turn on a desktop pair (transport pair matrix, long
//! cell, 2026-11-24).
//!
//! `patch` is a JSON merge patch (RFC 7386): an object merges key by key, `null` removes the key
//! (a row field that is `null` and one that is absent mean the same), anything else replaces it.
//! One addition, for the long lists that grow at one end (the time breakdown's spans):
//! `{"$splice": [from, keep, items]}` in place of an array is `held[from..from + keep]` followed by
//! `items`.

use super::{Conn, Message, method};
use crate::no_panic::LockExt as _;
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap};

#[path = "session_patch_keys.rs"]
mod keys;
use std::hash::{Hash, Hasher};
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// The capability id `initialize` lists (`capabilities.rs`).
pub const CAPABILITY: &str = "session-changed-delta-v1";
/// Version 2: patches to a masked connection, and `_acpmux/session_resync`.
pub const CAPABILITY_V2: &str = "session-changed-delta-v2";
/// What a client that also reads version 2 sends as `sessionChangedDelta`.
pub const VERSION: u64 = 2;

/// The chats whose last row a peer daemon's link keeps the shape of; past it, the one sent
/// longest ago is let go and its next change goes out whole. A link holds as many
/// (`peer_row_patch.rs`), so the two sides let the same rows go.
pub(crate) const MAX_ROWS: usize = 256;

/// The same bound for a connection on this machine (the app's agent pane, the phone host, a
/// script): it holds every row it hears, so this daemon keeps the shapes of up to this many.
/// With 256 a watcher of a busy fleet never settled: one idle app's 370 chats that changed within two
/// minutes let a row go on almost every change, and the row it let went out whole on its next
/// change, so an idle app's two pane sockets took about 53 KB/s each of `session_changed`
/// (2026-11-27, `wsbucket.py`: 254 whole rows and 309 patches in 30 s). A shape is a few KB of
/// hashes (`Shape`), so 4096 rows cost a connection on the order of 10 MB, bounded.
pub(crate) const LOCAL_MAX_ROWS: usize = 4096;

/// The bound for a connection that reads text raw (this machine's) or masked (a peer's link).
pub(crate) fn bound(raw_text: bool) -> usize {
    if raw_text { LOCAL_MAX_ROWS } else { MAX_ROWS }
}

/// The row field a change row leaves out when it has not changed (`views::CENSUS_LEAVES_OUT`,
/// the time breakdown): left out, the reader keeps what it holds, so a patch never removes it.
const KEPT_WHEN_LEFT_OUT: &str = crate::hub::views::CENSUS_LEAVES_OUT;

/// A JSON object's hashed shape: an interned sorted key tuple paired with positional child shapes.
#[derive(Debug)]
pub(crate) struct ObjectShape {
    keys: Arc<[Arc<str>]>,
    values: Box<[Shape]>,
}

/// Thin-pointer wrapper for array element hashes so `Shape::Array` is 8 bytes instead of a
/// 16-byte fat pointer, shrinking `size_of::<Shape>()` from 24 bytes to 16 bytes (4 entries per
/// 64-byte cache line) and saving 8 bytes per object field across every cached row.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ArrayShape(pub(super) Box<[u64]>);

/// A value as hashes: what a row was, without holding the row.
///
/// Object key tuples are interned via `Arc<[Arc<str>]>` (`session_patch_keys.rs`) matching
/// `serde_json::Map` (`BTreeMap`) iteration order, avoiding per-row key string allocations,
/// enabling O(1) schema-match fast paths in diffs, and making `kept_chart` clones O(1).
/// Shared across watching connections via `Arc<Shape>` (`SharedRow::shape_for`).
#[derive(Debug, Clone)]
pub(crate) enum Shape {
    Leaf(u64),
    Object(Arc<ObjectShape>),
    /// One hash per item, shared for O(1) clones (e.g. `timeBreakdown.spans` in `kept_chart`).
    Array(Arc<ArrayShape>),
}

impl Shape {
    /// Looks up a key in a sorted `Shape::Object` by binary search over its shared key tuple.
    fn get(&self, key: &str) -> Option<&Shape> {
        let Shape::Object(obj) = self else { return None };
        obj.keys.binary_search_by(|k| k.as_ref().cmp(key)).ok().and_then(|idx| obj.values.get(idx))
    }

    #[cfg(test)]
    pub(super) fn shares_keys(&self, other: &Self) -> bool {
        matches!((self, other), (Self::Object(a), Self::Object(b)) if Arc::ptr_eq(&a.keys, &b.keys))
    }

    #[cfg(test)]
    pub(super) fn shares_object(&self, other: &Self) -> bool {
        matches!((self, other), (Self::Object(a), Self::Object(b)) if Arc::ptr_eq(a, b))
    }

    #[cfg(test)]
    pub(super) fn shares_array(&self, other: &Self) -> bool {
        matches!((self, other), (Self::Array(a), Self::Array(b)) if Arc::ptr_eq(a, b))
    }
}

fn hash_value(v: &Value, h: &mut impl Hasher) {
    match v {
        Value::Null => 0u8.hash(h),
        Value::Bool(b) => (1u8, b).hash(h),
        // A number by its value, not its text: `to_string` allocated once per number of every row.
        // Equal numbers hash alike (`Number`'s `==` compares the same three forms).
        Value::Number(n) => match (n.as_u64(), n.as_i64()) {
            (Some(u), _) => (2u8, 0u8, u).hash(h),
            (None, Some(i)) => (2u8, 1u8, i).hash(h),
            (None, None) => (2u8, 2u8, n.as_f64().map_or(0, f64::to_bits)).hash(h),
        },
        Value::String(s) => (3u8, s).hash(h),
        Value::Array(a) => {
            (4u8, a.len()).hash(h);
            for item in a {
                hash_value(item, h);
            }
        }
        Value::Object(o) => {
            (5u8, o.len()).hash(h);
            for (k, item) in o {
                k.hash(h);
                hash_value(item, h);
            }
        }
    }
}

fn hash_of(v: &Value) -> u64 {
    #[cfg(test)]
    HASHED.with(|n| n.set(n.get() + 1));
    let mut h = std::collections::hash_map::DefaultHasher::new();
    hash_value(v, &mut h);
    h.finish()
}

#[cfg(test)]
thread_local! {
    /// How many values `hash_of` hashed on this thread (the tests' count of the work per change).
    static HASHED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// `Value::Null`'s hash, which a held field that was null has (absent and null are the same row).
fn null_hash() -> u64 {
    static NULL: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    *NULL.get_or_init(|| {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        hash_value(&Value::Null, &mut h);
        h.finish()
    })
}

#[cfg(all(test, acpmux_tests_server))]
fn hashed() -> usize {
    HASHED.with(std::cell::Cell::get)
}

pub(crate) fn shape_of(v: &Value) -> Shape {
    match v {
        Value::Object(o) => {
            let keys = keys::intern_keys(o);
            let values: Box<[Shape]> = o.values().map(shape_of).collect();
            debug_assert_eq!(keys.len(), values.len());
            debug_assert!(keys.windows(2).all(|w| matches!(w, [a, b] if a.as_ref() < b.as_ref())));
            Shape::Object(Arc::new(ObjectShape { keys, values }))
        }
        Value::Array(a) if a.is_empty() => Shape::Array(keys::empty_array()),
        Value::Array(a) => Shape::Array(Arc::new(ArrayShape(a.iter().map(hash_of).collect()))),
        other => Shape::Leaf(hash_of(other)),
    }
}

/// What takes `old` to `new`, as a merge patch; None when nothing changed. `shape` is `new`'s
/// (`shape_of`), which the connection keeps next: compared hash to hash, so a row is hashed once
/// per change, not again here (each watcher hashed every row twice, about half of `send_row` with
/// 25 chats streaming).
fn diff(old: &Shape, shape: &Shape, new: &Value) -> Option<Value> {
    diff_inner(old, shape, new, None, None)
}

/// Top-level and recursive merge-join diff.
/// - `kept_override`: when a previous row omitted `KEPT_WHEN_LEFT_OUT`, supplies the preserved
///   shape when `KEPT_WHEN_LEFT_OUT` reappears in `new`.
/// - `omit_removal`: when `new` omits `KEPT_WHEN_LEFT_OUT`, suppresses emitting `null` for it.
fn diff_inner(
    old: &Shape,
    shape: &Shape,
    new: &Value,
    kept_override: Option<(&str, &Shape)>,
    omit_removal: Option<&str>,
) -> Option<Value> {
    match (old, shape, new) {
        (Shape::Object(held), Shape::Object(shapes), Value::Object(now)) => {
            if kept_override.is_none() && omit_removal.is_none() && Arc::ptr_eq(held, shapes) {
                return None;
            }
            let mut patch = Map::new();
            // Fast path: identical interned key tuple and no left-out chart overrides -> skip all
            // string comparisons and merge-join iterator state.
            if kept_override.is_none()
                && omit_removal.is_none()
                && Arc::ptr_eq(&held.keys, &shapes.keys)
                && held.values.len() == now.len()
            {
                debug_assert!(
                    held.keys.iter().zip(now.keys()).all(|(a, b)| a.as_ref() == b.as_str())
                );
                for ((was, is), (k, v)) in
                    held.values.iter().zip(shapes.values.iter()).zip(now.iter())
                {
                    match (was, is) {
                        (Shape::Leaf(a), Shape::Leaf(b)) if a == b => continue,
                        (Shape::Array(a), Shape::Array(b)) if Arc::ptr_eq(a, b) => continue,
                        (Shape::Object(a), Shape::Object(b)) if Arc::ptr_eq(a, b) => continue,
                        _ => {}
                    }
                    if let Some(p) = diff(was, is, v) {
                        patch.insert(k.clone(), p);
                    }
                }
                return (!patch.is_empty()).then_some(Value::Object(patch));
            }
            let null = null_hash();
            let mut held_iter = held.keys.iter().zip(held.values.iter()).peekable();
            let mut shape_iter = shapes.keys.iter().zip(shapes.values.iter()).peekable();
            for (k, v) in now {
                while let Some(&(hk, hv)) = held_iter.peek()
                    && hk.as_ref() < k.as_str()
                {
                    if omit_removal != Some(hk.as_ref())
                        && !matches!(hv, Shape::Leaf(h) if *h == null)
                    {
                        patch.insert(hk.as_ref().to_owned(), Value::Null);
                    }
                    held_iter.next();
                }
                while let Some(&(sk, _)) = shape_iter.peek()
                    && sk.as_ref() < k.as_str()
                {
                    shape_iter.next();
                }
                let is = shape_iter
                    .peek()
                    .filter(|&&(sk, _)| sk.as_ref() == k.as_str())
                    .map(|&(_, s)| s);
                let was = if let Some(&(hk, hv)) = held_iter.peek()
                    && hk.as_ref() == k.as_str()
                {
                    held_iter.next();
                    Some(hv)
                } else if let Some((override_key, override_shape)) = kept_override
                    && override_key == k.as_str()
                {
                    Some(override_shape)
                } else {
                    None
                };
                match (was, is) {
                    (Some(was), Some(is)) => {
                        if let Some(p) = diff(was, is, v) {
                            patch.insert(k.clone(), p);
                        }
                    }
                    (Some(_), None) => {
                        patch.insert(k.clone(), v.clone());
                    }
                    // Absent and null are the same row.
                    (None, _) if v.is_null() => {}
                    (None, _) => {
                        patch.insert(k.clone(), v.clone());
                    }
                }
            }
            for (hk, hv) in held_iter {
                if omit_removal != Some(hk.as_ref()) && !matches!(hv, Shape::Leaf(h) if *h == null)
                {
                    patch.insert(hk.as_ref().to_owned(), Value::Null);
                }
            }
            (!patch.is_empty()).then_some(Value::Object(patch))
        }
        (Shape::Array(held), Shape::Array(hashes), Value::Array(now)) => {
            if Arc::ptr_eq(held, hashes) || held.0 == hashes.0 {
                return None;
            }
            Some(splice(&held.0, &hashes.0, now).unwrap_or_else(|| new.clone()))
        }
        (Shape::Leaf(h), Shape::Leaf(is), _) if h == is => None,
        _ => Some(new.clone()),
    }
}

/// `now` as the longest run of `held` it starts with and the items after it, when that is
/// smaller than `now` itself.
fn splice(held: &[u64], hashes: &[u64], now: &[Value]) -> Option<Value> {
    let first = *hashes.first()?;
    let from = held.iter().position(|h| *h == first)?;
    let keep = held.get(from..)?.iter().zip(hashes).take_while(|(a, b)| a == b).count();
    // Only the items after the run go out; a run of one or two saves nothing worth the form.
    if keep < 3 {
        return None;
    }
    let after = now.get(keep..)?;
    Some(json!({"$splice": [from, keep, after]}))
}

/// The last row of a chat one connection was sent.
#[derive(Debug)]
struct Sent {
    /// With its tools (an attached chat's, or a watch with `tools`), or the list's row.
    full: bool,
    row_seq: u64,
    /// Shared immutable shape of the last row sent.
    shape: Arc<Shape>,
    /// Preserved `KEPT_WHEN_LEFT_OUT` shape when the latest `shape` omitted it, so `shape` stays
    /// immutable and shareable across watching connections.
    kept_chart: Option<Shape>,
    /// The client asked for it whole (`resync`): the next change goes whole, numbered on.
    resend: bool,
    /// When it was last sent, in [`SentRows::stamps`]: the row sent longest ago goes first.
    used: u64,
}

/// Per connection: whether it asked for patches, and the shape of each chat's last row it heard.
#[derive(Debug, Default)]
pub(crate) struct SentRows {
    rows: HashMap<Arc<str>, Sent>,
    /// Monotonic access stamp -> session key for O(log N) LRU eviction without scanning all rows.
    order: BTreeMap<u64, Arc<str>>,
    /// The most rows it keeps ([`bound`]); 0 is [`MAX_ROWS`].
    bound: usize,
    stamps: u64,
}

/// What one row change sends a connection.
pub(crate) enum Change {
    /// The whole row, as `session_changed` with this `rowSeq`.
    Whole { row_seq: u64 },
    /// `session_patch`.
    Patch { patch: Value, row_seq: u64 },
}

impl SentRows {
    /// Keeps up to `bound` chats' rows ([`bound`]).
    pub(crate) fn bounded(bound: usize) -> Self {
        Self { bound, ..Self::default() }
    }

    fn limit(&self) -> usize {
        if self.bound == 0 { MAX_ROWS } else { self.bound }
    }

    /// The change of `session`'s row to `row` (`full`: the row with its tools), and what this
    /// connection holds of it from now on.
    #[cfg(test)]
    pub(crate) fn change(&mut self, session: &str, full: bool, row: &Value) -> Change {
        self.change_with_shape(session, full, row, Arc::new(shape_of(row)))
    }

    /// [`Self::change`] using a precomputed shared `shape` for `row`, so multiple watching
    /// connections hash the row once and share the resulting `Arc<Shape>`.
    pub(crate) fn change_with_shape(
        &mut self,
        session: &str,
        full: bool,
        row: &Value,
        shape: Arc<Shape>,
    ) -> Change {
        self.stamps += 1;
        let used = self.stamps;
        if let Some(sent) = self.rows.get_mut(session)
            && sent.full == full
            && !sent.resend
        {
            // A change row that does not owe its time breakdown leaves it out, and its reader
            // keeps the one it holds (`time_breakdown::State::row_snapshot`,
            // `PeerRow::keeping_time_breakdown`). Diffed as a removal, it went out as
            // `"timeBreakdown": null` and the next turn's chart, held nowhere here, went out
            // whole: up to 512 spans, about 47 KB, every turn of a running chat, 80% of what a
            // peer's link carried under load (transport pair matrix, duress, 2026-11-25). The
            // held chart stays held, so the next one splices onto it.
            let now_has_chart = shape.get(KEPT_WHEN_LEFT_OUT).is_some();
            let patch = if !now_has_chart {
                let held_in_shape = sent.shape.get(KEPT_WHEN_LEFT_OUT);
                if sent.kept_chart.is_none()
                    && let Some(chart) = held_in_shape
                {
                    sent.kept_chart = Some(chart.clone());
                }
                let omit = held_in_shape.is_some().then_some(KEPT_WHEN_LEFT_OUT);
                diff_inner(&sent.shape, &shape, row, None, omit)
            } else {
                let kept_override =
                    sent.kept_chart.as_ref().map(|chart| (KEPT_WHEN_LEFT_OUT, chart));
                let patch = diff_inner(&sent.shape, &shape, row, kept_override, None);
                sent.kept_chart = None;
                patch
            };
            let old_used = sent.used;
            sent.row_seq += 1;
            sent.shape = shape;
            sent.used = used;
            if let Some(key) = self.order.remove(&old_used) {
                self.order.insert(used, key);
            }
            return Change::Patch {
                patch: patch.unwrap_or_else(|| json!({})),
                row_seq: sent.row_seq,
            };
        }
        if let Some(existing) = self.rows.get_mut(session) {
            let old_used = existing.used;
            let row_seq = existing.row_seq + 1;
            *existing = Sent { full, row_seq, shape, kept_chart: None, resend: false, used };
            if let Some(key) = self.order.remove(&old_used) {
                self.order.insert(used, key);
            }
            return Change::Whole { row_seq };
        }
        // Evict the least recently sent row in O(log N) via `order` instead of scanning all rows.
        let limit = self.limit();
        while self.rows.len() >= limit {
            let Some((_, gone)) = self.order.pop_first() else { break };
            self.rows.remove(&gone);
        }
        let key: Arc<str> = Arc::from(session);
        self.order.insert(used, Arc::clone(&key));
        self.rows
            .insert(key, Sent { full, row_seq: 1, shape, kept_chart: None, resend: false, used });
        Change::Whole { row_seq: 1 }
    }

    /// The chat is gone (purged): its next row, under the same id, goes out whole.
    pub(crate) fn forget(&mut self, session: &str) {
        if let Some(sent) = self.rows.remove(session) {
            self.order.remove(&sent.used);
        }
    }

    /// The client no longer holds `session`'s row: the next change goes whole with the next
    /// `rowSeq`, so no patch numbered before it can read as one of the row after it.
    pub(crate) fn resend(&mut self, session: &str) {
        if let Some(sent) = self.rows.get_mut(session) {
            sent.resend = true;
        }
    }
}

/// Sends `conn` the change of `key`'s row to `row` (`full`: with its tools), when it asked for
/// patches: the whole row as `session_changed` with its `rowSeq`, or `session_patch`. `notice` is
/// the notification's other fields. False, with nothing sent, for a connection that did not ask:
/// the caller sends the whole row as before.
pub(super) fn send_row(
    conn: &Conn,
    key: &str,
    full: bool,
    attached: bool,
    row: &Value,
    notice: Value,
) -> bool {
    send_row_with_shape(conn, key, full, attached, row, || Arc::new(shape_of(row)), notice)
}

/// [`send_row`] that obtains `row`'s `Arc<Shape>` lazily via `shared_shape` when the row is sent
/// unmasked, sharing one hash pass across every watching connection.
pub(super) fn send_row_with_shape(
    conn: &Conn,
    key: &str,
    full: bool,
    attached: bool,
    row: &Value,
    shared_shape: impl FnOnce() -> Arc<Shape>,
    notice: Value,
) -> bool {
    if !conn.session_delta.load(Ordering::SeqCst) {
        return false;
    }
    // A peer reads the row masked: the patch is diffed from the masked row, so it carries no
    // text the whole row would not (masking a patch alone would miss a field whose summary
    // keys it leaves out).
    let masked = (!conn.raw_text).then(|| super::peer_text::masked_row(row)).flatten();
    let (row, shape) = match masked.as_ref() {
        Some(masked_row) => (masked_row, Arc::new(shape_of(masked_row))),
        None => (row, shared_shape()),
    };
    let Value::Object(mut params) = notice else { return false };
    // Held while it is queued: a resync (`resync`) and the fan-out send rows of one chat from
    // two tasks, and the client applies them in `rowSeq` order.
    let mut rows = conn.sent_rows.lock_or_recover();
    let kind = if attached { super::outbound::Row::Attached } else { super::outbound::Row::None };
    match rows.change_with_shape(key, full, row, shape) {
        Change::Whole { row_seq } => {
            params.insert("session".into(), row.clone());
            params.insert("rowSeq".into(), json!(row_seq));
            conn.send_row(
                &Message::notification(method::MUX_SESSION_CHANGED, Value::Object(params)),
                kind,
            );
        }
        Change::Patch { patch, row_seq } => {
            params.insert("patch".into(), patch);
            params.insert("rowSeq".into(), json!(row_seq));
            params.insert("baseRowSeq".into(), json!(row_seq - 1));
            conn.send_row(
                &Message::notification(method::MUX_SESSION_PATCH, Value::Object(params)),
                kind,
            );
        }
    }
    drop(rows);
    true
}

/// `_acpmux/session_resync {sessionId}` (version 2): the client no longer holds the chat's row
/// (it missed one, or let it go): the daemon sends the row whole now,
/// as `session_changed` with the next `rowSeq`. `{"sent": false}` for a connection that did not
/// ask for patches, which hears every row whole anyway.
pub(super) fn resync(
    hub: &crate::hub::Hub,
    conn: &Conn,
    params: &Value,
) -> Result<Value, crate::rpc::RpcError> {
    let id = params
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| crate::rpc::RpcError::invalid_params("sessionId is required"))?;
    if !conn.session_delta.load(Ordering::SeqCst) {
        return Ok(json!({"sent": false}));
    }
    conn.sent_rows.lock_or_recover().resend(id);
    let s = hub.resolve(id)?;
    let full = conn.sub_opts(id).is_some() || conn.watch_tools.load(Ordering::SeqCst);
    let row = if full { hub.session_summary(&s) } else { hub.session_list_summary(&s) };
    let notice = json!({"sessionId": id, "kind": "status", "recordKind": "resync", "seq": s.read_meta(|m| m.last_seq)});
    Ok(json!({"sent": send_row(conn, id, full, true, &row, notice)}))
}

/// `key`'s chat is gone from `conn`'s view: its next row goes out whole.
pub(super) fn forget(conn: &Conn, key: &str) {
    if conn.session_delta.load(Ordering::SeqCst) {
        conn.sent_rows.lock_or_recover().forget(key);
    }
}

/// Whether a connection hears row changes as patches: it asked in its `initialize`
/// (`_meta.acpmux.sessionChangedDelta`, `true` or a version). A masked connection (a peer's)
/// gets patches of the masked row (`send_row`).
pub(super) fn allowed(initialize: &Value) -> bool {
    match initialize.pointer("/_meta/acpmux/sessionChangedDelta") {
        Some(Value::Bool(b)) => *b,
        Some(v) => v.as_u64().is_some_and(|v| v >= 1),
        None => false,
    }
}

/// Applies `patch` (this module's form) to `target`, the row held at its `baseRowSeq`: the
/// client's side of the contract (a peer's link, `peer_row_patch.rs`). False, with `target`
/// left part-applied, when the patch does not fit what is held (a splice past its end): the
/// caller drops the row and reads it whole.
pub(crate) fn apply(target: &mut Value, patch: &Value) -> bool {
    match patch {
        Value::Object(p) if p.len() == 1 && p.contains_key("$splice") => {
            let args = &p["$splice"];
            let (Some(from), Some(keep), Some(items)) =
                (args[0].as_u64(), args[1].as_u64(), args[2].as_array())
            else {
                return false;
            };
            let (from, keep) = (from as usize, keep as usize);
            let Some(held) = target.as_array_mut() else { return false };
            let Some(end) = from.checked_add(keep).filter(|end| *end <= held.len()) else {
                return false;
            };
            held.truncate(end);
            held.drain(..from);
            held.extend(items.iter().cloned());
            true
        }
        Value::Object(p) => {
            if !target.is_object() {
                *target = Value::Object(Map::new());
            }
            let Some(obj) = target.as_object_mut() else { return false };
            for (k, v) in p {
                if v.is_null() {
                    obj.remove(k);
                } else if !apply(obj.entry(k.clone()).or_insert(Value::Null), v) {
                    return false;
                }
            }
            true
        }
        other => {
            *target = other.clone();
            true
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "session_patch_tests.rs"]
mod tests;
