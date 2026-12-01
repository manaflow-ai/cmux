//! Part of `Hub`; see `hub/mod.rs`. A local copy of peer sessions' events: a client paints a
//! paused or offline peer's chat at once (maybe stale), then catches up via `afterSeq`
//! (cmuxterm-hq#4381). The peer's journal is the authority, a copy never a lease or
//! checkpoint; records past a peer back on an older disk go back to it (`restore.rs`). Files:
//! `disk.rs`. One thread (`Store`) owns copies and files, fed in order; sends never wait, reads
//! and flushes wait at most [`ANSWER_WITHIN`].
//!
//! Growth (generation = `createdAt`):
//! - The peer's list (`listed`) names each generation; older rows, other generations and
//!   unlisted copies lose; a purged one (`barred`) returns only after a full list omits it.
//! - Ops from a `Link` older than the peer's newest are dropped.
//! - A copy covers `first_seq..=last_seq`; only a page naming the listed generation (`asked`)
//!   starts or replaces it, `_acpmux/events` pages only extend. A page joins adjacent or inside;
//!   else newer replaces, older drops. A peer behind the copy on an unjoined link (older disk,
//!   fresh machine) gets the extra records back (`hub/journal_restore.rs`), gap and all, or is
//!   replaced if it refuses. A rewind that then passed the copy shows only by `createdAt`.
//! - Live records extend only a copy joined on their link, one seq at a time; none after
//!   `_acpmux/lagged` until a page.
//!
//! Bounds: [`SESSION_EVENTS`], [`SESSION_BYTES`], [`FILE_BYTES`], [`HEAD_BYTES`] per copy;
//! [`TOTAL_BYTES`] on disk, refused removals too (LRU goes, else writes wait); [`MEMORY_BYTES`]
//! loaded (written unload first); [`KEPT_TOTAL`] overhead; [`QUEUED_BYTES`] queued, at least
//! [`OP_BYTES`] an op (overflow drops the peer's copies until it lists again). Failures retry
//! 1 s doubling to 60 s (`daemon/persist_retry.rs`), never exit. No disk change until the
//! directory is this user's (no symlink); then `Store::admits` applies what happened meanwhile.
//! Leased peers (Cloud VMs) are kept: no URL, port or token is stored.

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
/// Thread allocation counts (`disk_tests.rs`) for Linux scale tests.
#[cfg(all(test, target_os = "linux"))]
pub(crate) use disk::tests::{
    thread_allocations, thread_peak_bytes, thread_peak_start, thread_peak_take,
};
use disk::{Head, Key, Writer, record_bytes, seq_of};
#[cfg(debug_assertions)]
pub(crate) use restore::reads_fail;
/// For `journal_restore_tests.rs`.
#[cfg(test)]
pub(crate) use restore::row_of;

/// Records and bytes one peer session keeps; more than an attach page (400).
pub(crate) const SESSION_EVENTS: usize = if cfg!(test) { 40 } else { 1000 };
pub(crate) const SESSION_BYTES: u64 = if cfg!(test) { 16 << 10 } else { 2 << 20 };
/// Head line (row) cap; bigger: not kept.
pub(crate) const HEAD_BYTES: u64 = if cfg!(test) { 4 << 10 } else { 256 << 10 };
/// File cap, read or written; past it, no copy.
pub(crate) const FILE_BYTES: u64 = SESSION_BYTES + HEAD_BYTES;
/// Bytes every copy's file keeps together, refused removals included.
pub(crate) const TOTAL_BYTES: u64 = if cfg!(test) { 40 << 10 } else { 64 << 20 };
/// Loaded records, all copies. 16 MB churned 2,000 live copies (17k rereads per coord-sim
/// fan-in run); 64 MB reread none (cmux#49864) for up to 48 MB more RSS.
const MEMORY_BYTES: u64 = if cfg!(test) { 24 << 10 } else { 64 << 20 };
/// Evicted keys read-ahead skips (`Store::covers`).
const EVICTED_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Purged sessions whose generation is barred (`Store::bar`).
const BARRED_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Removals noted before the disk reads; past it, all old data goes.
const UNREAD_KEYS: usize = if cfg!(test) { 8 } else { 4096 };
/// Bytes of captures sent to the store's thread and not yet taken.
const QUEUED_BYTES: u64 = if cfg!(test) { 64 << 10 } else { 16 << 20 };
/// Read-ahead pages' share of [`QUEUED_BYTES`] (`warm.rs`); past it a page waits an interval,
/// never causing `Op::LostPeer`. Uncapped, a full queue dropped all copies, reread each
/// round (25 peers, load 266, 2026-11-22).
const WARM_QUEUED_BYTES: u64 = QUEUED_BYTES / 2;
/// Batches a streaming turn's writes, not one per token.
const FLUSH_AFTER: Duration = Duration::from_millis(if cfg!(test) { 10 } else { 2000 });
/// Timed-write rate. Whole rewrites (`disk::write`) every [`FLUSH_AFTER`] hit 14-23 MB/s;
/// fseventsd passed 40 GB, the Mac OOM-panicked (2026-11-24 21:35). Past it writes wait
/// (`Store::budget_at`), not flushes or shutdown. 256 KB/s ≤ ~22 GB/day.
const WRITE_BYTES_PER_SEC: u64 = if cfg!(test) { 64 << 10 } else { 256 << 10 };
const RETRY_FIRST: Duration = Duration::from_millis(if cfg!(test) { 10 } else { 1000 });
const RETRY_MAX: Duration = Duration::from_secs(60);
/// The longest a read or a flush waits for the store's thread.
const ANSWER_WITHIN: Duration = Duration::from_secs(5);
/// Never copied: a stale peer's `retry.nextAt` may have fired.
const VOLATILE_ROW_FIELDS: &[&str] = &["retry"];
/// Left out as a census row does (`views::CENSUS_LEAVES_OUT`), unused by `read.rs` and
/// `session_move_snapshot.rs`. Rows averaged 45 KB (83 KB `timeBreakdown`, 55 KB `tools` at
/// most): 74 heads filled 80% of [`KEPT_TOTAL`], so read-ahead (`warm.rs`) churned 1,200-1,400
/// fseventsd events/min (2026-11-23).
const LEFT_OUT_ROW_FIELDS: &[&str] = &[views::CENSUS_LEAVES_OUT, "tools", "toolsMutable"];
/// Per-op queue cost; bounds empty ops.
const OP_BYTES: u64 = 256;
/// Per-copy overhead (key, retry); counts empty, disk-only copies in [`KEPT_TOTAL`].
const KEPT_BYTES: u64 = 256;
/// Sum of `Kept::own`, loaded or not.
const KEPT_TOTAL: u64 = if cfg!(test) { 16 << 10 } else { 4 << 20 };
/// Listed generations kept, all peers; extras keep no copy until a full list frees room.
const LISTED_KEYS: usize = if cfg!(test) { 64 } else { 65536 };

/// (`Peer::generation`, `Peer::link_epoch`): both only grow, so later links compare greater.
pub(crate) type Link = (u64, u64);

/// Forwarded `attach`/`events` page.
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
    /// Peer `lastSeq`, for `Store::behind`.
    pub host_last_seq: Option<u64>,
    /// `pageThrough` (peer `lastSeq` before the page): complete through it. Absent, the page
    /// covers only its own records.
    pub through: Option<u64>,
    pub row: Option<Value>,
    pub turn_opener: Option<Value>,
    pub records: Vec<Value>,
}

impl Page {
    /// Where the peer's journal is the copy's history: `lastSeq`, capped by the row's
    /// `recoveredAfter`. 8b5f3063 used `lastSeq` alone, joining a fresh machine's recovery over
    /// restored records (#37284 review, F2).
    fn seen(&self) -> Option<u64> {
        let seen = self.host_last_seq.or(self.through);
        let from = self.row.as_ref().and_then(|r| r.get("recoveredAfter")).and_then(Value::as_u64);
        match from.filter(|_| !crate::hub::journal_restore::rules_of_8b5f()) {
            Some(from) => seen.map(|s| s.min(from)),
            None => seen,
        }
    }

    /// Seqs fully covered: after `A`, `A+1` to the last record; newest, the first record (first
    /// seq if complete) to the last. Complete pages run to `through`; a log read is whole to its
    /// last record.
    fn covers(&self) -> Option<(u64, u64)> {
        let seqs = || self.records.iter().filter_map(seq_of);
        let (min, max) = (seqs().min(), seqs().max());
        let to = self.through.max(max);
        match self.after {
            Some(after) => {
                // A catch-up with nothing new covers no seq yet still joins on its link.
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

/// As attach: prompts, never steers.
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
    /// Queue full: the peer's copies go.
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
    /// Records past rows' `lastSeq`, and copy starts (`restore.rs`).
    Ahead {
        peer: String,
        rows: Vec<restore::Row>,
        reply: mpsc::SyncSender<Option<(Vec<restore::Ahead>, crate::hub::open_delivery::Since)>>,
    },
    /// Restore answer: journal ends at `last`, or None (refused: copy goes); only on the newest
    /// `link` and same generation.
    Restored {
        key: Key,
        link: Link,
        generation: u64,
        last: Option<u64>,
    },
}

/// Told after a copy's write: key, generation, newest link of its new prompt-life records,
/// those records (proofs, `open_delivery.rs`), and `since` (seq it saw all from). Answers
/// whether the proofs are on disk; until then they count untold (review of #37284 at
/// a088585e, F3). Re-told empty when `since` moves and before the copy goes, so a known
/// miss outlives it (review of #37284 at 918d2403, F1).
pub(crate) type Written =
    Arc<dyn Fn(&(String, String), u64, Link, Vec<Value>, u64) -> bool + Send + Sync>;

/// Overflowed peers (true: incl. a removal) and flushes; each sent once till taken, so bounded.
#[derive(Default)]
struct Dropped {
    peers: HashMap<String, bool>,
    /// Unsent losses (no thread); go at next op.
    unsent: HashSet<String>,
    flushes: HashSet<Option<String>>,
}

/// Ops a panicked thread left for the next.
type Untaken = Arc<StdMutex<Vec<Op>>>;

/// Queued op and cost, returned once taken or dropped; one a dead thread left goes to
/// `Untaken`, taken first by the next (`Store::run`).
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

/// Queue, and handle a successor joins.
struct Thread {
    tx: mpsc::Sender<Queued>,
    handle: std::thread::JoinHandle<()>,
}

/// The hub's handle on the store's thread, started at the first op.
pub struct PeerSnapshots {
    dir: Option<PathBuf>,
    /// Bars older instances after a sign-out.
    generation_floor: AtomicU64,
    /// Failed or ended threads restart at the next op.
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
    /// At `disk::root(home)`; None keeps nothing.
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

    /// Never refused: `Dropped` bounds it.
    fn send(&self, cost: u64, op: Op) -> bool {
        self.queued.fetch_add(cost, Ordering::AcqRel);
        self.enqueue(cost, op)
    }

    /// `cost` is pre-counted; returned unsent or once taken. Unsent (no thread), the caller,
    /// holding `dropped`, sends a substitute.
    fn enqueue(&self, cost: u64, op: Op) -> bool {
        let (queued, untaken) = (self.queued.clone(), self.untaken.clone());
        let mut msg = Queued { cost, op: Some(op), queued, untaken };
        let Some(root) = &self.dir else {
            msg.op = None;
            return false;
        };
        let mut thread = self.tx.lock().unwrap_or_else(|e| e.into_inner());
        // A panicked thread restarts once, rereading the disk first.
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

    /// Atomically counts `cost` within [`QUEUED_BYTES`]; whether it fit.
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

    /// Past [`QUEUED_BYTES`] `op` drops for `Op::LostPeer`: the peer's copies go until it lists
    /// again, and nothing more of it is sent while the loss waits (bounded by peers). One lock
    /// keeps order. A lost `forget` rides the loss, which removes the peer.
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

    /// Sends each unsent loss once, with the next op or flush; whether none is left.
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

    /// Listed generations, all if `full`.
    pub(crate) fn listed(&self, peer: &str, rows: Vec<(String, Option<u64>)>, full: bool) {
        let cost = OP_BYTES + rows.iter().map(|(m, _)| m.len() as u64 + 16).sum::<u64>();
        self.admit(peer, cost, false, || Op::Listed { peer: peer.to_owned(), rows, full });
    }

    /// Purge: copy goes, `generation` (None: any) barred.
    pub(crate) fn gone(&self, peer: &str, mux: &str, generation: Option<u64>) {
        let key = (peer.to_owned(), mux.to_owned());
        let cost = OP_BYTES + (peer.len() + mux.len()) as u64;
        self.admit(peer, cost, false, || Op::Gone { key, generation });
    }

    /// Peer `peer` was removed: all of its copies go.
    pub(crate) fn forget_peer(&self, peer: &str) {
        self.admit(peer, OP_BYTES, true, || Op::ForgetPeer(peer.to_owned()));
    }

    /// Link dropped notices: no live records until a page; later-link copies unaffected.
    pub(crate) fn lagged(&self, peer: &str, link: Link) {
        self.admit(peer, OP_BYTES, false, || Op::Lagged { peer: peer.to_owned(), link });
    }

    pub(crate) fn page(&self, (peer, mux): (&str, &str), page: Page) {
        let cost = page_cost(mux, &page);
        self.admit(peer, cost, false, || Op::Page { key: (peer.to_owned(), mux.to_owned()), page });
    }

    /// Read-ahead page (`warm.rs`): as [`Self::page`] below [`WARM_QUEUED_BYTES`] with no loss
    /// waiting, else skipped; false (store behind) ends the round.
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

    /// Writes pending (None: all), no wait.
    pub(crate) fn flush(&self, peer: Option<&str>) {
        if self.dir.is_none() {
            return;
        }
        let peer = peer.map(str::to_owned);
        let mut dropped = self.dropped();
        // Unsent losses first (the flush must not write what they remove); none can go without a
        // thread. Marked once queued.
        if self.send_unsent(&mut dropped)
            && !dropped.flushes.contains(&peer)
            && self.send(OP_BYTES, Op::Flush { peer: peer.clone(), done: None })
        {
            dropped.flushes.insert(peer);
        }
    }

    /// Writes pending and waits up to [`ANSWER_WITHIN`] (shutdown). Free in `queued`: each
    /// caller waits on its own.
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

/// Blocks from async: on a multi-thread worker it tells the runtime first (as
/// `persist_retry.rs`); current-thread needs not.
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

/// Strips [`LEFT_OUT_ROW_FIELDS`] (new or old).
fn trim_row(row: &mut Value) {
    if let Some(obj) = row.as_object_mut() {
        for f in LEFT_OUT_ROW_FIELDS {
            obj.remove(*f);
        }
    }
}

/// `record`'s `sessionId` is `key`'s session.
fn of_session(record: &Value, key: &Key) -> bool {
    record.get("sessionId").and_then(Value::as_str) == Some(key.1.as_str())
}

/// `createdAt` of a session row or detail.
fn created_at(row: &Value) -> Option<u64> {
    row.get("createdAt").and_then(Value::as_u64)
}

/// Record floor (`hub::peer_snapshot_bound`).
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
    /// Last-encoded lines (`disk::encode_with`): only changed records reencode; uncharged.
    lines: disk::Lines,
    /// Bytes of `records`, and of its file on disk (0: none).
    memory: u64,
    disk: u64,
    /// Copy's own cost: [`KEPT_BYTES`], key, head; bounded by [`KEPT_TOTAL`].
    own: u64,
    /// Last join link, unless it lagged: only it continues.
    epoch: Option<Link>,
    /// Last join link: its lower `lastSeq` is late (`Store::behind`).
    joined: Option<Link>,
    /// Pending write's due; retry backoff.
    due: Option<Instant>,
    retry: Option<Duration>,
    failures: u64,
    /// Last use ms; restart reuses `capturedAt`.
    used: u64,
    /// Unwritten prompt-life seqs, told on write ([`Written`]).
    fresh: BTreeSet<u64>,
    /// The newest link `fresh`'s records came on.
    fresh_link: Option<Link>,
    /// Last written [`disk::content_hash`] (this run); equal skips. None: not yet.
    written: Option<u64>,
    /// The `since` the hook last took ([`Written`]); this run's only.
    told_since: u64,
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
        }
    }
}

/// What `Store::read_in` made of a copy.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Loaded {
    /// Its records are in.
    Yes,
    /// None: unkept, gone, or bad content.
    Gone,
    /// I/O error: stays, read again later.
    Unread,
}

/// I/O failure, not bad content (cut, oversized, foreign copies never read, retried or not).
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
    /// Other journal (none, new gen, rollback, gap): restart or drop.
    Restart,
}

struct Store {
    root: PathBuf,
    write: Writer,
    scanned: bool,
    scan_retry: Option<(Instant, Duration)>,
    copies: HashMap<Key, Kept>,
    /// Session generations (None: no copy), ≤ [`LISTED_KEYS`]; full lists omit None.
    listed: HashMap<Key, Option<u64>>,
    /// Full lists this run: unlisted is unowned.
    full_listed: HashSet<String>,
    barred: HashMap<Key, Option<u64>>,
    /// Bound-evicted generations ([`Store::trim_kept`], [`Store::evict_disk`]), ≤ [`EVICTED_KEYS`];
    /// `warm.rs` skips them. Else, with every VM read ahead (#52790), reevicting rewrote 14 MB/s
    /// (137 GB, 2026-11-25) and beachballed the Mac; #55956's reread-on-move still did 3-4 MB/s.
    evicted: HashMap<Key, u64>,
    /// Peers removed (or lost) pre-scan: files go at scan.
    forgotten: HashSet<String>,
    /// Sessions whose copy went pre-scan: older runs' files go at scan.
    unread: HashSet<Key>,
    /// Over [`UNREAD_KEYS`]: old runs' all go.
    unread_all: bool,
    /// Newest link per peer; older: late.
    links: HashMap<String, Link>,
    /// Refused removals, bytes; retry time.
    dead: HashMap<PathBuf, u64>,
    dead_retry: Option<(Instant, Duration)>,
    /// Next due (write/retry/scan): running min, so no walk per record.
    wake: Option<Instant>,
    /// Timed writes wait till here; each adds its bytes at [`WRITE_BYTES_PER_SEC`].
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

    /// Due work, then ops in order; final write once the hub drops. Joins a panicked
    /// predecessor and takes its `Untaken` as lost first.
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
            // Each op, so streams never stall due writes.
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
                // A purge spares newer generations; one naming none removes all.
                let newer = |g: Option<u64>| matches!((g, generation), (Some(g), Some(p)) if g > p);
                if !self.listed.get(&key).is_some_and(|l| newer(*l)) {
                    self.listed.remove(&key);
                }
                self.evicted.remove(&key);
                // None over a barred generation is that purge retold (hub's, then peer's), so the bar stays.
                let bar = match (self.barred.get(&key), generation) {
                    (Some(Some(a)), Some(b)) => Some((*a).max(b)),
                    (Some(Some(a)), None) => Some(*a),
                    (None, g) => g,
                    (Some(None), _) => None,
                };
                self.bar(key.clone(), bar);
                // Pre-scan the bar marks old-run files; newer stays.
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
                // Older links are late; records stop joining till a page; a late page is late (`joined`).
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
                // Flushes keep backoff; shutdown's (`done`) retries all.
                let when = if done.is_some() { When::Last } else { When::Pending };
                self.write_due(peer.as_deref(), when);
                if let Some(done) = done {
                    let _ = done.send(());
                }
            }
        }
    }

    /// Left by a dead thread, taken first: a flush drops (its waiter's reply goes); a peer op
    /// becomes a peer loss.
    fn untaken(&mut self, op: Op) {
        let (peer, forget) = match op {
            Op::Flush { peer, done: None } => {
                self.dropped.lock().unwrap_or_else(|e| e.into_inner()).flushes.remove(&peer);
                return;
            }
            Op::Flush { .. } => return,
            // Reply went with it: reads as nothing.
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

    /// Bars `key`, ≤ [`BARRED_KEYS`]; full, an idle bar goes first (moot by peer order), else
    /// any.
    fn bar(&mut self, key: Key, bar: Option<u64>) {
        if self.barred.len() >= BARRED_KEYS && !self.barred.contains_key(&key) {
            let idle = |k: &Key| !self.copies.contains_key(k) && !self.listed.contains_key(k);
            let old = self.barred.keys().find(|k| idle(k)).or_else(|| self.barred.keys().next());
            if let Some(old) = old.cloned() {
                self.barred.remove(&old);
                // Pre-scan the bar stood for old-run files: drop them all.
                if !self.scanned {
                    self.unread_all = true;
                }
            }
        }
        self.barred.insert(key, bar);
    }

    /// Lost ops: keep nothing of `peer` until it lists again, nor old-run files. `forget` drops
    /// it whole.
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
            // Dir goes only once empty, so a re-added peer keeps its copies.
            if let Some(dir) = disk::peer_dir(&self.root, peer) {
                let _ = crate::home_fs::remove_dir(dir);
            }
        } else {
            self.forget_unread(peer.to_owned());
        }
    }

    /// Pre-scan: `peer`'s old files go; past [`UNREAD_KEYS`] all do.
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
            // Generations (`createdAt`) only grow: an older row is a stale list (watch replies can
            // trail later notices), so ignored.
            if let (Some(Some(now)), Some(g)) = (self.listed.get(&key), generation)
                && g < *now
            {
                continue;
            }
            if let Some(bar) = self.barred.get(&key).copied() {
                // A pre-purge list relisting a purged generation: ignored; newer stays.
                if bar.is_none() || generation.is_none_or(|g| bar.is_some_and(|b| g <= b)) {
                    continue;
                }
                self.barred.remove(&key);
            }
            // None from a full-listed peer: unlisted.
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

    /// Whether `link` is newest (newer becomes it); older is dropped.
    fn fresh_link(&mut self, peer: &str, link: Link) -> bool {
        match self.links.get(peer) {
            Some(newest) if link < *newest => false,
            _ => {
                self.links.insert(peer.to_owned(), link);
                true
            }
        }
    }

    /// `page` behind `c` on an unjoined link: journal rolled back (old VM disk, restart). On
    /// the joined link it's just late.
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
        // Seqs < 2^53 (`seq_of`): a bound's `+ 1` can't overflow.
        let fits = |s: Option<u64>| s.is_none_or(|s| s < 1 << 53);
        // A record with no such seq makes the page not one: nothing of it is taken.
        if !(fits(page.after) && fits(page.through) && fits(page.host_last_seq))
            || page.records.iter().any(|r| seq_of(r).is_none())
        {
            return;
        }
        // No file name (id too long): never kept.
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
        // Oversized row: unwritable, not kept.
        let row = page.row.as_ref().map(|row| snapshot_row(row.clone()));
        if row.as_ref().is_some_and(|r| record_bytes(r) > HEAD_BYTES) {
            self.remove(key);
            return;
        }
        // Empty full attach starts an empty copy so live records join.
        let empty = page.generation == Some(generation)
            && page.after.is_none()
            && !page.has_more
            && page.records.is_empty();
        let covered = page.covers().or(empty.then_some((1, 0)));
        let Some((from, to)) = covered else {
            // Still, a peer behind voids the copy.
            if self
                .copies
                .get(key)
                .is_some_and(|c| Self::behind(c, &page, None) && !Self::keeps_ahead(c, &page))
            {
                self.remove(key);
            }
            return;
        };
        // Unread copy stays: continuation unknown (review of #37284 at c4a1c13b, F1: dropping it
        // lost newer restore records).
        if self.read_in(key, !crate::hub::journal_restore::rules_of_c4a1()) == Loaded::Unread {
            return;
        }
        match self.fate(key, &page, (from, to), generation) {
            Fate::Ignore => return,
            Fate::Join => {}
            Fate::Restart => {
                // Nothing crosses a gap; `open_delivery.rs` holds it.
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
        // Seen: max of `lastSeq` and claimed hold (a `hasMore` page's log went that far).
        let seen = page.host_last_seq.unwrap_or(0).max(page.through.unwrap_or(0)).max(to);
        h.host_last_seq = h.host_last_seq.max(seen);
        h.from_start = h.first_seq <= 1;
        // Keep only an opener before the run; a backward extension may contain it.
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

    /// Live record joins on its page's link, adjacent or inside, never leaving a hole.
    fn take_record(&mut self, key: &Key, link: Link, record: Value) {
        let Some(seq) = seq_of(&record) else { return };
        if !self.fresh_link(&key.0, link) || !of_session(&record, key) {
            return;
        }
        self.join_live(key, link, seq, vec![record]);
    }

    /// Seq not sent live (agent request/answer, `server::deliver`): covered as a record would
    /// be, so a lost record is never skipped.
    fn take_unsent(&mut self, key: &Key, link: Link, seq: u64) {
        // As `seq_of`: a seq a client's number holds exactly.
        if seq >= 1 << 53 || !self.fresh_link(&key.0, link) {
            return;
        }
        self.join_live(key, link, seq, vec![]);
    }

    /// Live `seq` (record or none) joins `key`.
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

    /// Notes `link` for the next write's report ([`Written`]).
    fn came_on(&mut self, key: &Key, link: Link) {
        if let Some(c) = self.copies.get_mut(key) {
            c.fresh_link = c.fresh_link.max(Some(link));
        }
    }

    /// Adds `records`, bounds them, makes the write due.
    fn add(&mut self, key: &Key, records: Vec<Value>) {
        let Store { copies, memory, .. } = self;
        let Some(c) = copies.get_mut(key) else { return };
        let Some(held) = c.records.as_mut() else { return };
        for r in records {
            let Some(seq) = seq_of(&r) else { continue };
            // Already held as is: a write tells it.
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
        // Pre-scan only retries wake (`write_due`); captures don't.
        if self.scanned {
            self.wake_by(due);
        }
        self.trim_memory(Some(key));
    }

    /// Cuts `key`'s oldest records to [`SESSION_EVENTS`]/[`SESSION_BYTES`] (oversize ones too);
    /// coverage follows. Whether any went. Each record goes once: O(log n) per record.
    fn bound(&mut self, key: &Key) -> bool {
        let cut = self.cut_to_bound(key);
        // Untold cuts move the proofs' `since`.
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
            // Unreported prompt record cut: `since` passes it (review of #37284 at 91b1343d, F1;
            // `open_delivery::whole`).
            if c.fresh.remove(&seq) && !crate::hub::journal_restore::rules_of_91b() {
                c.head.since = c.head.since.max(seq.saturating_add(1));
            }
            // Keep the latest evicted prompt (not steers) as the turn's opener.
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

    /// [`MEMORY_BYTES`]: unload LRU written, then drop LRU unwritten.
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

    /// [`KEPT_TOTAL`]: drop LRU written copy with file, then LRU unwritten; `keep` only if
    /// written.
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
        // Unfittable head (`write_one` line): dropped.
        let line = |c: &Kept| serde_json::to_vec(&c.head).map_or(u64::MAX, |h| h.len() as u64);
        // Oversized prompt mustn't evict the tail; the opener shares the head bound.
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

    /// Loads disk-only records; unreadable content drops, I/O failure stays unread (review of
    /// #37284 at c4a1c13b, F1). Whether loaded.
    fn load(&mut self, key: &Key) -> bool {
        self.read_in(key, !crate::hub::journal_restore::rules_of_c4a1()) == Loaded::Yes
    }

    /// [`Self::load`]; `keep` skips a copy on I/O error (#37284 8b5f3063 F1): it may
    /// hold records past the journal.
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

    /// Whether an earlier run's `key` copy may stand: no removed peer, purged or
    /// unlisted generation, or session a full list omitted.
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

    /// Disk copies by head; the rest go. Unread: no writes or removes; backoff retry.
    fn scan(&mut self) -> bool {
        // A head's I/O error is an unreadable disk (#37284 8b5f3063 F1); removing it
        // as a stray lost records past the journal.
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
            // Empty only: re-added peer's copy stays.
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

    /// [`Store::remove`], noted in [`Store::evicted`] (≤[`EVICTED_KEYS`])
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

    /// Drops `key`'s copy, file, and pre-scan copy.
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

    /// Drops `path`'s peer dir once empty. Never recursive.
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

    /// `size` for `key` + other copies + refused removals.
    fn disk_with(&self, key: Option<&Key>, size: u64) -> u64 {
        let others = self.copies.iter().filter(|(k, _)| Some(*k) != key).map(|(_, c)| c.disk);
        others.sum::<u64>() + self.dead.values().sum::<u64>() + size
    }

    /// Evicts LRU copies till `size` fits [`TOTAL_BYTES`], written first, else an
    /// unwritten one whole (no gap). Returns fit.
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

    /// Retry removals, scan; write `peer`'s due (None: all) per `when`.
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
            // Only timed writes wait for the rate.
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
        // Pre-scan, only its retry wakes: no spin on stuck writes.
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
        // Proofs first (#37284 a088585e F3): unsaved ones set `since`; a proof that missed
        // a record is never whole, restarts too.
        let unsaved = !crate::hub::journal_restore::rules_of_a088() && !self.tell_written(key);
        #[cfg(test)]
        if stops_before_write(key) {
            anyhow::bail!("tests only: the daemon stopped before the copy's file was written");
        }
        let Some(c) = self.copies.get_mut(key) else { return Ok(()) };
        let Some(records) = &c.records else { return Ok(()) };
        let bytes = disk::encode_with(&c.head, records, &mut c.lines);
        let (hash, last) = (disk::content_hash(&c.head, &bytes), (c.written, c.disk));
        // `encode`'s head line; empty: failed.
        let head = match bytes.iter().position(|b| *b == b'\n') {
            Some(0) | None => u64::MAX,
            Some(len) => len as u64,
        };
        if !disk::head_fits(head) || bytes.len() as u64 > FILE_BYTES {
            // Head (row) past a restart's bound.
            tracing::warn!(peer = %key.0, session = %key.1, "peer snapshot past its bound; not kept");
            self.remove(key);
            return Ok(());
        }
        if !self.evict_disk(Some(key), bytes.len() as u64) {
            anyhow::bail!("no room within the peer snapshots' total bound");
        }
        // Same content as this run's file bar capture time: touch no disk while it stays
        // whole (a stat; gone or cut: rewritten).
        let path = disk::path(&self.root, key);
        let size = bytes.len() as u64;
        let same = last == (Some(hash), size)
            && path.as_deref().is_some_and(|p| {
                std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file() && m.len() == size)
            });
        let written = if same {
            last.1
        } else {
            let written = disk::write(self.write, &self.root, key, &bytes)?;
            self.bytes_written += written;
            if let Some(path) = path {
                // The write took the place of a file whose removal was refused.
                self.dead.remove(&path);
            }
            written
        };
        if let Some(c) = self.copies.get_mut(key) {
            c.disk = written;
            c.written = Some(hash);
            (c.due, c.retry, c.failures) = (None, None, 0);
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

    /// Tells the hook ([`Written`]) `key`'s untold prompt-life records once their proofs are
    /// on disk; else the copy vouches only past them (`since`), retold next write.
    /// True if none untold; bound-cut ones are gone.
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

    /// Tells the hook ([`Written`]) the seq `key`'s copy saw all from: pinned proofs keep
    /// it; one missing a record is never whole (`open_delivery.rs` `cut`; #37284 918d2403
    /// F1). Unsaved: retold.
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

/// Tests: chats whose write stops after `Store::tell_written`, before the file (#37284
/// 27f3761b F1).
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
    /// Sends only while `peer` is instance `generation` on `link` (`Store::fresh_link`
    /// rechecks). Arc read before rows snapshot: link check fences stale calls; generation
    /// and row checks serialize replacement.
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

    /// `createdAt` `peer` lists for `mux` now (vs `Page::asked`).
    #[cfg(test)]
    pub fn listed_generation(&self, peer: &str, mux: &str) -> Option<u64> {
        self.resolve_remote(&format!("{peer}/{mux}")).and_then(|(_, _, row)| created_at(&row))
    }

    /// Keeps a live `mux` record (`apply_peer_notice`); only if `listed` (row found).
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

    /// Unsent record at `seq` (`method::MUX_UNSENT`): the copy continues past it.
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

    /// Keeps a forwarded `_acpmux/attach` (or, `events`, `_acpmux/events`) page of `mux`
    /// (`server/peer_forward.rs`) on `link`, row generation `asked`. Only a client's run:
    /// no older history (`beforeSeq` < [`warm::NEWEST`]) nor transcript-less kinds; read
    /// aheads too (`warm.rs`).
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

    /// Read-ahead [`Self::capture_peer_page`]; false (no room) stops the round.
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
        // `kinds` (`EventKinds`) sans `transcript`, or `subagent`, omits the chat.
        let transcript = |k: &Value| k.as_str() == Some("transcript");
        // A recap starts at a reader's cursor.
        let leaves_out = params.get("sinceSeen") == Some(&Value::Bool(true))
            || params.get("subagent").is_some_and(|v| !v.is_null())
            || match params.get("kinds") {
                None | Some(Value::Null) => false,
                Some(Value::Array(kinds)) => !kinds.iter().any(transcript),
                Some(kind) => !transcript(kind),
            };
        // Newest page (`beforeSeq` past all, no `afterSeq`; `warm.rs`) is the run, as attach;
        // with `afterSeq` it needn't start there.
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
            // Attach names it in session, events beside records (5/8+). Unnamed (older peer) only
            // joins the asked generation, never starts a copy.
            generation: result.get("session").and_then(created_at).or_else(|| created_at(result)),
            // `_acpmux/events` with no `afterSeq` pages forward from the first record.
            after: params
                .get("afterSeq")
                .and_then(Value::as_u64)
                .or((events && !newest).then_some(0)),
            has_more: result.get("hasMore") != Some(&Value::Bool(false)),
            host_last_seq: result.get("lastSeq").and_then(Value::as_u64),
            // Past last record only by `pageThrough`.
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
mod warm;

#[cfg(test)]
#[path = "peer_snapshot_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "move_sim_tests.rs"]
mod move_sim_tests;
