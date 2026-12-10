//! `list-workspaces` pages from one snapshot (`list-workspaces-snapshot-v1`).
//!
//! A `limit` page is cut by position from the live tree (list_workspaces_page.rs), so a
//! workspace added, closed or moved between two page requests skips or repeats a row in the
//! list the client joins. With `snapshot: true` on its first page, the daemon takes one copy of
//! the state (`Mux::tree_state_and_decorations`) with its sidebar order, registry identity,
//! terminal revision and tree revision, and cuts that page and every later one that names the
//! snapshot's id (`snapshot: "<id>"`) from the copy: the pages join into the tree as it was when
//! the first page was read, with no gap and no repeat. Each page says `snapshot` and
//! `page_tree_revision`; the first page also says the delta cursor (`epoch`, `seq`) that a
//! `since` catch-up after the last page starts from (list_workspaces_delta.rs), for what changed
//! after the snapshot.
//!
//! One snapshot per connection, held on its writer: a new one replaces it, and it goes when its
//! last page is served, when the connection closes, or [`SNAPSHOT_IDLE`] after its last use. A
//! page that names a snapshot the connection does not hold answers `snapshot_expired`, and the
//! client starts again from the first page. A remote device that must not see some workspaces
//! (incognito_remote.rs) is answered as before, with no snapshot.
//!
//! The pages are in sidebar order; the whole tree the delta ring reads is in session order
//! (sidebar_doc_order.rs). So the catch-up after the pages never carries the ring's `order`: it
//! carries the sidebar order as it is then, and only when it is not the order the pages had
//! ([`catch_up_order`]). A client that sorted its pages by the ring's `order` held the Mac's rows
//! in the wrong order after any add, close or move, and missed a move the document alone made
//! (a group move).

use super::*;
use crate::TreeDecorations;
use crate::panic_free::RecoverPoison as _;
use crate::workspace_delta::DeltaCursor;
use std::sync::LazyLock;

/// `snapshot` on `list-workspaces` with `limit`: every page of one read cut from one copy of
/// the tree.
pub const LIST_WORKSPACES_SNAPSHOT_CAPABILITY: &str = "list-workspaces-snapshot-v1";

/// How long a snapshot stays after its last page request.
pub(crate) const SNAPSHOT_IDLE: Duration = Duration::from_secs(60);

/// `snapshot` on `list-workspaces`: `true` to take one (the first page), or the id the first
/// page named (every later page). `false` asks for none.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(untagged)]
pub(crate) enum SnapshotParam {
    Start(bool),
    Id(String),
}

impl SnapshotParam {
    /// Whether the request reads pages of a snapshot (`false` reads the live tree, as before).
    pub(crate) fn asks(&self) -> bool {
        !matches!(self, Self::Start(false))
    }
}

/// The state one read's pages are cut from.
struct ListSnapshot {
    id: String,
    state: State,
    decorations: TreeDecorations,
    /// The indices in `state.workspaces` of every workspace, in sidebar order.
    order: Vec<usize>,
    registry_id: String,
    generation: String,
    terminal_revision: u64,
    /// The daemon's tree revision, read before the copy: a change that lands while the copy is
    /// taken moves the daemon past it.
    tree_revision: String,
    cursor: DeltaCursor,
    used_at: Instant,
}

/// A connection's snapshot (at most one), on its writer (message_writer.rs).
#[derive(Default)]
pub(crate) struct ListSnapshots {
    held: Mutex<Option<ListSnapshot>>,
    /// The delta cursor the connection's last snapshot gave, and the digest of the ids its pages
    /// have, in their order: what the catch-up from that cursor compares the order now with.
    pages_order: Mutex<Option<(DeltaCursor, u64)>>,
    /// In the expiry sweep's list.
    swept: AtomicBool,
}

impl ListSnapshots {
    /// Drops the snapshot (the connection closed).
    pub(crate) fn clear(&self) {
        drop(self.held.lock().recover_poison().take());
        drop(self.pages_order.lock().recover_poison().take());
    }

    /// Whether a snapshot is held.
    #[cfg(test)]
    pub(crate) fn holds(&self) -> bool {
        self.held.lock().recover_poison().is_some()
    }

    /// Drops the snapshot when it is past [`SNAPSHOT_IDLE`] at `now`. True when none is left.
    fn expire(&self, now: Instant) -> bool {
        let mut held = self.held.lock().recover_poison();
        if held
            .as_ref()
            .is_some_and(|snapshot| now.duration_since(snapshot.used_at) >= SNAPSHOT_IDLE)
        {
            drop(held.take());
        }
        held.is_none()
    }
}

/// The snapshots that may expire while their connection is idle: a thread wakes every quarter
/// of [`SNAPSHOT_IDLE`] while any is held, drops those past it, and ends when none is left.
struct Sweep {
    held: Mutex<Vec<Weak<ListSnapshots>>>,
    running: AtomicBool,
}

static SWEEP: LazyLock<Sweep> =
    LazyLock::new(|| Sweep { held: Mutex::new(Vec::new()), running: AtomicBool::new(false) });

fn sweep_later(snapshots: &Arc<ListSnapshots>) {
    let mut held = SWEEP.held.lock().recover_poison();
    if !snapshots.swept.swap(true, Ordering::AcqRel) {
        held.push(Arc::downgrade(snapshots));
    }
    if SWEEP.running.swap(true, Ordering::AcqRel) {
        return;
    }
    drop(held);
    let started =
        std::thread::Builder::new().name("cmux-list-snapshot-expiry".into()).spawn(|| {
            loop {
                std::thread::park_timeout(SNAPSHOT_IDLE / 4);
                let now = Instant::now();
                let mut held = SWEEP.held.lock().recover_poison();
                held.retain(|weak| {
                    let Some(snapshots) = weak.upgrade() else { return false };
                    let empty = snapshots.expire(now);
                    if empty {
                        snapshots.swept.store(false, Ordering::Release);
                    }
                    !empty
                });
                if held.is_empty() {
                    SWEEP.running.store(false, Ordering::Release);
                    return;
                }
            }
        });
    if started.is_err() {
        // No sweep: the snapshot still goes after its last page, with its connection, or at
        // the connection's next page request past its age.
        SWEEP.running.store(false, Ordering::Release);
    }
}

/// `{"snapshot_expired": true}`: the connection holds no snapshot by that id (it expired, the
/// connection is a new one, or a newer read replaced it). The client reads again from the first
/// page.
fn expired_reply() -> Value {
    json!({"snapshot_expired": true, "workspaces": [], "total": 0})
}

impl ListSnapshot {
    fn take(mux: &Mux, now: Instant) -> anyhow::Result<Self> {
        // As with `known` and `since`: a branch switch reaches the tree through the background
        // refresh.
        mux.revalidate_git_heads();
        // Before the copy: a cursor or a revision older than the copy is a superset of what
        // changed after it.
        let cursor =
            mux.workspace_delta.cursor(|| mux.tree_revision(), || list_workspaces_reply(mux))?;
        let tree_revision = mux.tree_revision();
        let order = SidebarOrder::read(mux)?;
        let (state, decorations) = mux.tree_state_and_decorations();
        let (order, _) = order.page(&state, 0, usize::MAX, None);
        let (registry_id, generation) = mux.registry_identity();
        Ok(Self {
            id: crate::workspace_delta::random_epoch(),
            state,
            decorations,
            order,
            registry_id,
            generation,
            terminal_revision: mux.terminal_registry_revision()?,
            tree_revision,
            cursor,
            used_at: now,
        })
    }

    /// The ids of this snapshot's rows, in the order its pages have.
    fn ids_in_order(&self) -> Vec<WorkspaceId> {
        self.order
            .iter()
            .filter_map(|index| self.state.workspaces.get(*index).map(|workspace| workspace.id))
            .collect()
    }

    /// The page of this snapshot from `after`: at most `limit` rows and
    /// [`LIST_WORKSPACES_PAGE_BYTES`] of them (at least one). True with it when it holds every
    /// workspace.
    fn page(
        &self,
        limit: usize,
        after: usize,
        shape: tree_json::RowShape,
        first: bool,
    ) -> (Value, bool) {
        let total = self.order.len();
        let from = after.min(total);
        let to = from.saturating_add(limit).min(total);
        let (mut reply, taken) = tree_json::workspaces_json_at(
            &self.state,
            &self.decorations,
            self.order.get(from..to).unwrap_or_default(),
            total,
            LIST_WORKSPACES_PAGE_BYTES,
            shape,
        );
        let next = from.saturating_add(taken);
        if next < total {
            reply.set("next", json!(next));
        }
        reply.set("registry_id", json!(self.registry_id));
        reply.set("generation", json!(self.generation));
        reply.set("terminal_revision", json!(self.terminal_revision));
        reply.set("snapshot", json!(self.id));
        reply.set("page_tree_revision", json!(self.tree_revision));
        if first {
            reply.set("epoch", json!(self.cursor.epoch));
            reply.set("seq", json!(self.cursor.seq));
        }
        (reply, from == 0 && taken == total)
    }
}

/// A `list-workspaces` page with `snapshot` for a client that sees every workspace: with
/// `true`, a new snapshot (replacing the connection's) and its page from `after`; with an id,
/// the page of the connection's snapshot by that id, or `snapshot_expired`. The snapshot goes
/// once a page reaches its end. True with the reply when it holds every workspace.
pub(in crate::server) fn list_workspaces_snapshot_page(
    mux: &Mux,
    snapshots: &Arc<ListSnapshots>,
    snapshot: &SnapshotParam,
    limit: usize,
    after: usize,
    shape: tree_json::RowShape,
) -> anyhow::Result<(Value, bool)> {
    let now = Instant::now();
    let mut held = snapshots.held.lock().recover_poison();
    let first = match snapshot {
        SnapshotParam::Start(_) => {
            // The old copy goes before the new one is taken: one per connection at a time.
            drop(held.take());
            let taken = ListSnapshot::take(mux, now)?;
            *snapshots.pages_order.lock().recover_poison() =
                Some((taken.cursor.clone(), order_digest(&taken.ids_in_order())));
            *held = Some(taken);
            true
        }
        SnapshotParam::Id(id) => {
            let Some(current) = held.as_ref().filter(|current| current.id == *id) else {
                return Ok((expired_reply(), false));
            };
            if now.duration_since(current.used_at) >= SNAPSHOT_IDLE {
                drop(held.take());
                return Ok((expired_reply(), false));
            }
            false
        }
    };
    let Some(current) = held.as_mut() else { return Ok((expired_reply(), false)) };
    current.used_at = now;
    let (reply, whole) = current.page(limit, after, shape, first);
    if reply.get("next").is_none() {
        drop(held.take());
    } else {
        drop(held);
        sweep_later(snapshots);
    }
    Ok((reply, whole))
}

fn order_digest(ids: &[WorkspaceId]) -> u64 {
    use std::hash::{Hash as _, Hasher as _};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    ids.hash(&mut hasher);
    hasher.finish()
}

/// Makes the `order` of a catch-up (`list-workspaces {since, limit}`, a `delta` reply) the order
/// the connection's pages have: the sidebar order now, and only when it is not the order the
/// pages of the snapshot that gave `since` had. The ring's own `order` (the session order of the
/// whole tree, set when that order changed) never goes out here. A cursor no snapshot of this
/// connection gave gets the order every time.
///
/// The order is read after the tree the delta was cut from, so it may name a workspace made
/// since (the client holds no such row and skips it) or miss one closed since (the client keeps
/// that row after the ordered ones): the reply's `tree_revision` was read before both, so the
/// client's next list reads again.
pub(in crate::server) fn catch_up_order(
    mux: &Mux,
    snapshots: &ListSnapshots,
    since: &DeltaCursor,
    reply: &mut Value,
) -> anyhow::Result<()> {
    let Some(fields) =
        reply.as_object_mut().filter(|fields| fields.get("delta") == Some(&json!(true)))
    else {
        return Ok(());
    };
    let order = SidebarOrder::read(mux)?;
    let ids = mux.with_state(|state| {
        let (indices, _) = order.page(state, 0, usize::MAX, None);
        indices
            .into_iter()
            .filter_map(|index| state.workspaces.get(index).map(|workspace| workspace.id))
            .collect::<Vec<_>>()
    });
    let as_paged = snapshots
        .pages_order
        .lock()
        .recover_poison()
        .as_ref()
        .is_some_and(|(cursor, digest)| cursor == since && *digest == order_digest(&ids));
    if as_paged {
        fields.remove("order");
    } else {
        fields.insert("order".into(), json!(ids));
    }
    Ok(())
}

#[cfg(test)]
#[path = "list_workspaces_snapshot_tests.rs"]
mod list_workspaces_snapshot_tests;
