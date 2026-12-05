//! Part of `Hub`; see `hub/mod.rs`. A durable local copy of each peer session's events, so a
//! client paints a paused or offline peer's chat at once, marked possibly stale, then catches up
//! from the peer with `afterSeq` (cmuxterm-hq#4381; Lawrence: "decouple persistence of acp
//! trajectories from the VM itself, in case the VM is resuming"). The peer's journal stays the
//! authority: this is what this daemon saw of it (its clients' pages, the pages it read ahead of
//! an open, `warm.rs`, the peer's live records), never a write lease or an execution checkpoint;
//! but what it holds past a peer back on an older disk goes back to that peer (`restore.rs`).
//! The files are `disk.rs`'s.
//!
//! One thread owns every copy and every file (`Store`); the hub only sends it what it saw, in
//! the order it saw it, so no capture, listing, purge or write ever runs beside another. Sending
//! never waits; a read or a flush waits for its answer at most [`ANSWER_WITHIN`].
//!
//! Which copy may grow (the generation is the session's `createdAt`):
//! - The peer's session list (`listed`, from its full lists and changed rows) says which
//!   generation of each session is current; a row naming an older generation than the one listed
//!   is a list read before it and takes nothing back. A copy of another generation, or of a session
//!   it no longer lists, goes. A purged generation (`barred`) is not listed again until a full list
//!   leaves the session out (the peer has done the purge, so no older list can come after).
//! - Each op names the link it came on (`Link`: the peer instance and its link epoch); one of an
//!   older link than the newest the store has seen of that peer is not kept, however late it is.
//! - A copy covers a run of seqs (`first_seq..=last_seq`: every record of them a page held). A page
//!   starts or replaces a copy only when it names the listed generation itself (an attach's
//!   `session.createdAt`) and the row named it when the page was asked (`asked`); a page that
//!   names none (`_acpmux/events`) only continues one. A page joins a copy only next to or inside
//!   what it covers; a newer page that does not replaces it, an older one is left out. A peer whose
//!   `lastSeq` is behind what the copy saw of it, on a link no page joined the copy on (a VM back
//!   on an older disk, a session moved to a fresh machine), does not replace a copy that holds
//!   records past that `lastSeq`: the newer copy stays, and the hub gives the peer those
//!   records back (`restore.rs`, `hub/journal_restore.rs`), across a gap when the copy starts
//!   past it (what is between is gone everywhere); a peer that refuses them is replaced. A journal that went back and then
//!   ran past where the copy was cannot be told by seq; only a new `createdAt` would tell.
//! - A live record continues only a copy a page joined on the link it came on, and only at most
//!   one past what it covers; when the link drops notifications (`_acpmux/lagged`) no record is
//!   taken until a page again.
//!
//! Bounds: [`SESSION_EVENTS`] and [`SESSION_BYTES`] per copy (its oldest records go), and
//! [`FILE_BYTES`] per file (a head past [`HEAD_BYTES`] is not kept, nor read);
//! [`TOTAL_BYTES`] on disk, every file and every refused removal counted (the least recently used
//! copy goes, and with nothing left to evict a write waits); [`MEMORY_BYTES`] of records in memory
//! (written copies are unloaded first, then the least recently used unwritten one goes);
//! [`KEPT_TOTAL`] for what copies cost themselves, loaded or not (written copies go first);
//! [`QUEUED_BYTES`] of ops waiting for the thread, each counted at least [`OP_BYTES`] and reserved
//! before it is sent (past it every copy of the op's peer goes, never a copy with a hole, until it
//! lists again; a loss and a flush are sent at most once per peer until the thread takes them). A failed write is logged and tried again,
//! 1 s doubling to 60 s (`daemon/persist_retry.rs`), never an exit; a refused removal, and a disk
//! that cannot be read, are tried again the same way. Nothing is written or removed until the
//! directory reads as this user's own (no symlink), and what was purged, removed or unlisted
//! meanwhile is applied to what it holds (`Store::admits`).
//! A leased peer (a Cloud VM) is kept too: what a lease must not leave behind is its URL, port and
//! tokens, none of which is here.

use super::*;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex, mpsc};
use std::time::{Duration, Instant};

mod bound_warns;
mod disk;
mod restore;
#[cfg(test)]
use bound_warns::BOUND_WARN_EVERY;
use bound_warns::BoundWarns;
/// The test allocator's count for one closure on this thread (`disk_tests.rs`); only the
/// Linux-only chat activity scale tests read it.
#[cfg(all(test, target_os = "linux"))]
pub(crate) use disk::tests::{
    thread_allocations, thread_peak_bytes, thread_peak_start, thread_peak_take,
};
use disk::{Head, Key, Writer, record_bytes, seq_of};
#[cfg(debug_assertions)]
pub(crate) use restore::reads_fail;
/// A listed row as the owner compares its copy with it (`journal_restore_tests.rs`).
#[cfg(test)]
pub(crate) use restore::row_of;

/// Records and bytes one peer session keeps; more than an attach page (400).
pub(crate) const SESSION_EVENTS: usize = if cfg!(test) { 40 } else { 1000 };
pub(crate) const SESSION_BYTES: u64 = if cfg!(test) { 16 << 10 } else { 2 << 20 };
/// Bytes of a copy's head line (its row, mostly); a copy whose head is past it is not kept.
pub(crate) const HEAD_BYTES: u64 = if cfg!(test) { 4 << 10 } else { 256 << 10 };
/// Bytes of one copy's file, written or read: its records and its head. One past it is not a copy.
pub(crate) const FILE_BYTES: u64 = SESSION_BYTES + HEAD_BYTES;
/// Bytes every copy's file keeps together, refused removals included.
pub(crate) const TOTAL_BYTES: u64 = if cfg!(test) { 40 << 10 } else { 64 << 20 };
/// Bytes of records held in memory, every copy together. At 16 MB, 2,000 live copies did not
/// fit: each fan-out round unloaded and read back about 2,000 of them from disk (17k rereads in
/// one coord-sim fan-in run); at 64 MB that run read none back (cmux#49864). The cost is up to
/// 48 MB more resident memory, only while that many copies are live.
const MEMORY_BYTES: u64 = if cfg!(test) { 24 << 10 } else { 64 << 20 };
/// Copies a bound evicted whose generation the store remembers, so the read-ahead does not read
/// such a chat again (`Store::covers`).
const EVICTED_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Purged sessions whose generation is barred (`Store::bar`).
const BARRED_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Sessions and peers removed before the disk reads that are remembered one by one; past it,
/// everything an earlier run kept goes once it reads.
const UNREAD_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Bytes of captures sent to the store's thread and not yet taken.
const QUEUED_BYTES: u64 = if cfg!(test) { 64 << 10 } else { 16 << 20 };
/// Of [`QUEUED_BYTES`], what a read ahead's page may fill (`warm.rs`): past it the page alone is
/// passed over and read again after its interval, so a read ahead never costs a peer its copies
/// (`Op::LostPeer`). Before, every peer's round put its chats' newest pages in the queue as a
/// forwarded page goes, a full queue cost the peer every copy, and the next round read every chat
/// whole again: a loop on the owner's Mac with 25 peers (load 266, 2026-11-22).
const WARM_QUEUED_BYTES: u64 = QUEUED_BYTES / 2;
/// How long new records wait before their write, so a streaming turn writes every few seconds,
/// not on every token.
const FLUSH_AFTER: Duration = Duration::from_millis(if cfg!(test) { 10 } else { 2000 });
/// Bytes a second the store's timed writes may put on disk, all copies together: a copy is
/// rewritten whole (`disk::write`), so with many chats streaming at once, each written every
/// [`FLUSH_AFTER`], the rate was the sum of their sizes. On the owner's Mac that came to 14-23
/// MB/s of renames for hours, fseventsd grew past 40 GB on the events, and the Mac panicked out
/// of memory (2026-11-24 21:35). A write past this waits its turn (`Store::budget_at`); a flush
/// or the last write at shutdown never does. 256 KB/s is at most about 22 GB a day.
const WRITE_BYTES_PER_SEC: u64 = if cfg!(test) { 64 << 10 } else { 256 << 10 };
const RETRY_FIRST: Duration = Duration::from_millis(if cfg!(test) { 10 } else { 1000 });
const RETRY_MAX: Duration = Duration::from_secs(60);
/// The longest a read or a flush waits for the store's thread.
const ANSWER_WITHIN: Duration = Duration::from_secs(5);
/// Row fields a copy never repeats: a countdown (`retry.nextAt`) from a peer that is not
/// answering may already have fired.
const VOLATILE_ROW_FIELDS: &[&str] = &["retry"];
/// Row fields a copy leaves out, as a census row does (`views::CENSUS_LEAVES_OUT`, a list
/// without tools): detail no reader of a copy uses (`read.rs`, `session_move_snapshot.rs`), and
/// most of a row. A fleet host's rows came to 45 KB a copy on average, 134 KB at most, 83 KB of
/// it `timeBreakdown` and 55 KB `tools` (a developer Mac, 2026-11-23): 74 copies' heads alone filled
/// 80% of [`KEPT_TOTAL`], so each chat read ahead (`warm.rs`) evicted another, file and all,
/// and the next round read and wrote it again: about 1,200-1,400 fseventsd events a minute under
/// `peer-snapshots/`, and 61 copies gone and 44 new in 90 s.
const LEFT_OUT_ROW_FIELDS: &[&str] = &[views::CENSUS_LEAVES_OUT, "tools", "toolsMutable"];
/// What every op costs in the queue on top of its records, so empty ones are bounded too.
const OP_BYTES: u64 = 256;
/// What every copy costs in memory on top of its records and its head (its key, its retry
/// state), so empty copies and copies only on disk are bounded too, by [`KEPT_TOTAL`].
const KEPT_BYTES: u64 = 256;
/// What every copy costs itself (`Kept::own`), every copy together, loaded or not.
const KEPT_TOTAL: u64 = if cfg!(test) { 16 << 10 } else { 4 << 20 };
/// Sessions whose listed generation the store keeps, every peer together; one listed past it
/// keeps no copy (its pages are not taken) until a full list of its peer makes room.
const LISTED_KEYS: usize = if cfg!(test) { 64 } else { 65536 };

/// Which connection to a peer something came on: the peer instance (`Peer::generation`, unique
/// across instances) and its link (`Peer::link_epoch`). Both only grow, so a later link of a peer
/// name is always greater.
pub(crate) type Link = (u64, u64);

/// A page of a peer session this daemon forwarded (`_acpmux/attach`, `_acpmux/events`).
#[derive(Debug, Default)]
pub(crate) struct Page {
    /// The link it was asked on (read before the request).
    pub link: Link,
    /// The generation the session's row named when the page was asked.
    pub asked: Option<u64>,
    /// The generation the page names itself (an attach's `session.createdAt`).
    pub generation: Option<u64>,
    /// `afterSeq`: the page holds every record after it (none: the newest records).
    pub after: Option<u64>,
    pub has_more: bool,
    /// The peer's `lastSeq` with the page: how far it had gone (rollbacks, `Store::behind`).
    pub host_last_seq: Option<u64>,
    /// How far the page holds every record of the kinds it was asked for, when the peer says
    /// (`pageThrough`: its `lastSeq` read before the page). A peer that does not say may have
    /// taken records between the page and its `lastSeq`, so its page covers its own records only.
    pub through: Option<u64>,
    pub row: Option<Value>,
    pub turn_opener: Option<Value>,
    pub records: Vec<Value>,
}

impl Page {
    /// How far the peer's journal is the history the copy saw: its `lastSeq` with the page (or
    /// `through`), or where its own startup recovery began when its row says that is lower
    /// (`recoveredAfter`). A fresh machine's recovery past that point is not the copy's history:
    /// 8b5f3063 compared `lastSeq` alone, and a page of a recovery that went as far as the copy
    /// joined it, over the records the restore gives back (review of #37284 at 8b5f3063, F2).
    fn seen(&self) -> Option<u64> {
        let seen = self.host_last_seq.or(self.through);
        let from = self.row.as_ref().and_then(|r| r.get("recoveredAfter")).and_then(Value::as_u64);
        match from.filter(|_| !crate::hub::journal_restore::rules_of_8b5f()) {
            Some(from) => seen.map(|s| s.min(from)),
            None => seen,
        }
    }

    /// The seqs the page covers (every record of them it was asked for), when any: an events
    /// page after `A` covers `A+1` to its last record (to `through` when it holds all there is);
    /// a page of the newest records covers its first record (the first seq, when it holds all
    /// there is) to its last record, or to `through`. A page is one read of the peer's log, so
    /// every record of the kinds asked up to its last one is in it; past that, only `through`
    /// says what it holds.
    fn covers(&self) -> Option<(u64, u64)> {
        let seqs = || self.records.iter().filter_map(seq_of);
        let (min, max) = (seqs().min(), seqs().max());
        let to = self.through.max(max);
        match self.after {
            Some(after) => {
                // One that holds all there is up to `afterSeq` itself (a catch-up that found nothing
                // new) covers no seq, `after + 1..=after`, but still joins the copy on its link.
                let to = if self.has_more { max } else { to };
                to.filter(|to| *to >= after).map(|to| (after + 1, to))
            }
            None => {
                let from = if self.has_more { min? } else { 1 };
                to.filter(|to| *to >= from).map(|to| (from, to))
            }
        }
    }
}

/// Same prompt boundary as the attach reply: a user's prompt, never an in-turn steer.
fn starts_turn(record: &Value) -> bool {
    record.get("dir").and_then(Value::as_str) == Some("mux")
        && record.get("kind").and_then(Value::as_str) == Some("user_message")
        && record.get("msg").and_then(|msg| msg.get("steer")) != Some(&Value::Bool(true))
}

enum Op {
    Listed {
        peer: String,
        rows: Vec<(String, Option<u64>)>,
        full: bool,
    },
    Gone {
        key: Key,
        generation: Option<u64>,
    },
    ForgetPeer(String),
    Clear(mpsc::SyncSender<bool>),
    Lagged {
        peer: String,
        link: Link,
    },
    Page {
        key: Key,
        page: Page,
    },
    Record {
        key: Key,
        link: Link,
        record: Value,
    },
    /// A seq of the session its link is not sent live (`take_unsent`).
    Unsent {
        key: Key,
        link: Link,
        seq: u64,
    },
    /// An op of the peer did not fit the queue: what it would have changed goes instead.
    LostPeer(String),
    /// `_acpmux/peer_snapshot` (`read.rs`).
    Read {
        key: Key,
        generation: Option<u64>,
        bounds: (usize, usize),
        reply: mpsc::SyncSender<Value>,
    },
    /// What each copy of a peer covers (`warm.rs`).
    Covers {
        peer: String,
        reply: mpsc::SyncSender<warm::Covers>,
    },
    Flush {
        peer: Option<String>,
        done: Option<mpsc::SyncSender<()>>,
    },
    /// The records past each row's `lastSeq` its copy holds, and from which seq each copy saw
    /// every record (`restore.rs`).
    Ahead {
        peer: String,
        rows: Vec<restore::Row>,
        reply: mpsc::SyncSender<Option<(Vec<restore::Ahead>, crate::hub::open_delivery::Since)>>,
    },
    /// The peer's answer to a restore of generation `generation`, on link `link`: taken (its
    /// journal ends at `last`) or refused (None, and the copy goes), only while `link` is the
    /// newest the store saw and the copy is still of that generation.
    Restored {
        key: Key,
        link: Link,
        generation: u64,
        last: Option<u64>,
    },
}

/// Told, after a copy's write, the records of prompts' lives that came since its last write and
/// the write put on disk (never one a bound cut before it): the copy's key, its generation, the
/// newest link those records came on (never the link the peer is on when the write runs) and
/// the records (`open_delivery.rs`: their deliveries keep them as proof), and the seq from which
/// the copy saw every record (`since`). It answers whether the proofs are on disk: until then
/// the copy counts them as not told (review of #37284 at a088585e, F3). It is told again, with
/// no records, each time `since` moves past what it last told, and before the copy goes: the
/// proofs keep it, so one known to miss a record stays so once the copy is gone (review of
/// #37284 at 918d2403, F1).
pub(crate) type Written =
    Arc<dyn Fn(&(String, String), u64, Link, Vec<Value>, u64) -> bool + Send + Sync>;

/// The peers whose ops did not fit the queue (with whether a removal of the peer was among
/// them), and the flushes sent: each is sent once until the thread takes it, so they are bounded
/// by the peers.
#[derive(Default)]
struct Dropped {
    peers: HashMap<String, bool>,
    /// Of `peers`, those whose loss could not be sent yet (no thread then): sent at their next op.
    unsent: HashSet<String>,
    flushes: HashSet<Option<String>>,
}

/// The ops a thread that ended (a panic) never took, for the thread started after it.
type Untaken = Arc<StdMutex<Vec<Op>>>;

/// An op in the queue, with what it costs there. Its cost is given back once the thread takes it
/// or it goes; one the thread never takes (it ended with the op still queued) goes to `Untaken`,
/// which the next thread takes before anything else (`Store::run`).
struct Queued {
    cost: u64,
    op: Option<Op>,
    queued: Arc<AtomicU64>,
    untaken: Untaken,
}

impl Queued {
    fn take(mut self) -> Option<Op> {
        self.op.take()
    }
}

impl Drop for Queued {
    fn drop(&mut self) {
        self.queued.fetch_sub(self.cost, Ordering::AcqRel);
        if let Some(op) = self.op.take() {
            self.untaken.lock().unwrap_or_else(|e| e.into_inner()).push(op);
        }
    }
}

/// The store's thread: its queue, and its handle, which the next thread joins if it ends.
struct Thread {
    tx: mpsc::Sender<Queued>,
    handle: std::thread::JoinHandle<()>,
}

/// The hub's handle on the store's thread, started at the first op.
pub struct PeerSnapshots {
    dir: Option<PathBuf>,
    /// A sign-out bars earlier peer instances, including their reconnects and late replies.
    generation_floor: AtomicU64,
    /// Set once the thread runs: a spawn that failed, or a thread that ended, is started again at
    /// the next op.
    tx: StdMutex<Option<Thread>>,
    /// The thread that ended, until the next one joins it (`Store::run`).
    ended: Arc<StdMutex<Option<std::thread::JoinHandle<()>>>>,
    /// Bytes of ops sent and not yet taken.
    queued: Arc<AtomicU64>,
    dropped: Arc<StdMutex<Dropped>>,
    untaken: Untaken,
    /// The reads ahead of an open (`warm.rs`).
    warm: warm::Warm,
    /// The peers whose journals are being given back their records (`restore.rs`).
    restoring: restore::Gate,
    /// Told the prompts each write of a copy put on disk (`Hub::new` sets it).
    pub(crate) written: Arc<StdMutex<Option<Written>>>,
}

impl PeerSnapshots {
    /// The store in the daemon's home `home` (`disk::root`, beside `peers/`); None keeps nothing.
    pub fn open(home: Option<PathBuf>) -> Self {
        Self {
            dir: home.map(|h| disk::root(&h)),
            generation_floor: AtomicU64::new(0),
            tx: StdMutex::new(None),
            ended: Arc::default(),
            queued: Arc::default(),
            dropped: Arc::default(),
            untaken: Arc::default(),
            warm: warm::Warm::default(),
            restoring: restore::Gate::default(),
            written: Arc::default(),
        }
    }

    /// Sends `op` costing `cost` (a loss or a flush: bounded by `Dropped`, so never refused).
    fn send(&self, cost: u64, op: Op) -> bool {
        self.queued.fetch_add(cost, Ordering::AcqRel);
        self.enqueue(cost, op)
    }

    /// Sends `op` whose `cost` is already counted in `queued`; its cost is given back when it is
    /// not sent, or once taken (`Queued`). Not sent (no thread could start), the caller says what
    /// goes instead, so callers hold `dropped` while they send.
    fn enqueue(&self, cost: u64, op: Op) -> bool {
        let (queued, untaken) = (self.queued.clone(), self.untaken.clone());
        let mut msg = Queued { cost, op: Some(op), queued, untaken };
        let Some(root) = &self.dir else {
            msg.op = None;
            return false;
        };
        let mut thread = self.tx.lock().unwrap_or_else(|e| e.into_inner());
        // A thread that ended (it panicked) is started again, once, for this op, as after a
        // restart: it reads the disk again first.
        for _ in 0..2 {
            if thread.is_none() {
                let (tx, rx) = mpsc::channel();
                let store = Store::new(root.clone(), self.dropped.clone(), self.written.clone());
                let (ended, untaken) = (self.ended.clone(), self.untaken.clone());
                let spawned = std::thread::Builder::new()
                    .name("acpmux-peer-snapshots".into())
                    .spawn(move || store.run(&rx, &ended, &untaken));
                match spawned {
                    Ok(handle) => *thread = Some(Thread { tx, handle }),
                    Err(e) => tracing::warn!("peer snapshots: could not start their thread: {e}"),
                }
            }
            let Some(running) = thread.as_ref() else { break };
            match running.tx.send(msg) {
                Ok(()) => return true,
                Err(mpsc::SendError(back)) => {
                    msg = back;
                    if let Some(gone) = thread.take() {
                        let before = self
                            .ended
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .replace(gone.handle);
                        // One no thread joined yet (a start that failed since) has ended too.
                        if let Some(before) = before {
                            let _ = before.join();
                        }
                    }
                }
            }
        }
        msg.op = None;
        false
    }

    /// Counts `cost` more in `queued` when it fits [`QUEUED_BYTES`], in one step, so callers on
    /// several threads never pass it together. Answers whether it did.
    fn reserve(&self, cost: u64) -> bool {
        self.reserve_within(cost, QUEUED_BYTES)
    }

    /// [`Self::reserve`] within `bound`.
    fn reserve_within(&self, cost: u64, bound: u64) -> bool {
        let fits = |q: u64| (q + cost <= bound).then_some(q + cost);
        self.queued.fetch_update(Ordering::AcqRel, Ordering::Acquire, fits).is_ok()
    }

    fn dropped(&self) -> std::sync::MutexGuard<'_, Dropped> {
        self.dropped.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Sends `op` of peer `peer` costing `cost`. Past [`QUEUED_BYTES`] it is dropped and a loss of
    /// the peer goes in its place (`Op::LostPeer`): every copy of the peer goes, and nothing of it
    /// is kept until it lists again. While the loss waits for the thread nothing more of the peer
    /// is sent: the loss stands for all of it, so losses are bounded by the peers. One lock holds
    /// the check, the loss and the send, so nothing sent after a loss stands before it.
    /// A removal of the peer (`forget`) lost so is kept with the loss: the loss removes the peer.
    fn admit(&self, peer: &str, cost: u64, forget: bool, op: impl FnOnce() -> Op) {
        if self.dir.is_none() {
            return;
        }
        let mut dropped = self.dropped();
        if let Some(removed) = dropped.peers.get_mut(peer) {
            *removed |= forget;
        } else if !(self.reserve(cost) && self.enqueue(cost, op())) {
            // Past the bound, or not sent (no thread): a loss of the peer stands for it.
            dropped.peers.insert(peer.to_owned(), forget);
            dropped.unsent.insert(peer.to_owned());
            tracing::warn!(peer, "peer snapshot: captures fell behind; this peer's copies go");
        }
        self.send_unsent(&mut dropped);
    }

    /// Sends every loss not sent yet (one each), with whichever peer's op or flush comes next:
    /// the one that starts the thread again, or any after it. Answers whether none is left.
    fn send_unsent(&self, dropped: &mut Dropped) -> bool {
        let unsent: Vec<String> = dropped.unsent.iter().cloned().collect();
        for lost in unsent {
            if !self.send(OP_BYTES, Op::LostPeer(lost.clone())) {
                return false;
            }
            dropped.unsent.remove(&lost);
        }
        true
    }

    /// The generations peer `peer` lists now: every session (`full`) or the ones that changed.
    pub(crate) fn listed(&self, peer: &str, rows: Vec<(String, Option<u64>)>, full: bool) {
        let cost = OP_BYTES + rows.iter().map(|(m, _)| m.len() as u64 + 16).sum::<u64>();
        self.admit(peer, cost, false, || Op::Listed { peer: peer.to_owned(), rows, full });
    }

    /// Session `mux` of `peer` was purged: its copy goes, and `generation` (None: any) is not
    /// kept again.
    pub(crate) fn gone(&self, peer: &str, mux: &str, generation: Option<u64>) {
        let key = (peer.to_owned(), mux.to_owned());
        let cost = OP_BYTES + (peer.len() + mux.len()) as u64;
        self.admit(peer, cost, false, || Op::Gone { key, generation });
    }

    /// Peer `peer` was removed: all of its copies go.
    pub(crate) fn forget_peer(&self, peer: &str) {
        self.admit(peer, OP_BYTES, true, || Op::ForgetPeer(peer.to_owned()));
    }

    /// Peer `peer`'s link `link` dropped notifications: no live record of it is taken until a
    /// page again. A copy a later link's page joined keeps taking that link's records.
    pub(crate) fn lagged(&self, peer: &str, link: Link) {
        self.admit(peer, OP_BYTES, false, || Op::Lagged { peer: peer.to_owned(), link });
    }

    pub(crate) fn page(&self, (peer, mux): (&str, &str), page: Page) {
        let cost = page_cost(mux, &page);
        self.admit(peer, cost, false, || Op::Page { key: (peer.to_owned(), mux.to_owned()), page });
    }

    /// A read ahead's page (`warm.rs`): sent as [`Self::page`] sends one while the queue holds
    /// less than [`WARM_QUEUED_BYTES`] and no loss of the peer waits; else it alone is passed
    /// over, and nothing of the peer goes. Answers whether it was sent: a round stops at the
    /// first that was not, as the store is behind.
    pub(crate) fn page_ahead(&self, (peer, mux): (&str, &str), page: Page) -> bool {
        if self.dir.is_none() {
            return false;
        }
        let cost = page_cost(mux, &page);
        let mut dropped = self.dropped();
        // A loss waiting stands for everything of the peer: nothing is sent behind it.
        let sent = !dropped.peers.contains_key(peer)
            && self.reserve_within(cost, WARM_QUEUED_BYTES)
            && self.enqueue(cost, Op::Page { key: (peer.to_owned(), mux.to_owned()), page });
        self.send_unsent(&mut dropped);
        sent
    }

    pub(crate) fn record(&self, (peer, mux): (&str, &str), link: Link, record: Value) {
        let cost = OP_BYTES + mux.len() as u64 + record_bytes(&record);
        self.admit(peer, cost, false, || Op::Record {
            key: (peer.to_owned(), mux.to_owned()),
            link,
            record,
        });
    }

    pub(crate) fn unsent(&self, (peer, mux): (&str, &str), link: Link, seq: u64) {
        let cost = OP_BYTES + mux.len() as u64;
        self.admit(peer, cost, false, || Op::Unsent {
            key: (peer.to_owned(), mux.to_owned()),
            link,
            seq,
        });
    }

    /// Writes what is not written yet, of peer `peer` (None: every peer), without waiting.
    pub(crate) fn flush(&self, peer: Option<&str>) {
        if self.dir.is_none() {
            return;
        }
        let peer = peer.map(str::to_owned);
        let mut dropped = self.dropped();
        // A loss not sent yet goes first: the flush never writes what it removes. One that cannot
        // go (no thread starts) holds the flush back too: no thread would take it either.
        // Marked once queued (not queued: no thread, the next flush tries again).
        if self.send_unsent(&mut dropped)
            && !dropped.flushes.contains(&peer)
            && self.send(OP_BYTES, Op::Flush { peer: peer.clone(), done: None })
        {
            dropped.flushes.insert(peer);
        }
    }

    /// Writes what is not written yet and waits for it, at most [`ANSWER_WITHIN`] (shutdown). It
    /// costs nothing in `queued`: each caller waits for its own, so they are bounded by their
    /// callers (the shutdown's one), and no capture is refused for one.
    pub(crate) fn flush_now(&self) {
        let (done, rx) = mpsc::sync_channel(1);
        let sent = {
            let mut dropped = self.dropped();
            self.send_unsent(&mut dropped)
                && self.send(0, Op::Flush { peer: None, done: Some(done) })
        };
        if sent {
            let _ = blocking(|| rx.recv_timeout(ANSWER_WITHIN));
        }
    }
}

/// What page `page` of session `mux` costs in the queue.
fn page_cost(mux: &str, page: &Page) -> u64 {
    let row = page.row.as_ref().map_or(0, record_bytes);
    let records = page.records.iter().map(record_bytes).sum::<u64>();
    let opener = page.turn_opener.as_ref().map_or(0, record_bytes);
    OP_BYTES + mux.len() as u64 + row + records + opener
}

/// Runs a wait called from async code without holding up the runtime's other tasks: on a worker
/// of a multi-thread runtime (the daemon's) it tells the runtime first, as `persist_retry.rs`
/// does. A current-thread runtime (a test, a one-shot CLI) has no other worker to hold up.
fn blocking<T>(f: impl FnOnce() -> T) -> T {
    let multi = tokio::runtime::Handle::try_current()
        .is_ok_and(|h| h.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread);
    if multi { tokio::task::block_in_place(f) } else { f() }
}

fn snapshot_row(mut row: Value) -> Value {
    trim_row(&mut row);
    if let Some(obj) = row.as_object_mut() {
        for f in VOLATILE_ROW_FIELDS {
            obj.remove(*f);
        }
        obj.insert("stale".into(), Value::Bool(true));
    }
    row
}

/// Leaves [`LEFT_OUT_ROW_FIELDS`] out of a kept row: one taken now, or one an older run wrote.
fn trim_row(row: &mut Value) {
    if let Some(obj) = row.as_object_mut() {
        for f in LEFT_OUT_ROW_FIELDS {
            obj.remove(*f);
        }
    }
}

/// Whether `record` is of session `key` (its `sessionId`): a page or a file holding another
/// session's record is not this copy.
fn of_session(record: &Value, key: &Key) -> bool {
    record.get("sessionId").and_then(Value::as_str) == Some(key.1.as_str())
}

/// `createdAt` of a session row or detail.
fn created_at(row: &Value) -> Option<u64> {
    row.get("createdAt").and_then(Value::as_u64)
}

/// Debug builds only: a lower bound of records for every copy (`hub::peer_snapshot_bound`).
#[cfg(debug_assertions)]
pub(crate) static BOUND_EVENTS: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// [`SESSION_EVENTS`], or the lower bound a debug build's test set.
fn session_events() -> usize {
    #[cfg(debug_assertions)]
    {
        let n = BOUND_EVENTS.load(Ordering::SeqCst);
        if n > 0 {
            return n.min(SESSION_EVENTS);
        }
    }
    SESSION_EVENTS
}

struct Kept {
    head: Head,
    /// Its records once read (`Store::load`); None while they are only on disk.
    records: Option<BTreeMap<u64, Value>>,
    /// Its records' lines as its last write encoded them (`disk::encode_with`): only records
    /// that came or changed since are serialized again. Never more than `records` holds, and
    /// dropped with them, so not charged apart.
    lines: disk::Lines,
    /// Bytes of `records`, and of its file on disk (0: none).
    memory: u64,
    disk: u64,
    /// What the copy itself costs in memory, loaded or not: [`KEPT_BYTES`], its key, its head
    /// (bounded apart from its records, by [`KEPT_TOTAL`]).
    own: u64,
    /// The link a page last joined it on, this run, while no lag of that link came after: only
    /// records of that link continue it.
    epoch: Option<Link>,
    /// The link a page last joined it on, this run, lag or not: a page of that link with a lower
    /// `lastSeq` only came late (`Store::behind`).
    joined: Option<Link>,
    /// Not written yet: when the write is due, and the retry delay after a failed one.
    due: Option<Instant>,
    retry: Option<Duration>,
    failures: u64,
    /// When it was last captured or read (ms), for eviction; a restart keeps its `capturedAt`.
    used: u64,
    /// The seqs of records of prompts' lives that came since its last write: the ones still held
    /// are told once written ([`Written`]).
    fresh: BTreeSet<u64>,
    /// The newest link `fresh`'s records came on.
    fresh_link: Option<Link>,
    /// [`disk::content_hash`] of the file this run last wrote for it: a write with the same
    /// content (only `capturedAt` moved) leaves the file as it is. None: not written this run.
    written: Option<u64>,
    /// The `since` the hook last took ([`Written`]); this run's only.
    told_since: u64,
    /// The highest record seq the file this run last wrote holds (0: none), and the bytes of its
    /// last whole write: a write that only adds newer records appends (`disk::append`) while the
    /// file stays within twice that.
    file_max: u64,
    whole: u64,
}

impl Kept {
    fn new(head: Head, disk: u64) -> Self {
        let used = head.captured_at;
        let (memory, epoch, joined, due, retry, failures, own) = (0, None, None, None, None, 0, 0);
        let fresh = BTreeSet::new();
        Self {
            head,
            records: None,
            lines: disk::Lines::new(),
            memory,
            disk,
            own,
            epoch,
            joined,
            due,
            retry,
            failures,
            used,
            fresh,
            fresh_link: None,
            told_since: 0,
            written: None,
            file_max: 0,
            whole: 0,
        }
    }
}

/// What `Store::read_in` made of a copy.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Loaded {
    /// Its records are in.
    Yes,
    /// There is none (it was never kept, its file is gone, or what it holds does not read).
    Gone,
    /// Its file did not read (an I/O error): it stays, unread, and is read again later.
    Unread,
}

/// Whether `e` is the filesystem not reading a file, rather than what the file holds: a copy
/// cut, past its bound, not of its session or not this user's is never read whole, however
/// often it is read again.
fn unread(e: &anyhow::Error) -> bool {
    e.chain().any(|c| {
        c.downcast_ref::<std::io::Error>()
            .is_some_and(|e| e.kind() != std::io::ErrorKind::InvalidData)
    })
}

/// What a page does to the copy it is of.
enum Fate {
    /// It joins the copy: its records are added.
    Join,
    /// It is older history that does not reach the copy: nothing changes.
    Ignore,
    /// The copy is not this page's journal (none, another generation, rolled back, or a gap
    /// between them): the page starts a new one if it can, else the copy just goes.
    Restart,
}

struct Store {
    root: PathBuf,
    write: Writer,
    append: disk::Appender,
    /// The buffers every write encodes into, kept: a write does not grow new ones each time.
    buf: Vec<u8>,
    tail: Vec<u8>,
    /// Writes that appended rather than wrote whole (tests read it).
    appends: u64,
    scanned: bool,
    scan_retry: Option<(Instant, Duration)>,
    copies: HashMap<Key, Kept>,
    /// The generation each session is listed with (None: listed with none, which keeps no copy),
    /// at most [`LISTED_KEYS`]; for a peer whose full list came, a session it does not list or
    /// lists with none is not here.
    listed: HashMap<Key, Option<u64>>,
    /// Peers whose full list came this run: a session they do not list is not theirs any more.
    full_listed: HashSet<String>,
    barred: HashMap<Key, Option<u64>>,
    /// Copies a bound evicted ([`Store::trim_kept`], [`Store::evict_disk`]): their generation, at
    /// most [`EVICTED_KEYS`]. The read-ahead (`warm.rs`) does not read them again, so a chat is
    /// not read and written again every round only to be evicted again: on the owner's Mac, with
    /// every agent VM's chats read ahead (#52790), that loop rewrote copies at 14 MB/s for hours
    /// (137 GB, 2026-11-25) and the Mac beachballed. #55956 read one again once it moved, and a
    /// fleet's chats all move: the loop went on at 3-4 MB/s.
    evicted: HashMap<Key, u64>,
    /// Peers removed before the disk was read (or whose ops were lost then): their files go
    /// when it is.
    forgotten: HashSet<String>,
    /// Sessions whose copy went before the disk was read (purged, unlisted, replaced, lost):
    /// what an earlier run kept of them goes too when it is.
    unread: HashSet<Key>,
    /// More than [`UNREAD_KEYS`] of `unread` or `forgotten`: everything an earlier run kept goes.
    unread_all: bool,
    /// The newest link each peer was seen on: anything of an older one comes too late.
    links: HashMap<String, Link>,
    /// Removals the filesystem refused, with their bytes, and when they are tried again.
    dead: HashMap<PathBuf, u64>,
    dead_retry: Option<(Instant, Duration)>,
    /// When something is next due (a write, a retry, a scan); kept as a running minimum so taking
    /// a record costs no walk of the copies, and recomputed after the work it wakes for.
    wake: Option<Instant>,
    /// Until when the timed writes wait: each write moves it on by its bytes at
    /// [`WRITE_BYTES_PER_SEC`], so what the store writes stays within that rate.
    budget_at: Option<Instant>,
    /// Bytes on disk the writes put there this run (tests read it).
    bytes_written: u64,
    /// Bytes of every loaded copy's records.
    memory: u64,
    /// Told the prompts a write put on disk ([`Written`]).
    written: Arc<StdMutex<Option<Written>>>,
    /// What every copy costs itself (`Kept::own`).
    own: u64,
    dropped: Arc<StdMutex<Dropped>>,
    /// The copies a bound took before they were written, told in one line per
    /// [`BOUND_WARN_EVERY`] ([`BoundWarns`]).
    bound_warns: BoundWarns,
}

/// Which work `Store::write_due` does.
#[derive(Clone, Copy, PartialEq, Eq)]
enum When {
    /// What is due by now.
    Due,
    /// And every write not tried yet (a flush); what failed keeps its backoff.
    Pending,
    /// Everything once more, backoff or not (shutdown).
    Last,
}

/// The next delay after `before` (none: the first).
fn backoff(before: Option<Duration>) -> Duration {
    before.map_or(RETRY_FIRST, |d| (d * 2).min(RETRY_MAX))
}

impl Store {
    fn new(
        root: PathBuf,
        dropped: Arc<StdMutex<Dropped>>,
        written: Arc<StdMutex<Option<Written>>>,
    ) -> Self {
        Self {
            root,
            write: crate::config::write_atomic,
            append: disk::append_synced,
            buf: Vec::new(),
            tail: Vec::new(),
            appends: 0,
            scanned: false,
            scan_retry: None,
            copies: HashMap::new(),
            listed: HashMap::new(),
            full_listed: HashSet::new(),
            barred: HashMap::new(),
            evicted: HashMap::new(),
            forgotten: HashSet::new(),
            unread: HashSet::new(),
            unread_all: false,
            links: HashMap::new(),
            dead: HashMap::new(),
            dead_retry: None,
            wake: None,
            budget_at: None,
            bytes_written: 0,
            memory: 0,
            own: 0,
            dropped,
            written,
            bound_warns: BoundWarns::default(),
        }
    }

    /// The thread: does what is due, then takes the next op, in order. It ends, after a last
    /// write, when the hub's handle is gone. A thread that ended before it (a panic) is gone first,
    /// and what it never took (`Untaken`) is taken as lost before any op this one is sent.
    fn run(
        mut self,
        rx: &mpsc::Receiver<Queued>,
        ended: &StdMutex<Option<std::thread::JoinHandle<()>>>,
        untaken: &StdMutex<Vec<Op>>,
    ) {
        let before = ended.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(before) = before {
            let _ = before.join();
        }
        let lost = std::mem::take(&mut *untaken.lock().unwrap_or_else(|e| e.into_inner()));
        self.scan();
        for op in lost {
            self.untaken(op);
        }
        loop {
            // Before every op, not only when none is waiting: a steady stream never holds up a
            // write that is due.
            if self.wake.is_some_and(|at| at <= Instant::now()) {
                self.write_due(None, When::Due);
            }
            let next = match self.wake {
                Some(at) => rx.recv_timeout(at.saturating_duration_since(Instant::now())),
                None => rx.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected),
            };
            match next {
                Ok(queued) => {
                    if let Some(op) = queued.take() {
                        self.take(op);
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    self.write_due(None, When::Last);
                    return;
                }
            }
        }
    }

    fn wake_by(&mut self, at: Instant) {
        self.wake = Some(self.wake.map_or(at, |w| w.min(at)));
    }

    fn take(&mut self, op: Op) {
        match op {
            Op::Listed { peer, rows, full } => self.take_listed(&peer, rows, full),
            // An id no file can have has no copy, nor any to bar.
            Op::Gone { key, .. } if disk::path(&self.root, &key).is_none() => {
                self.listed.remove(&key);
            }
            Op::Gone { key, generation } => {
                // A purge names the generation it removed: a newer one listed or kept since (the
                // session recreated) stays. One that names none removes whatever there is.
                let newer = |g: Option<u64>| matches!((g, generation), (Some(g), Some(p)) if g > p);
                if !self.listed.get(&key).is_some_and(|l| newer(*l)) {
                    self.listed.remove(&key);
                }
                self.evicted.remove(&key);
                // One that names none over a bar of a generation is that purge told again (the
                // hub's own purge first, then the peer's notice once the row is gone), so it keeps
                // the bar: a session recreated since is listed again.
                let bar = match (self.barred.get(&key), generation) {
                    (Some(Some(a)), Some(b)) => Some((*a).max(b)),
                    (Some(Some(a)), None) => Some(*a),
                    (None, g) => g,
                    (Some(None), _) => None,
                };
                self.bar(key.clone(), bar);
                // Before the disk reads, the bar alone says what an earlier run kept of it that
                // goes: a newer generation there stays too.
                if !self.copies.get(&key).is_some_and(|c| newer(c.head.generation)) {
                    self.discard(&key);
                }
            }
            Op::ForgetPeer(peer) => self.forget_peer(&peer),
            Op::Clear(done) => {
                let cleared = self.clear();
                let _ = done.send(cleared);
            }
            Op::Lagged { peer, link } => {
                // The lag tells of the link too: anything of an older one comes too late.
                // Records of the link stop joining until a page again; the link still joined the
                // copy, so a late page of it is only late (`joined`).
                self.fresh_link(&peer, link);
                for (_, c) in self.copies.iter_mut().filter(|(k, _)| k.0 == peer) {
                    c.epoch = c.epoch.filter(|e| *e != link);
                }
            }
            Op::Page { key, page } => self.take_page(&key, page),
            Op::Record { key, link, record } => self.take_record(&key, link, record),
            Op::Unsent { key, link, seq } => self.take_unsent(&key, link, seq),
            Op::LostPeer(peer) => {
                let mut dropped = self.dropped.lock().unwrap_or_else(|e| e.into_inner());
                let forget = dropped.peers.remove(&peer) == Some(true);
                drop(dropped);
                self.lose_peer(peer, forget);
            }
            Op::Read { key, generation, bounds, reply } => {
                let _ = reply.send(self.read(&key, generation, bounds));
            }
            Op::Covers { peer, reply } => {
                let _ = reply.send(self.covers(&peer));
            }
            Op::Ahead { peer, rows, reply } => {
                let _ = reply.send(self.ahead(&peer, rows));
            }
            Op::Restored { key, link, generation, last } => {
                let same =
                    self.copies.get(&key).is_some_and(|c| c.head.generation == Some(generation));
                if same && self.fresh_link(&key.0, link) {
                    self.restored(&key, last);
                }
            }
            Op::Flush { peer, done } => {
                if done.is_none() {
                    self.dropped.lock().unwrap_or_else(|e| e.into_inner()).flushes.remove(&peer);
                }
                // A flush (a link dropped) keeps every retry's backoff, however often it comes;
                // only the shutdown's (`done`) tries everything once more.
                let when = if done.is_some() { When::Last } else { When::Pending };
                self.write_due(peer.as_deref(), when);
                if let Some(done) = done {
                    let _ = done.send(());
                }
            }
        }
    }

    /// An op a thread that ended never took, taken before anything the next thread is sent: a
    /// flush is no longer queued (a shutdown's waiter is answered as its reply goes), and what an
    /// op of a peer would have done goes as a loss of the peer, as one past the bound does.
    fn untaken(&mut self, op: Op) {
        let (peer, forget) = match op {
            Op::Flush { peer, done: None } => {
                self.dropped.lock().unwrap_or_else(|e| e.into_inner()).flushes.remove(&peer);
                return;
            }
            Op::Flush { .. } => return,
            // Its reader is answered at once that there is nothing (its reply went with it).
            Op::Read { .. } | Op::Covers { .. } | Op::Ahead { .. } => return,
            Op::LostPeer(_) => return self.take(op),
            Op::Clear(_) => {
                self.clear();
                return;
            }
            Op::ForgetPeer(peer) => (peer, true),
            Op::Listed { peer, .. } | Op::Lagged { peer, .. } => (peer, false),
            Op::Page { key, .. }
            | Op::Record { key, .. }
            | Op::Unsent { key, .. }
            | Op::Gone { key, .. }
            | Op::Restored { key, .. } => (key.0, false),
        };
        self.lose_peer(peer, forget);
    }

    /// Bars `key` (`Op::Gone`), within [`BARRED_KEYS`]: past it, a bar of a session neither
    /// kept nor listed goes first (it bars only a list sent before its purge, which the peer's
    /// order already rules out), else any other.
    fn bar(&mut self, key: Key, bar: Option<u64>) {
        if self.barred.len() >= BARRED_KEYS && !self.barred.contains_key(&key) {
            let idle = |k: &Key| !self.copies.contains_key(k) && !self.listed.contains_key(k);
            let old = self.barred.keys().find(|k| idle(k)).or_else(|| self.barred.keys().next());
            if let Some(old) = old.cloned() {
                self.barred.remove(&old);
                // Before the disk reads, the bar stood for what an earlier run kept of it: past
                // the bound, everything an earlier run kept goes instead.
                if !self.scanned {
                    self.unread_all = true;
                }
            }
        }
        self.barred.insert(key, bar);
    }

    /// What ops of peer `peer` changed is not known (they were lost): nothing of the peer is kept
    /// until it lists again, nor what an earlier run kept of it once the disk reads. A removal of
    /// the peer among them (`forget`) removes it whole, bars and links.
    fn lose_peer(&mut self, peer: String, forget: bool) {
        if forget {
            return self.forget_peer(&peer);
        }
        let keys: Vec<Key> = self.copies.keys().filter(|k| k.0 == peer).cloned().collect();
        for key in keys {
            self.remove(&key);
        }
        self.listed.retain(|k, _| k.0 != peer);
        self.evicted.retain(|k, _| k.0 != peer);
        self.full_listed.remove(&peer);
        self.forget_unread(peer);
    }

    fn forget_peer(&mut self, peer: &str) {
        let keys: Vec<Key> = self.copies.keys().filter(|k| k.0 == peer).cloned().collect();
        for key in keys {
            self.remove(&key);
        }
        self.listed.retain(|k, _| k.0 != peer);
        self.barred.retain(|k, _| k.0 != peer);
        self.evicted.retain(|k, _| k.0 != peer);
        self.full_listed.remove(peer);
        self.links.remove(peer);
        if self.scanned {
            // Its files went one by one above; the directory goes only once it is empty, so a
            // peer added again under the name never loses a copy to a removal tried later.
            if let Some(dir) = disk::peer_dir(&self.root, peer) {
                let _ = crate::home_fs::remove_dir(dir);
            }
        } else {
            self.forget_unread(peer.to_owned());
        }
    }

    /// Before the disk reads: what an earlier run kept of peer `peer` goes when it does. Past
    /// [`UNREAD_KEYS`] everything an earlier run kept goes instead.
    fn forget_unread(&mut self, peer: String) {
        if !self.scanned && !self.forgotten.contains(&peer) {
            if self.forgotten.len() < UNREAD_KEYS {
                self.forgotten.insert(peer);
            } else {
                self.unread_all = true;
            }
        }
    }

    fn take_listed(&mut self, peer: &str, rows: Vec<(String, Option<u64>)>, full: bool) {
        if full {
            let names: HashSet<&str> = rows.iter().map(|(m, _)| m.as_str()).collect();
            let unlisted = |k: &Key| k.0 == peer && !names.contains(k.1.as_str());
            self.listed.retain(|k, _| !unlisted(k));
            self.barred.retain(|k, _| !unlisted(k));
            let drop: Vec<Key> = self.copies.keys().filter(|k| unlisted(k)).cloned().collect();
            for key in drop {
                self.remove(&key);
            }
            self.full_listed.insert(peer.to_owned());
        }
        for (mux, generation) in rows {
            let key = (peer.to_owned(), mux);
            // An id no file can have keeps no copy, nor a place in the list.
            if disk::path(&self.root, &key).is_none() {
                continue;
            }
            // A session's generation (`createdAt`) only grows: a row naming an older one than the
            // one listed is a list read before the change that named the newer (a peer's watch
            // reply can reach the hub after notices it sent later), so it takes nothing back.
            if let (Some(Some(now)), Some(g)) = (self.listed.get(&key), generation)
                && g < *now
            {
                continue;
            }
            if let Some(bar) = self.barred.get(&key).copied() {
                // A purged generation listed again by a list sent before the purge: nothing of it
                // is taken, and what the purge left (a newer generation listed or kept) stays.
                if bar.is_none() || generation.is_none_or(|g| bar.is_some_and(|b| g <= b)) {
                    continue;
                }
                self.barred.remove(&key);
            }
            // Listed with none by a peer whose full list came reads as not listed (no entry).
            let room = self.listed.len() < LISTED_KEYS || self.listed.contains_key(&key);
            if generation.is_none() && self.full_listed.contains(peer) {
                self.listed.remove(&key);
            } else if room {
                self.listed.insert(key.clone(), generation);
            } else {
                tracing::debug!(
                    peer,
                    "peer snapshot: too many sessions listed; this one keeps no copy"
                );
            }
            let other = self
                .copies
                .get(&key)
                .is_some_and(|c| !room || generation.is_none() || c.head.generation != generation);
            if other {
                self.remove(&key);
            }
        }
    }

    /// The generation the peer lists for `key`, when it lists one.
    fn current(&self, key: &Key) -> Option<u64> {
        self.listed.get(key).copied().flatten()
    }

    /// Whether `link` is peer `peer`'s newest link seen (it becomes so when it is newer): anything
    /// of an older one, however late it is taken, is not kept.
    fn fresh_link(&mut self, peer: &str, link: Link) -> bool {
        match self.links.get(peer) {
            Some(newest) if link < *newest => false,
            _ => {
                self.links.insert(peer.to_owned(), link);
                true
            }
        }
    }

    /// Whether `page` shows a peer behind what copy `c` saw of it, on a link no page has joined
    /// the copy on: its journal went back (a VM resumed from an older disk, or this daemon
    /// restarted). On the link that joined it, a lower `lastSeq` is only a reply that came late.
    fn behind(c: &Kept, page: &Page, to: Option<u64>) -> bool {
        let seen = page.seen().or(to);
        c.joined != Some(page.link)
            && seen.is_some_and(|s| s < c.head.host_last_seq.max(c.head.last_seq))
    }

    fn fate(&self, key: &Key, page: &Page, (from, to): (u64, u64), generation: u64) -> Fate {
        let Some(c) = self.copies.get(key) else { return Fate::Restart };
        let h = &c.head;
        if h.generation != Some(generation) {
            Fate::Restart
        } else if Self::behind(c, page, Some(to)) {
            // The newer copy stays while the peer can take its records back (`restore.rs`).
            if Self::keeps_ahead(c, page) { Fate::Ignore } else { Fate::Restart }
        } else if to + 1 < h.first_seq {
            Fate::Ignore
        } else if from > h.last_seq + 1 {
            Fate::Restart
        } else {
            Fate::Join
        }
    }

    fn take_page(&mut self, key: &Key, page: Page) {
        // Seqs a client's number holds exactly (`seq_of`): no watermark a peer sends can make a
        // bound's `+ 1` overflow.
        let fits = |s: Option<u64>| s.is_none_or(|s| s < 1 << 53);
        // A record with no such seq makes the page not one: nothing of it is taken.
        if !(fits(page.after) && fits(page.through) && fits(page.host_last_seq))
            || page.records.iter().any(|r| seq_of(r).is_none())
        {
            return;
        }
        // A key with no file name (an id too long for one) is never kept: it could not be written.
        if disk::path(&self.root, key).is_none()
            || !self.fresh_link(&key.0, page.link)
            || !page.records.iter().all(|r| of_session(r, key))
        {
            return;
        }
        let Some(generation) = self.current(key) else { return };
        if page.asked != Some(generation) || page.generation.is_some_and(|g| g != generation) {
            return;
        }
        // A row past what a copy's head may hold is not kept (it could never be written).
        let row = page.row.as_ref().map(|row| snapshot_row(row.clone()));
        if row.as_ref().is_some_and(|r| record_bytes(r) > HEAD_BYTES) {
            self.remove(key);
            return;
        }
        // An attach of a journal with no record of the kinds asked yet (it names its generation
        // and holds all there is) starts an empty copy, so its first live record joins.
        let empty = page.generation == Some(generation)
            && page.after.is_none()
            && !page.has_more
            && page.records.is_empty();
        let covered = page.covers().or(empty.then_some((1, 0)));
        let Some((from, to)) = covered else {
            // Nothing to keep, but a peer behind the copy still says it is not this journal.
            if self
                .copies
                .get(key)
                .is_some_and(|c| Self::behind(c, &page, None) && !Self::keeps_ahead(c, &page))
            {
                self.remove(key);
            }
            return;
        };
        // A copy whose file did not read stays as it is: whether this page continues it, or is
        // older history it holds records past, is not known until it reads (review of #37284 at
        // c4a1c13b, F1). c4a1c13b removed it and started again from this page, and the newer
        // records it held for the peer's restore were lost.
        if self.read_in(key, !crate::hub::journal_restore::rules_of_c4a1()) == Loaded::Unread {
            return;
        }
        match self.fate(key, &page, (from, to), generation) {
            Fate::Ignore => return,
            Fate::Join => {}
            Fate::Restart => {
                // What a replaced copy held of a message's life its delivery holds itself
                // (`open_delivery.rs`): no record is carried over a gap.
                self.remove(key);
                // Only a page that names its generation itself starts a copy.
                if page.generation != Some(generation) {
                    return;
                }
                let head = Head {
                    peer: key.0.clone(),
                    session_id: key.1.clone(),
                    generation: Some(generation),
                    first_seq: from,
                    last_seq: to,
                    since: from,
                    ..Head::default()
                };
                let mut copy = Kept::new(head, 0);
                copy.records = Some(BTreeMap::new());
                self.insert(key.clone(), copy);
                // Past a gap: a proof of before it may miss what the gap held.
                self.tell_since(key);
            }
        }
        let Some(c) = self.copies.get_mut(key) else { return };
        (c.epoch, c.joined) = (Some(page.link), Some(page.link));
        let h = &mut c.head;
        (h.first_seq, h.last_seq) = (h.first_seq.min(from), h.last_seq.max(to));
        // How far the peer was seen: its `lastSeq`, and how far it said it held (a page cut by
        // `hasMore` covers only its records, but the peer's log still went that far).
        let seen = page.host_last_seq.unwrap_or(0).max(page.through.unwrap_or(0)).max(to);
        h.host_last_seq = h.host_last_seq.max(seen);
        h.from_start = h.first_seq <= 1;
        // Only retain a prompt before the copy's run, from this same accepted page and
        // generation. A page that extends the run backwards may put the old opener inside it.
        if h.turn_opener.as_ref().and_then(seq_of).is_some_and(|s| s >= h.first_seq) {
            h.turn_opener = None;
        }
        if let Some(opener) = page.turn_opener.filter(|r| {
            starts_turn(r) && of_session(r, key) && seq_of(r).is_some_and(|s| s < h.first_seq)
        }) && h.turn_opener.as_ref().and_then(seq_of) < seq_of(&opener)
        {
            h.turn_opener = Some(opener);
        }
        if let Some(row) = row {
            h.summary = row;
        }
        self.came_on(key, page.link);
        self.charge(key);
        self.add(key, page.records);
    }

    /// A live record continues only a copy a page joined on the link it came on, and only next to
    /// or inside what the copy covers: one past a seq it never saw would leave a hole.
    fn take_record(&mut self, key: &Key, link: Link, record: Value) {
        let Some(seq) = seq_of(&record) else { return };
        if !self.fresh_link(&key.0, link) || !of_session(&record, key) {
            return;
        }
        self.join_live(key, link, seq, vec![record]);
    }

    /// A seq the link is not sent live (an agent request or answer, `server::deliver`):
    /// the copy covers it as a page that leaves its kind out would, under the same rule as a
    /// record (next to what it covers, on the link a page joined), so a record the link lost is
    /// never passed over.
    fn take_unsent(&mut self, key: &Key, link: Link, seq: u64) {
        // As `seq_of`: a seq a client's number holds exactly.
        if seq >= 1 << 53 || !self.fresh_link(&key.0, link) {
            return;
        }
        self.join_live(key, link, seq, vec![]);
    }

    /// What came live at `seq` (its record, or none) continues `key`'s copy when it joins.
    fn join_live(&mut self, key: &Key, link: Link, seq: u64, records: Vec<Value>) {
        let Some(generation) = self.current(key) else { return };
        let joins = |c: &Kept| {
            c.head.generation == Some(generation)
                && c.epoch == Some(link)
                && seq >= c.head.first_seq
                && seq <= c.head.last_seq + 1
        };
        if !self.copies.get(key).is_some_and(joins) {
            return;
        }
        // Not read, it stays and takes nothing until a page joins it again.
        if self.read_in(key, !crate::hub::journal_restore::rules_of_c4a1()) != Loaded::Yes {
            return;
        }
        if let Some(c) = self.copies.get_mut(key) {
            c.head.last_seq = c.head.last_seq.max(seq);
            c.head.host_last_seq = c.head.host_last_seq.max(seq);
        }
        self.came_on(key, link);
        self.add(key, records);
    }

    /// Records that the records `key`'s copy takes next came on `link`: its next write tells
    /// the newest link its fresh records came on ([`Written`]).
    fn came_on(&mut self, key: &Key, link: Link) {
        if let Some(c) = self.copies.get_mut(key) {
            c.fresh_link = c.fresh_link.max(Some(link));
        }
    }

    /// Adds `records` to `key`'s loaded copy, keeps it within its bounds and the memory bound,
    /// and makes its write due.
    fn add(&mut self, key: &Key, records: Vec<Value>) {
        let Store { copies, memory, .. } = self;
        let Some(c) = copies.get_mut(key) else { return };
        let Some(held) = c.records.as_mut() else { return };
        for r in records {
            let Some(seq) = seq_of(&r) else { continue };
            // One the copy holds as it is already came before (a page again): a write told it,
            // or will.
            let same = held.get(&seq) == Some(&r);
            if crate::hub::open_delivery::of_a_prompt(&r) && !same {
                c.fresh.insert(seq);
            }
            if !same {
                c.lines.remove(&seq);
            }
            let bytes = record_bytes(&r);
            if let Some(old) = held.insert(seq, r) {
                let old_bytes = record_bytes(&old);
                c.memory -= old_bytes;
                *memory -= old_bytes;
            }
            c.memory += bytes;
            *memory += bytes;
        }
        self.bound(key);
        let Some(c) = self.copies.get_mut(key) else { return };
        c.head.captured_at = now_ms();
        c.used = c.head.captured_at;
        let due = *c.due.get_or_insert_with(|| Instant::now() + FLUSH_AFTER);
        // Until the disk reads only its retry wakes the thread (`write_due`): a capture never
        // brings back a write's time that passed meanwhile.
        if self.scanned {
            self.wake_by(due);
        }
        self.trim_memory(Some(key));
    }

    /// Keeps `key`'s loaded copy within [`SESSION_EVENTS`] and [`SESSION_BYTES`]: its oldest
    /// records go, and the copy then covers only what follows them (a record larger than the
    /// bound on its own goes too). Answers whether any went. A record goes at most once after it
    /// came, so however many one large record pushes out, the work is paid for by their adding:
    /// O(log n) per record, never a walk of the copy per record.
    fn bound(&mut self, key: &Key) -> bool {
        let cut = self.cut_to_bound(key);
        // A record a write did not tell went: its proofs keep where the copy sees from now.
        self.tell_since(key);
        cut
    }

    fn cut_to_bound(&mut self, key: &Key) -> bool {
        let events = session_events();
        let Store { copies, memory, .. } = self;
        let Some(c) = copies.get_mut(key) else { return false };
        let Some(held) = c.records.as_mut() else { return false };
        let mut cut = false;
        let mut opener_changed = false;
        while held.len() > events || c.memory > SESSION_BYTES {
            let Some((seq, old)) = held.pop_first() else { break };
            c.lines.remove(&seq);
            let old_bytes = record_bytes(&old);
            c.memory -= old_bytes;
            *memory -= old_bytes;
            c.head.first_seq = c.head.first_seq.max(seq.saturating_add(1));
            c.head.last_seq = c.head.last_seq.max(c.head.first_seq - 1);
            c.head.from_start = false;
            // A record of a prompt's life no write reported goes with no proof taking it (review
            // of #37284 at 91b1343d, F1): a proof that needed it is not whole, so the copy saw
            // every record only from past it (`open_delivery::whole`).
            if c.fresh.remove(&seq) && !crate::hub::journal_restore::rules_of_91b() {
                c.head.since = c.head.since.max(seq.saturating_add(1));
            }
            // Keep only the latest evicted prompt, not steers. This preserves the opener
            // when a long live turn pushes its own prompt out of the bounded record run.
            if starts_turn(&old) {
                c.head.turn_opener = Some(old);
                opener_changed = true;
            }
            cut = true;
        }
        if opener_changed {
            self.charge(key);
        }
        cut
    }

    /// Within [`MEMORY_BYTES`]: written copies' records are unloaded, least recently used first;
    /// then the least recently used copy not written yet goes.
    fn trim_memory(&mut self, keep: Option<&Key>) {
        while self.memory > MEMORY_BYTES {
            let loaded =
                self.copies.iter().filter(|(k, c)| c.records.is_some() && Some(*k) != keep);
            let lru = |(k, c): (&Key, &Kept)| (c.used, k.clone());
            // Written: on disk, and nothing since (a copy not written yet has no file).
            let unload =
                loaded.clone().filter(|(_, c)| c.disk > 0 && c.due.is_none()).map(lru).min();
            if let Some((_, key)) = unload {
                if let Some(c) = self.copies.get_mut(&key) {
                    crate::gauges::peer_notices().snapshot_unloads.fetch_add(1, Ordering::Relaxed);
                    c.records = None;
                    c.lines = disk::Lines::new();
                    self.memory -= std::mem::take(&mut c.memory);
                }
                continue;
            }
            let Some((_, key)) = loaded.map(lru).min() else { break };
            self.bound_warns.note("memory", &key);
            self.remove(&key);
        }
    }

    /// Within [`KEPT_TOTAL`]: the least recently used written copy goes, file and all; then (none
    /// left) the least recently used copy not written yet.
    /// `keep`, the copy charged, goes too only when it is written (one a scan restored).
    fn trim_kept(&mut self, keep: &Key) {
        while self.own > KEPT_TOTAL {
            let written = |c: &Kept| c.disk > 0 && c.due.is_none();
            let others = self.copies.iter().filter(|(k, c)| *k != keep || written(c));
            let lru = |(k, c): (&Key, &Kept)| (c.used, k.clone(), c.due.is_some());
            let oldest = others.clone().filter(|(_, c)| written(c)).map(lru).min();
            let Some((_, key, unwritten)) = oldest.or_else(|| others.map(lru).min()) else {
                break;
            };
            if unwritten {
                self.bound_warns.note("kept", &key);
            }
            self.evict(&key);
        }
    }

    /// Starts `key`'s copy (one already there goes), counting what it costs itself.
    fn insert(&mut self, key: Key, copy: Kept) {
        self.discard(&key);
        self.evicted.remove(&key);
        self.copies.insert(key.clone(), copy);
        self.charge(&key);
    }

    /// Counts again what `key`'s copy costs itself, after its head changed.
    fn charge(&mut self, key: &Key) {
        // A head no file can hold (the whole line, as `write_one` measures it) is not kept, nor
        // counted.
        let line = |c: &Kept| serde_json::to_vec(&c.head).map_or(u64::MAX, |h| h.len() as u64);
        // An oversized prompt must not evict an otherwise useful tail. The optional opener
        // shares the existing head bound, including the row and serialization overhead.
        let too_large = self.copies.get_mut(key).is_some_and(|c| {
            if disk::head_fits(line(c)) {
                return false;
            }
            // Count a second time only when removing an oversized opener changed the head.
            c.head.turn_opener.take().is_none() || !disk::head_fits(line(c))
        });
        if too_large {
            self.remove(key);
            return;
        }
        let Some(c) = self.copies.get_mut(key) else { return };
        let own = KEPT_BYTES
            + (key.0.len() + key.1.len()) as u64
            + record_bytes(&c.head.summary)
            + c.head.turn_opener.as_ref().map_or(0, record_bytes);
        self.own = self.own - std::mem::replace(&mut c.own, own) + own;
        self.trim_kept(key);
    }

    /// Reads `key`'s records in when they are only on disk; a copy whose records do not read
    /// goes, and one whose file the filesystem did not read stays, unread (review of #37284 at
    /// c4a1c13b, F1: c4a1c13b kept it only for `ahead`, and the next page or live record removed
    /// it). Answers whether its records are loaded.
    fn load(&mut self, key: &Key) -> bool {
        self.read_in(key, !crate::hub::journal_restore::rules_of_c4a1()) == Loaded::Yes
    }

    /// [`Self::load`], and with `keep`, a copy whose file the filesystem did not read (an I/O
    /// error, not what it holds) stays as it is, unread (review of #37284 at 8b5f3063, F1): its
    /// records may be past where the peer's journal ends.
    fn read_in(&mut self, key: &Key, keep: bool) -> Loaded {
        let Some(c) = self.copies.get(key) else { return Loaded::Gone };
        if c.records.is_some() {
            return Loaded::Yes;
        }
        let read = match disk::path(&self.root, key) {
            Some(_) if c.disk > FILE_BYTES => Err(anyhow::anyhow!("past its bound")),
            Some(path) => {
                crate::gauges::peer_notices().snapshot_reads.fetch_add(1, Ordering::Relaxed);
                disk::read(&path, key)
            }
            None => Err(anyhow::anyhow!("a name that cannot be kept")),
        };
        match read {
            Ok(Some((mut head, records))) => {
                let bytes: u64 = records.values().map(record_bytes).sum();
                // What it covers holds every record it has, whatever an earlier run wrote.
                let (lo, hi) =
                    (records.keys().next().copied(), records.keys().next_back().copied());
                head.last_seq = head.last_seq.max(hi.unwrap_or(0));
                if head.first_seq == 0 || lo.is_some_and(|lo| lo < head.first_seq) {
                    head.first_seq = if head.from_start { 1 } else { lo.unwrap_or(1) };
                }
                head.from_start = head.first_seq <= 1;
                if let Some(c) = self.copies.get_mut(key) {
                    c.head = head;
                    c.records = Some(records);
                    c.lines = disk::Lines::new();
                    c.memory = bytes;
                }
                self.memory += bytes;
                self.charge(key);
                // Within this run's bounds (an earlier run's may have been larger), written so.
                if self.bound(key)
                    && let Some(c) = self.copies.get_mut(key)
                {
                    let due = *c.due.get_or_insert_with(|| Instant::now() + FLUSH_AFTER);
                    self.wake_by(due);
                }
                self.trim_memory(Some(key));
                Loaded::Yes
            }
            Err(e) if keep && !crate::hub::journal_restore::rules_of_8b5f() && unread(&e) => {
                tracing::warn!(peer = %key.0, session = %key.1, "peer snapshot: a copy did not read; it stays: {e:#}");
                Loaded::Unread
            }
            other => {
                if let Err(e) = other {
                    tracing::warn!(peer = %key.0, session = %key.1, "peer snapshot: a copy that does not read goes: {e:#}");
                }
                self.remove(key);
                Loaded::Gone
            }
        }
    }

    /// Whether a copy an earlier run kept of `key` (of `generation`) may stand, given what this
    /// run was told before the disk could be read: not of a removed peer, nor a purged
    /// generation, nor another generation than the listed one, nor a session a full list left out.
    fn admits(&self, key: &Key, generation: Option<u64>) -> bool {
        if self.unread_all
            || self.forgotten.contains(&key.0)
            || self.unread.contains(key)
            || self.copies.contains_key(key)
        {
            return false;
        }
        if let Some(bar) = self.barred.get(key)
            && (bar.is_none() || generation.is_none_or(|g| bar.is_some_and(|b| g <= b)))
        {
            return false;
        }
        match self.listed.get(key) {
            Some(listed) => listed.is_some() && *listed == generation,
            None => !self.full_listed.contains(&key.0),
        }
    }

    /// Every copy on disk, by its head; anything else there goes. Until it reads, nothing is
    /// written or removed (what the disk holds is not known), and it is tried again with backoff.
    fn scan(&mut self) -> bool {
        // A head the filesystem did not read (an I/O error, not what the file holds) is a disk
        // that does not read, as a directory is (review of #37284 at 8b5f3063, F1): 8b5f3063
        // removed its copy as a stray, and with it records past where the peer's journal ends.
        let found = disk::scan(&self.root).and_then(|mut found| {
            let heads = std::mem::take(&mut found.copies).into_iter().map(|(key, path, bytes)| {
                let head = disk::read_head(&path, &key);
                match head {
                    Err(e) if !crate::hub::journal_restore::rules_of_8b5f() && unread(&e) => Err(e),
                    head => Ok((key, path, bytes, head.ok().flatten())),
                }
            });
            Ok((heads.collect::<anyhow::Result<Vec<_>>>()?, found))
        });
        let (heads, found) = match found {
            Ok(found) => found,
            Err(e) => {
                let wait = backoff(self.scan_retry.map(|(_, d)| d));
                if self.scan_retry.is_none() {
                    tracing::warn!("peer snapshots: could not read {}: {e:#}", self.root.display());
                }
                self.scan_retry = Some((Instant::now() + wait, wait));
                self.wake_by(Instant::now() + wait);
                return false;
            }
        };
        self.scanned = true;
        self.scan_retry = None;
        for (path, bytes) in found.stray {
            self.unlink(path, bytes);
        }
        for dir in found.empty {
            // Only while empty: a copy written in it meanwhile stays (a removed peer added again).
            let _ = std::fs::remove_dir(dir);
        }
        for (key, path, bytes, head) in heads {
            match head {
                Some(head) if bytes <= FILE_BYTES && self.admits(&key, head.generation) => {
                    self.insert(key, Kept::new(head, bytes));
                }
                _ => self.unlink(path, bytes),
            }
        }
        self.forgotten.clear();
        self.unread.clear();
        self.unread_all = false;
        self.evict_disk(None, 0);
        true
    }

    /// Removes `key`'s copy as a bound does ([`Store::remove`]), remembering how far it covered
    /// ([`Store::evicted`]), within [`EVICTED_KEYS`].
    fn evict(&mut self, key: &Key) {
        let covered = self.copies.get(key).and_then(|c| c.head.generation);
        self.remove(key);
        let Some(covered) = covered else { return };
        if self.evicted.len() >= EVICTED_KEYS
            && !self.evicted.contains_key(key)
            && let Some(old) = self.evicted.keys().next().cloned()
        {
            self.evicted.remove(&old);
        }
        self.evicted.insert(key.clone(), covered);
    }

    /// Removes `key`'s copy and its file, and, before the disk reads, what an earlier run kept
    /// of it.
    fn remove(&mut self, key: &Key) {
        if !self.scanned && !self.unread.contains(key) {
            if self.unread.len() < UNREAD_KEYS {
                self.unread.insert(key.clone());
            } else {
                self.unread_all = true;
            }
        }
        self.discard(key);
    }

    /// Removes `key`'s copy and its file.
    fn discard(&mut self, key: &Key) {
        self.tell_since(key);
        let Some(c) = self.copies.remove(key) else { return };
        self.memory -= c.memory;
        self.own -= c.own;
        if c.disk > 0
            && let Some(path) = disk::path(&self.root, key)
        {
            self.unlink(path, c.disk);
        }
    }

    /// Removes `path`; one the filesystem refuses stays counted and is tried again.
    fn unlink(&mut self, path: PathBuf, bytes: u64) {
        if let Err(e) = disk::remove(&path) {
            tracing::warn!("peer snapshot: could not remove {}: {e}; trying again", path.display());
            *self.dead.entry(path).or_default() += bytes;
            let (at, _) =
                *self.dead_retry.get_or_insert((Instant::now() + RETRY_FIRST, RETRY_FIRST));
            self.wake_by(at);
        } else {
            self.emptied(&path);
        }
    }

    /// After `path` went: its peer directory goes too once it is empty (one still in use is not
    /// empty, and a write makes it again). Never recursive.
    fn emptied(&self, path: &Path) {
        if let Some(dir) = path.parent().filter(|d| *d != self.root) {
            let _ = crate::home_fs::remove_dir(dir);
        }
    }

    fn sweep(&mut self) {
        let dead: Vec<(PathBuf, u64)> = self.dead.drain().collect();
        let before = self.dead_retry.take();
        for (path, bytes) in dead {
            if disk::remove(&path).is_err() {
                self.dead.insert(path, bytes);
            } else {
                self.emptied(&path);
            }
        }
        if !self.dead.is_empty() {
            let wait = backoff(before.map(|(_, d)| d));
            self.dead_retry = Some((Instant::now() + wait, wait));
        }
    }

    /// Bytes on disk with `size` for `key`'s file instead of its own: every other copy's file and
    /// every refused removal.
    fn disk_with(&self, key: Option<&Key>, size: u64) -> u64 {
        let others = self.copies.iter().filter(|(k, _)| Some(*k) != key).map(|(_, c)| c.disk);
        others.sum::<u64>() + self.dead.values().sum::<u64>() + size
    }

    /// Evicts the least recently used other copies until `size` for `key` fits [`TOTAL_BYTES`]:
    /// written ones first, then (none left) one not written yet, which goes whole, records and
    /// file, so no later record joins it with a gap. Answers whether it fits.
    fn evict_disk(&mut self, key: Option<&Key>, size: u64) -> bool {
        while self.disk_with(key, size) > TOTAL_BYTES {
            let others = self.copies.iter().filter(|(k, c)| Some(*k) != key && c.disk > 0);
            let victim = others
                .clone()
                .filter(|(_, c)| c.due.is_none())
                .min_by_key(|(_, c)| c.used)
                .or_else(|| others.min_by_key(|(_, c)| c.used))
                .map(|(k, c)| (k.clone(), c.due.is_some()));
            let Some((victim, unwritten)) = victim else { return false };
            if unwritten {
                tracing::warn!(peer = %victim.0, session = %victim.1, "peer snapshot: unwritten copies past the disk bound; this one goes");
            }
            self.evict(&victim);
        }
        true
    }

    /// Does what is due: a refused removal tried again, a scan that failed, and the writes due
    /// of `peer` (None: all); `when` says which are due.
    fn write_due(&mut self, peer: Option<&str>, when: When) {
        let now = Instant::now();
        let last = when == When::Last;
        if self.dead_retry.is_some_and(|(at, _)| last || at <= now) {
            self.sweep();
        }
        if !self.scanned && self.scan_retry.is_some_and(|(at, _)| last || at <= now) {
            self.scan();
        }
        // Until the disk reads, nothing is written: its retry wakes the thread, once.
        let due: Vec<Key> = if !self.scanned {
            Vec::new()
        } else {
            self.copies
                .iter()
                .filter(|(k, c)| {
                    let early = last || (when == When::Pending && c.failures == 0);
                    c.due.is_some_and(|d| early || d <= now) && peer.is_none_or(|p| k.0 == p)
                })
                .map(|(k, _)| k.clone())
                .collect()
        };
        for key in due {
            // A timed write past the rate waits its turn; a flush or the last write does not.
            let wait = self.budget_at.filter(|at| when == When::Due && *at > now);
            if let (Some(at), Some(c)) = (wait, self.copies.get_mut(&key)) {
                c.due = Some(at);
                continue;
            }
            let before = self.bytes_written;
            if let Err(e) = self.write_one(&key) {
                self.failed(&key, &e);
            }
            let cost = Duration::from_secs_f64(
                (self.bytes_written - before) as f64 / WRITE_BYTES_PER_SEC as f64,
            );
            self.budget_at = Some(self.budget_at.map_or(now, |at| at.max(now)) + cost);
        }
        // Writes wait for the scan, so only its retry wakes the thread until then (never a spin
        // on writes that are due and cannot run).
        let due = self.copies.values().filter_map(|c| c.due).min().filter(|_| self.scanned);
        let retries = [self.dead_retry, self.scan_retry.filter(|_| !self.scanned)];
        self.wake = due.into_iter().chain(retries.into_iter().flatten().map(|(at, _)| at)).min();
    }

    fn write_one(&mut self, key: &Key) -> anyhow::Result<()> {
        if !self.scanned {
            anyhow::bail!("the snapshot directory does not read");
        }
        if disk::path(&self.root, key).is_none() {
            // An id with no file name never writes: not kept, never retried.
            self.remove(key);
            return Ok(());
        }
        if self.copies.get(key).is_none_or(|c| c.records.is_none()) {
            return Ok(());
        }
        // The proofs go first (review of #37284 at a088585e, F3): a copy whose proofs are not
        // on disk writes that it does not vouch for its records through those (`since`), so a
        // proof that missed a later record of its prompt is never whole, after a restart too.
        let unsaved = !crate::hub::journal_restore::rules_of_a088() && !self.tell_written(key);
        #[cfg(test)]
        if stops_before_write(key) {
            anyhow::bail!("tests only: the daemon stopped before the copy's file was written");
        }
        let Some(c) = self.copies.get_mut(key) else { return Ok(()) };
        let Some(records) = &c.records else { return Ok(()) };
        let mut bytes = std::mem::take(&mut self.buf);
        let changed = disk::encode_into(&c.head, records, &mut c.lines, &mut bytes);
        let wrote = self.write_encoded(key, &bytes, changed);
        self.buf = bytes;
        if !wrote? {
            return Ok(());
        }
        if crate::hub::journal_restore::rules_of_a088() {
            // a088585e: told after the write, kept as told whatever the outbox's save did.
            self.tell_written(key);
        }
        if unsaved {
            // Told again until their proofs are on disk.
            self.failed(key, &anyhow::anyhow!("its records' proofs are not on disk yet"));
        }
        self.trim_memory(None);
        Ok(())
    }

    /// Puts `bytes`, `key`'s copy encoded whole (`changed`: what that encoding changed), on disk:
    /// nothing when the file this run wrote holds the same but for its capture time, an append
    /// of its new records and head when it only gained records past the file's, else the whole
    /// copy. Answers false when the copy was not kept (past its bound).
    fn write_encoded(
        &mut self,
        key: &Key,
        bytes: &[u8],
        changed: disk::Changed,
    ) -> anyhow::Result<bool> {
        let Some(c) = self.copies.get(key) else { return Ok(false) };
        let (hash, last) = (disk::content_hash(&c.head, bytes), (c.written, c.disk));
        let (file_max, whole, first_seq) = (c.file_max, c.whole, c.head.first_seq);
        let new_max = c.lines.keys().next_back().copied().unwrap_or(0);
        // Its head line as `encode` wrote it, not serialized again; an empty one did not serialize.
        let head = match bytes.iter().position(|b| *b == b'\n') {
            Some(0) | None => u64::MAX,
            Some(len) => len as u64,
        };
        if !disk::head_fits(head) || bytes.len() as u64 > FILE_BYTES {
            // Its head (its row) is past what a copy may hold, as a restart reads it: not kept.
            tracing::warn!(peer = %key.0, session = %key.1, "peer snapshot past its bound; not kept");
            self.remove(key);
            return Ok(false);
        }
        // The file as this run left it is still there whole (a stat, no read; a file gone, cut
        // or grown from under the store is written again).
        let path = disk::path(&self.root, key);
        let on_disk = |size: u64| {
            path.as_deref().is_some_and(|p| {
                std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file() && m.len() == size)
            })
        };
        if last.0 == Some(hash) && on_disk(last.1) {
            // The same content as the file this run wrote, but for its capture time: nothing on
            // disk is touched (no temporary file, no rename).
            self.wrote(key, hash, last.1, None);
            return Ok(true);
        }
        let appendable = last.0.is_some()
            && file_max > 0
            && changed.new_from.is_none_or(|s| s > file_max)
            && changed.dropped_to.is_none_or(|s| s < first_seq);
        if appendable {
            let mut tail = std::mem::take(&mut self.tail);
            disk::encode_append(
                &bytes[..=head as usize],
                &self.copies[key].lines,
                file_max,
                &mut tail,
            );
            let total = last.1 + tail.len() as u64;
            let fits = total <= whole.saturating_mul(2).max(bytes.len() as u64)
                && total <= FILE_BYTES
                && self.evict_disk(Some(key), total);
            let appended = fits
                && disk::append(self.append, &self.root, key, last.1, &tail)
                    .inspect_err(|e| {
                        tracing::debug!(peer = %key.0, session = %key.1, "peer snapshot: append refused ({e:#}); written whole");
                    })
                    .is_ok();
            let grew = tail.len() as u64;
            self.tail = tail;
            if appended {
                self.bytes_written += grew;
                self.appends += 1;
                self.wrote(key, hash, total, Some((new_max, None)));
                return Ok(true);
            }
        }
        if !self.evict_disk(Some(key), bytes.len() as u64) {
            anyhow::bail!("no room within the peer snapshots' total bound");
        }
        let written = disk::write(self.write, &self.root, key, bytes)?;
        self.bytes_written += written;
        if let Some(path) = path {
            // The write took the place of a file whose removal was refused.
            self.dead.remove(&path);
        }
        self.wrote(key, hash, written, Some((new_max, Some(written))));
        Ok(true)
    }

    /// `key`'s file is `size` bytes holding content `hash`; `file`: the highest seq it holds now
    /// and, for a whole write, its bytes (None: unchanged).
    fn wrote(&mut self, key: &Key, hash: u64, size: u64, file: Option<(u64, Option<u64>)>) {
        if let Some(c) = self.copies.get_mut(key) {
            c.disk = size;
            c.written = Some(hash);
            if let Some((max, whole)) = file {
                c.file_max = max;
                if let Some(whole) = whole {
                    c.whole = whole;
                }
            }
            (c.due, c.retry, c.failures) = (None, None, 0);
        }
    }

    /// Tells the hook ([`Written`]) the records of prompts' lives `key`'s copy took since it last
    /// told them; they are told only once the hook answers their proofs on disk. When it does
    /// not, the copy vouches for its records only past them (`since`), as for a record its
    /// bound cuts before a write tells it, and they are told again at its next write. Answers
    /// whether none is left untold. Only records the copy holds: one a bound cut is gone.
    fn tell_written(&mut self, key: &Key) -> bool {
        let Some(c) = self.copies.get_mut(key) else { return true };
        let records: Vec<Value> = c
            .records
            .as_ref()
            .map(|held| c.fresh.iter().filter_map(|s| held.get(s)).cloned().collect())
            .unwrap_or_default();
        let link = c.fresh_link.unwrap_or_default();
        let since = c.head.since;
        let Some(generation) = c.head.generation.filter(|_| !records.is_empty()) else {
            c.fresh.clear();
            c.fresh_link = None;
            self.tell_since(key);
            return true;
        };
        let hook = self.written.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let saved = hook.is_none_or(|hook| hook(key, generation, link, records, since));
        let Some(c) = self.copies.get_mut(key) else { return saved };
        if saved {
            c.told_since = c.told_since.max(since);
        }
        if saved || crate::hub::journal_restore::rules_of_a088() {
            c.fresh.clear();
            c.fresh_link = None;
        } else if let Some(last) = c.fresh.last() {
            c.head.since = c.head.since.max(last.saturating_add(1));
        }
        saved
    }

    /// Tells the hook ([`Written`]), with no records, the seq from which `key`'s copy saw every
    /// record, when it moved past what the hook last took: the proofs pinned to the copy keep
    /// it, and one it says missed a record is never whole, once the copy goes too
    /// (`open_delivery.rs` `cut`; review of #37284 at 918d2403, F1). One not saved is told
    /// again at the copy's next write, or before it goes.
    fn tell_since(&mut self, key: &Key) {
        if crate::hub::journal_restore::rules_of_918d() {
            return;
        }
        let Some(c) = self.copies.get(key) else { return };
        let (since, link) = (c.head.since, c.fresh_link.unwrap_or_default());
        let Some(generation) = c.head.generation.filter(|_| since > c.told_since) else { return };
        let hook = self.written.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let saved = hook.is_none_or(|hook| hook(key, generation, link, Vec::new(), since));
        if saved && let Some(c) = self.copies.get_mut(key) {
            c.told_since = since;
        }
    }

    fn failed(&mut self, key: &Key, e: &anyhow::Error) {
        let Some(c) = self.copies.get_mut(key) else { return };
        c.failures += 1;
        if c.failures == 1 || c.failures % 20 == 0 {
            tracing::warn!(peer = %key.0, session = %key.1, failures = c.failures, "peer snapshot not written; trying again: {e:#}");
        }
        let wait = backoff(c.retry);
        c.retry = Some(wait);
        let due = Instant::now() + wait;
        c.due = Some(due);
        self.wake_by(due);
    }
}

/// Tests only: the chats (peer, session) whose next copy write stops once its records were
/// told (`Store::tell_written`) and before its file is written: a daemon that stopped there
/// (review of #37284 at 27f3761b, F1).
// test-hook-allow: armed per chat id, and only that chat's write takes it
#[cfg(test)]
static STOP_BEFORE_WRITE: StdMutex<Vec<(String, String)>> = StdMutex::new(Vec::new());

#[cfg(test)]
pub(crate) fn stop_before_write_once(key: &Key) {
    STOP_BEFORE_WRITE.lock().unwrap_or_else(|e| e.into_inner()).push(key.clone());
}

/// Whether [`stop_before_write_once`] armed `key`'s write; it takes the arming.
#[cfg(test)]
fn stops_before_write(key: &Key) -> bool {
    let mut armed = STOP_BEFORE_WRITE.lock().unwrap_or_else(|e| e.into_inner());
    let at = armed.iter().position(|k| k == key);
    at.map(|at| armed.swap_remove(at)).is_some()
}

impl Hub {
    /// Whether `link` is still the link of peer `peer` while `generation` is the instance
    /// registered under the name (the store checks again, in order: `Store::fresh_link`).
    /// Sends a capture's op when it is of instance `generation` and link `link` still. The peer
    /// Arc is looked up before the rows snapshot, so the current link check fences a stale call;
    /// replacement itself remains serialized by the peer's generation and row checks.
    fn capture_on(&self, peer: &str, (generation, link): (u64, u64), send: impl FnOnce()) {
        let Some(_current) = self.peer(peer).filter(|p| p.generation == generation) else {
            return;
        };
        #[cfg(test)]
        if let Some(hook) =
            self.peer_notice_projection_hook.lock().unwrap_or_else(|e| e.into_inner()).clone()
        {
            hook.pause();
        }
        // The rows fence, then the registry with no lock (`peer_table.rs`).
        let _rows = self.remote_sessions.fence();
        let Some(current) = self.peers.get(peer).filter(|p| p.generation == generation) else {
            return;
        };
        if self.peer_snapshots.allows(generation) && current.link_epoch() == link {
            send();
        }
    }

    /// The generation (`createdAt`) peer `peer` lists for session `mux` now (a forwarded page's
    /// `Page::asked` is the one the row it was resolved by named).
    #[cfg(test)]
    pub fn listed_generation(&self, peer: &str, mux: &str) -> Option<u64> {
        self.resolve_remote(&format!("{peer}/{mux}")).and_then(|(_, _, row)| created_at(&row))
    }

    /// Keeps a live record of peer `peer`'s session `mux` (`apply_peer_notice`), which came on
    /// link `link`; `listed`: the caller found its row (none: nothing is kept).
    pub(super) fn capture_peer_record(
        &self,
        (peer, generation, link): (&str, u64, u64),
        mux: &str,
        listed: bool,
        r: &EventRecord,
    ) {
        if r.seq == 0 || r.dir == "peer" || !listed {
            return;
        }
        let value = json!({"sessionId": mux, "seq": r.seq, "at": r.at, "dir": r.dir, "kind": r.kind, "msg": r.msg});
        self.capture_on(peer, (generation, link), || {
            self.peer_snapshots.record((peer, mux), (generation, link), value);
        });
    }

    /// Peer `peer`'s session `mux` has a record at `seq` its link is not sent live
    /// (`method::MUX_UNSENT`): the copy continues past it, as a record there would continue it.
    pub(super) fn capture_peer_unsent(
        &self,
        (peer, generation, link): (&str, u64, u64),
        mux: &str,
        seq: u64,
    ) {
        if seq == 0 {
            return;
        }
        self.capture_on(peer, (generation, link), || {
            self.peer_snapshots.unsent((peer, mux), (generation, link), seq);
        });
    }

    /// Keeps a page of peer `peer`'s session `mux` this daemon forwarded (`_acpmux/attach`,
    /// `_acpmux/events`; `server/peer_forward.rs`), asked on link `link` while the row named
    /// generation `asked`; `events`: an `_acpmux/events` page, else an attach. Only a run of the
    /// chat as a client reads it is kept: not a page of older history (a `beforeSeq` short of
    /// [`warm::NEWEST`]), nor one of some kinds only that leaves the transcript out (the app's
    /// attach asks for `transcript` and a few more, which its live records follow too). A read
    /// ahead (`warm.rs`) is kept here too.
    pub fn capture_peer_page(
        &self,
        on: (&str, u64, u64, Option<u64>),
        (mux, events): (&str, bool),
        params: &Value,
        result: &Value,
    ) {
        let (peer, generation, link, _) = on;
        if let Some(page) = self.peer_page(on, (mux, events), params, result) {
            self.capture_on(peer, (generation, link), || {
                self.peer_snapshots.page((peer, mux), page);
            });
        }
    }

    /// [`Self::capture_peer_page`] for a read ahead (`warm.rs`, `PeerSnapshots::page_ahead`):
    /// answers false when the store had no room for it, so the round stops.
    pub(super) fn capture_peer_page_ahead(
        &self,
        on: (&str, u64, u64, Option<u64>),
        mux: &str,
        params: &Value,
        result: &Value,
    ) -> bool {
        let (peer, generation, link, _) = on;
        let Some(page) = self.peer_page(on, (mux, true), params, result) else { return true };
        let mut room = true;
        self.capture_on(peer, (generation, link), || {
            room = self.peer_snapshots.page_ahead((peer, mux), page);
        });
        room
    }

    /// The page [`Self::capture_peer_page`] keeps of `result`, when it keeps one.
    fn peer_page(
        &self,
        (peer, generation, link, asked): (&str, u64, u64, Option<u64>),
        (mux, events): (&str, bool),
        params: &Value,
        result: &Value,
    ) -> Option<Page> {
        // `kinds` is a name or a list of names (`EventKinds`): without `transcript`, the page
        // leaves the chat out. So does a page of one subagent's records (`subagent`).
        let transcript = |k: &Value| k.as_str() == Some("transcript");
        // A recap starts at a reader-specific cursor, not at the start of the shared journal.
        let leaves_out = params.get("sinceSeen") == Some(&Value::Bool(true))
            || params.get("subagent").is_some_and(|v| !v.is_null())
            || match params.get("kinds") {
                None | Some(Value::Null) => false,
                Some(Value::Array(kinds)) => !kinds.iter().any(transcript),
                Some(kind) => !transcript(kind),
            };
        // A page of the newest records (`beforeSeq` past every seq and no `afterSeq`: the pane's
        // read-ahead, a read ahead here, `warm.rs`) is the chat's run as an attach's is. One with
        // an `afterSeq` too is the newest `limit` records after it, which need not start there.
        let before = params.get("beforeSeq").filter(|v| !v.is_null());
        let after = params.get("afterSeq").filter(|v| !v.is_null());
        let newest =
            after.is_none() && before.and_then(Value::as_u64).is_some_and(|b| b >= warm::NEWEST);
        if (before.is_some() && !newest) || leaves_out {
            return None;
        }
        let records = result.get("events").and_then(Value::as_array)?;
        Some(Page {
            link: (generation, link),
            asked,
            // An attach names it in its session, an events page beside its records (acpmux 5/8 and
            // later). A page that names none (an older peer's events page) only joins a copy of
            // the generation asked, never starts one: a generation read before the request cannot
            // say which journal answered it.
            generation: result.get("session").and_then(created_at).or_else(|| created_at(result)),
            // `_acpmux/events` with no `afterSeq` pages forward from the first record.
            after: params
                .get("afterSeq")
                .and_then(Value::as_u64)
                .or((events && !newest).then_some(0)),
            has_more: result.get("hasMore") != Some(&Value::Bool(false)),
            host_last_seq: result.get("lastSeq").and_then(Value::as_u64),
            // Only a peer that says how far its page holds is taken past the page's last record.
            through: result.get("pageThrough").and_then(Value::as_u64),
            row: self.resolve_remote(&format!("{peer}/{mux}")).map(|(_, _, row)| row),
            turn_opener: result.get("turnOpener").filter(|v| !v.is_null()).cloned(),
            records: records.clone(),
        })
    }
}

mod clear;
pub(crate) use clear::clear_offline;
mod read;
pub(super) mod warm;

#[cfg(test)]
#[path = "peer_snapshot_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "move_sim_tests.rs"]
mod move_sim_tests;
