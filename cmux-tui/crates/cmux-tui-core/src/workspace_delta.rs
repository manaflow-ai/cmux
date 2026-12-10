//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): only the workspace
//! entries that changed since the client's cursor, keyed by their `id`, instead of the whole
//! tree on one change.
//!
//! The daemon keeps one digest per workspace entry of the last tree a `since` request read, and
//! for each entry the sequence number of the read that last found it changed; the sequence
//! number moves once for each read that found a change. A client that holds the cursor
//! `{epoch, seq}` of an earlier reply gets the entries of every id that changed past its `seq`,
//! as the current tree renders them, and the ids of those no longer there. The digests come from
//! the rendered tree itself, so no event has to say which workspace it touched: whatever the tree
//! shows (a title, an unread marker, a branch) moves exactly the entry that shows it.
//!
//! How far back a cursor is answered. Before 2026-12-10 the changed ids were kept as a ring of
//! 256, one list of ids per seq: a batch of 500 closes was longer than the ring, and every `since`
//! read that found a change took room in it, so a phone that came back after either was
//! answered "stale" and read its whole list again (1,488 workspaces took about 90 s over a slow
//! relay). Now each workspace that is there holds only the seq it last
//! changed at (16 bytes a workspace, however often it changed), so a change is answered for as
//! long as the daemon runs. Only the ids that went away are a list, the last
//! [`WORKSPACE_DELTA_RING_IDS`] of them (16 bytes each, 256 KiB at most): a cursor from before
//! the oldest one held is the only one of this run that gets no delta.
//!
//! `epoch` is random per daemon run. A cursor from another run, or one older than the removed
//! ids held, gets the whole tree with a fresh cursor, as `list-workspaces` answers today.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Mutex, PoisonError};

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

/// `since` on `list-workspaces`: the changed entries keyed by id against a cursor.
pub const WORKSPACE_LIST_DELTA_CAPABILITY: &str = "workspace-list-delta-v1";

/// The removed ids held at most. Past it, the oldest leave, and a cursor from before them gets
/// the whole tree. Changed ids are not counted: each workspace holds its own last seq.
pub(crate) const WORKSPACE_DELTA_RING_IDS: usize = 16_384;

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
    pub(crate) order: bool,
    pub(crate) groups: bool,
    /// The sidebar order (the order pages have) is not the one noted at the cursor
    /// ([`WorkspaceDeltaRing::note_sidebar`]).
    pub(crate) sidebar: bool,
}

/// The digests of the last tree read and what changed, by seq.
pub(crate) struct WorkspaceDeltaRing {
    epoch: String,
    seq: u64,
    /// A cursor at or past this seq is answered: every removal after it is held.
    floor: u64,
    /// Each workspace of the last tree read: the seq of the read that last found it changed.
    changed_at: HashMap<u64, u64>,
    /// The ids that went away and the seq of the read that found them gone, oldest first.
    removed: VecDeque<(u64, u64)>,
    capacity: usize,
    baseline: bool,
    entries: HashMap<u64, u64>,
    order: Vec<u64>,
    groups: u64,
    order_seq: u64,
    groups_seq: u64,
    /// The digest of the sidebar order last noted, and the seq it was first noted at.
    sidebar: Option<u64>,
    sidebar_seq: u64,
}

impl WorkspaceDeltaRing {
    pub(crate) fn new(epoch: String, capacity: usize) -> Self {
        Self {
            epoch,
            seq: 0,
            floor: 0,
            changed_at: HashMap::new(),
            removed: VecDeque::new(),
            capacity: capacity.max(1),
            baseline: false,
            entries: HashMap::new(),
            order: Vec::new(),
            groups: 0,
            order_seq: 0,
            groups_seq: 0,
            sidebar: None,
            sidebar_seq: 0,
        }
    }

    pub(crate) fn epoch(&self) -> &str {
        &self.epoch
    }

    pub(crate) fn seq(&self) -> u64 {
        self.seq
    }

    /// The bytes the change record holds now (the seq of each workspace and the removed ids),
    /// not counting the digests the ring held before.
    #[cfg(test)]
    pub(crate) fn record_bytes(&self) -> usize {
        (self.changed_at.capacity() + self.removed.capacity()) * size_of::<(u64, u64)>()
    }

    /// Records a read of the tree: `entries` are each workspace's id and the digest of its
    /// entry, in the tree's order. Moves `seq` when anything differs from the last read.
    pub(crate) fn record(&mut self, entries: &[(u64, u64)], groups: u64) -> u64 {
        let order = entries.iter().map(|(id, _)| *id).collect::<Vec<_>>();
        let digests = entries.iter().copied().collect::<HashMap<_, _>>();
        if !self.baseline {
            self.baseline = true;
            self.seq = 1;
            self.floor = 1;
            self.changed_at = digests.keys().map(|id| (*id, 1)).collect();
            self.entries = digests;
            self.order = order;
            self.groups = groups;
            return self.seq;
        }
        let changed = entries
            .iter()
            .filter(|(id, digest)| self.entries.get(id) != Some(digest))
            .map(|(id, _)| *id)
            .collect::<Vec<_>>();
        let gone =
            self.entries.keys().filter(|id| !digests.contains_key(id)).copied().collect::<Vec<_>>();
        let order_changed = order != self.order;
        let groups_changed = groups != self.groups;
        if changed.is_empty() && gone.is_empty() && !order_changed && !groups_changed {
            return self.seq;
        }
        self.seq += 1;
        if order_changed {
            self.order_seq = self.seq;
        }
        if groups_changed {
            self.groups_seq = self.seq;
        }
        for id in changed {
            self.changed_at.insert(id, self.seq);
        }
        for id in gone {
            self.changed_at.remove(&id);
            self.removed.push_back((self.seq, id));
        }
        while self.removed.len() > self.capacity {
            let Some((seq, _)) = self.removed.pop_front() else { break };
            // A cursor before this seq no longer learns of that removal.
            self.floor = self.floor.max(seq);
        }
        self.entries = digests;
        self.order = order;
        self.groups = groups;
        self.seq
    }

    /// Notes the sidebar order as it is now (`digest` of its ids): `seq` moves when it is not the
    /// one noted before, so a cursor given out after this holds this order, and one from before
    /// is told the order again ([`Delta::sidebar`]). The sidebar order is the Mac's document
    /// order (server/sidebar_doc_order.rs), which a move can change with no entry, group or
    /// session-order change for [`Self::record`] to find.
    pub(crate) fn note_sidebar(&mut self, digest: u64) {
        if !self.baseline || self.sidebar == Some(digest) {
            return;
        }
        if self.sidebar.is_some() {
            self.seq += 1;
        }
        self.sidebar = Some(digest);
        self.sidebar_seq = self.seq;
    }

    /// What changed past `cursor`, or `None` when the ring cannot say (another daemon run, a
    /// seq older than the removals held, or one it never gave out).
    pub(crate) fn since(&self, cursor: &DeltaCursor) -> Option<Delta> {
        if !self.baseline
            || cursor.epoch != self.epoch
            || cursor.seq < self.floor
            || cursor.seq > self.seq
        {
            return None;
        }
        let ids = self
            .changed_at
            .iter()
            .filter(|(_, seq)| **seq > cursor.seq)
            .map(|(id, _)| *id)
            .chain(self.removed.iter().filter(|(seq, _)| *seq > cursor.seq).map(|(_, id)| *id))
            .collect();
        Some(Delta {
            ids,
            order: self.order_seq > cursor.seq,
            groups: self.groups_seq > cursor.seq,
            sidebar: self.sidebar_seq > cursor.seq,
        })
    }
}

/// The ring and the last tree it read, for `list-workspaces {since}`. One request reads, diffs
/// and answers at a time, so the digests always follow the trees in the order they were read.
pub(crate) struct WorkspaceDelta {
    state: Mutex<WorkspaceDeltaState>,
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
        }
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
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn digest(value: &Value) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    value.to_string().hash(&mut hasher);
    hasher.finish()
}

fn entry_id(entry: &Value) -> Option<u64> {
    entry.get("id").and_then(Value::as_u64)
}

/// The id and digest of each workspace entry of `tree`, in its order, and the groups' digest.
fn digests_of(tree: &Value) -> (Vec<(u64, u64)>, u64) {
    let entries = tree
        .get("workspaces")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|entry| Some((entry_id(entry)?, digest(entry))))
        .collect();
    (entries, digest(tree.get("groups").unwrap_or(&Value::Null)))
}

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
    /// `sidebar` is the digest of the sidebar order as the caller read it just before
    /// ([`WorkspaceDeltaRing::note_sidebar`]); true comes back with the reply when that order
    /// is not the one noted at `since`, so the caller sends it.
    pub(crate) fn reply_or_stale(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
        since: &DeltaCursor,
        stale_without_tree: bool,
        sidebar: Option<u64>,
    ) -> anyhow::Result<(Value, bool)> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if stale_without_tree
            && (!state.ring.baseline
                || since.epoch != state.ring.epoch
                || since.seq > state.ring.seq
                || since.seq < state.ring.floor)
        {
            return Ok((stale_reply(state.ring.epoch(), state.ring.seq()), false));
        }
        let revision = revision();
        let tree = match &state.read {
            // Nothing the tree shows changed since the last read: answer from it, with no read.
            Some((read_at, tree)) if *read_at == revision => tree.clone(),
            _ => {
                let tree = Arc::new(read_tree()?);
                let (entries, groups) = digests_of(&tree);
                state.ring.record(&entries, groups);
                state.read = Some((revision, tree.clone()));
                tree
            }
        };
        if let Some(digest) = sidebar {
            state.ring.note_sidebar(digest);
        }
        let (epoch, seq) = (state.ring.epoch().to_string(), state.ring.seq());
        let delta = state.ring.since(since);
        drop(state);
        let Some(delta) = delta else {
            if stale_without_tree {
                return Ok((stale_reply(&epoch, seq), false));
            }
            let mut whole = Value::clone(&tree);
            whole.set("epoch", json!(epoch));
            whole.set("seq", json!(seq));
            return Ok((whole, false));
        };
        Ok((delta_reply(&tree, &delta, epoch, seq, stale_without_tree), delta.sidebar))
    }

    /// Notes the sidebar order a snapshot's pages have (`digest` of its ids), after the cursor
    /// the snapshot gives was read: when it is not the order noted before, the catch-up from
    /// that cursor says the order.
    pub(crate) fn note_sidebar(&self, digest: u64) {
        self.state.lock().unwrap_or_else(PoisonError::into_inner).ring.note_sidebar(digest);
    }

    /// The bytes the change record holds now (tests: the memory of a long run).
    #[cfg(test)]
    pub(crate) fn record_bytes(&self) -> usize {
        self.state.lock().unwrap_or_else(PoisonError::into_inner).ring.record_bytes()
    }

    /// The ring's cursor as of its last read of the tree, for a reply that hands one out without
    /// answering a `since` (a snapshot's first page, `list-workspaces-snapshot-v1`). The tree is
    /// read only when the ring never read one. A cursor from a read older than the caller's
    /// snapshot is a superset: a later `since` with it gets every entry that changed after that
    /// read, the snapshot's own changes included.
    pub(crate) fn cursor(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
    ) -> anyhow::Result<DeltaCursor> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.read.is_none() {
            let revision = revision();
            let tree = Arc::new(read_tree()?);
            let (entries, groups) = digests_of(&tree);
            state.ring.record(&entries, groups);
            state.read = Some((revision, tree));
        }
        Ok(DeltaCursor { epoch: state.ring.epoch().to_string(), seq: state.ring.seq() })
    }
}

impl WorkspaceDelta {
    /// The ring's cursor after a read of the tree as it is now (read only when its revision is
    /// not the last read's): a `since` with it gets only what changes after this call. For a
    /// reply whose rows are the tree's as it is now (`list-workspaces-digest-v1`), where an older
    /// cursor would send every row that changed since its read a second time.
    pub(crate) fn cursor_now(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
    ) -> anyhow::Result<DeltaCursor> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let revision = revision();
        if !matches!(&state.read, Some((read_at, _)) if *read_at == revision) {
            let tree = Arc::new(read_tree()?);
            let (entries, groups) = digests_of(&tree);
            state.ring.record(&entries, groups);
            state.read = Some((revision, tree));
        }
        Ok(DeltaCursor { epoch: state.ring.epoch().to_string(), seq: state.ring.seq() })
    }
}

/// `{"since_stale": true}`: the ring cannot answer the cursor; the client keeps what it holds
/// and reads the list again later (`known`).
fn stale_reply(epoch: &str, seq: u64) -> Value {
    json!({"since_stale": true, "workspaces": [], "epoch": epoch, "seq": seq})
}

/// The reply for `delta` against `tree`: the identity and revisions of the whole tree, its
/// changed entries as it renders them, the ids it no longer holds, and the order and the groups
/// when they changed. With `total` (a catch-up that came with `limit`), how many workspaces the
/// tree holds: a client that kept its list checks the rows it ends with against it.
fn delta_reply(tree: &Value, delta: &Delta, epoch: String, seq: u64, total: bool) -> Value {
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
    if total {
        reply.insert("total".into(), json!(entries.len()));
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
