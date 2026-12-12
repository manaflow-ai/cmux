//! The Workspaces list's store and plan for the phone, behind the DEV switch
//! `workspaces.liveStructure` (cmux-next-ios I40 step P3). The engine is
//! `cmux-mobile-workspaces-list`; this module only binds it. This doc is the
//! contract for the Swift list.
//!
//! # What it replaces
//!
//! Today the list works its order, Needs You, Pinned, folds and the
//! diff out in Swift, on the main thread, from the Mac tree. The DEV switch
//! `workspaces.liveStructure` (`DevSwitch+WorkspacesLiveStructure.swift`,
//! values `off` and `on`, step P1b) takes a third value, `rust`: the list
//! hands every input to one [`WorkspacesListStore`] per signed-in account and
//! draws only what [`WorkspacesListStore::take_frame`] returns. Swift keeps no
//! order, no diff and no copy of a row's value. `off` and `on` stay as they
//! are, so the three lanes compare in one build.
//!
//! # Threads
//!
//! - **One serial background queue** (the "ingest queue") makes every call
//!   that feeds the store: [`set_macs`](WorkspacesListStore::set_macs),
//!   [`load_doc`](WorkspacesListStore::load_doc),
//!   [`apply_doc_batch`](WorkspacesListStore::apply_doc_batch),
//!   [`reset_rows`](WorkspacesListStore::reset_rows),
//!   [`upsert_rows`](WorkspacesListStore::upsert_rows),
//!   [`remove_rows`](WorkspacesListStore::remove_rows),
//!   [`set_fold`](WorkspacesListStore::set_fold),
//!   [`fold`](WorkspacesListStore::fold) (a read, but it waits for a
//!   `prepare` in progress),
//!   [`set_view`](WorkspacesListStore::set_view), then
//!   [`prepare`](WorkspacesListStore::prepare) once after a run of them (one
//!   `prepare` per queue drain, not per call: a burst costs one plan).
//! - **Main thread**, once per display frame (a `CADisplayLink`, or the
//!   next run-loop turn after `prepare` answered `true`):
//!   [`take_frame`](WorkspacesListStore::take_frame), then
//!   [`row`](WorkspacesListStore::row) / [`value`](WorkspacesListStore::value)
//!   as cells are configured. These never wait on planning or on disk: they
//!   take the frame mailbox's lock and the value table's read lock only
//!   (ingest write-locks the table only to insert a batch's finished values).
//! - `open` and `clear` run on the ingest queue; `flush` blocks until
//!   the disk caught up (sign-out, background task expiry).
//!
//! # Applying a frame
//!
//! A [`ListFrame`] is the step from what the list shows (`base`, the
//! version of the last frame taken) to `version`. Apply every frame you take,
//! in order, on the main thread:
//!
//! 1. Keep the new [`ListSection`]s as the data source's model (they are
//!    what `numberOfSections` / `numberOfItemsInSection` / `cellForItemAt`
//!    read from here on).
//! 2. If `structure` is not empty, run one `performBatchUpdates` with it,
//!    animated: `deleteSections`, `insertSections`, `moveSection`,
//!    `deleteItems`, `insertItems`, `moveItem`, exactly as given. Deleted
//!    items and section and item move sources are old index paths; inserted
//!    items and move destinations are new ones; the rows of an inserted or
//!    deleted section are not listed (UIKit's rules; the engine's tests replay
//!    every batch under them). Every structural change animates; nothing waits
//!    for a previous animation: a frame taken mid-animation retargets the
//!    rows from where they are going.
//! 3. After the batch (not inside its updates block), for each
//!    [`ListValueChange`] reconfigure the cell at its `at` (a new index path)
//!    **without** animation: `reconfigureItems` inside
//!    `UIView.performWithoutAnimation`, or configure the visible cell in
//!    place. When `height_changed`, invalidate that item's layout so it
//!    measures again. A row the batch moves and whose value changed is in
//!    both (a move does not redraw a cell); a row the batch inserts, itself
//!    or with its section (a row going into a new Needs You section), is
//!    never listed here: it configures fresh.
//! 4. Keep the viewport: before applying, note the first fully visible row's
//!    key and its offset from the top; after, scroll so that row sits at the
//!    same offset (unless the person is at the top, where the list stays at
//!    the top). A change outside the viewport never moves what is read.
//!
//! A cell reads its row by key ([`row`](WorkspacesListStore::row)) and its
//! value with [`value`](WorkspacesListStore::value) when it is configured, so
//! it always shows the newest value the store holds: never an older one
//! than the frame it came with. A key is stable for the store's life and
//! never names another row; use it as the diffable/cell identity and the
//! height cache key.
//!
//! # Inputs
//!
//! - **Macs** ([`set_macs`](WorkspacesListStore::set_macs)): every Mac the
//!   list shows, in the app's Mac order, with its daemon session id (its
//!   sidebar document's machine section is `sec_m_<session>`) and link state.
//!   [`ListMacState::Cached`] lists the last rows the phone saw in their last
//!   order and puts none in Needs You (a cached "needs you" may be false);
//!   [`ListMacState::Offline`] lists nothing (the app draws its fold line).
//! - **Document** ([`load_doc`](WorkspacesListStore::load_doc)): the Mac's
//!   `sidebar.get` reply bytes as they came (`{"result": doc}` or the bare
//!   document). Today's link reloads the whole document; the store diffs it.
//! - **Deltas** ([`apply_doc_batch`](WorkspacesListStore::apply_doc_batch)):
//!   one `session.events` item, the bytes as they came. Its `sidebar_item`,
//!   `sidebar_section` and `sidebar_doc` `state_upsert`s apply in place, other
//!   resources are skipped. When the reply says `refetch`, read `sidebar.get`
//!   and `load_doc` it. (The phone cannot open `session.events` yet: hostd's
//!   phone allowlist does not list it. Until it does, `load_doc` is the path.)
//! - **Rows** ([`reset_rows`](WorkspacesListStore::reset_rows) with the
//!   Mac's whole live list in its live order;
//!   [`upsert_rows`](WorkspacesListStore::upsert_rows) for rows that changed
//!   or arrived; [`remove_rows`](WorkspacesListStore::remove_rows) for rows
//!   that closed). A row is keyed by the app's workspace id; `resource` is
//!   its daemon workspace id (the `workspace_id` the sidebar document's
//!   references name), and `payload` is whatever Swift needs to draw the
//!   cell (an encoded row model): the store keeps it, versions it and hands
//!   it back, but never reads it.
//! - **Folds** ([`set_fold`](WorkspacesListStore::set_fold)): the phone's own
//!   fold of a group; never sent to the Mac. A group the phone has not seen
//!   takes the Mac's fold once; after that the phone's fold wins.
//! - **View** ([`set_view`](WorkspacesListStore::set_view)): the Mac filter
//!   (`scope`), and whether the app draws other sections (an offline Mac's
//!   fold line) so the Workspaces title stays.
//!
//! # Order
//!
//! Outside Needs You the list is the Mac sidebar's order, worked out by the
//! Mac's own engine (`cmux-layout-reducer`'s view, projection and group
//! sorts) over the Mac's document: Pinned first (across Macs by place, then
//! Mac order), then each Mac's loose workspaces and groups in document
//! order, group members in the group's sort, a folded group's members not
//! listed. Needs You lists each live Mac's rows that need you, in their
//! sidebar place, Mac after Mac; a row in Needs You is listed only there
//! (a move between sections when it leaves).
//!
//! # Disk
//!
//! [`WorkspacesListStore::open`] reads the store's directory (one per
//! account, in the app's caches) and paints the last list at once: every Mac
//! cached, so nothing in Needs You until its link is live again. Every
//! change is written behind, in batches, on a writer thread of its own, as
//! versioned records: an older value never replaces a newer one, and a torn
//! write loses at most the batch it was writing. A write that fails (a full
//! disk) leaves no torn bytes for later records to land behind: the writer's
//! next batch rewrites the whole log from memory. A record too large to read
//! back is written as a removal, so the disk never serves an older value in
//! its place. [`clear`](WorkspacesListStore::clear) (sign-out) empties memory
//! and disk, and the list empties on the next frame: a frame whose batch
//! deletes every section on screen, applied like any other (the rows on
//! screen keep their values until it is taken). Keys stay stable across
//! `clear`.

use std::sync::Arc;

use cmux_mobile_workspaces_list::diff::{IndexPath, StructureChange};
use cmux_mobile_workspaces_list::frames::{Frame, Indexed};
use cmux_mobile_workspaces_list::plan::{PlanRow, RowKey, RowKind, SectionKind};
use cmux_mobile_workspaces_list::store::{DocReply, MacInfo, MacState, ViewOptions, WorkspacesList};
use cmux_mobile_workspaces_list::value::{RowInput, RowValue};

/// A Mac's link, as the list reads it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ListMacState {
    /// Every row as the Mac has it now.
    Live,
    /// The last rows the phone saw, in their last order; nothing in Needs You.
    Cached,
    /// Not listed (the app draws its fold line).
    Offline,
}

impl From<ListMacState> for MacState {
    fn from(state: ListMacState) -> Self {
        match state {
            ListMacState::Live => MacState::Live,
            ListMacState::Cached => MacState::Cached,
            ListMacState::Offline => MacState::Offline,
        }
    }
}

/// One Mac the list shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListMac {
    /// The phone's Mac id.
    pub mac: String,
    /// The Mac daemon's session (registry) id.
    pub session: String,
    pub state: ListMacState,
}

/// What a document load or batch did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListDocReply {
    /// The store holds the change (or already did).
    pub ok: bool,
    /// The batch does not follow the document held: read `sidebar.get` and
    /// [`WorkspacesListStore::load_doc`] it.
    pub refetch: bool,
    /// The document revision the store holds now.
    pub revision: u64,
    /// Why it failed (bad JSON); the store kept what it had.
    pub error: Option<String>,
}

impl From<DocReply> for ListDocReply {
    fn from(reply: DocReply) -> Self {
        ListDocReply { ok: reply.ok, refetch: reply.refetch, revision: reply.revision, error: reply.error }
    }
}

/// One workspace row's input.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ListRowInput {
    /// The app's workspace id (unique within its Mac).
    pub id: String,
    /// The daemon's workspace id, the one the sidebar document names; `None`
    /// before the Mac reported one (listed last, in live order).
    pub resource: Option<String>,
    pub needs_you: bool,
    /// Its title (a group sorted by name orders by it).
    pub title: String,
    /// Seconds since 1970 of its last activity (a group sorted by recent
    /// orders by it).
    pub last_activity: Option<f64>,
    /// The cell's layout class: a change means the cell may draw taller or
    /// shorter (the value lane says `height_changed`).
    pub shape: u8,
    /// Whatever Swift draws the cell from; kept, versioned, handed back,
    /// never read.
    pub payload: Vec<u8>,
}

impl From<ListRowInput> for RowInput {
    fn from(row: ListRowInput) -> Self {
        RowInput {
            id: row.id,
            resource: row.resource,
            needs_you: row.needs_you,
            title: row.title,
            last_activity: row.last_activity,
            shape: row.shape,
            payload: row.payload,
        }
    }
}

/// A workspace row's newest value.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ListRowValue {
    /// Grows with every change the store takes (any row): a cell that drew
    /// version `v` and reads `v` again needs no redraw.
    pub version: u64,
    pub needs_you: bool,
    pub title: String,
    pub last_activity: Option<f64>,
    pub shape: u8,
    pub payload: Vec<u8>,
}

impl From<RowValue> for ListRowValue {
    fn from(value: RowValue) -> Self {
        ListRowValue {
            version: value.version,
            needs_you: value.needs_you,
            title: value.title.to_string(),
            last_activity: value.last_activity,
            shape: value.shape,
            payload: value.payload.to_vec(),
        }
    }
}

/// What the list shows besides the Macs.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ListView {
    /// List only this Mac (the Mac filter); `None` lists every Mac.
    pub scope: Option<String>,
    /// The app draws other sections (an offline Mac's fold line): the
    /// Workspaces title stays even with Needs You and Pinned empty.
    pub other_sections_shown: bool,
}

/// Which section a section is. They come in this order, each only when it
/// lists a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum ListSectionKind {
    NeedsYou,
    Pinned,
    Workspaces,
}

impl From<SectionKind> for ListSectionKind {
    fn from(kind: SectionKind) -> Self {
        match kind {
            SectionKind::NeedsYou => ListSectionKind::NeedsYou,
            SectionKind::Pinned => ListSectionKind::Pinned,
            SectionKind::Workspaces => ListSectionKind::Workspaces,
        }
    }
}

/// What a row is.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ListRowKind {
    /// The section's title ("Needs You", "Pinned", "Workspaces"): first in
    /// its section.
    Title { section: ListSectionKind },
    /// A workspace: `mac` the phone's Mac id, `workspace` the app's
    /// workspace id. Its value: [`WorkspacesListStore::value`].
    Workspace { mac: String, workspace: String },
    /// A group's header: `group` its sidebar document item id, `folded` on
    /// this phone, `members` its workspaces listed under it (shown or folded
    /// away; not the ones in Needs You).
    GroupHeader { mac: String, group: String, name: String, folded: bool, members: u32 },
}

/// One row of a section.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListRow {
    /// Stable for the store's life, never reused: the cell's identity.
    pub key: u64,
    /// Group levels above it (0: a title, a loose row, a top-level group).
    pub depth: u8,
    pub kind: ListRowKind,
}

/// One section: what the data source reads for it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListSection {
    /// Stable for the store's life.
    pub key: u64,
    pub kind: ListSectionKind,
    /// Row keys in order (the row itself: [`WorkspacesListStore::row`]).
    pub rows: Vec<u64>,
}

/// An index path.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Record)]
pub struct ListIndexPath {
    pub section: u32,
    pub item: u32,
}

impl From<IndexPath> for ListIndexPath {
    fn from(at: IndexPath) -> Self {
        ListIndexPath { section: at.section, item: at.item }
    }
}

/// One moved item: `from` an old index path, `to` a new one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ListItemMove {
    pub from: ListIndexPath,
    pub to: ListIndexPath,
}

/// One moved section: `from` its old index, `to` its new one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ListSectionMove {
    pub from: u32,
    pub to: u32,
}

/// The animated batch: one `performBatchUpdates`, under UIKit's rules.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ListStructure {
    /// Old section indexes.
    pub deleted_sections: Vec<u32>,
    /// New section indexes.
    pub inserted_sections: Vec<u32>,
    pub moved_sections: Vec<ListSectionMove>,
    /// Old index paths.
    pub deleted_items: Vec<ListIndexPath>,
    /// New index paths.
    pub inserted_items: Vec<ListIndexPath>,
    pub moved_items: Vec<ListItemMove>,
}

impl From<StructureChange> for ListStructure {
    fn from(change: StructureChange) -> Self {
        ListStructure {
            deleted_sections: change.deleted_sections,
            inserted_sections: change.inserted_sections,
            moved_sections: change
                .moved_sections
                .into_iter()
                .map(|(from, to)| ListSectionMove { from, to })
                .collect(),
            deleted_items: change.deleted_items.into_iter().map(ListIndexPath::from).collect(),
            inserted_items: change.inserted_items.into_iter().map(ListIndexPath::from).collect(),
            moved_items: change
                .moved_items
                .into_iter()
                .map(|(from, to)| ListItemMove { from: from.into(), to: to.into() })
                .collect(),
        }
    }
}

/// A row that changed in place: reconfigure it without animation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ListValueChange {
    /// Its index path after the frame.
    pub at: ListIndexPath,
    pub key: u64,
    /// The cell may draw taller or shorter: measure it again.
    pub height_changed: bool,
}

/// One display frame's change. See the module docs, "Applying a frame".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListFrame {
    /// The version the list showed before (the last frame's `version`).
    pub base: u64,
    /// The version it shows after.
    pub version: u64,
    /// What the data source reads from now on.
    pub sections: Vec<ListSection>,
    /// The animated batch; empty when nothing came, went or moved.
    pub structure: ListStructure,
    /// Rows to reconfigure in place, unanimated, at their new index paths.
    pub values: Vec<ListValueChange>,
}

fn sections(target: &Indexed) -> Vec<ListSection> {
    target
        .plan
        .sections
        .iter()
        .map(|section| ListSection {
            key: section.key.0,
            kind: section.kind.into(),
            rows: section.rows.iter().map(|row| row.key.0).collect(),
        })
        .collect()
}

fn list_row(row: &PlanRow) -> ListRow {
    let kind = match &row.kind {
        RowKind::Title { section } => ListRowKind::Title { section: (*section).into() },
        RowKind::Workspace { mac, workspace } => {
            ListRowKind::Workspace { mac: mac.to_string(), workspace: workspace.to_string() }
        }
        RowKind::GroupHeader { mac, group, name, folded, members } => ListRowKind::GroupHeader {
            mac: mac.to_string(),
            group: group.to_string(),
            name: name.to_string(),
            folded: *folded,
            members: *members,
        },
    };
    ListRow { key: row.key.0, depth: row.depth, kind }
}

fn list_frame(frame: Frame) -> ListFrame {
    ListFrame {
        base: frame.base,
        version: frame.target.plan.version,
        sections: sections(&frame.target),
        structure: frame.structure.into(),
        values: frame
            .values
            .into_iter()
            .map(|change| ListValueChange {
                at: change.at.into(),
                key: change.key.0,
                height_changed: change.height_changed,
            })
            .collect(),
    }
}

/// Why the store could not open its directory.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum WorkspacesListError {
    #[error("{message}")]
    Disk { message: String },
}

/// One account's Workspaces list. See the module docs for which thread calls
/// what.
#[derive(uniffi::Object)]
pub struct WorkspacesListStore {
    store: WorkspacesList,
}

#[uniffi::export]
impl WorkspacesListStore {
    /// The store kept in `directory` (created if missing), painting the last
    /// list at once with every Mac cached. Take the first frame with
    /// [`Self::current`].
    #[uniffi::constructor]
    pub fn open(directory: String) -> Result<Arc<Self>, WorkspacesListError> {
        let store = WorkspacesList::open(std::path::Path::new(&directory))
            .map_err(|error| WorkspacesListError::Disk { message: error.to_string() })?;
        Ok(Arc::new(WorkspacesListStore { store }))
    }

    /// A store kept only in memory (a phone whose disk failed; previews).
    #[uniffi::constructor]
    pub fn in_memory() -> Arc<Self> {
        Arc::new(WorkspacesListStore { store: WorkspacesList::in_memory() })
    }

    /// The Macs the list shows, in the app's order, with their link state.
    pub fn set_macs(&self, macs: Vec<ListMac>) {
        self.store.set_macs(
            macs.into_iter()
                .map(|mac| MacInfo { mac: mac.mac, session: mac.session, state: mac.state.into() })
                .collect(),
        );
    }

    /// The Mac's whole sidebar document: a `sidebar.get` reply's bytes.
    pub fn load_doc(&self, mac: String, reply: Vec<u8>) -> ListDocReply {
        self.store.load_doc(&mac, &reply).into()
    }

    /// One `session.events` item of the Mac's daemon, as it came.
    pub fn apply_doc_batch(&self, mac: String, batch: Vec<u8>) -> ListDocReply {
        self.store.apply_doc_batch(&mac, &batch).into()
    }

    /// The Mac's whole live list in its live order: rows not in it closed.
    pub fn reset_rows(&self, mac: String, rows: Vec<ListRowInput>) {
        self.store.reset_rows(&mac, rows.into_iter().map(RowInput::from).collect());
    }

    /// Rows that changed or arrived.
    pub fn upsert_rows(&self, mac: String, rows: Vec<ListRowInput>) {
        self.store.upsert_rows(&mac, rows.into_iter().map(RowInput::from).collect());
    }

    /// Rows that closed (the app's workspace ids).
    pub fn remove_rows(&self, mac: String, ids: Vec<String>) {
        self.store.remove_rows(&mac, ids);
    }

    /// The person folded or opened a group on this phone.
    pub fn set_fold(&self, mac: String, group: String, folded: bool) {
        self.store.set_fold(&mac, &group, folded);
    }

    /// A group's fold on this phone (`None`: a group the list has not seen).
    /// Ingest queue: it waits for a `prepare` in progress. A cell reads the
    /// fold it draws from its row (`GroupHeader.folded`).
    pub fn fold(&self, mac: String, group: String) -> Option<bool> {
        self.store.fold(&mac, &group)
    }

    /// The Mac filter and whether other sections show.
    pub fn set_view(&self, view: ListView) {
        self.store
            .set_view(ViewOptions { scope: view.scope, other_sections_shown: view.other_sections_shown });
    }

    /// Plans what the ingests since the last call changed (ingest queue,
    /// once per drain). `true` when a frame is waiting: ask the main thread
    /// for one on its next display frame.
    pub fn prepare(&self) -> bool {
        self.store.prepare()
    }

    /// The next frame, or `None` when nothing changed. Main thread, at most
    /// once per display frame.
    pub fn take_frame(&self) -> Option<ListFrame> {
        self.store.take_frame().map(list_frame)
    }

    /// What the list shows now, as a frame from nothing (first paint, or
    /// after the list was rebuilt): `structure` and `values` are empty; load
    /// `sections` with no animation.
    pub fn current(&self) -> ListFrame {
        let shown = self.store.shown();
        ListFrame {
            base: shown.plan.version,
            version: shown.plan.version,
            sections: sections(&shown),
            structure: ListStructure::default(),
            values: Vec::new(),
        }
    }

    /// A row the list shows now, by key; `None` for a key it does not list.
    pub fn row(&self, key: u64) -> Option<ListRow> {
        let shown = self.store.shown();
        let at = shown.index.get(&RowKey(key))?;
        shown.plan.row(*at).map(list_row)
    }

    /// The rows of a section the list shows now, in order (one call per
    /// section instead of one per row).
    pub fn rows(&self, section: u32) -> Vec<ListRow> {
        let shown = self.store.shown();
        shown
            .plan
            .sections
            .get(section as usize)
            .map(|s| s.rows.iter().map(list_row).collect())
            .unwrap_or_default()
    }

    /// A workspace row's newest value (when its cell is configured).
    pub fn value(&self, key: u64) -> Option<ListRowValue> {
        self.store.value(RowKey(key)).map(ListRowValue::from)
    }

    /// Blocks until every change so far is on disk.
    pub fn flush(&self) {
        self.store.flush();
    }

    /// Sign-out: empties the store and its disk. The list empties on the
    /// next frame (its batch deletes every section on screen). Ingest queue.
    pub fn clear(&self) {
        self.store.clear();
    }

    /// Whether the store writes to disk.
    pub fn persistent(&self) -> bool {
        self.store.persistent()
    }
}

#[cfg(test)]
#[path = "workspaces_list_tests.rs"]
mod tests;
