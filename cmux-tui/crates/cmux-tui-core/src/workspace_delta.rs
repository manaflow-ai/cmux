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
        let order = entries.iter().map(|(id, _)| *id).collect::<Vec<_>>();
        let digests = entries.iter().copied().collect::<HashMap<_, _>>();
        let (slim, slim2) = slim.unwrap_or_else(|| (digests.clone(), digests.clone()));
        if !self.baseline {
            self.baseline = true;
            self.seq = 1;
            self.floor = 1;
            self.slim_entries = slim;
            self.slim2_entries = slim2;
            self.entries = digests;
            self.order = order;
            self.groups = groups;
            return self.seq;
        }
        let mut ids = entries
            .iter()
            .filter(|(id, digest)| self.entries.get(id) != Some(digest))
            .map(|(id, _)| *id)
            .collect::<Vec<_>>();
        ids.extend(self.entries.keys().filter(|id| !digests.contains_key(id)).copied());
        let order_changed = order != self.order;
        let groups_changed = groups != self.groups;
        if ids.is_empty() && !order_changed && !groups_changed {
            return self.seq;
        }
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
        let ids = self
            .ring
            .iter()
            .filter(|(seq, _)| *seq > cursor.seq)
            .flat_map(|(_, ids)| ids.iter().copied())
            .collect();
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

/// Appends lowercase hex for `bytes` into `out` using a stack LUT (no per-byte `format!`).
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    out.reserve(bytes.len().saturating_mul(2));
    for &byte in bytes {
        out.push(char::from(HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0')));
    }
}

/// Encodes `bytes` as lowercase hex in a single pre-sized allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}

/// Hashes `value`'s compact JSON serialization directly into `hasher` without
/// allocating an intermediate `String`, matching `value.to_string().hash(hasher)`
/// bit-for-bit.
pub(crate) fn hash_json_value<H: Hasher>(value: &Value, hasher: &mut H) {
    struct HasherWriter<'a, H: Hasher> {
        hasher: &'a mut H,
        buf: [u8; 256],
        len: usize,
    }
    impl<H: Hasher> HasherWriter<'_, H> {
        #[inline]
        fn flush_buf(&mut self) {
            if self.len > 0 {
                if let Some(filled) = self.buf.get(..self.len) {
                    self.hasher.write(filled);
                }
                self.len = 0;
            }
        }
    }
    impl<H: Hasher> std::io::Write for HasherWriter<'_, H> {
        #[inline]
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            if data.len() > self.buf.len().saturating_sub(self.len) {
                self.flush_buf();
                if data.len() >= self.buf.len() {
                    self.hasher.write(data);
                    return Ok(data.len());
                }
            }
            let end = self.len.saturating_add(data.len());
            if let Some(dst) = self.buf.get_mut(self.len..end) {
                dst.copy_from_slice(data);
                self.len = end;
            } else {
                self.hasher.write(data);
            }
            Ok(data.len())
        }
        #[inline]
        fn flush(&mut self) -> std::io::Result<()> {
            self.flush_buf();
            Ok(())
        }
    }
    let mut writer = HasherWriter { hasher, buf: [0u8; 256], len: 0 };
    let _ = serde_json::to_writer(&mut writer, value);
    writer.flush_buf();
    // Matches `str::hash` trailing 0xff terminator.
    writer.hasher.write_u8(0xff);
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
    let rows = || tree.get("workspaces").and_then(Value::as_array).into_iter().flatten();
    let entries = rows().filter_map(|entry| Some((entry_id(entry)?, digest(entry)))).collect();
    let by = |of: fn(&Value) -> u64| {
        rows().filter_map(|entry| Some((entry_id(entry)?, of(entry)))).collect::<HashMap<_, _>>()
    };
    (
        entries,
        (by(slim_digest), by(slim2_digest)),
        digest(tree.get("groups").unwrap_or(&Value::Null)),
    )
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
    let changed = entries
        .iter()
        .filter(|entry| entry_id(entry).is_some_and(|id| delta.ids.contains(&id)))
        .cloned()
        .collect::<Vec<_>>();
    let present = entries.iter().filter_map(entry_id).collect::<BTreeSet<_>>();
    let removed = delta.ids.iter().filter(|id| !present.contains(id)).copied().collect::<Vec<_>>();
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
mod wave166_ab_bench {
    use super::*;
    use serde_json::json;
    use sha2::{Digest as _, Sha256};
    use std::hint::black_box;
    use std::time::Instant;

    fn old_digest(value: &Value) -> u64 {
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        value.to_string().hash(&mut hasher);
        hasher.finish()
    }

    fn old_params_sha256(params: &Value) -> String {
        fn write_old(value: &Value, out: &mut String) {
            match value {
                Value::Object(map) => {
                    let mut keys = map.keys().collect::<Vec<_>>();
                    keys.sort();
                    out.push('{');
                    for (index, key) in keys.into_iter().enumerate() {
                        if index > 0 { out.push(','); }
                        out.push_str(&Value::String(key.clone()).to_string());
                        out.push(':');
                        if let Some(member) = map.get(key) { write_old(member, out); }
                    }
                    out.push('}');
                }
                Value::Array(items) => {
                    out.push('[');
                    for (index, item) in items.iter().enumerate() {
                        if index > 0 { out.push(','); }
                        write_old(item, out);
                    }
                    out.push(']');
                }
                scalar => out.push_str(&scalar.to_string()),
            }
        }
        let mut canonical = String::new();
        write_old(params, &mut canonical);
        Sha256::digest(canonical.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn old_hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn bench_ab<F1, F2>(name: &str, iters: usize, mut old_f: F1, mut new_f: F2)
    where
        F1: FnMut() -> u64,
        F2: FnMut() -> u64,
    {
        assert_eq!(old_f(), new_f(), "parity mismatch on {name}");
        let mut old_ns = Vec::with_capacity(7);
        let mut new_ns = Vec::with_capacity(7);
        for t in 0..7 {
            if t % 2 == 0 {
                let s = Instant::now();
                for _ in 0..iters { black_box(old_f()); }
                old_ns.push(s.elapsed().as_nanos() as f64 / iters as f64);
                let s = Instant::now();
                for _ in 0..iters { black_box(new_f()); }
                new_ns.push(s.elapsed().as_nanos() as f64 / iters as f64);
            } else {
                let s = Instant::now();
                for _ in 0..iters { black_box(new_f()); }
                new_ns.push(s.elapsed().as_nanos() as f64 / iters as f64);
                let s = Instant::now();
                for _ in 0..iters { black_box(old_f()); }
                old_ns.push(s.elapsed().as_nanos() as f64 / iters as f64);
            }
        }
        old_ns.sort_by(f64::total_cmp);
        new_ns.sort_by(f64::total_cmp);
        let b = old_ns[3];
        let a = new_ns[3];
        let x = b / a;
        let pct = (1.0 - a / b) * 100.0;
        eprintln!("BENCH | {name} | before={b:.2} ns | after={a:.2} ns | {x:.2}x ({pct:+.1}%)");
    }

    #[test]
    fn run_wave166_ab_benches() {
        let tabs: Vec<Value> = (0..8)
            .map(|i| json!({
                "id": format!("tab-{i}"),
                "title": format!("Terminal {i} — café \"quoted\" \\path"),
                "cwd": format!("/Users/alice/Projects/cmux/worktree-{i}"),
                "dead": false,
                "active": i == 0,
                "relaunch": {"argv": ["/bin/zsh", "-l"], "cwd": "/Users/alice"},
                "badge": {"count": i, "level": "info"}
            }))
            .collect();
        let workspace = json!({
            "id": 42,
            "public_id": "ws_0123456789abcdef",
            "title": "Main Workspace 🚀",
            "screens": [{"id": 1, "panes": [{"id": 10, "tabs": tabs}]}],
            "status": {"branch": "feat-cmux-next", "dirty": true, "ahead": 3}
        });

        assert_eq!(old_digest(&workspace), digest(&workspace), "exact u64 hash parity failed!");
        bench_ab("workspace_delta::digest (8-tab workspace)", 20_000, || {
            old_digest(black_box(&workspace))
        }, || {
            digest(black_box(&workspace))
        });

        let params = json!({
            "workspace": "ws_0123456789abcdef",
            "surface": "surf_99",
            "command": "git status --porcelain=v2",
            "env": {"TERM": "xterm-256color", "LANG": "en_US.UTF-8", "RUST_LOG": "info"},
            "flags": [true, false, null, 12345, "unicode: 日本語 \"esc\""]
        });
        assert_eq!(old_params_sha256(&params), crate::request_origin::params_sha256(&params));
        bench_ab("request_origin::params_sha256 (nested params)", 20_000, || {
            old_params_sha256(black_box(&params)).len() as u64
        }, || {
            crate::request_origin::params_sha256(black_box(&params)).len() as u64
        });

        let raw = [0xab_u8; 32];
        assert_eq!(old_hex(&raw), hex_lower(&raw));
        bench_ab("workspace_delta::hex_lower (32B digest)", 200_000, || {
            old_hex(black_box(&raw)).len() as u64
        }, || {
            hex_lower(black_box(&raw)).len() as u64
        });
    }
}
