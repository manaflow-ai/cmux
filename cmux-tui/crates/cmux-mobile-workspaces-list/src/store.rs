//! The store: every Mac's sidebar document mirror and live workspaces, the
//! phone's folds, each row's value under a version, and the list plan with
//! its frames. One instance per signed-in account.
//!
//! Threads:
//! - **Ingest** (`set_macs`, `load_doc`, `apply_doc_batch`, `reset_rows`,
//!   `upsert_rows`, `remove_rows`, `set_fold`, `set_view`) and
//!   [`WorkspacesList::prepare`] run on one background queue. An ingest
//!   applies at once (memory first, disk behind) and marks what it touched;
//!   `prepare` builds the plan and its batch only when the structure may
//!   have changed. Queue `prepare` after a run of ingests: the queued
//!   ingests all land first, so a burst costs one plan.
//! - **Main**: [`WorkspacesList::take_frame`] once per display frame, and
//!   [`WorkspacesList::value`] / the plan handle when a cell is configured.
//!   Neither waits on planning or on disk: the main thread takes only the
//!   frame mailbox's lock and the value table's read lock, which ingest
//!   write-locks only to insert a batch's finished values. Everything else
//!   (`fold` too) takes the store's lock, which `prepare` holds while it
//!   plans: background queue only.
//!
//! Never stale: a value change shows on the next frame (the value lane
//! names the row; the cell reads the latest value), a structure change on
//! the frame after its `prepare`. A Mac whose list is cached (read from
//! disk, not yet confirmed live) lists in its last known order, but none of
//! its rows is put in Needs You: a cached "needs you" may be false.

use std::collections::{HashMap, HashSet};
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};

use cmux_layout_reducer::sidebar_doc::mirror::Mirror;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::disk::{self, DiskWriter, Record};
use crate::frames::{Frame, Frames, Indexed};
use crate::order::{self, Entry, Folds, LiveRow, MacOrder};
use crate::plan::{Interner, Plan, PlanRow, PlanSection, RowKey, RowKind, SectionKey, SectionKind};
use crate::value::{RowInput, RowValue};

/// Separates the parts of an internal key (never in a Mac id or a key the
/// daemon makes).
const SEP: char = '\u{1f}';

/// A Mac's link, as the plan reads it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MacState {
    /// Its list is live: every row as the Mac has it now.
    Live,
    /// Its list is the last one the phone saw (a cold launch before the
    /// link is up, or a link that dropped): listed in that order, nothing in
    /// Needs You.
    Cached,
    /// Not listed by the plan (the app draws its fold line).
    Offline,
}

/// One Mac the list shows, in the order the app lists Macs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MacInfo {
    /// The phone's Mac id.
    pub mac: String,
    /// The Mac's daemon session (registry) id: its sidebar document's
    /// machine section is `sec_m_<session>`.
    pub session: String,
    pub state: MacState,
}

/// What the plan shows besides the Macs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ViewOptions {
    /// List only this Mac (the app's Mac filter).
    pub scope: Option<String>,
    /// The app draws other sections (an offline Mac's fold): the Workspaces
    /// section keeps its title even with Needs You and Pinned empty.
    pub other_sections_shown: bool,
}

/// What a document load or batch did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocReply {
    /// The store holds the change (or it was already there).
    pub ok: bool,
    /// The batch does not follow the document the store holds: read
    /// `sidebar.get` again and `load_doc` it.
    pub refetch: bool,
    /// The document revision the store holds now.
    pub revision: u64,
    /// Why it failed (bad JSON).
    pub error: Option<String>,
}

#[derive(Debug, Default)]
struct MacData {
    session: String,
    state: Option<MacState>,
    mirror: Mirror,
    /// Live workspaces in the app's live order.
    live: Vec<Arc<str>>,
    /// Membership index for `live` (O(1) lookups during open/upsert).
    live_set: HashSet<Arc<str>>,
    folds: Folds,
    /// The order over the current document, live set and folds; `None`
    /// once any of them changed.
    order: Option<MacOrder>,
}

#[derive(Debug, Default)]
struct Inner {
    macs: Vec<MacInfo>,
    data: HashMap<String, MacData>,
    view: ViewOptions,
    interner: Interner,
    plan_version: u64,
    /// The last version handed out (values and disk records).
    version: u64,
    /// The structure may have changed since the last plan.
    dirty: bool,
    /// Rows whose values changed since the last `prepare` (and whether
    /// their height may have): they go to the frame with the plan, so a
    /// value and the move it causes land on the same frame.
    touched: Vec<(RowKey, bool)>,
    /// Rows that closed but whose value a plan the main thread holds (or
    /// may take next) still lists: the cell keeps its last value until the
    /// delete animates, then the value goes (see [`WorkspacesList::prepare`]).
    retired: HashSet<RowKey>,
}

/// The store. See the module docs for which thread calls what.
#[derive(Debug)]
pub struct WorkspacesList {
    inner: Mutex<Inner>,
    values: RwLock<HashMap<RowKey, RowValue>>,
    frames: Frames,
    disk: Option<DiskWriter>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn write_id<'a>(buf: &'a mut String, prefix: char, a: &str, b: &str) -> &'a str {
    buf.clear();
    buf.push(prefix);
    buf.push(SEP);
    buf.push_str(a);
    buf.push(SEP);
    buf.push_str(b);
    buf.as_str()
}

fn value_key(mac: &str, workspace: &str) -> String {
    format!("v{SEP}{mac}{SEP}{workspace}")
}

fn doc_key(mac: &str) -> String {
    format!("doc{SEP}{mac}")
}

fn live_key(mac: &str) -> String {
    format!("live{SEP}{mac}")
}

fn fold_key(mac: &str, group: &str) -> String {
    format!("fold{SEP}{mac}{SEP}{group}")
}

const MACS_KEY: &str = "macs";

/// A `sidebar.get` reply's document: `{"result": doc}` or the bare document.
fn document_bytes(input: &[u8]) -> Result<Vec<u8>, String> {
    let mut value: Value = serde_json::from_slice(input).map_err(|e| e.to_string())?;
    let doc = match &mut value {
        Value::Object(map) if map.get("result").and_then(|r| r.get("revision")).is_some() => {
            map.remove("result").unwrap_or(value)
        }
        _ => value,
    };
    serde_json::to_vec(&doc).map_err(|e| e.to_string())
}

fn revision_of(reply: &Value) -> Option<u64> {
    reply.get("revision").and_then(Value::as_str).and_then(|r| r.parse().ok())
}

impl Inner {
    fn next_version(&mut self) -> u64 {
        self.version += 1;
        self.version
    }

    fn mac(&mut self, mac: &str) -> &mut MacData {
        self.data.entry(mac.to_owned()).or_default()
    }

    /// Records for one Mac's document, live list and folds (after a change).
    fn doc_record(&mut self, mac: &str) -> Option<Record> {
        let version = self.next_version();
        let data = self.data.get(mac)?;
        if !data.mirror.loaded() {
            return None;
        }
        let bytes = serde_json::to_vec(data.mirror.confirmed()).ok()?;
        Some(Record::Put { key: doc_key(mac), version, bytes })
    }

    fn live_record(&mut self, mac: &str) -> Option<Record> {
        let version = self.next_version();
        let data = self.data.get(mac)?;
        let ids: Vec<&str> = data.live.iter().map(AsRef::as_ref).collect();
        let bytes = serde_json::to_vec(&ids).ok()?;
        Some(Record::Put { key: live_key(mac), version, bytes })
    }

    fn macs_record(&mut self) -> Option<Record> {
        let version = self.next_version();
        let bytes = serde_json::to_vec(&self.macs).ok()?;
        Some(Record::Put { key: MACS_KEY.to_owned(), version, bytes })
    }

    /// The Mac's order, worked out again when its inputs changed. A group
    /// seen for the first time takes the Mac's fold, once (`folds_learned`).
    fn order(
        &mut self,
        mac: &str,
        values: &HashMap<RowKey, RowValue>,
        learned: &mut Vec<(String, String, bool)>,
    ) {
        let Some(data) = self.data.get(mac) else { return };
        if data.order.is_some() {
            return;
        }
        let mut id_buf = String::with_capacity(mac.len() + 32);
        let live: Vec<LiveRow> = data
            .live
            .iter()
            .filter_map(|id| {
                let key = RowKey(self.interner.get(write_id(&mut id_buf, 'w', mac, id))?);
                let value = values.get(&key)?;
                Some(LiveRow {
                    id: id.clone(),
                    resource: value.resource.clone(),
                    title: value.title.clone(),
                    last_activity: value.last_activity,
                })
            })
            .collect();
        let doc = data.mirror.loaded().then(|| data.mirror.shown());
        let order = order::mac_order(&data.session, doc, &live, &data.folds);
        let data = self.mac(mac);
        for entry in &order.rows {
            if let Entry::Group { item, folded, .. } = entry
                && !data.folds.contains_key(item.as_ref())
            {
                data.folds.insert(item.to_string(), *folded);
                learned.push((mac.to_owned(), item.to_string(), *folded));
            }
        }
        data.order = Some(order);
    }

    /// The plan over every listed Mac (orders already worked out).
    fn plan(&mut self, values: &HashMap<RowKey, RowValue>) -> Plan {
        self.plan_version += 1;
        let sections = build_sections(
            &mut self.interner,
            &self.macs,
            &self.view,
            |mac| self.data.get(mac).and_then(|d| d.order.as_ref()),
            values,
        );
        Plan { version: self.plan_version, sections }
    }
}

impl WorkspacesList {
    /// A store kept only in memory (tests; a phone whose disk failed).
    pub fn in_memory() -> Self {
        WorkspacesList {
            inner: Mutex::new(Inner::default()),
            values: RwLock::new(HashMap::new()),
            frames: Frames::default(),
            disk: None,
        }
    }

    /// The store in `dir`, as the disk last held it: every Mac cached (or
    /// offline), its last document, live rows, values and folds; the plan
    /// over them is shown at once (first paint, no animation).
    pub fn open(dir: &Path) -> io::Result<Self> {
        let (contents, file, len) = disk::open(dir)?;
        let mut inner = Inner::default();
        let mut values: HashMap<RowKey, RowValue> = HashMap::new();
        for record in contents.records.values() {
            inner.version = inner.version.max(record.version());
        }
        if let Some((_, bytes)) = contents.get(MACS_KEY)
            && let Ok(macs) = serde_json::from_slice::<Vec<MacInfo>>(bytes)
        {
            inner.macs = macs
                .into_iter()
                .map(|mut info| {
                    if info.state == MacState::Live {
                        info.state = MacState::Cached;
                    }
                    info
                })
                .collect();
        }
        for info in inner.macs.clone() {
            let data = inner.mac(&info.mac);
            data.session = info.session.clone();
            data.state = Some(info.state);
            if let Some((_, bytes)) = contents.get(&doc_key(&info.mac)) {
                let _ = data.mirror.load(bytes);
            }
            if let Some((_, bytes)) = contents.get(&live_key(&info.mac))
                && let Ok(ids) = serde_json::from_slice::<Vec<String>>(bytes)
            {
                data.live = ids.into_iter().map(Arc::from).collect();
                data.live_set = data.live.iter().cloned().collect();
            }
        }
        let fold_prefix = format!("fold{SEP}");
        let value_prefix = format!("v{SEP}");
        let mut id_buf = String::with_capacity(64);
        for (key, _, bytes) in contents.values() {
            if let Some(rest) = key.strip_prefix(&fold_prefix)
                && let Some((mac, group)) = rest.split_once(SEP)
            {
                inner.mac(mac).folds.insert(group.to_owned(), bytes.first() == Some(&1));
            } else if let Some(rest) = key.strip_prefix(&value_prefix)
                && let Some((mac, id)) = rest.split_once(SEP)
                && inner.data.get(mac).is_some_and(|data| data.live_set.contains(id))
                && let Some(value) = RowValue::decode(bytes)
            {
                let key = RowKey(inner.interner.key(write_id(&mut id_buf, 'w', mac, id)));
                values.insert(key, value);
            }
        }
        // A live id with no value read back is not listed: never a blank row.
        let mut learned = Vec::new();
        for info in inner.macs.clone() {
            let Some(data) = inner.data.get(&info.mac) else { continue };
            let keep: Vec<Arc<str>> = data
                .live
                .iter()
                .filter(|id| {
                    inner
                        .interner
                        .get(write_id(&mut id_buf, 'w', &info.mac, id))
                        .is_some_and(|k| values.contains_key(&RowKey(k)))
                })
                .cloned()
                .collect();
            let mac_data = inner.mac(&info.mac);
            if keep.len() != mac_data.live.len() {
                mac_data.live_set = keep.iter().cloned().collect();
                mac_data.live = keep;
            }
            inner.order(&info.mac, &values, &mut learned);
        }
        let plan = inner.plan(&values);
        let disk = DiskWriter::spawn(dir, file, len, contents)?;
        let store = WorkspacesList {
            inner: Mutex::new(inner),
            values: RwLock::new(values),
            frames: Frames::new(Indexed::new(plan)),
            disk: Some(disk),
        };
        store.write_folds(learned);
        Ok(store)
    }

    fn write(&self, records: Vec<Record>) {
        if let Some(disk) = &self.disk {
            disk.write(records);
        }
    }

    fn write_folds(&self, learned: Vec<(String, String, bool)>) {
        if learned.is_empty() || self.disk.is_none() {
            return;
        }
        let mut inner = lock(&self.inner);
        let records = learned
            .into_iter()
            .map(|(mac, group, folded)| Record::Put {
                key: fold_key(&mac, &group),
                version: inner.next_version(),
                bytes: vec![u8::from(folded)],
            })
            .collect();
        drop(inner);
        self.write(records);
    }

    fn values_read(&self) -> std::sync::RwLockReadGuard<'_, HashMap<RowKey, RowValue>> {
        self.values.read().unwrap_or_else(PoisonError::into_inner)
    }

    fn values_write(&self) -> std::sync::RwLockWriteGuard<'_, HashMap<RowKey, RowValue>> {
        self.values.write().unwrap_or_else(PoisonError::into_inner)
    }

    /// The Macs the list shows, in the app's order, with their link state.
    pub fn set_macs(&self, macs: Vec<MacInfo>) {
        let mut inner = lock(&self.inner);
        if inner.macs == macs {
            return;
        }
        // A state change only changes the plan (live and cached differ in
        // Needs You; offline leaves it); a session change changes the order.
        for info in &macs {
            let data = inner.mac(&info.mac);
            if data.session != info.session {
                data.session = info.session.clone();
                data.order = None;
            }
            data.state = Some(info.state);
        }
        inner.macs = macs;
        inner.dirty = true;
        let record = inner.macs_record();
        drop(inner);
        self.write(record.into_iter().collect());
    }

    /// The Mac's whole sidebar document (a `sidebar.get` reply).
    pub fn load_doc(&self, mac: &str, input: &[u8]) -> DocReply {
        let bytes = match document_bytes(input) {
            Ok(bytes) => bytes,
            Err(error) => {
                return DocReply { ok: false, refetch: false, revision: 0, error: Some(error) };
            }
        };
        let mut inner = lock(&self.inner);
        let data = inner.mac(mac);
        let before = data.mirror.loaded().then(|| data.mirror.shown().clone());
        let reply = data.mirror.load(&bytes);
        if let Some(error) = reply.get("error").and_then(Value::as_str) {
            return DocReply {
                ok: false,
                refetch: false,
                revision: 0,
                error: Some(error.to_owned()),
            };
        }
        let revision = revision_of(&reply).unwrap_or_default();
        let changed = before.as_ref() != Some(data.mirror.shown());
        let mut records = Vec::new();
        if changed {
            data.order = None;
            inner.dirty = true;
            records.extend(inner.doc_record(mac));
        }
        drop(inner);
        self.write(records);
        DocReply { ok: true, refetch: false, revision, error: None }
    }

    /// One `session.events` item of the Mac's daemon: its `sidebar_item`,
    /// `sidebar_section` and `sidebar_doc` changes apply in place (other
    /// resources are ignored). `refetch` when it does not follow the
    /// document held: read `sidebar.get` and [`Self::load_doc`] it.
    pub fn apply_doc_batch(&self, mac: &str, input: &[u8]) -> DocReply {
        let mut inner = lock(&self.inner);
        let data = inner.mac(mac);
        let before = data.mirror.shown().revision;
        let reply = data.mirror.apply_batch(input);
        if let Some(error) = reply.get("error").and_then(Value::as_str) {
            return DocReply {
                ok: false,
                refetch: false,
                revision: before,
                error: Some(error.to_owned()),
            };
        }
        let refetch = reply.get("refetch") == Some(&json!(true));
        let revision = data.mirror.shown().revision;
        let mut records = Vec::new();
        if revision != before {
            data.order = None;
            inner.dirty = true;
            records.extend(inner.doc_record(mac));
        }
        drop(inner);
        self.write(records);
        DocReply { ok: !refetch, refetch, revision, error: None }
    }

    /// The Mac's whole live list, in its live order: rows not in it are
    /// gone (closed), the rest are upserted.
    pub fn reset_rows(&self, mac: &str, rows: Vec<RowInput>) {
        self.ingest_rows(mac, rows, true);
    }

    /// Rows that changed or arrived (an arriving row goes last in the live
    /// order, which only a Mac with no document lists by).
    pub fn upsert_rows(&self, mac: &str, rows: Vec<RowInput>) {
        self.ingest_rows(mac, rows, false);
    }

    fn ingest_rows(&self, mac: &str, rows: Vec<RowInput>, reset: bool) {
        let mut inner = lock(&self.inner);
        let mut records = Vec::new();
        let mut touched: Vec<(RowKey, bool)> = Vec::new();
        let mut membership = false;
        let mut reorder = false;
        let mut needs_you = false;
        let sorts_by_value = inner
            .data
            .get(mac)
            .and_then(|d| d.order.as_ref())
            .is_some_and(|order| order.sorts_by_value);
        let mut incoming: HashSet<&str> = HashSet::with_capacity(rows.len());
        let mut fresh: Vec<(RowKey, RowValue)> = Vec::with_capacity(rows.len());
        let mut id_buf = String::with_capacity(mac.len() + 32);
        {
            // Only ingest writes values, and only under `inner`: reading here
            // and inserting below sees no other writer between the two, and
            // the main thread's `value()` waits only for the inserts.
            let values = self.values_read();
            for input in &rows {
                if !incoming.insert(input.id.as_str()) {
                    continue;
                }
                let key = RowKey(inner.interner.key(write_id(&mut id_buf, 'w', mac, &input.id)));
                // A row that closed and came back is a new row, whatever its last value.
                let back = inner.retired.remove(&key);
                let difference =
                    values.get(&key).filter(|_| !back).map(|value| value.difference(input));
                match difference {
                    Some(difference) if !difference.any => continue,
                    Some(difference) => {
                        needs_you |= difference.needs_you;
                        reorder |= difference.resource || (difference.sort_keys && sorts_by_value);
                        touched.push((key, difference.shape));
                    }
                    None => {
                        membership = true;
                        // Back before any frame showed it gone, the row never
                        // left the list on screen: no insert draws it fresh,
                        // so it redraws in place (a frame that does insert it
                        // leaves it out of the value lane).
                        if back {
                            touched.push((key, true));
                        }
                    }
                }
                let version = inner.next_version();
                let value = RowValue::from_input(input, version);
                records.push(Record::Put {
                    key: value_key(mac, &input.id),
                    version,
                    bytes: value.encode(),
                });
                fresh.push((key, value));
            }
        }
        if !fresh.is_empty() {
            self.values_write().extend(fresh);
        }
        let data = inner.mac(mac);
        let before = data.live.len();
        if reset {
            let identical = incoming.len() == rows.len()
                && rows.len() == data.live.len()
                && rows.iter().zip(&data.live).all(|(row, id)| row.id == **id);
            if !identical {
                let gone: Vec<Arc<str>> = data
                    .live
                    .iter()
                    .filter(|id| !incoming.contains(id.as_ref()))
                    .cloned()
                    .collect();
                let mut next_live = Vec::with_capacity(incoming.len());
                let mut next_set: HashSet<Arc<str>> = HashSet::with_capacity(incoming.len());
                for row in &rows {
                    if !next_set.contains(row.id.as_str()) {
                        let id = data
                            .live_set
                            .get(row.id.as_str())
                            .cloned()
                            .unwrap_or_else(|| Arc::from(row.id.as_str()));
                        next_set.insert(id.clone());
                        next_live.push(id);
                    }
                }
                let order_changed = next_live.len() != data.live.len()
                    || next_live.iter().zip(&data.live).any(|(a, b)| a != b);
                data.live = next_live;
                data.live_set = next_set;
                membership |= order_changed || !gone.is_empty();
                for id in gone {
                    if let Some(key) = inner.interner.get(write_id(&mut id_buf, 'w', mac, &id)) {
                        inner.retired.insert(RowKey(key));
                    }
                    let version = inner.next_version();
                    records.push(Record::Delete { key: value_key(mac, &id), version });
                }
            }
        } else {
            for row in &rows {
                if !data.live_set.contains(row.id.as_str()) {
                    let id: Arc<str> = Arc::from(row.id.as_str());
                    data.live_set.insert(id.clone());
                    data.live.push(id);
                }
            }
            membership |= data.live.len() != before;
        }
        let data = inner.mac(mac);
        if membership || reorder {
            data.order = None;
        }
        if membership || reorder || needs_you {
            inner.dirty = true;
        }
        if membership {
            records.extend(inner.live_record(mac));
        }
        inner.touched.extend(touched);
        drop(inner);
        self.write(records);
    }

    /// Rows that closed.
    pub fn remove_rows(&self, mac: &str, ids: Vec<String>) {
        let mut inner = lock(&self.inner);
        let gone: HashSet<&str> = ids.iter().map(String::as_str).collect();
        let data = inner.mac(mac);
        let before = data.live.len();
        data.live.retain(|id| !gone.contains(id.as_ref()));
        if data.live.len() == before {
            return;
        }
        for id in &gone {
            data.live_set.remove(*id);
        }
        data.order = None;
        inner.dirty = true;
        let mut records = Vec::with_capacity(ids.len() + 1);
        let mut id_buf = String::with_capacity(mac.len() + 32);
        for id in &ids {
            // The list may still show it (or be about to): its value stays
            // until a plan without it is on screen.
            if let Some(key) = inner.interner.get(write_id(&mut id_buf, 'w', mac, id)) {
                inner.retired.insert(RowKey(key));
            }
            let version = inner.next_version();
            records.push(Record::Delete { key: value_key(mac, id), version });
        }
        records.extend(inner.live_record(mac));
        drop(inner);
        self.write(records);
    }

    /// Folds or opens a group on this phone (never sent to the Mac).
    pub fn set_fold(&self, mac: &str, group: &str, folded: bool) {
        let mut inner = lock(&self.inner);
        let data = inner.mac(mac);
        if data.folds.get(group) == Some(&folded) {
            return;
        }
        data.folds.insert(group.to_owned(), folded);
        data.order = None;
        inner.dirty = true;
        let version = inner.next_version();
        drop(inner);
        self.write(vec![Record::Put {
            key: fold_key(mac, group),
            version,
            bytes: vec![u8::from(folded)],
        }]);
    }

    /// The phone's fold of a group, if it has seen the group. Background
    /// queue: it waits for a `prepare` in progress.
    pub fn fold(&self, mac: &str, group: &str) -> Option<bool> {
        lock(&self.inner).data.get(mac)?.folds.get(group).copied()
    }

    pub fn set_view(&self, view: ViewOptions) {
        let mut inner = lock(&self.inner);
        if inner.view != view {
            inner.view = view;
            inner.dirty = true;
        }
    }

    /// Builds the plan when the structure may have changed and hands it to
    /// the frame mailbox. Background queue. Returns whether a frame waits.
    pub fn prepare(&self) -> bool {
        let mut inner = lock(&self.inner);
        let touched = std::mem::take(&mut inner.touched);
        if !inner.dirty {
            self.purge_retired(&mut inner);
            drop(inner);
            self.frames.touch(touched);
            return self.frames.pending();
        }
        inner.dirty = false;
        let mut learned = Vec::new();
        let plan = {
            let values = self.values_read();
            for info in inner.macs.clone() {
                inner.order(&info.mac, &values, &mut learned);
            }
            inner.plan(&values)
        };
        self.frames.prepare_with(Indexed::new(plan), touched);
        self.purge_retired(&mut inner);
        drop(inner);
        self.write_folds(learned);
        true
    }

    /// Drops the values of closed rows that neither the plan on screen nor
    /// the waiting one lists. Every plan made after a row closed leaves it
    /// out (unless it came back, which un-retires it), so once both do no
    /// frame can bring it back to a cell.
    fn purge_retired(&self, inner: &mut Inner) {
        if inner.retired.is_empty() {
            return;
        }
        let held = self.frames.holding(inner.retired.iter().copied());
        if held.len() == inner.retired.len() {
            return;
        }
        let mut values = self.values_write();
        inner.retired.retain(|key| {
            let keep = held.contains(key);
            if !keep {
                values.remove(key);
            }
            keep
        });
    }

    /// The next frame, or `None` when nothing changed. Main thread.
    pub fn take_frame(&self) -> Option<Frame> {
        self.frames.take()
    }

    /// What the list shows now (the target of the last frame taken).
    pub fn shown(&self) -> Arc<Indexed> {
        self.frames.shown()
    }

    /// A workspace row's latest value. Main thread, when a cell is
    /// configured: never older than what the store holds.
    pub fn value(&self, key: RowKey) -> Option<RowValue> {
        self.values_read().get(&key).cloned()
    }

    /// Whether the store writes to disk (false: [`Self::in_memory`]).
    pub fn persistent(&self) -> bool {
        self.disk.is_some()
    }

    /// Waits until every change so far is on disk.
    pub fn flush(&self) {
        if let Some(disk) = &self.disk {
            disk.flush();
        }
    }

    /// Sign-out: empties the store and its disk. The list empties on the
    /// next frame like any other change (its batch deletes every section on
    /// screen); until the main thread takes it, the rows on screen keep
    /// their values. Keys stay stable: a key never names another row for
    /// the store's life.
    pub fn clear(&self) {
        let mut inner = lock(&self.inner);
        let old = std::mem::take(&mut *inner);
        let mut retired = old.retired;
        retired.extend(self.values_read().keys().copied());
        *inner = Inner {
            interner: old.interner,
            version: old.version,
            plan_version: old.plan_version + 1,
            retired,
            ..Inner::default()
        };
        let empty = Plan { version: inner.plan_version, sections: Vec::new() };
        self.frames.prepare_with(Indexed::new(empty), Vec::new());
        self.purge_retired(&mut inner);
        drop(inner);
        if let Some(disk) = &self.disk {
            disk.clear();
        }
    }

    /// The plan built from scratch over the store's inputs (no cached
    /// order), with version 0: what the incremental plan must equal.
    pub fn rebuild(&self) -> Plan {
        let mut inner = lock(&self.inner);
        let values = self.values_read();
        let mut orders = HashMap::with_capacity(inner.macs.len());
        let mut id_buf = String::with_capacity(64);
        for info in inner.macs.clone() {
            let Some(data) = inner.data.get(&info.mac) else { continue };
            let live: Vec<LiveRow> = data
                .live
                .iter()
                .filter_map(|id| {
                    let key =
                        RowKey(inner.interner.get(write_id(&mut id_buf, 'w', &info.mac, id))?);
                    let value = values.get(&key)?;
                    Some(LiveRow {
                        id: id.clone(),
                        resource: value.resource.clone(),
                        title: value.title.clone(),
                        last_activity: value.last_activity,
                    })
                })
                .collect();
            let doc = data.mirror.loaded().then(|| data.mirror.shown());
            orders
                .insert(info.mac.clone(), order::mac_order(&data.session, doc, &live, &data.folds));
        }
        let inner = &mut *inner;
        let sections = build_sections(
            &mut inner.interner,
            &inner.macs,
            &inner.view,
            |mac| orders.get(mac),
            &values,
        );
        Plan { version: 0, sections }
    }
}

fn intern_plan_row(interner: &mut Interner, id: &str, kind: RowKind, depth: u8) -> PlanRow {
    let key = RowKey(interner.key(id));
    let id = interner.text(key.0).cloned().unwrap_or_else(|| Arc::from(id));
    PlanRow { key, id, kind, depth }
}

fn make_section(interner: &mut Interner, kind: SectionKind, rows: Vec<PlanRow>) -> PlanSection {
    let key = SectionKey(interner.key(&format!("s{SEP}{}", kind.id())));
    PlanSection { key, id: Arc::from(kind.id()), kind, rows }
}

fn make_title(interner: &mut Interner, section: SectionKind) -> PlanRow {
    intern_plan_row(interner, &format!("t{SEP}{}", section.id()), RowKind::Title { section }, 0)
}

/// Builds the plan sections directly from borrowed per-Mac orders without cloning `MacOrder`.
fn build_sections<'a>(
    interner: &mut Interner,
    macs: &[MacInfo],
    view: &ViewOptions,
    get_order: impl Fn(&str) -> Option<&'a MacOrder>,
    values: &HashMap<RowKey, RowValue>,
) -> Vec<PlanSection> {
    let mut needs: Vec<((usize, usize), PlanRow)> = Vec::new();
    let mut pinned: Vec<((usize, usize), PlanRow)> = Vec::new();
    let mut workspaces: Vec<PlanRow> = Vec::new();
    let mut id_buf = String::with_capacity(64);
    for (rank, info) in macs.iter().enumerate() {
        if info.state == MacState::Offline
            || view.scope.as_ref().is_some_and(|scope| *scope != info.mac)
        {
            continue;
        }
        let Some(order) = get_order(&info.mac) else { continue };
        let mac: Arc<str> = Arc::from(info.mac.as_str());
        let live = info.state == MacState::Live;
        for (place, id) in order.pinned.iter().enumerate() {
            let row = intern_plan_row(
                interner,
                write_id(&mut id_buf, 'w', &mac, id),
                RowKind::Workspace { mac: mac.clone(), workspace: id.clone() },
                0,
            );
            if live && values.get(&row.key).is_some_and(|v| v.needs_you) {
                needs.push(((rank, order.rows.len() + place), row));
            } else {
                pinned.push(((place, rank), row));
            }
        }
        let mut header_at: Vec<Option<usize>> = vec![None; order.rows.len()];
        workspaces.reserve(order.rows.len());
        for (index, entry) in order.rows.iter().enumerate() {
            match entry {
                Entry::Group { item, name, depth, folded, hidden, .. } => {
                    if *hidden {
                        continue;
                    }
                    if let Some(slot) = header_at.get_mut(index) {
                        *slot = Some(workspaces.len());
                    }
                    let row = intern_plan_row(
                        interner,
                        write_id(&mut id_buf, 'g', &mac, item),
                        RowKind::GroupHeader {
                            mac: mac.clone(),
                            group: item.clone(),
                            name: name.clone(),
                            folded: *folded,
                            members: 0,
                        },
                        *depth,
                    );
                    workspaces.push(row);
                }
                Entry::Workspace { id, depth, hidden, group } => {
                    let row_str = write_id(&mut id_buf, 'w', &mac, id);
                    let key = RowKey(interner.key(row_str));
                    if live && values.get(&key).is_some_and(|v| v.needs_you) {
                        let text =
                            interner.text(key.0).cloned().unwrap_or_else(|| Arc::from(row_str));
                        needs.push((
                            (rank, index),
                            PlanRow {
                                key,
                                id: text,
                                kind: RowKind::Workspace {
                                    mac: mac.clone(),
                                    workspace: id.clone(),
                                },
                                depth: 0,
                            },
                        ));
                        continue;
                    }
                    if let Some(group_idx) = *group
                        && let Some(&Some(at)) = header_at.get(group_idx)
                        && let Some(RowKind::GroupHeader { members, .. }) =
                            workspaces.get_mut(at).map(|r| &mut r.kind)
                    {
                        *members += 1;
                    }
                    if !hidden {
                        let text =
                            interner.text(key.0).cloned().unwrap_or_else(|| Arc::from(row_str));
                        workspaces.push(PlanRow {
                            key,
                            id: text,
                            kind: RowKind::Workspace { mac: mac.clone(), workspace: id.clone() },
                            depth: *depth,
                        });
                    }
                }
            }
        }
    }
    needs.sort_by_key(|(place, _)| *place);
    pinned.sort_by_key(|(place, _)| *place);
    let mut sections = Vec::with_capacity(3);
    let has_needs = !needs.is_empty();
    let has_pinned = !pinned.is_empty();
    if has_needs {
        let mut rows = Vec::with_capacity(needs.len() + 1);
        rows.push(make_title(interner, SectionKind::NeedsYou));
        rows.extend(needs.into_iter().map(|(_, row)| row));
        sections.push(make_section(interner, SectionKind::NeedsYou, rows));
    }
    if has_pinned {
        let mut rows = Vec::with_capacity(pinned.len() + 1);
        rows.push(make_title(interner, SectionKind::Pinned));
        rows.extend(pinned.into_iter().map(|(_, row)| row));
        sections.push(make_section(interner, SectionKind::Pinned, rows));
    }
    if !workspaces.is_empty() {
        let mut rows = Vec::with_capacity(workspaces.len() + 1);
        if has_needs || has_pinned || view.other_sections_shown {
            rows.push(make_title(interner, SectionKind::Workspaces));
        }
        rows.extend(workspaces);
        sections.push(make_section(interner, SectionKind::Workspaces, rows));
    }
    sections
}
