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
//! after the snapshot. While the snapshot is held the delta ring keeps everything past that
//! cursor (workspace_delta.rs, `DeltaPin`), so a read that took minutes over a dropping link
//! still ends with a catch-up, not with `since_stale` and the whole list read again.
//!
//! The daemon holds the last [`HELD_SNAPSHOTS`] snapshots, each until [`SNAPSHOT_IDLE`] after
//! its last use; a connection that takes a new one drops the one it took before. Serving the
//! last page does not release it: a reader asks several pages at once, so the last one is served
//! while earlier ones are still on the wire, and a reader whose link drops then asks them again
//! from the same snapshot on its next connection. Released on the last page, the snapshot was
//! gone by then and the read started over from the first page. A page that names a snapshot the daemon does not hold answers `snapshot_expired`, and
//! the client starts again from the first page. A remote device that must not see some
//! workspaces (incognito_remote.rs) is answered as before, with no snapshot.
//!
//! A snapshot is named by its id (64 random bits, told only to the connection that asked for
//! it), not by its connection: a page on any connection that names it is cut from it. So a
//! phone reads the pages on a channel of their own (the link's input lane, where they do not
//! wait behind a chat's or a terminal's output), and a phone whose channel a slow relay stalled
//! or whose link changed networks goes on from the page it stopped at on its next connection,
//! instead of from the first: a list of 45 pages over a link that dropped every 30 s never
//! finished from the first (cmux-next-ios link_list_bench.rs).
//!
//! The pages are in sidebar order; the whole tree the delta ring reads is in session order
//! (sidebar_doc_order.rs). So the catch-up after the pages never carries the ring's `order`: it
//! carries the sidebar order as it is then, and only when it is not the order the pages had
//! ([`catch_up_order`]). A client that sorted its pages by the ring's `order` held the Mac's rows
//! in the wrong order after any add, close or move, and missed a move the document alone made
//! (a group move). The order a snapshot's pages had is kept by the cursor it gave
//! ([`PAGE_ORDERS`] of them), whichever connection asks the catch-up: the pages may have been
//! read on another.

use super::*;
use crate::TreeDecorations;
use crate::panic_free::RecoverPoison as _;
use crate::workspace_delta::{DeltaCursor, DeltaPin};
use std::sync::LazyLock;

/// `snapshot` on `list-workspaces` with `limit`: every page of one read cut from one copy of
/// the tree.
pub const LIST_WORKSPACES_SNAPSHOT_CAPABILITY: &str = "list-workspaces-snapshot-v1";

/// How long a snapshot stays after its last page request. Long enough for a reader whose link
/// dropped to dial again and ask its next page: over a relay of 25 KB/s shared with a chat's and
/// a browser's streams a new link's first answer took 27 s, and with 60 s here the snapshot was
/// gone before the next page was asked, so the read started over (link_list_bench, 2026-12-09).
pub(crate) const SNAPSHOT_IDLE: Duration = Duration::from_secs(180);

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

/// How many snapshots the daemon holds at once: the oldest goes for a new one.
pub(crate) const HELD_SNAPSHOTS: usize = 4;

/// The state one read's pages are cut from.
struct ListSnapshot {
    id: String,
    /// The mux it was copied from (its address): a process holds one, a test binary many.
    mux: usize,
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
    /// Keeps the delta ring answering `cursor` while this snapshot is held: what changes while
    /// its pages are read, however much, is in the catch-up after them (workspace_delta.rs).
    _pin: DeltaPin,
    used_at: Mutex<Instant>,
}

impl ListSnapshot {
    /// The ids of this snapshot's rows, in the order its pages have.
    fn ids_in_order(&self) -> Vec<WorkspaceId> {
        self.order
            .iter()
            .filter_map(|index| self.state.workspaces.get(*index).map(|workspace| workspace.id))
            .collect()
    }

    fn idle(&self, now: Instant) -> bool {
        now.duration_since(*self.used_at.lock().recover_poison()) >= SNAPSHOT_IDLE
    }
}

/// The snapshots held, oldest first, and whether the expiry sweep runs.
#[derive(Default)]
struct Held {
    snapshots: Vec<Arc<ListSnapshot>>,
    sweeping: bool,
    /// The delta cursor each of the last [`PAGE_ORDERS`] snapshots gave, its mux, and the digest
    /// of the ids its pages have, in their order: what the catch-up from that cursor compares
    /// the order now with. Kept past the snapshot (the catch-up comes after its last page).
    orders: VecDeque<(usize, DeltaCursor, u64)>,
}

/// How many snapshots' page orders are remembered for their catch-ups.
const PAGE_ORDERS: usize = 16;

static HELD: LazyLock<Mutex<Held>> = LazyLock::new(Mutex::default);

/// Takes the snapshot named `id` out of the held ones. The copy is freed by the caller,
/// outside the lock.
fn release(id: &str) -> Option<Arc<ListSnapshot>> {
    let mut held = HELD.lock().recover_poison();
    let at = held.snapshots.iter().position(|snapshot| snapshot.id == id)?;
    Some(held.snapshots.remove(at))
}

/// `mux`'s held snapshot named `id`, used now; `None` when there is none, or it is past
/// [`SNAPSHOT_IDLE`] (it is dropped then).
fn held(mux: usize, id: &str, now: Instant) -> Option<Arc<ListSnapshot>> {
    let found = {
        let held = HELD.lock().recover_poison();
        held.snapshots.iter().find(|snapshot| snapshot.id == id && snapshot.mux == mux).cloned()
    }?;
    if found.idle(now) {
        drop(release(id));
        return None;
    }
    *found.used_at.lock().recover_poison() = now;
    Some(found)
}

/// Holds `snapshot`; the oldest of its mux go when more than [`HELD_SNAPSHOTS`] are held. Starts the
/// expiry sweep when it is not running: a thread that wakes every quarter of [`SNAPSHOT_IDLE`]
/// while any snapshot is held, drops those past it, and ends when none is left.
fn hold(snapshot: Arc<ListSnapshot>) {
    let (dropped, start) = {
        let mut held = HELD.lock().recover_poison();
        let mux = snapshot.mux;
        held.snapshots.push(snapshot);
        let mut over = held
            .snapshots
            .iter()
            .filter(|held| held.mux == mux)
            .count()
            .saturating_sub(HELD_SNAPSHOTS);
        let mut dropped = Vec::new();
        held.snapshots.retain(|held| {
            let goes = over > 0 && held.mux == mux;
            if goes {
                over -= 1;
                dropped.push(Arc::clone(held));
            }
            !goes
        });
        (dropped, !std::mem::replace(&mut held.sweeping, true))
    };
    drop(dropped);
    if !start {
        return;
    }
    let started =
        std::thread::Builder::new().name("cmux-list-snapshot-expiry".into()).spawn(|| {
            loop {
                std::thread::park_timeout(SNAPSHOT_IDLE / 4);
                let now = Instant::now();
                let (gone, done) = {
                    let mut held = HELD.lock().recover_poison();
                    let (kept, gone): (Vec<_>, Vec<_>) = std::mem::take(&mut held.snapshots)
                        .into_iter()
                        .partition(|snapshot| !snapshot.idle(now));
                    held.snapshots = kept;
                    let done = held.snapshots.is_empty();
                    if done {
                        held.sweeping = false;
                    }
                    (gone, done)
                };
                drop(gone);
                if done {
                    return;
                }
            }
        });
    if started.is_err() {
        // No sweep: a snapshot still goes for a newer one, or at the next page request past
        // its age.
        HELD.lock().recover_poison().sweeping = false;
    }
}

/// The snapshot a connection took last (its id), on its writer (message_writer.rs): the
/// connection's next one replaces it.
#[derive(Default)]
pub(crate) struct ListSnapshots {
    taken: Mutex<Option<String>>,
}

impl ListSnapshots {
    /// Whether the snapshot this connection took last is still held.
    #[cfg(test)]
    pub(crate) fn holds(&self) -> bool {
        let taken = self.taken.lock().recover_poison().clone();
        let held = HELD.lock().recover_poison();
        taken.is_some_and(|id| held.snapshots.iter().any(|snapshot| snapshot.id == id))
    }

    /// Drops the snapshot this connection took last.
    #[cfg(test)]
    pub(crate) fn clear(&self) {
        let taken = self.taken.lock().recover_poison().take();
        drop(taken.and_then(|id| release(&id)));
    }

    /// Makes this connection's snapshot `age` old, as if its last page was asked then.
    #[cfg(test)]
    pub(crate) fn age(&self, age: Duration) {
        let taken = self.taken.lock().recover_poison().clone();
        let held = HELD.lock().recover_poison();
        for snapshot in
            held.snapshots.iter().filter(|snapshot| Some(&snapshot.id) == taken.as_ref())
        {
            let now = Instant::now();
            *snapshot.used_at.lock().recover_poison() = now.checked_sub(age).unwrap_or(now);
        }
    }
}

fn order_digest(ids: &[WorkspaceId]) -> u64 {
    use std::hash::{Hash as _, Hasher as _};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    ids.hash(&mut hasher);
    hasher.finish()
}

/// Makes the `order` of a catch-up (`list-workspaces {since, limit}`, a `delta` reply) the order
/// the pages have: the sidebar order now, and only when it is not the order the pages of the
/// snapshot that gave `since` had. The ring's own `order` (the session order of the whole tree,
/// set when that order changed) never goes out here. A cursor no remembered snapshot gave gets
/// the order every time.
///
/// The order is read after the tree the delta was cut from, so it may name a workspace made
/// since (the client holds no such row and skips it) or miss one closed since (the client keeps
/// that row after the ordered ones): the reply's `tree_revision` was read before both, so the
/// client's next list reads again.
pub(in crate::server) fn catch_up_order(
    mux: &Mux,
    _snapshots: &ListSnapshots,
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
    let digest_now = order_digest(&ids);
    let of_mux = std::ptr::from_ref(mux) as usize;
    let as_paged =
        HELD.lock().recover_poison().orders.iter().rev().any(|(held_mux, cursor, digest)| {
            *held_mux == of_mux && cursor == since && *digest == digest_now
        });
    if as_paged {
        fields.remove("order");
    } else {
        fields.insert("order".into(), json!(ids));
    }
    Ok(())
}

/// `{"snapshot_expired": true}`: the daemon holds no snapshot by that id (it expired, or newer
/// reads replaced it). The client reads again from the first page.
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
        let (cursor, pin) = mux
            .workspace_delta
            .pinned_cursor(|| mux.tree_revision(), || list_workspaces_reply(mux))?;
        let tree_revision = mux.tree_revision();
        let order = SidebarOrder::read(mux)?;
        let (state, decorations) = mux.tree_state_and_decorations();
        let (order, _) = order.page(&state, 0, usize::MAX, None);
        let (registry_id, generation) = mux.registry_identity();
        Ok(Self {
            id: crate::workspace_delta::random_epoch(),
            mux: std::ptr::from_ref(mux) as usize,
            state,
            decorations,
            order,
            registry_id,
            generation,
            terminal_revision: mux.terminal_registry_revision()?,
            tree_revision,
            cursor,
            _pin: pin,
            used_at: Mutex::new(now),
        })
    }

    /// The page of this snapshot from `after`: at most `limit` rows and `budget` bytes of them
    /// (`page_budget`; at least one row). True with it when it holds every workspace.
    fn page(
        &self,
        limit: usize,
        after: usize,
        shape: tree_json::RowShape,
        first: bool,
        budget: usize,
    ) -> (Value, bool) {
        let total = self.order.len();
        let from = after.min(total);
        let to = from.saturating_add(limit).min(total);
        let (mut reply, taken) = tree_json::workspaces_json_at(
            &self.state,
            &self.decorations,
            self.order.get(from..to).unwrap_or_default(),
            total,
            budget,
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
/// `true`, a new snapshot (replacing the one this connection took before) and its page from
/// `after`; with an id, the page of the held snapshot by that id, whichever connection took it,
/// or `snapshot_expired`. The snapshot stays past its last page, until its age (the module
/// doc). True with the reply when it holds every workspace. The page stops at `budget` bytes of
/// rows (`page_budget`): pages of one snapshot may each ask their own.
pub(in crate::server) fn list_workspaces_snapshot_page(
    mux: &Mux,
    snapshots: &Arc<ListSnapshots>,
    snapshot: &SnapshotParam,
    limit: usize,
    after: usize,
    shape: tree_json::RowShape,
    budget: usize,
) -> anyhow::Result<(Value, bool)> {
    let now = Instant::now();
    let (current, first) = match snapshot {
        SnapshotParam::Start(_) => {
            // The connection's old copy goes before the new one is taken. The copy is taken
            // with no lock held: other connections' pages are not kept waiting for it.
            let before = snapshots.taken.lock().recover_poison().take();
            drop(before.and_then(|id| release(&id)));
            let taken = Arc::new(ListSnapshot::take(mux, now)?);
            *snapshots.taken.lock().recover_poison() = Some(taken.id.clone());
            let digest = order_digest(&taken.ids_in_order());
            {
                let mut held = HELD.lock().recover_poison();
                if held.orders.len() >= PAGE_ORDERS {
                    held.orders.pop_front();
                }
                held.orders.push_back((taken.mux, taken.cursor.clone(), digest));
            }
            hold(Arc::clone(&taken));
            (taken, true)
        }
        SnapshotParam::Id(id) => {
            let Some(current) = held(std::ptr::from_ref(mux) as usize, id, now) else {
                return Ok((expired_reply(), false));
            };
            (current, false)
        }
    };
    Ok(current.page(limit, after, shape, first, budget))
}

#[cfg(test)]
#[path = "list_workspaces_snapshot_tests.rs"]
mod list_workspaces_snapshot_tests;
