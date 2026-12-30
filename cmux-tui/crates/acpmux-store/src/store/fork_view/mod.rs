//! A fork's history by reference. Fork Conversation copied every transcript record of the chat
//! into the fork's log before it answered: a 531-turn chat's fork wrote ~250,000 records and the
//! app waited the whole time (Leo, 2026-11-06: "it's so SLOW"; "it shouldn't have duplicated all
//! chats right?"). A fork made now writes none: its meta names the chat and the seq it was forked
//! through ([`HistoryRef`]), its own log starts past that seq, and [`ForkView`], the store every
//! reader goes through, shows the chat's [`HISTORY_KINDS`] records through that seq before the
//! fork's own. The cost of a fork no longer grows with the chat.
//!
//! The chat's log is only appended to, and retention keeps every record's `seq`
//! (`store/compact.rs`), so the records a fork shows never change under it. The reference ends
//! when the chat it names goes, or when the fork's own files are read or moved as files (a
//! transfer to another machine): then the history is written into the fork's own log as segment
//! `000000` (a log's own segments start at `000001`, `LocalStore::open_writer`), and its meta
//! drops the reference ([`ForkView::materialize`]). Until the meta drops it, a read takes the
//! fork's own records past the seq only, so a segment `000000` written meanwhile is never read
//! twice. A fork of a fork names the fork, whose own view this one reads through.
//!
//! A store that cannot write segment `000000` ([`StoreOps::history_writer`], the journal store's
//! log) gets copies as before (`hub/fork.rs`).

use super::*;
use std::sync::RwLock;

#[path = "../fork_view_fence.rs"]
mod fence;
pub use fence::{HistoryFence, fence_history, folder_to_replace};

/// The records a fork shows of its chat: what attach replays as the chat's transcript.
pub const HISTORY_KINDS: &[&str] = &[
    "user_message",
    "agent_message_chunk",
    "agent_thought_chunk",
    "tool_call",
    "tool_call_update",
    "turn_started",
    "turn_result",
    "turn_end",
];

/// The chat a fork shows the history of, through `through_seq`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HistoryRef {
    pub session: String,
    pub through_seq: u64,
}

/// Writes a fork's history as its log's first segment; nothing is in place until `commit`.
pub trait HistoryWriter {
    fn write(&mut self, record: &EventRecord) -> Result<()>;
    fn commit(self: Box<Self>) -> Result<()>;
}

/// Which of the inner store's backward reads a [`ForkView`] read takes.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Back {
    Plain,
    Indexed,
    Checked,
}

/// The store the hub reads and writes through: `inner`, with every fork that names a
/// [`HistoryRef`] shown with its chat's history ([module docs](self)).
pub struct ForkView {
    inner: Box<dyn Store>,
    /// What this view knows of the references ([`Refs`]).
    refs: RwLock<Refs>,
    /// Held exclusively by `materialize` for the whole write, so one fork's history is written
    /// once, by the delete and compaction of a chat, by a cold archive's commit, and by a save of
    /// a meta that names a reference, from its check to its write; shared by each read of a fork's
    /// history: a save that read the reference first cannot write it back after the drop (review
    /// of #37020: after a restart the fork named its deleted chat again; two writes of one fork's
    /// history raced).
    ///
    /// Lock order: the hub's `Session::append_lock` (a retention or cold archive commit takes it
    /// first, `hub/retention.rs`, `hub/cold_archive.rs`), then this, then the inner store's own
    /// locks (`LocalStore`'s writers', then its cold lock). This view takes no session lock under
    /// it, and nothing under the inner store's locks takes it.
    dropping: crate::worker_lock::RwLock<()>,
    /// Count of active non-fork reads that bypassed `dropping`. Dekker-paired (`SeqCst`) with
    /// `cold_committing` so `commit_cold` never renames `events/` mid-read without making
    /// non-fork reads contend on the global `dropping` RwLock.
    active_reads: std::sync::atomic::AtomicUsize,
    /// True only while `commit_cold` holds `dropping` exclusively to check `active_reads` and
    /// commit a cold archive.
    cold_committing: std::sync::atomic::AtomicBool,
}

thread_local! {
    /// Whether this thread holds `dropping` already: a fork of a fork reads its parent through
    /// this view again, and a write reads the history it writes, under the hold they started.
    static HELD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Tests: this thread says so, once, when it is about to wait for `dropping` held exclusively
    /// by another thread.
    pub static NOTE_DROPPING_WAIT: super::log_sync::Note =
        const { std::cell::RefCell::new(None) };
}

/// A hold of [`ForkView`]'s `dropping`, or none when this thread holds it already.
pub(super) enum Held<'a> {
    Shared(#[allow(dead_code)] crate::worker_lock::ReadHold<'a, ()>),
    Exclusive(#[allow(dead_code)] std::sync::RwLockWriteGuard<'a, ()>),
    Nested,
}

impl Drop for Held<'_> {
    fn drop(&mut self) {
        if !matches!(self, Held::Nested) {
            HELD.with(|h| h.set(false));
        }
    }
}

/// Read access guard returned by [`ForkView::read_access`]: either a lock-free non-fork read
/// tracked in `active_reads`, or a `dropping` shared/nested hold for an unmaterialized fork.
pub(super) enum ReadGuard<'a> {
    Direct(&'a std::sync::atomic::AtomicUsize),
    Held(#[allow(dead_code)] Held<'a>),
}

impl Drop for ReadGuard<'_> {
    fn drop(&mut self) {
        if let ReadGuard::Direct(counter) = self {
            counter.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        }
    }
}

/// Marks `cold_committing` while `commit_cold` holds `dropping` exclusively; resets before
/// `dropping` is released.
pub(super) struct ColdCommitting<'a>(&'a std::sync::atomic::AtomicBool);

impl<'a> ColdCommitting<'a> {
    pub(super) fn enter(flag: &'a std::sync::atomic::AtomicBool) -> Self {
        flag.store(true, std::sync::atomic::Ordering::SeqCst);
        Self(flag)
    }
}

impl Drop for ColdCommitting<'_> {
    fn drop(&mut self) {
        self.0.store(false, std::sync::atomic::Ordering::SeqCst);
    }
}

/// Every reference is read from a session's stored meta before it is used, and once dropped it
/// never comes back: a meta loaded before the drop and noted after it names it no more.
#[derive(Default)]
struct Refs {
    /// Each referencing fork's reference.
    by_fork: HashMap<String, HistoryRef>,
    /// The sessions whose meta this view has read: any other is read before its reference is
    /// asked for, so a fork of a fork opened before the store's full list reads through both
    /// (review of #37020).
    known: std::collections::HashSet<String>,
    /// Forks whose history was written into their logs, with the seq it was shown through.
    dropped: HashMap<String, u64>,
    /// Whether the whole store was listed: before then, `forks_of` lists it first.
    listed: bool,
    /// The chats under a [`HistoryFence`], with how many hold one: no fork references them.
    fenced: HashMap<String, usize>,
}

/// How long a write of a fork's history waits for that fork's first save, and a new fork for a
/// move or delete of its chat to end.
const FORK_SAVE_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// A fork reserved and not saved yet, past [`FORK_SAVE_WAIT`]: its history has nowhere to go.
#[derive(Debug)]
struct ForkUnsaved;

impl std::fmt::Display for ForkUnsaved {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a fork of this chat is still being made, so the chat's history cannot be written into it yet")
    }
}

impl std::error::Error for ForkUnsaved {}

fn is_history(kind: &str) -> bool {
    HISTORY_KINDS.contains(&kind)
}

impl ForkView {
    pub fn new(inner: Box<dyn Store>) -> Self {
        Self {
            inner,
            refs: Default::default(),
            dropping: Default::default(),
            active_reads: std::sync::atomic::AtomicUsize::new(0),
            cold_committing: std::sync::atomic::AtomicBool::new(false),
        }
    }

    /// The history `id` references, if any. A meta that cannot be read is an error, never taken
    /// for one that names none: a read of a fork of a fork would then show only that chat's own
    /// records, and a copy made from it (an export, a write of the history) would keep that for
    /// good (review of #37020). It is read again next time.
    fn reference(&self, id: &str) -> Result<Option<HistoryRef>> {
        {
            let refs = self.refs.read().unwrap_or_else(|e| e.into_inner());
            if refs.known.contains(id) {
                return Ok(refs.by_fork.get(id).cloned());
            }
        }
        match self.inner.load(id) {
            Ok(Some(meta)) => self.note(&meta),
            Ok(None) => {
                self.refs.write().unwrap_or_else(|e| e.into_inner()).known.insert(id.to_owned());
            }
            Err(e) => {
                return Err(e.context(format!("chat {id}: its history's source is unreadable")));
            }
        }
        Ok(self.refs.read().unwrap_or_else(|e| e.into_inner()).by_fork.get(id).cloned())
    }

    fn note(&self, meta: &SessionMeta) {
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        refs.known.insert(meta.id.clone());
        match &meta.history_from {
            Some(r) if !refs.dropped.contains_key(&meta.id) => {
                refs.by_fork.insert(meta.id.clone(), r.clone())
            }
            _ => refs.by_fork.remove(&meta.id),
        };
    }

    /// Writes the history `id` references into its own log and drops the reference: before its
    /// chat goes, or before its files are read or moved as files. Nothing for a session that
    /// references none. A failure leaves the reference as it was.
    pub fn materialize(&self, id: &str) -> Result<()> {
        // Most chats reference no history: that is read under a shared hold, so asking for one's
        // folder does not wait for a long read of any chat to end (a move's begin waited seconds
        // for a pack's read of a large log). No write of a reference runs under a shared hold,
        // so a chat that names none here would name none under the exclusive one either.
        let hr = {
            let _reading = self.shared();
            match self.reference(id)? {
                Some(hr) => hr,
                None => return Ok(()),
            }
        };
        // Rehydrate cold/cloud archives outside `dropping` so a slow cloud fetch never holds
        // the exclusive lock across all chats.
        self.warm_fork_chain(id, &hr)?;
        self.exclusive_awaiting_forks(|| self.materialize_locked(id))
    }
}

mod ops_impl;
mod store_impl;

#[path = "../fork_view_prefix.rs"]
mod prefix;

#[cfg(test)]
#[path = "../fork_view_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "../fork_view_stall_tests.rs"]
mod stall_tests;
