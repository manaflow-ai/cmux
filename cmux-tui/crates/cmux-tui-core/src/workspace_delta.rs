//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): only the workspace
//! entries that changed since the client's cursor, keyed by their `id`, instead of the whole
//! tree on one change.
//!
//! The daemon keeps one digest per workspace entry of the last tree a `since` request read, and
//! a bounded ring of the ids whose entry changed (or that went away), keyed by a sequence number
//! that moves once for each read that found a change. A client that holds the cursor
//! `{epoch, seq}` of an earlier reply gets the entries of every id the ring holds past its `seq`,
//! as the current tree renders them, and the ids of those no longer there. The digests come from
//! the rendered tree itself, so no event has to say which workspace it touched: whatever the tree
//! shows (a title, an unread marker, a branch) moves exactly the entry that shows it.
//!
//! `epoch` is random per daemon run. A cursor from another run, or one older than the ring holds,
//! gets the whole tree with a fresh cursor, as `list-workspaces` answers today.
//!
//! A held list snapshot (`list-workspaces-snapshot-v1`, server/list_workspaces_snapshot.rs) pins
//! the cursor its first page gave ([`DeltaPin`]): while it is held, the ring keeps every seq past
//! that cursor, up to [`WORKSPACE_DELTA_PINNED_IDS`] ids, so the catch-up after the snapshot's
//! pages is answered however much changed while they were read (a phone on a slow or dropping
//! link reads them for minutes). Unpinned, a batch past [`WORKSPACE_DELTA_RING_IDS`] ids left
//! the ring at once and the catch-up was `since_stale`: the phone read the whole list again.

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Mutex, PoisonError};

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

/// `since` on `list-workspaces`: the changed entries keyed by id against a cursor.
pub const WORKSPACE_LIST_DELTA_CAPABILITY: &str = "workspace-list-delta-v1";

/// The changed or removed ids the ring holds at most. Past it, the oldest seqs leave the ring,
/// and a cursor from before them gets the whole tree. The newest seq never leaves, whatever
/// its size (one read's ids are at most the tree's workspaces).
pub(crate) const WORKSPACE_DELTA_RING_IDS: usize = 256;

/// The ids the ring holds at most while a held list snapshot pins a cursor: 512 KiB of ids
/// (8 bytes each), whatever the number of snapshots held (they share the one ring). On a Mac of
/// 3,500 workspaces that is every row changing 18 times while a snapshot is held. Past it the
/// oldest seqs leave as they do unpinned, and a pinned cursor from before them is `since_stale`.
pub(crate) const WORKSPACE_DELTA_PINNED_IDS: usize = 65_536;

/// The cursors that held list snapshots gave, by seq: how many snapshots pin each.
type Pins = Arc<Mutex<BTreeMap<u64, usize>>>;

/// Keeps the ring answering one cursor (a held list snapshot's) until it is dropped.
pub(crate) struct DeltaPin {
    pins: Pins,
    seq: u64,
}

impl Drop for DeltaPin {
    fn drop(&mut self) {
        let mut pins = self.pins.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(count) = pins.get_mut(&self.seq) {
            *count = count.saturating_sub(1);
            if *count == 0 {
                pins.remove(&self.seq);
            }
        }
    }
}

/// A client's cursor (`since`): the `epoch` and `seq` of the last reply it applied.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct DeltaCursor {
    pub(crate) epoch: String,
    pub(crate) seq: u64,
}

/// What changed past a cursor: the ids to send (as changed entries or as removed ids), and
/// whether the sidebar order or the groups changed.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Delta {
    pub(crate) ids: BTreeSet<u64>,
    /// Those of `ids` whose slim row (`list-workspaces-slim-v1`) also changed, came or went: what
    /// a connection that reads slim rows is sent. A row that changed only in fields the slim row
    /// leaves out (a terminal's size or state) is not among them.
    pub(crate) slim: BTreeSet<u64>,
    /// The same for the second slim row (`list-workspaces-slim-v2`): fewer still, a terminal
    /// that started is not among them.
    pub(crate) slim2: BTreeSet<u64>,
    pub(crate) order: bool,
    pub(crate) groups: bool,
}

/// The digests of the last tree read and the ring of what changed, by seq.
pub(crate) struct WorkspaceDeltaRing {
    epoch: String,
    seq: u64,
    /// A cursor at or past this seq is answered from the ring: every seq after it is held.
    floor: u64,
    ring: VecDeque<(u64, Vec<u64>)>,
    /// By seq, the ids of that seq whose slim row changed too (absent: none did).
    slim_ring: BTreeMap<u64, Vec<u64>>,
    /// The digest of each entry's slim row at the last read.
    slim_entries: HashMap<u64, u64>,
    /// [`Self::slim_ring`] and [`Self::slim_entries`] of the second slim row.
    slim2_ring: BTreeMap<u64, Vec<u64>>,
    slim2_entries: HashMap<u64, u64>,
    held: usize,
    capacity: usize,
    pinned_capacity: usize,
    baseline: bool,
    entries: HashMap<u64, u64>,
    order: Vec<u64>,
    groups: u64,
    order_seq: u64,
    groups_seq: u64,
}

impl WorkspaceDeltaRing {
    pub(crate) fn new(epoch: String, capacity: usize) -> Self {
        Self {
            epoch,
            seq: 0,
            floor: 0,
            ring: VecDeque::new(),
            slim_ring: BTreeMap::new(),
            slim_entries: HashMap::new(),
            slim2_ring: BTreeMap::new(),
            slim2_entries: HashMap::new(),
            held: 0,
            capacity: capacity.max(1),
            pinned_capacity: WORKSPACE_DELTA_PINNED_IDS.max(capacity),
            baseline: false,
            entries: HashMap::new(),
            order: Vec::new(),
            groups: 0,
            order_seq: 0,
            groups_seq: 0,
        }
    }

    /// The ids held at most while a cursor is pinned (a test's small ring).
    #[cfg(test)]
    pub(crate) fn with_pinned_capacity(mut self, ids: usize) -> Self {
        self.pinned_capacity = ids.max(self.capacity);
        self
    }

    /// The ids the ring holds now.
    #[cfg(test)]
    pub(crate) fn held(&self) -> usize {
        self.held
    }

    pub(crate) fn epoch(&self) -> &str {
        &self.epoch
    }

    pub(crate) fn seq(&self) -> u64 {
        self.seq
    }

    /// Records a read of the tree: `entries` are each workspace's id and the digest of its
    /// entry, in the tree's order. Moves `seq` when anything differs from the last read.
    #[cfg(test)]
    pub(crate) fn record(&mut self, entries: &[(u64, u64)], groups: u64) -> u64 {
        self.record_pinned(entries, groups, None)
    }

    /// [`Self::record`] while the cursor at seq `pinned` (the oldest a held list snapshot gave)
    /// must stay answerable: the seqs past it stay in the ring beyond its capacity, up to the
    /// pinned capacity.
    #[cfg(test)]
    pub(crate) fn record_pinned(
        &mut self,
        entries: &[(u64, u64)],
        groups: u64,
        pinned: Option<u64>,
    ) -> u64 {
        self.record_shaped(entries, None, groups, pinned)
    }

    /// [`Self::record_pinned`] with each entry's slim digests (`slim`, by id: the slim row's and
    /// the second slim row's; `None`: each is taken to change whenever the entry does).
    pub(crate) fn record_shaped(
        &mut self,
        entries: &[(u64, u64)],
        slim: Option<SlimDigests>,
        groups: u64,
        pinned: Option<u64>,
    ) -> u64 {
        let mut digests = HashMap::with_capacity(entries.len());
        for &(id, digest) in entries {
            digests.insert(id, digest);
        }
        let (slim, slim2) = slim.unwrap_or_else(|| (digests.clone(), digests.clone()));
        if !self.baseline {
            self.baseline = true;
            self.seq = 1;
            self.floor = 1;
            self.slim_entries = slim;
            self.slim2_entries = slim2;
            self.entries = digests;
            self.order = entries.iter().map(|(id, _)| *id).collect();
            self.groups = groups;
            return self.seq;
        }
        let mut ids = entries
            .iter()
            .filter(|(id, digest)| self.entries.get(id) != Some(digest))
            .map(|(id, _)| *id)
            .collect::<Vec<_>>();
        ids.extend(self.entries.keys().filter(|id| !digests.contains_key(id)).copied());
        let order_changed = self.order.len() != entries.len()
            || self.order.iter().zip(entries.iter()).any(|(old, (new, _))| old != new);
        let groups_changed = groups != self.groups;
        if ids.is_empty() && !order_changed && !groups_changed {
            return self.seq;
        }
        let order = if order_changed {
            entries.iter().map(|(id, _)| *id).collect::<Vec<_>>()
        } else {
            std::mem::take(&mut self.order)
        };
        self.seq += 1;
        if order_changed {
            self.order_seq = self.seq;
        }
        if groups_changed {
            self.groups_seq = self.seq;
        }
        // An id that came or went has no digest on one side: it is a slim change too.
        let slim_ids = ids
            .iter()
            .filter(|id| self.slim_entries.get(id) != slim.get(id))
            .copied()
            .collect::<Vec<_>>();
        if !slim_ids.is_empty() {
            self.slim_ring.insert(self.seq, slim_ids);
        }
        self.slim_entries = slim;
        let slim2_ids = ids
            .iter()
            .filter(|id| self.slim2_entries.get(id) != slim2.get(id))
            .copied()
            .collect::<Vec<_>>();
        if !slim2_ids.is_empty() {
            self.slim2_ring.insert(self.seq, slim2_ids);
        }
        self.slim2_entries = slim2;
        self.held += ids.len();
        self.ring.push_back((self.seq, ids));
        // The newest batch always stays: a reader whose cursor is the read before it (a phone
        // that asks `since` for each list) is answered however many rows that one read found
        // changed. Dropped with the rest, a batch past the capacity left the ring in the read
        // that made it, and that reader was told `since_stale` and read the whole list again.
        while self.held > self.capacity && self.ring.len() > 1 {
            let needed =
                self.ring.front().is_some_and(|(seq, _)| pinned.is_some_and(|at| *seq > at));
            if needed && self.held <= self.pinned_capacity {
                break;
            }
            let Some((seq, ids)) = self.ring.pop_front() else { break };
            self.slim_ring.remove(&seq);
            self.slim2_ring.remove(&seq);
            self.held -= ids.len();
            self.floor = seq;
        }
        self.entries = digests;
        self.order = order;
        self.groups = groups;
        self.seq
    }

    /// What changed past `cursor`, or `None` when the ring cannot say (another daemon run, a
    /// seq older than the ring, or one it never gave out).
    pub(crate) fn since(&self, cursor: &DeltaCursor) -> Option<Delta> {
        if !self.baseline
            || cursor.epoch != self.epoch
            || cursor.seq < self.floor
            || cursor.seq > self.seq
        {
            return None;
        }
        if cursor.seq == self.seq {
            return Some(Delta::default());
        }
        let start = self.ring.partition_point(|(seq, _)| *seq <= cursor.seq);
        let ids = self.ring.range(start..).flat_map(|(_, ids)| ids.iter().copied()).collect();
        let past = |ring: &BTreeMap<u64, Vec<u64>>| {
            ring.range((std::ops::Bound::Excluded(cursor.seq), std::ops::Bound::Unbounded))
                .flat_map(|(_, ids)| ids.iter().copied())
                .collect()
        };
        Some(Delta {
            ids,
            slim: past(&self.slim_ring),
            slim2: past(&self.slim2_ring),
            order: self.order_seq > cursor.seq,
            groups: self.groups_seq > cursor.seq,
        })
    }
}

/// The ring and the last tree it read, for `list-workspaces {since}`. One request reads, diffs
/// and answers at a time, so the digests always follow the trees in the order they were read.
pub(crate) struct WorkspaceDelta {
    state: Mutex<WorkspaceDeltaState>,
    /// Locked after `state`, or alone.
    pins: Pins,
}

struct WorkspaceDeltaState {
    ring: WorkspaceDeltaRing,
    /// The tree revision read before the last tree, and that tree.
    read: Option<(String, Arc<Value>)>,
}

impl Default for WorkspaceDelta {
    fn default() -> Self {
        Self::new(WORKSPACE_DELTA_RING_IDS)
    }
}

impl WorkspaceDelta {
    pub(crate) fn new(capacity: usize) -> Self {
        Self {
            state: Mutex::new(WorkspaceDeltaState {
                ring: WorkspaceDeltaRing::new(random_epoch(), capacity),
                read: None,
            }),
            pins: Pins::default(),
        }
    }

    /// The oldest cursor a held list snapshot pins.
    fn oldest_pin(&self) -> Option<u64> {
        self.pins.lock().unwrap_or_else(PoisonError::into_inner).keys().next().copied()
    }
}

/// Appends lowercase hexadecimal digits for `bytes` into `out` via a 16-byte LUT.
#[inline]
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for &byte in bytes {
        out.push(char::from(HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0')));
    }
}

/// Encodes `bytes` as lowercase hexadecimal in one preallocated `String`.
#[inline]
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}

/// Hashes a JSON string scalar with the same tag as [`hash_json_value`].
#[inline]
pub(crate) fn hash_json_str(text: &str, hasher: &mut impl Hasher) {
    3u8.hash(hasher);
    text.hash(hasher);
}

/// Recursively hashes a `serde_json::Value` in place with zero allocations,
/// distinguishing every JSON type and numeric representation.
pub(crate) fn hash_json_value(value: &Value, hasher: &mut impl Hasher) {
    match value {
        Value::Null => 0u8.hash(hasher),
        Value::Bool(b) => {
            1u8.hash(hasher);
            b.hash(hasher);
        }
        Value::Number(n) => {
            2u8.hash(hasher);
            if let Some(u) = n.as_u64() {
                0u8.hash(hasher);
                u.hash(hasher);
            } else if let Some(i) = n.as_i64() {
                1u8.hash(hasher);
                i.hash(hasher);
            } else if let Some(f) = n.as_f64() {
                2u8.hash(hasher);
                f.to_bits().hash(hasher);
            }
        }
        Value::String(s) => hash_json_str(s, hasher),
        Value::Array(items) => {
            4u8.hash(hasher);
            items.len().hash(hasher);
            for item in items {
                hash_json_value(item, hasher);
            }
        }
        Value::Object(map) => {
            5u8.hash(hasher);
            map.len().hash(hasher);
            for (k, v) in map {
                k.hash(hasher);
                hash_json_value(v, hasher);
            }
        }
    }
}

/// Order-independent recursive hash of a `serde_json::Value` with zero
/// allocations when object maps are already in key order (`BTreeMap`).
pub(crate) fn hash_json_value_order_independent(value: &Value, hasher: &mut impl Hasher) {
    match value {
        Value::Object(map) => {
            5u8.hash(hasher);
            map.len().hash(hasher);
            let mut prev: Option<&str> = None;
            let mut sorted = true;
            for key in map.keys() {
                if prev.is_some_and(|p| p > key.as_str()) {
                    sorted = false;
                    break;
                }
                prev = Some(key.as_str());
            }
            if sorted {
                for (k, v) in map {
                    k.hash(hasher);
                    hash_json_value_order_independent(v, hasher);
                }
            } else {
                let mut fields: Vec<(&str, &Value)> =
                    map.iter().map(|(k, v)| (k.as_str(), v)).collect();
                fields.sort_unstable_by(|a, b| a.0.cmp(b.0));
                for (k, v) in fields {
                    k.hash(hasher);
                    hash_json_value_order_independent(v, hasher);
                }
            }
        }
        Value::Array(items) => {
            4u8.hash(hasher);
            items.len().hash(hasher);
            for item in items {
                hash_json_value_order_independent(item, hasher);
            }
        }
        scalar => hash_json_value(scalar, hasher),
    }
}

/// 16 random hex digits (a daemon run's epoch; a list snapshot's id).
pub(crate) fn random_epoch() -> String {
    let mut bytes = [0u8; 8];
    if getrandom::fill(&mut bytes).is_err() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_nanos() as u64);
        bytes = (nanos ^ u64::from(std::process::id())).to_le_bytes();
    }
    hex_lower(&bytes)
}

fn digest(value: &Value) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    hash_json_value(value, &mut hasher);
    hasher.finish()
}

fn entry_id(entry: &Value) -> Option<u64> {
    entry.get("id").and_then(Value::as_u64)
}

/// The id and digest of each workspace entry of `tree`, in its order, and the groups' digest.
fn digests_of(tree: &Value) -> (Vec<(u64, u64)>, SlimDigests, u64) {
    use crate::tree_wire::tree_json::{slim_digest, slim2_digest};
    let rows =
        tree.get("workspaces").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    let mut entries = Vec::with_capacity(rows.len());
    let mut slim = HashMap::with_capacity(rows.len());
    let mut slim2 = HashMap::with_capacity(rows.len());
    for entry in rows {
        let Some(id) = entry_id(entry) else { continue };
        entries.push((id, digest(entry)));
        slim.insert(id, slim_digest(entry));
        slim2.insert(id, slim2_digest(entry));
    }
    (entries, (slim, slim2), digest(tree.get("groups").unwrap_or(&Value::Null)))
}

/// Each entry's digest as its slim row (`list-workspaces-slim-v1`) and as its second slim row
/// (`list-workspaces-slim-v2`), by id.
pub(crate) type SlimDigests = (HashMap<u64, u64>, HashMap<u64, u64>);

impl WorkspaceDelta {
    /// The `since` reply: under this delta's lock, the tree at `revision()` (read through
    /// `read_tree` only when the revision moved since the last read), diffed against the ring
    /// and answered for `since`. `server` passes its tree read, so this state holds no server
    /// type and `Mux` holds it without depending on `server`.
    ///
    /// With `stale_without_tree` (a `since` that came with `limit`: the catch-up
    /// after a snapshot's pages, `list-workspaces-snapshot-v1`), a cursor the ring cannot answer
    /// gets `{"since_stale": true}` instead of the whole tree, so no reply to a phone that reads
    /// its list as pages is ever the whole tree. A cursor that cannot be answered before the read
    /// (another daemon run, a seq the ring never gave out) is refused with no read of the tree.
    ///
    /// With a slim `rows` (the asking connection's row shape: `list-workspaces-slim-v1` or
    /// `list-workspaces-slim-v2`) only the rows that changed in that shape are answered. After a daemon restart every restored
    /// terminal's state and size settle in turn: each moved its whole row's digest, and a phone
    /// that had just read 1,002 rows was sent 180 to 258 KB of them again, each the same slim row
    /// it held (2026-12-13).
    pub(crate) fn reply_or_stale(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
        since: &DeltaCursor,
        stale_without_tree: bool,
        rows: crate::tree_wire::tree_json::RowShape,
    ) -> anyhow::Result<Value> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if stale_without_tree
            && (!state.ring.baseline
                || since.epoch != state.ring.epoch
                || since.seq > state.ring.seq
                || since.seq < state.ring.floor)
        {
            return Ok(stale_reply(state.ring.epoch(), state.ring.seq()));
        }
        let revision = revision();
        let tree = match &state.read {
            // Nothing the tree shows changed since the last read: answer from it, with no read.
            Some((read_at, tree)) if *read_at == revision => tree.clone(),
            _ => {
                let tree = Arc::new(read_tree()?);
                let (entries, slim, groups) = digests_of(&tree);
                let pinned = self.oldest_pin();
                state.ring.record_shaped(&entries, Some(slim), groups, pinned);
                state.read = Some((revision, tree.clone()));
                tree
            }
        };
        let (epoch, seq) = (state.ring.epoch().to_string(), state.ring.seq());
        let mut delta = state.ring.since(since);
        drop(state);
        // A connection that reads slim rows holds each row as its slim fields: a row whose other
        // fields alone changed is the row it holds, and is not sent again.
        if let Some(delta) = delta.as_mut() {
            match rows {
                crate::tree_wire::tree_json::RowShape::Slim => {
                    delta.ids = std::mem::take(&mut delta.slim);
                }
                crate::tree_wire::tree_json::RowShape::Slim2
                | crate::tree_wire::tree_json::RowShape::Slim2Stamped => {
                    delta.ids = std::mem::take(&mut delta.slim2);
                }
                _ => {}
            }
        }
        let Some(delta) = delta else {
            if stale_without_tree {
                return Ok(stale_reply(&epoch, seq));
            }
            let mut whole = Value::clone(&tree);
            whole.set("epoch", json!(epoch));
            whole.set("seq", json!(seq));
            return Ok(whole);
        };
        Ok(delta_reply(&tree, &delta, epoch, seq))
    }

    /// The ring's cursor as of the tree now, pinned, for a list snapshot's first page
    /// (`list-workspaces-snapshot-v1`): the `since` catch-up after the snapshot's pages starts
    /// from it. The tree is read when the revision moved since the ring's last read, so the
    /// cursor is the tree as the snapshot copies it (the caller copies right after; a change in
    /// between is in both, and the catch-up sends that row again). Left at the ring's last read,
    /// the catch-up carried every row that changed since then, the snapshot's own rows included:
    /// on a Mac nobody had listed for a while, more than the ring holds, so `since_stale`.
    ///
    /// The ring keeps answering the cursor until the [`DeltaPin`] is dropped (the snapshot's
    /// release), within [`WORKSPACE_DELTA_PINNED_IDS`].
    pub(crate) fn pinned_cursor(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
    ) -> anyhow::Result<(DeltaCursor, DeltaPin)> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let revision = revision();
        if state.read.as_ref().is_none_or(|(read_at, _)| *read_at != revision) {
            let tree = Arc::new(read_tree()?);
            let (entries, slim, groups) = digests_of(&tree);
            let pinned = self.oldest_pin();
            state.ring.record_shaped(&entries, Some(slim), groups, pinned);
            state.read = Some((revision, tree));
        }
        let seq = state.ring.seq();
        // Under the ring's lock: no read drops this seq's successors before the pin holds them.
        *self.pins.lock().unwrap_or_else(PoisonError::into_inner).entry(seq).or_insert(0) += 1;
        Ok((
            DeltaCursor { epoch: state.ring.epoch().to_string(), seq },
            DeltaPin { pins: Arc::clone(&self.pins), seq },
        ))
    }

    /// The tree at `revision()` and the ring's cursor as of it, for a reply cut from that tree
    /// whose reader asks `since` from the cursor afterwards (`list-workspaces {have}`,
    /// server/list_workspaces_have.rs). The tree is read, and recorded in the ring, only when
    /// the revision moved since the last read.
    pub(crate) fn tree_at_cursor(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
    ) -> anyhow::Result<(Arc<Value>, String, u64)> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let revision = revision();
        let tree = match &state.read {
            Some((read_at, tree)) if *read_at == revision => tree.clone(),
            _ => {
                let tree = Arc::new(read_tree()?);
                let (entries, slim, groups) = digests_of(&tree);
                let pinned = self.oldest_pin();
                state.ring.record_shaped(&entries, Some(slim), groups, pinned);
                state.read = Some((revision, tree.clone()));
                tree
            }
        };
        Ok((tree, state.ring.epoch().to_string(), state.ring.seq()))
    }

    /// How many ids the ring holds, and how many cursors are pinned.
    #[cfg(test)]
    pub(crate) fn held_and_pins(&self) -> (usize, usize) {
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let pins = self.pins.lock().unwrap_or_else(PoisonError::into_inner);
        (state.ring.held(), pins.values().sum())
    }
}

/// `{"since_stale": true}`: the ring cannot answer the cursor; the client keeps what it holds
/// and reads the list again later (`known`).
pub(crate) fn stale_reply(epoch: &str, seq: u64) -> Value {
    json!({"since_stale": true, "workspaces": [], "epoch": epoch, "seq": seq})
}

/// The reply for `delta` against `tree`: the identity and revisions of the whole tree, its
/// changed entries as it renders them, the ids it no longer holds, and the order and the groups
/// when they changed.
fn delta_reply(tree: &Value, delta: &Delta, epoch: String, seq: u64) -> Value {
    let mut reply = Map::new();
    if let Some(fields) = tree.as_object() {
        for (key, value) in fields {
            if !matches!(key.as_str(), "workspaces" | "groups") {
                reply.insert(key.clone(), value.clone());
            }
        }
    }
    let entries =
        tree.get("workspaces").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    let (changed, removed) = if delta.ids.is_empty() {
        (Vec::new(), Vec::new())
    } else {
        let mut remaining = delta.ids.clone();
        let mut changed = Vec::with_capacity(delta.ids.len());
        for entry in entries {
            if let Some(id) = entry_id(entry)
                && delta.ids.contains(&id)
            {
                remaining.remove(&id);
                changed.push(entry.clone());
            }
        }
        let removed = remaining.into_iter().collect::<Vec<_>>();
        (changed, removed)
    };
    if delta.groups {
        reply.insert("groups".into(), tree.get("groups").cloned().unwrap_or(json!([])));
    }
    if delta.order {
        reply.insert("order".into(), json!(present_in_order(entries)));
    }
    reply.insert("delta".into(), json!(true));
    reply.insert("epoch".into(), json!(epoch));
    reply.insert("seq".into(), json!(seq));
    reply.insert("changed".into(), Value::Array(changed));
    reply.insert("removed".into(), json!(removed));
    // Empty, so a typed SDK still decodes the reply as the `Tree` it declares.
    reply.insert("workspaces".into(), json!([]));
    Value::Object(reply)
}

fn present_in_order(entries: &[Value]) -> Vec<u64> {
    entries.iter().filter_map(entry_id).collect()
}

#[cfg(test)]
mod hash_perf_tests {
    use super::*;

    fn hash_of(v: &Value) -> u64 {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        hash_json_value(v, &mut h);
        h.finish()
    }

    #[test]
    fn hash_json_value_distinguishes_types_and_numbers() {
        assert_ne!(hash_of(&json!(null)), hash_of(&json!(false)));
        assert_ne!(hash_of(&json!(false)), hash_of(&json!(0)));
        assert_ne!(hash_of(&json!(0)), hash_of(&json!("0")));
        assert_ne!(hash_of(&json!(1)), hash_of(&json!(1.0)));
        assert_ne!(hash_of(&json!(-1)), hash_of(&json!(1)));
        assert_ne!(hash_of(&json!(0.0)), hash_of(&json!(-0.0)));
        assert_ne!(hash_of(&json!([])), hash_of(&json!({})));
        assert_eq!(hash_of(&json!({"a": [1, "x", true]})), hash_of(&json!({"a": [1, "x", true]})));
        assert_ne!(hash_of(&json!({"a": [1, "x", true]})), hash_of(&json!({"a": [1, "y", true]})));
        assert_eq!(hex_lower(&[0x00, 0x0f, 0xa5, 0xff]), "000fa5ff");
    }

    #[test]
    fn since_fast_path_and_partition_point_match_linear_scan() {
        let mut ring = WorkspaceDeltaRing::new("ep".into(), 16);
        let s1 = ring.record(&[(1, 10), (2, 20)], 1);
        let s2 = ring.record(&[(1, 11), (2, 20)], 1);
        let s3 = ring.record(&[(1, 11), (2, 21)], 1);
        assert_eq!(
            ring.since(&DeltaCursor { epoch: "ep".into(), seq: s3 }),
            Some(Delta::default())
        );
        let d1 = ring.since(&DeltaCursor { epoch: "ep".into(), seq: s1 }).unwrap();
        assert_eq!(d1.ids, BTreeSet::from([1, 2]));
        let d2 = ring.since(&DeltaCursor { epoch: "ep".into(), seq: s2 }).unwrap();
        assert_eq!(d2.ids, BTreeSet::from([2]));
    }
}
