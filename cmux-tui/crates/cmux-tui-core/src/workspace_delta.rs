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
//! The ring holds each id once, at the last seq it changed (2026-12-07): a Mac whose agents retitle
//! the same few workspaces twenty times a second filled a ring of 256 changes in seconds, and every
//! cursor older than that got the whole tree again. Its bound counts distinct ids.
//!
//! `workspace-list-sync-v1` (`since {.., whole: false}`, [`WorkspaceDelta::sync_reply`]) never
//! answers the whole tree: a cursor the ring cannot answer gets `too_old`, every reply carries the
//! sidebar order as ids, and rows come at most [`SYNC_ROWS_BYTES`] a reply, the rest named in
//! `stale` for the client to read by id (`ids`). A phone on a relay reads a 1,500-workspace list in
//! bounded replies, in the order it shows them, and never a tree it cannot place.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Mutex, PoisonError};

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

/// `since` on `list-workspaces`: the changed entries keyed by id against a cursor.
pub const WORKSPACE_LIST_DELTA_CAPABILITY: &str = "workspace-list-delta-v1";

/// `since {epoch, seq, whole: false, ids}` on `list-workspaces`: bounded replies with the sidebar
/// order, `too_old` instead of the whole tree, and rows read by id.
pub const WORKSPACE_LIST_SYNC_CAPABILITY: &str = "workspace-list-sync-v1";

/// The distinct changed or removed ids the ring holds at most. Past it, the ids of the oldest
/// seqs leave the ring, and a cursor from before them gets the whole tree (or `too_old`).
///
/// 20,000 (2026-12-07): a Mac's workspaces each take one place however often they change, so the
/// ring outlives a cursor by the ids created or closed past it. 1,500 workspaces leave 18,500
/// places: at 200 workspaces opened and closed a day (a busy agent Mac) that is about 90 days
/// offline before a phone's cursor is `too_old`.
pub(crate) const WORKSPACE_DELTA_RING_IDS: usize = 20_000;

/// The seqs written ahead to the delta's file at once (`reserved`): seqs given out never pass
/// what the file says, so a daemon that stopped without writing its last state never gives out
/// a seq again that a client already holds for another state.
const RESERVE_SEQS: u64 = 4096;

/// How often the ring's state is written while it changes, at most.
const WRITE_EVERY: std::time::Duration = std::time::Duration::from_secs(5);

/// The file the delta's state is kept in, beside the session journal.
pub(crate) const WORKSPACE_DELTA_FILE: &str = "workspace-list-delta.json";

/// The rows one `workspace-list-sync-v1` reply carries at most, in bytes (at least one row), as
/// a `list-workspaces-page-v1` page.
pub(crate) const SYNC_ROWS_BYTES: usize = 64 * 1024;

/// A client's cursor (`since`): the `epoch` and `seq` of the last reply it applied.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct DeltaCursor {
    pub(crate) epoch: String,
    pub(crate) seq: u64,
    /// False (`workspace-list-sync-v1`): answer with [`WorkspaceDelta::sync_reply`].
    #[serde(default = "whole_default")]
    pub(crate) whole: bool,
    /// With `whole: false`: the rows of these ids, in this order, instead of the delta.
    #[serde(default)]
    pub(crate) ids: Option<Vec<u64>>,
}

fn whole_default() -> bool {
    true
}

impl DeltaCursor {
    #[cfg(test)]
    pub(crate) fn at(epoch: impl Into<String>, seq: u64) -> Self {
        Self { epoch: epoch.into(), seq, whole: true, ids: None }
    }
}

/// What changed past a cursor: the ids to send (as changed entries or as removed ids), and
/// whether the sidebar order or the groups changed.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Delta {
    pub(crate) ids: BTreeSet<u64>,
    pub(crate) order: bool,
    pub(crate) groups: bool,
}

/// The digests of the last tree read and the ring of what changed, by seq.
pub(crate) struct WorkspaceDeltaRing {
    epoch: String,
    seq: u64,
    /// A cursor at or past this seq is answered from the ring: every seq after it is held.
    floor: u64,
    /// Each id the ring holds, at the last seq it changed.
    last: HashMap<u64, u64>,
    /// The same ids by seq, oldest first, to let the oldest go.
    by_seq: BTreeMap<u64, BTreeSet<u64>>,
    capacity: usize,
    baseline: bool,
    entries: HashMap<u64, u64>,
    order: Vec<u64>,
    groups: u64,
    order_seq: u64,
    groups_seq: u64,
    /// The last seq the delta's file allows (`RESERVE_SEQS`).
    reserved: u64,
    /// Seqs given out by runs that stopped before writing the state they name (`lo` exclusive,
    /// `hi` inclusive): a cursor among them gets none. Kept in the file, so a second restart still
    /// knows the first one's.
    holes: Vec<(u64, u64)>,
}

/// The ring as its file keeps it ([`WorkspaceDelta::open`]).
#[derive(serde::Serialize, serde::Deserialize)]
struct PersistedRing {
    version: u32,
    registry_id: String,
    epoch: String,
    seq: u64,
    reserved: u64,
    floor: u64,
    last: Vec<(u64, u64)>,
    entries: Vec<(u64, u64)>,
    order: Vec<u64>,
    groups: u64,
    order_seq: u64,
    groups_seq: u64,
    #[serde(default)]
    holes: Vec<(u64, u64)>,
}

const PERSISTED_VERSION: u32 = 1;

impl WorkspaceDeltaRing {
    fn persisted(&self, registry_id: &str) -> PersistedRing {
        PersistedRing {
            version: PERSISTED_VERSION,
            registry_id: registry_id.to_string(),
            epoch: self.epoch.clone(),
            seq: self.seq,
            reserved: self.reserved,
            floor: self.floor,
            last: self.last.iter().map(|(id, seq)| (*id, *seq)).collect(),
            entries: self.entries.iter().map(|(id, digest)| (*id, *digest)).collect(),
            order: self.order.clone(),
            groups: self.groups,
            order_seq: self.order_seq,
            groups_seq: self.groups_seq,
            holes: self.holes.clone(),
        }
    }

    #[cfg(test)]
    pub(crate) fn persisted_for_test(
        &self,
        registry_id: &str,
        reserved: u64,
    ) -> impl serde::Serialize {
        let mut persisted = self.persisted(registry_id);
        persisted.reserved = reserved;
        persisted
    }

    #[cfg(test)]
    pub(crate) fn restored_for_test(persisted: serde_json::Value, capacity: usize) -> Option<Self> {
        serde_json::from_value(persisted).ok().map(|persisted| Self::restored(persisted, capacity))
    }

    /// The ring a stopped run wrote: its epoch, ids and digests, with `seq` past every seq that
    /// run could have given out. A cursor from after its last write gets none (`hole`); one from
    /// before gets what changed past it, the changes while the daemon was down too (the first
    /// read diffs the tree against the digests written).
    fn restored(persisted: PersistedRing, capacity: usize) -> Self {
        let mut by_seq = BTreeMap::<u64, BTreeSet<u64>>::new();
        for (id, seq) in &persisted.last {
            by_seq.entry(*seq).or_default().insert(*id);
        }
        let seq = persisted.reserved.max(persisted.seq) + 1;
        Self {
            epoch: persisted.epoch,
            seq,
            floor: persisted.floor,
            last: persisted.last.into_iter().collect(),
            by_seq,
            capacity: capacity.max(1),
            baseline: true,
            entries: persisted.entries.into_iter().collect(),
            order: persisted.order,
            groups: persisted.groups,
            order_seq: persisted.order_seq,
            groups_seq: persisted.groups_seq,
            reserved: persisted.reserved,
            holes: {
                let floor = persisted.floor;
                let mut holes = persisted.holes;
                holes.retain(|(_, hi)| *hi >= floor);
                if persisted.seq < seq - 1 {
                    holes.push((persisted.seq, seq - 1));
                }
                holes
            },
        }
    }

    pub(crate) fn new(epoch: String, capacity: usize) -> Self {
        Self {
            epoch,
            seq: 0,
            floor: 0,
            last: HashMap::new(),
            by_seq: BTreeMap::new(),
            capacity: capacity.max(1),
            baseline: false,
            entries: HashMap::new(),
            order: Vec::new(),
            groups: 0,
            order_seq: 0,
            groups_seq: 0,
            reserved: 0,
            holes: Vec::new(),
        }
    }

    pub(crate) fn epoch(&self) -> &str {
        &self.epoch
    }

    pub(crate) fn seq(&self) -> u64 {
        self.seq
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
        for id in ids {
            if let Some(old) = self.last.insert(id, self.seq) {
                if let Some(bucket) = self.by_seq.get_mut(&old) {
                    bucket.remove(&id);
                    if bucket.is_empty() {
                        self.by_seq.remove(&old);
                    }
                }
            }
            self.by_seq.entry(self.seq).or_default().insert(id);
        }
        while self.last.len() > self.capacity {
            let Some((seq, ids)) = self.by_seq.pop_first() else { break };
            for id in ids {
                self.last.remove(&id);
            }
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
            || self.holes.iter().any(|(lo, hi)| cursor.seq > *lo && cursor.seq <= *hi)
        {
            return None;
        }
        let ids =
            self.by_seq.range(cursor.seq + 1..).flat_map(|(_, ids)| ids.iter().copied()).collect();
        Some(Delta {
            ids,
            order: self.order_seq > cursor.seq,
            groups: self.groups_seq > cursor.seq,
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
    /// The last tree read, with the revision read before it.
    read: Option<TreeRead>,
    /// Where the ring is kept across daemon runs, when it is.
    store: Option<DeltaStore>,
}

/// A tree the delta read, and the sidebar order that goes with it once a sync reply read one.
struct TreeRead {
    revision: String,
    tree: Arc<Value>,
    at: std::time::Instant,
    order: Option<Arc<Vec<u64>>>,
}

/// How long a sync `ids` reply answers from the last tree read instead of reading the tree again
/// (2026-12-08 bench: with the Mac changing 20 times a second, every reply of a 1,500-workspace
/// read rendered and digested the whole tree, 5 s of a direct link's read that pages did in
/// 0.7 s). Its rows carry that read's `seq`, so a phone holds them as of then, and its next
/// `since`, which always reads the tree, names what changed past it.
pub(crate) const IDS_READ_REUSE: std::time::Duration = std::time::Duration::from_secs(1);

/// The ring's file: a Mac app restart or an update keeps every phone's cursor (Aziz, 2026-12-07:
/// `too_old` only on a phone's first connect, a wiped cache, or offline past the ring).
struct DeltaStore {
    path: std::path::PathBuf,
    registry_id: String,
    written_at: Option<std::time::Instant>,
    written_seq: u64,
}

impl DeltaStore {
    fn write(&mut self, ring: &WorkspaceDeltaRing) -> std::io::Result<()> {
        let bytes = serde_json::to_vec(&ring.persisted(&self.registry_id))?;
        let temporary = self.path.with_extension("json.tmp");
        {
            use std::io::Write as _;
            let mut file = std::fs::File::create(&temporary)?;
            file.write_all(&bytes)?;
            // On disk before it replaces the last file: a crash between leaves one or the other.
            file.sync_all()?;
        }
        std::fs::rename(&temporary, &self.path)?;
        // The rename itself on disk too: a crash after it never finds the old file back.
        #[cfg(unix)]
        if let Some(directory) = self.path.parent() {
            std::fs::File::open(directory)?.sync_all()?;
        }
        self.written_at = Some(std::time::Instant::now());
        self.written_seq = ring.seq;
        Ok(())
    }

    /// After a read moved the ring: the seqs ahead are written before one past them goes out,
    /// and the state at most every [`WRITE_EVERY`]. False when the file cannot be written (it is
    /// removed then, so no later run trusts it).
    fn keep(&mut self, ring: &mut WorkspaceDeltaRing) -> bool {
        let due = self.written_at.is_none_or(|at| at.elapsed() >= WRITE_EVERY);
        if ring.seq > ring.reserved {
            ring.reserved = ring.seq + RESERVE_SEQS;
        } else if !(due && ring.seq != self.written_seq) {
            return true;
        }
        if self.write(ring).is_err() {
            let _ = std::fs::remove_file(&self.path);
            return false;
        }
        true
    }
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
                store: None,
            }),
        }
    }

    /// The delta kept in `directory` ([`WORKSPACE_DELTA_FILE`]) for the registry `registry_id`:
    /// the ring a run before this one wrote, when it was this registry's, else a new one.
    pub(crate) fn open(directory: Option<&std::path::Path>, registry_id: &str) -> Self {
        let delta = Self::default();
        let Some(directory) = directory else { return delta };
        let path = directory.join(WORKSPACE_DELTA_FILE);
        let restored = std::fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<PersistedRing>(&bytes).ok())
            .filter(|persisted| {
                persisted.version == PERSISTED_VERSION && persisted.registry_id == registry_id
            });
        let mut state = delta.state.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(persisted) = restored {
            state.ring = WorkspaceDeltaRing::restored(persisted, WORKSPACE_DELTA_RING_IDS);
        }
        state.store = Some(DeltaStore {
            path,
            registry_id: registry_id.to_string(),
            written_at: None,
            written_seq: 0,
        });
        drop(state);
        delta
    }
}

fn random_epoch() -> String {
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
    pub(crate) fn reply(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
        since: &DeltaCursor,
    ) -> anyhow::Result<Value> {
        let (tree, epoch, seq, delta, _, _) = self.read(revision, read_tree, since, false)?;
        let Some(delta) = delta else {
            let mut whole = Value::clone(&tree);
            whole.set("epoch", json!(epoch));
            whole.set("seq", json!(seq));
            return Ok(whole);
        };
        Ok(delta_reply(&tree, &delta, epoch, seq))
    }

    /// The ring's cursor as of now: the tree read (and its changes recorded) when its revision
    /// moved since the last read. A paged first list (`limit`, `after` 0) carries it, read before
    /// its rows, so a phone that holds that list asks `since` it for what changed during and after
    /// the pages (a row it took after the cursor may be named again; none is missed).
    pub(crate) fn cursor_now(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
    ) -> anyhow::Result<(String, u64)> {
        let (_, epoch, seq, _, _, _) = self.read(
            revision,
            read_tree,
            &DeltaCursor { epoch: String::new(), seq: 0, whole: true, ids: None },
            false,
        )?;
        Ok((epoch, seq))
    }

    /// The tree at `revision()` (read through `read_tree` only when the revision moved since the
    /// last read, and recorded in the ring then), the cursor it is at, and what changed past
    /// `since`, under this delta's lock. With `reuse`, a read younger than [`IDS_READ_REUSE`] is
    /// answered from even when the tree moved since. The revision returned is the one read before
    /// the tree, with the sidebar order kept with it only for a reused read (any other reply reads
    /// the order again).
    #[allow(clippy::type_complexity)]
    fn read(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
        since: &DeltaCursor,
        reuse: bool,
    ) -> anyhow::Result<(Arc<Value>, String, u64, Option<Delta>, String, Option<Arc<Vec<u64>>>)>
    {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if reuse
            && let Some(read) = &state.read
            && read.at.elapsed() < IDS_READ_REUSE
        {
            let (tree, revision, order) =
                (read.tree.clone(), read.revision.clone(), read.order.clone());
            let (epoch, seq) = (state.ring.epoch().to_string(), state.ring.seq());
            let delta = state.ring.since(since);
            return Ok((tree, epoch, seq, delta, revision, order));
        }
        let revision = revision();
        // The order is read again for any reply but a reused one: a drag in the sidebar reaches it
        // whether or not it moved the tree's revision.
        let (tree, order) = match &state.read {
            // Nothing the tree shows changed since the last read: answer from it, with no read.
            Some(read) if read.revision == revision => (read.tree.clone(), None),
            _ => {
                let tree = Arc::new(read_tree()?);
                let (entries, groups) = digests_of(&tree);
                state.ring.record(&entries, groups);
                let WorkspaceDeltaState { ring, store, .. } = &mut *state;
                if let Some(kept) = store.as_mut()
                    && !kept.keep(ring)
                {
                    *store = None;
                }
                state.read = Some(TreeRead {
                    revision: revision.clone(),
                    tree: tree.clone(),
                    at: std::time::Instant::now(),
                    order: None,
                });
                (tree, None)
            }
        };
        let (epoch, seq) = (state.ring.epoch().to_string(), state.ring.seq());
        let delta = state.ring.since(since);
        Ok((tree, epoch, seq, delta, revision, order))
    }

    /// Keeps `order`, the newest read, with the read of `revision`, while that is still the last
    /// read: the `ids` replies of the next [`IDS_READ_REUSE`] answer with it.
    fn keep_order(&self, revision: &str, order: &Arc<Vec<u64>>) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(read) = state.read.as_mut()
            && read.revision == revision
        {
            read.order = Some(order.clone());
        }
    }

    /// The `workspace-list-sync-v1` reply (`since {.., whole: false}`), never the whole tree:
    ///
    /// - with `ids`: `rows`, the entries of those ids in that order up to [`SYNC_ROWS_BYTES`]
    ///   (at least one), `rest`, the ids asked that did not fit, and `closed`, those the tree
    ///   no longer holds;
    /// - else, for a cursor the ring answers: `changed` up to [`SYNC_ROWS_BYTES`], `stale`, the
    ///   changed ids that did not fit (read them by id), and `removed`;
    /// - else `too_old: true`, with `rows`, the entries of the first ids of `sidebar_order` up to
    ///   [`SYNC_ROWS_BYTES`].
    ///
    /// Every reply carries the tree's identity and revisions (`tree_revision` too), its `groups`,
    /// its cursor (`epoch`, `seq`) and `sidebar_order`, the ids of every workspace in the order the sidebar
    /// shows them (`read_order`), so the client places each row it holds and knows the rows it
    /// lacks.
    ///
    /// With `shared` (`read_order` reads every workspace: not a remote view's own order), an `ids`
    /// reply answers from the last read while it is younger than [`IDS_READ_REUSE`], with the
    /// order kept with it: a read of many rows renders the tree about once a second, not once a
    /// reply. A `since` reads the tree whenever it moved.
    pub(crate) fn sync_reply(
        &self,
        revision: impl FnOnce() -> String,
        read_tree: impl FnOnce() -> anyhow::Result<Value>,
        read_order: impl FnOnce() -> anyhow::Result<Vec<u64>>,
        since: &DeltaCursor,
        shared: bool,
    ) -> anyhow::Result<Value> {
        let (tree, epoch, seq, delta, revision, kept) =
            self.read(revision, read_tree, since, shared && since.ids.is_some())?;
        let order = match kept.filter(|_| shared) {
            Some(order) => order,
            None => {
                let order = Arc::new(read_order()?);
                if shared {
                    self.keep_order(&revision, &order);
                }
                order
            }
        };
        let mut reply = Map::new();
        if let Some(fields) = tree.as_object() {
            for (key, value) in fields {
                if key != "workspaces" {
                    reply.insert(key.clone(), value.clone());
                }
            }
        }
        reply.entry("groups").or_insert_with(|| json!([]));
        let entries =
            tree.get("workspaces").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        let by_id = entries
            .iter()
            .filter_map(|entry| Some((entry_id(entry)?, entry)))
            .collect::<HashMap<_, _>>();
        if let Some(ids) = &since.ids {
            let closed =
                ids.iter().filter(|id| !by_id.contains_key(id)).copied().collect::<Vec<_>>();
            let (rows, rest) =
                rows_within(ids.iter().filter_map(|id| Some((*id, *by_id.get(id)?))));
            reply.insert("rows".into(), Value::Array(rows));
            reply.insert("rest".into(), json!(rest));
            reply.insert("closed".into(), json!(closed));
        } else if let Some(delta) = delta {
            // In the tree's order, so the rows that fit are the same ones on every retry.
            let changed = entries
                .iter()
                .filter_map(|entry| Some((entry_id(entry)?, entry)))
                .filter(|(id, _)| delta.ids.contains(id));
            let (changed, stale) = rows_within(changed);
            let removed =
                delta.ids.iter().filter(|id| !by_id.contains_key(id)).copied().collect::<Vec<_>>();
            reply.insert("delta".into(), json!(true));
            reply.insert("changed".into(), Value::Array(changed));
            reply.insert("stale".into(), json!(stale));
            reply.insert("removed".into(), json!(removed));
        } else {
            // The list's first rows come with its order, so a phone that holds nothing draws its
            // first screen after this one round trip.
            let (rows, _) = rows_within(order.iter().filter_map(|id| Some((*id, *by_id.get(id)?))));
            reply.insert("too_old".into(), json!(true));
            reply.insert("rows".into(), Value::Array(rows));
        }
        reply.insert("epoch".into(), json!(epoch));
        reply.insert("seq".into(), json!(seq));
        // The revision read before the tree: a client that holds every row of `sidebar_order` as
        // of this reply holds the tree at it, and sends it back as `known` (a tree read after a
        // later change only makes that `known` miss once).
        reply.insert("tree_revision".into(), json!(revision));
        reply.insert("sidebar_order".into(), json!(*order));
        // Empty, so a typed SDK still decodes the reply as the `Tree` it declares.
        reply.insert("workspaces".into(), json!([]));
        Ok(Value::Object(reply))
    }
}

/// The entries of `rows` up to [`SYNC_ROWS_BYTES`] (at least one), and the ids of the rest.
fn rows_within<'a>(rows: impl Iterator<Item = (u64, &'a Value)>) -> (Vec<Value>, Vec<u64>) {
    let mut taken = Vec::new();
    let mut rest = Vec::new();
    let mut bytes = 0usize;
    for (id, row) in rows {
        // Past the bound, the rest are only named: none of them is serialised.
        if !rest.is_empty() {
            rest.push(id);
            continue;
        }
        let size = serde_json::to_vec(row).map_or(0, |line| line.len()) + 1;
        if !taken.is_empty() && bytes + size > SYNC_ROWS_BYTES {
            rest.push(id);
            continue;
        }
        bytes += size;
        taken.push(Value::clone(row));
    }
    (taken, rest)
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
