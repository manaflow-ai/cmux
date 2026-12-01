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
//! A store that cannot write segment `000000` ([`Store::history_writer`], the journal store's
//! log) gets copies as before (`hub/fork.rs`).

use super::*;
use std::sync::RwLock;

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

/// `id`'s forks hold its history themselves, and no fork references it until this is dropped:
/// held over a move that replaces the chat's folder, and over its delete ([`Store::release_history`]).
pub struct HistoryFence<'a> {
    store: &'a dyn Store,
    id: String,
}

impl Drop for HistoryFence<'_> {
    fn drop(&mut self) {
        self.store.end_release(&self.id);
    }
}

/// Takes a [`HistoryFence`] on `id`: an error, and no fence, when a fork could not take its history.
pub fn fence_history<'a>(store: &'a dyn Store, id: &str) -> Result<HistoryFence<'a>> {
    store.release_history(id)?;
    Ok(HistoryFence { store, id: id.to_owned() })
}

/// Each chat's last [`Store::release_history`] split on a [`ForkView`], until a move's finish
/// takes it ([`take_fence_steps`]). A return move's fence took 17503 ms and 6334 ms on a busy
/// host (offload probe, hetzner-2, 2026-12-01 18:44Z and 22:43Z) and 0-3 ms on every other pass,
/// and nothing said whether it waited for `dropping`, listed the store, reread unlisted metas or
/// wrote forks' histories.
static FENCE_STEPS: std::sync::Mutex<Option<HashMap<String, serde_json::Value>>> =
    std::sync::Mutex::new(None);

/// At most this many splits wait to be taken: a fence no move takes (a delete's) leaves its own.
const FENCE_STEPS_KEPT: usize = 64;

/// Chat `id`'s last fence split, once: `lockWaitMs` (waiting for `dropping`, retry sleeps
/// included), `tries`, `listMs`, `unlistedMs` and `unlisted`, `forks`, `materializeMs`, `totalMs`.
pub fn take_fence_steps(id: &str) -> Option<serde_json::Value> {
    FENCE_STEPS.lock().unwrap_or_else(|e| e.into_inner()).as_mut()?.remove(id)
}

/// Where one fence's time went ([`take_fence_steps`]).
#[derive(Default)]
struct FenceSplit {
    lock_wait: std::time::Duration,
    tries: u64,
    list: std::time::Duration,
    unlisted_read: std::time::Duration,
    unlisted: usize,
    forks: usize,
    materialize: std::time::Duration,
}

impl FenceSplit {
    fn keep(&self, id: &str, total: std::time::Duration) {
        let ms = |d: std::time::Duration| d.as_millis() as u64;
        let split = serde_json::json!({
            "lockWaitMs": ms(self.lock_wait), "tries": self.tries, "listMs": ms(self.list),
            "unlistedMs": ms(self.unlisted_read), "unlisted": self.unlisted, "forks": self.forks,
            "materializeMs": ms(self.materialize), "totalMs": ms(total),
        });
        if total >= std::time::Duration::from_secs(1) {
            tracing::info!(target: "acpmux::move_steps", what = "fence", chat = %id, "{split}");
        }
        let mut kept = FENCE_STEPS.lock().unwrap_or_else(|e| e.into_inner());
        let kept = kept.get_or_insert_with(HashMap::new);
        if kept.len() >= FENCE_STEPS_KEPT && !kept.contains_key(id) {
            kept.clear();
        }
        kept.insert(id.to_owned(), split);
    }
}

/// The chat's folder, for a move that replaces it whole, under a [`HistoryFence`]: none when the
/// chat has none on disk, and
/// an error when it has one the store would not give (a fork whose history could not be written
/// into it, `ForkView::session_dir`), since a move into it would add the incoming log to the old
/// one (review of #37020).
pub fn folder_to_replace(store: &dyn Store, id: &str) -> Result<Option<PathBuf>> {
    if let Some(dir) = store.session_dir(id) {
        return Ok(Some(dir));
    }
    if store.session_path(id).is_some_and(|path| crate::home_fs::symlink_metadata(path).is_ok()) {
        anyhow::bail!("its history could not be written into its folder; try the move again");
    }
    Ok(None)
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
}

thread_local! {
    /// Whether this thread holds `dropping` already: a fork of a fork reads its parent through
    /// this view again, and a write reads the history it writes, under the hold they started.
    static HELD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[cfg(test)]
thread_local! {
    /// Tests: this thread says so, once, when it is about to wait for `dropping` held exclusively
    /// by another thread.
    pub(super) static NOTE_DROPPING_WAIT: super::log_sync::Note =
        const { std::cell::RefCell::new(None) };
}

/// A hold of [`ForkView`]'s `dropping`, or none when this thread holds it already.
enum Held<'a> {
    Shared(#[allow(dead_code)] std::sync::RwLockReadGuard<'a, ()>),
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
        Self { inner, refs: Default::default(), dropping: Default::default() }
    }

    /// Held by every read of a fork's history for its whole run: a write of that history and the
    /// delete or compaction of its chat wait for it, so a read never takes a reference and then
    /// reads a chat already gone (review of #37020: an export wrote a fork with no history).
    fn shared(&self) -> Held<'_> {
        if HELD.with(|h| h.replace(true)) {
            return Held::Nested;
        }
        Held::Shared(self.dropping.read().unwrap_or_else(|e| e.into_inner()))
    }

    /// `f` under `dropping` ([`Self::exclusive`]), run again while a fork it must write is still
    /// being made ([`ForkUnsaved`]: reserved, its meta not saved yet). That fork saves in moments,
    /// under this same lock, so the lock is let go between tries, for at most
    /// [`FORK_SAVE_WAIT`]. A caller already under the lock (nested) gets one try: waiting there
    /// would hold off the very save it waits for.
    fn exclusive_awaiting_forks<T>(&self, mut f: impl FnMut() -> Result<T>) -> Result<T> {
        use cmux_tui_util::retry::{Attempt, Patience};
        Patience::new("a fork of this chat to be saved", FORK_SAVE_WAIT)
            .quiet()
            .spaced(std::time::Duration::from_millis(10), std::time::Duration::from_millis(200))
            .run(|| {
                let held = self.exclusive();
                let nested = matches!(held, Held::Nested);
                f().map_err(|e| {
                    if !nested && e.is::<ForkUnsaved>() {
                        Attempt::Retry(e)
                    } else {
                        Attempt::Fail(e)
                    }
                })
            })
    }

    /// [`Self::reserve_reference`]'s wait for a move or delete of the chat (`fenced`) to end.
    fn exclusive_unfenced(&self, chat: &str) -> Result<Held<'_>> {
        use cmux_tui_util::retry::{Attempt, Patience};
        Patience::new("a move or delete of the chat to end", FORK_SAVE_WAIT)
            .quiet()
            .spaced(std::time::Duration::from_millis(10), std::time::Duration::from_millis(200))
            .run(|| {
                let held = self.exclusive();
                let nested = matches!(held, Held::Nested);
                let fenced =
                    self.refs.read().unwrap_or_else(|e| e.into_inner()).fenced.contains_key(chat);
                match (fenced, nested) {
                    (false, _) => Ok(held),
                    (true, false) => Err(Attempt::Retry(())),
                    (true, true) => Err(Attempt::Fail(())),
                }
            })
            .map_err(|()| {
                anyhow::anyhow!("the chat is being moved or deleted, so it cannot be forked now")
            })
    }

    fn exclusive(&self) -> Held<'_> {
        if HELD.with(|h| h.replace(true)) {
            return Held::Nested;
        }
        #[cfg(test)]
        if self.dropping.write_would_wait() {
            super::log_sync::note(&NOTE_DROPPING_WAIT, "waits");
        }
        Held::Exclusive(self.dropping.write().unwrap_or_else(|e| e.into_inner()))
    }

    /// [`Self::exclusive`] if `dropping` is free now, else None: never waits. A writer that
    /// waits behind a long read holds every read after it (macOS queues new readers behind a
    /// waiting writer, `worker_lock.rs`), and every chat's log read goes through here: an
    /// export's history pack held a read for minutes on a Mac at load 105, a cold archive's
    /// commit queued behind it, and for 5 min every delivery, `events` page and inbox read
    /// queued behind that commit (2026-11-27).
    fn try_exclusive(&self) -> Option<Held<'_>> {
        if HELD.with(|h| h.replace(true)) {
            return Some(Held::Nested);
        }
        match self.dropping.try_write() {
            Some(guard) => Some(Held::Exclusive(guard)),
            None => {
                HELD.with(|h| h.set(false));
                None
            }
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
        {
            let _reading = self.shared();
            if self.reference(id)?.is_none() {
                return Ok(());
            }
        }
        self.exclusive_awaiting_forks(|| self.materialize_locked(id))
    }

    /// [`ForkView::materialize`] under `dropping`.
    fn materialize_locked(&self, id: &str) -> Result<()> {
        // Read under the lock: a write that ran first left none.
        let Some(reference) = self.reference(id)? else { return Ok(()) };
        // A fork reserved and not saved yet has no meta to hold the history's end, and no folder
        // made with it: the history would go nowhere, or into a folder its meta's save then
        // takes as already there. Its first save comes under `dropping` too, so the chat waits
        // for that save (review of #37020).
        let Some(mut meta) = self.inner.load(id)? else {
            return Err(ForkUnsaved.into());
        };
        let Some(mut writer) = self.inner.history_writer(id)? else {
            anyhow::bail!("this store cannot hold a fork's history");
        };
        let mut failed = None;
        // Strict, through every chat the reference passes: a line that does not read stops the
        // write, and the reference stays (review of #37020: a lenient read wrote what it could).
        self.scan_strict(&reference.session, 0, &mut |rec| {
            if rec.seq > reference.through_seq {
                return false;
            }
            if is_history(&rec.kind)
                && let Err(e) = writer.write(&rec)
            {
                failed = Some(e);
                return false;
            }
            true
        })?;
        if let Some(e) = failed {
            return Err(e);
        }
        // From the commit on, the fork's history is its own segment `000000`, each record written
        // again: a line may read differently than the chat's line did. Its count (its own plus
        // its chat's, `log_stamp`) goes past what it was before the write: no read under `dropping`
        // sees it in between, and after the drop it reads its own count alone.
        let shown = self.log_stamp(&reference.session)?;
        self.inner.bump_log_stamp(id, shown.saturating_add(1))?;
        writer.commit()?;
        // The meta first: if its save fails, the reference stands on disk and here, and the next
        // write replaces segment `000000` whole (review of #37020: a failed save left the
        // reference on disk and none here, so the written history was never read).
        meta.history_from = None;
        meta.history_kept_through = Some(reference.through_seq);
        self.inner.save(&meta)?;
        // Durable before the chat may go: a journal store's save only queues its record, and a
        // crash before it is written would bring back the reference to a deleted chat, whose
        // fork then shows none of the history written here (review of #37020 at 82dd442, F1).
        self.inner.flush_session(id)?;
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        refs.dropped.insert(id.to_owned(), reference.through_seq);
        refs.by_fork.remove(id);
        Ok(())
    }

    /// The forks that reference `id`'s history.
    fn forks_of(&self, id: &str) -> Result<Vec<String>> {
        self.forks_of_timed(id, &mut FenceSplit::default())
    }

    /// [`Self::forks_of`], adding its list and unlisted reads to `split`.
    fn forks_of_timed(&self, id: &str, split: &mut FenceSplit) -> Result<Vec<String>> {
        if !self.refs.read().unwrap_or_else(|e| e.into_inner()).listed {
            let listing = std::time::Instant::now();
            let listed = self.list();
            split.list += listing.elapsed();
            listed?;
        }
        // A chat the list left out (its meta did not read) may be a fork of this one: read it
        // again, and refuse while it still does not read (review of #37020: the delete went on
        // without it, and it lost its history).
        let reading = std::time::Instant::now();
        let unlisted = self.inner.unlisted();
        split.unlisted = unlisted.len();
        let read = self.note_unlisted(id, unlisted);
        split.unlisted_read += reading.elapsed();
        read?;
        let refs = self.refs.read().unwrap_or_else(|e| e.into_inner());
        Ok(refs.by_fork.iter().filter(|(_, r)| r.session == id).map(|(f, _)| f.clone()).collect())
    }

    /// Reads each chat the list left out ([`Self::forks_of`]).
    fn note_unlisted(&self, id: &str, unlisted: Vec<String>) -> Result<()> {
        for other in unlisted {
            match self.inner.load(&other) {
                Ok(Some(meta)) => self.note(&meta),
                Ok(None) => {}
                Err(e) => {
                    return Err(e.context(format!(
                        "chat {other}'s metadata does not read, and it may be a fork of {id}"
                    )));
                }
            }
        }
        Ok(())
    }
}

impl ForkView {
    /// `save` through `write`: a save that names no reference must not undo a materialize the
    /// hub's copy of the meta has not heard of, so once dropped, a reference never comes back.
    fn save_with(
        &self,
        meta: &SessionMeta,
        write: impl Fn(&SessionMeta) -> Result<()>,
    ) -> Result<()> {
        if meta.history_from.is_none() {
            write(meta)?;
            self.note(meta);
            return Ok(());
        }
        let _dropping = self.exclusive();
        let mut meta = meta.clone();
        let dropped =
            self.refs.read().unwrap_or_else(|e| e.into_inner()).dropped.get(&meta.id).copied();
        if let Some(through) = dropped {
            meta.history_from = None;
            meta.history_kept_through = Some(through);
        } else if let Some(stored) = self.inner.load(&meta.id)?
            && stored.history_from.is_none()
            && stored.history_kept_through.is_some()
        {
            // Written in by another process (an earlier daemon): its meta on disk says so.
            meta.history_from = None;
            meta.history_kept_through = stored.history_kept_through;
        }
        write(&meta)?;
        self.note(&meta);
        Ok(())
    }
}

impl Store for ForkView {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        let metas = self.inner.list()?;
        metas.iter().for_each(|m| self.note(m));
        self.refs.write().unwrap_or_else(|e| e.into_inner()).listed = true;
        Ok(metas)
    }
    fn unlisted(&self) -> Vec<String> {
        self.inner.unlisted()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        let meta = self.inner.load(id)?;
        if let Some(m) = &meta {
            self.note(m);
        }
        Ok(meta)
    }
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        let meta = self.inner.load_startup(id)?;
        if let Some(m) = &meta {
            self.note(m);
        }
        Ok(meta)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.save_with(meta, |meta| self.inner.save(meta))
    }
    /// A draft or a name (`ShowAfter::Written`): the inner store's own kept save, which waits for
    /// no sync (review of #37020: a draft through the default `save` waited one).
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.save_with(meta, |meta| self.inner.save_kept(meta))
    }
    /// The inner store's digest when the metadata goes through as it is; a fork's save may
    /// rewrite its history fields first (`save_with`), so that one gives none.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        if meta.history_from.is_some() {
            return match keep {
                ShowAfter::Durable => self.save(meta),
                ShowAfter::Written => self.save_kept(meta),
            }
            .map(|()| None);
        }
        let digest = self.inner.save_digest(meta, keep)?;
        self.note(meta);
        Ok(digest)
    }
    fn digest(&self, meta: &SessionMeta) -> Option<MetaDigest> {
        self.inner.digest(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.inner.append(id, record)
    }
    fn flush_session(&self, id: &str) -> Result<()> {
        self.inner.flush_session(id)
    }
    /// A journal restore's cut of `id`'s own records past `after` (`hub/journal_restore.rs`):
    /// the forks that show them get them first, as a retention commit does. The trait's own
    /// default stages through this view, which stages nothing for a store with no segments (the
    /// memory store), and the cut never happened.
    fn truncate_after(&self, id: &str, after: u64) -> Result<bool> {
        self.exclusive_awaiting_forks(|| {
            for fork in self.forks_of(id)? {
                self.materialize_locked(&fork)?;
            }
            self.inner.truncate_after(id, after)
        })
    }
    /// What a chat keeps while a journal restore holds it (`hub/restore_writer.rs`): the
    /// store's own, beside its log. The trait's default keeps nothing across a restart.
    fn keep_parked(&self, id: &str, kept: Option<&[u8]>) -> Result<()> {
        self.inner.keep_parked(id, kept)
    }
    fn kept_parked(&self, id: &str) -> Result<Option<Vec<u8>>> {
        self.inner.kept_parked(id)
    }
    /// The held tool output bodies of a chat (`store/deferred.rs`): the store's own, beside its
    /// log, a fork's beside its own.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        self.inner.keep_held(id, slot, held)
    }
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        self.inner.kept_held(id)
    }
    /// A fork's lines are its chat's history lines through the seq it was forked through, then
    /// its own, as `scan` shows them. A chunk ends where the history does.
    fn read_log(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.read_log(id, from, filter, stamp, marks, out);
        };
        let mut read = 0;
        if from <= r.through_seq {
            let history = LogFilter {
                through: filter.through.min(r.through_seq),
                kinds: Some(HISTORY_KINDS),
            };
            let chunk = self.read_log(&r.session, from, history, stamp, marks, out)?;
            if !out.is_empty() || !chunk.at_end || filter.through <= r.through_seq {
                return Ok(LogChunk {
                    at_end: chunk.at_end && filter.through <= r.through_seq,
                    ..chunk
                });
            }
            read = chunk.read;
        }
        let from = from.max(r.through_seq.saturating_add(1));
        let chunk = self.inner.read_log(id, from, filter, stamp, marks, out)?;
        Ok(LogChunk { read: chunk.read + read, ..chunk })
    }
    /// A fork's line at a seq through the one it was forked through is its chat's history line,
    /// read from that chat's log; a later one is its own.
    fn read_log_part(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        let _held = self.shared();
        match self.reference(id)? {
            Some(r) if seq <= r.through_seq => {
                self.read_log_part(&r.session, seq, offset, max, stamp, marks, out)
            }
            _ => self.inner.read_log_part(id, seq, offset, max, stamp, marks, out),
        }
    }
    /// A fork by reference reads its own count plus its chat's: a change to either log's lines
    /// changes what the fork shows.
    fn log_stamp(&self, id: &str) -> Result<u64> {
        let _held = self.shared();
        let own = self.inner.log_stamp(id)?;
        match self.reference(id)? {
            Some(r) => Ok(own.saturating_add(self.log_stamp(&r.session)?)),
            None => Ok(own),
        }
    }
    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        self.inner.bump_log_stamp(id, by)
    }
    fn sync_log_through(&self, id: &str, seq: u64) -> Result<()> {
        let _held = self.shared();
        if let Some(r) = self.reference(id)?
            && seq <= r.through_seq.saturating_add(1)
        {
            return self.sync_log_through(&r.session, seq);
        }
        self.inner.sync_log_through(id, seq)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.events(id, after, limit) };
        let mut out = Vec::new();
        if after < r.through_seq && limit > 0 {
            self.scan(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    out.push(rec);
                }
                out.len() < limit
            })?;
        }
        if out.len() < limit {
            out.extend(self.inner.events(id, after.max(r.through_seq), limit - out.len())?);
        }
        Ok(out)
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan(id, after, visit) };
        if !self.prefix(&r, after, visit)? {
            return Ok(());
        }
        self.inner.scan(id, after.max(r.through_seq), visit)
    }
    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        // A fork's own log is read as its lines; one read from its source is read as `scan`
        // reads it, each record serialized.
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_raw(id, after, visit);
        }
        let mut failed = None;
        self.scan(id, after, &mut |rec| match serde_json::to_vec(&rec) {
            Ok(line) => visit(&line),
            Err(e) => {
                failed = Some(e);
                false
            }
        })?;
        match failed {
            Some(e) => Err(e.into()),
            None => Ok(()),
        }
    }
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_matching(id, after, may_match, visit);
        };
        // The history a fork reads from its source is read whole, as `scan` reads it.
        if !self.prefix(&r, after, visit)? {
            return Ok(());
        }
        self.inner.scan_matching(id, after.max(r.through_seq), may_match, visit)
    }
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_strict(id, after, visit) };
        let mut going = true;
        if after < r.through_seq {
            self.scan_strict(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    going = visit(rec);
                }
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_strict(id, after.max(r.through_seq), visit)
    }
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Plain)
    }
    fn scan_back_matching(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: &dyn Fn(&[u8], &[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, Some(may_match), visit, Back::Plain)
    }
    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Indexed)
    }
    /// Forwarded, so a load's checked read reaches the inner store, which keeps the copies it
    /// makes (`Store::scan_back_checked`): the trait's default read the view's indexed one.
    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.back(id, after, before, skip, None, visit, Back::Checked)
    }
    fn scan_back_read(
        &self,
        checked: bool,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let read = if checked { Back::Checked } else { Back::Indexed };
        self.back(id, after, before, skip, None, visit, read)
    }
    /// A fork's view joins two logs: it keeps no restore point, and its load reads it whole.
    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        let _held = self.shared();
        match self.reference(id) {
            Ok(None) => self.inner.restore_point(id),
            _ => None,
        }
    }
    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _held = self.shared();
        match self.reference(id)? {
            None => self.inner.save_restore_point(id, bytes),
            Some(_) => Ok(()),
        }
    }
    /// A fork's view joins two logs: it keeps no inbox point, and its inbox restore reads it whole.
    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        let _held = self.shared();
        match self.reference(id) {
            Ok(None) => self.inner.inbox_point(id),
            _ => None,
        }
    }
    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _held = self.shared();
        match self.reference(id)? {
            None => self.inner.save_inbox_point(id, bytes),
            Some(_) => Ok(()),
        }
    }
    /// A fork's view joins two logs: an adoption of it reads it whole (`hub/hosts/checkpoint.rs`).
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        let _held = self.shared();
        match self.reference(id) {
            Ok(None) => self.inner.adoption_checkpoint(id),
            _ => None,
        }
    }
    fn save_adoption_checkpoint(&self, id: &str, bytes: Vec<u8>) -> Result<()> {
        let _held = self.shared();
        match self.reference(id)? {
            None => self.inner.save_adoption_checkpoint(id, bytes),
            Some(_) => Ok(()),
        }
    }
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_heads_from(id, from, hint, visit);
        }
        self.scan_heads(id, &mut |head| head.seq < from || visit(head, None))
    }
    fn scan_adoption_heads(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_adoption_heads(id, raw_from, visit);
        }
        self.scan_heads(id, &mut |head| visit(head, None))
    }
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.tail_after(id, after) };
        let (mut count, mut last) = (0, after);
        self.prefix(&r, after, &mut |rec| {
            count += 1;
            last = last.max(rec.seq);
            true
        })?;
        let (own, own_last) = self.inner.tail_after(id, after.max(r.through_seq))?;
        Ok((count + own, if own > 0 { own_last } else { last }))
    }
    /// A fork's own log alone takes its store's read; one that shows its chat's history reads
    /// the joined view back (`scan_back`).
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        {
            let _held = self.shared();
            if self.reference(id)?.is_none() {
                return self.inner.newest_window(id, before, n);
            }
        }
        newest_window_by_scan(self, id, before, n)
    }
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_kinds(id, kinds, visit) };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds(&r.session, &shown, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_kinds(id, kinds, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    /// `scan_kinds`'s join, `keep` shown the heads of both sides: the parent's past the fork
    /// point and the fork's own before it are shown and never visited, which only keeps more.
    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&super::KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_kinds_keyed(id, kinds, keep, visit);
        };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds_keyed(&r.session, &shown, keep, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner
            .scan_kinds_keyed(id, kinds, keep, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else {
            return self.inner.scan_kinds_strict(id, kinds, visit);
        };
        let shown: Vec<&str> = kinds.iter().copied().filter(|k| is_history(k)).collect();
        let mut going = true;
        if !shown.is_empty() {
            self.scan_kinds_strict(&r.session, &shown, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                going = visit(rec);
                going
            })?;
        }
        if !going {
            return Ok(());
        }
        self.inner.scan_kinds_strict(id, kinds, &mut |rec| rec.seq <= r.through_seq || visit(rec))
    }
    /// A fork's view is read whole (it keeps no restore point): its kinds as `scan_kinds` joins
    /// them, past `after`.
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_kinds_after(id, after, kinds, visit);
        }
        self.scan_kinds(id, kinds, &mut |rec| rec.seq <= after || visit(rec))
    }
    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.scan_kinds_after_strict(id, after, kinds, visit);
        }
        self.scan_kinds_strict(id, kinds, &mut |rec| rec.seq <= after || visit(rec))
    }
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.scan_heads(id, visit) };
        let mut going = true;
        self.scan_heads(&r.session, &mut |head| {
            if head.seq > r.through_seq {
                return false;
            }
            if is_history(head.kind) {
                going = visit(head);
            }
            going
        })?;
        if !going {
            return Ok(());
        }
        self.inner.scan_heads(id, &mut |head| head.seq <= r.through_seq || visit(head))
    }
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        let _held = self.shared();
        let Some(r) = self.reference(id)? else { return self.inner.search_records(id, visit) };
        self.search_records(&r.session, &mut |rec| {
            if rec.seq <= r.through_seq {
                visit(rec);
            }
        })?;
        self.inner.search_records(id, &mut |rec| {
            if rec.seq > r.through_seq {
                visit(rec);
            }
        })
    }

    fn conversation_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        // A commit to cold storage or a fork's materialization cannot cross the read.
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.conversation_entries(id, visit);
        }
        crate::session_search::project_records(|feed| self.search_records(id, feed), visit)
    }

    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        let _held = self.shared();
        if self.reference(id)?.is_none() {
            return self.inner.text_entries(id, visit);
        }
        let mut projector = crate::session_search::Projector::default();
        self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
            projector.feed(&rec);
            true
        })?;
        projector.entries.into_iter().for_each(visit);
        Ok(())
    }
    fn flush(&self) -> Result<()> {
        self.inner.flush()
    }
    fn wait_durable(&self, timeout: std::time::Duration) -> Result<bool> {
        self.inner.wait_durable(timeout)
    }
    fn durability(&self) -> Option<Durability> {
        self.inner.durability()
    }
    fn appended_lsn(&self) -> Option<u64> {
        self.inner.appended_lsn()
    }
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        self.inner.stop_reason()
    }
    fn seal(&self) {
        self.inner.seal()
    }
    fn close_log(&self, id: &str) {
        self.inner.close_log(id)
    }
    fn compacted_seq(&self, id: &str) -> Option<u64> {
        self.inner.compacted_seq(id)
    }
    fn log_written_at(&self, id: &str) -> Option<u64> {
        self.inner.log_written_at(id)
    }
    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        self.inner.stage_compaction(id, mode)
    }
    /// Retention trims a chat's records in place: the forks that show them get them first, as
    /// they were (review of #37020: a fork lost the long tool output a copy had kept).
    fn commit_compaction(&self, id: &str, staged: Staged) -> Result<bool> {
        let _dropping = self.exclusive();
        for fork in self.forks_of(id)? {
            self.materialize_locked(&fork)?;
        }
        self.inner.commit_compaction(id, staged)
    }
    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        self.inner.stage_cold(id)
    }
    /// A cold archive keeps every byte (`store/cold.rs`): a fork that shows the chat's records
    /// keeps its reference, and its read brings the chat's log back. Under `dropping`, as a
    /// compaction's commit is: a write of `id`'s own history (`materialize`, its chat's delete)
    /// rehydrates its log and then writes segment `000000` into `events/`, and a commit between
    /// the two moved `events/` into the archive, so the write made a new `events/` with the
    /// history alone and the fork's own turns stayed in an archive never read again (third review
    /// of #39141, F2). After a write, the commit finds the log changed and refuses.
    ///
    /// The archive is background work a later pass does again, so it never waits for `dropping`:
    /// held by anyone (a read, a write), the commit leaves the log as it is (false) and the
    /// staged archive is removed ([`Self::try_exclusive`]).
    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        let Some(_dropping) = self.try_exclusive() else { return Ok(false) };
        self.inner.commit_cold(id, staged)
    }
    fn rehydrate(&self, id: &str) -> Result<bool> {
        self.inner.rehydrate(id)
    }
    fn is_cold(&self, id: &str) -> bool {
        self.inner.is_cold(id)
    }
    /// No `dropping` needed: the offload's commit runs under the inner store's cold lock and
    /// skips a chat that has a segment again, so a fork's write of `id`'s history (which
    /// rehydrates it first) between the upload and the commit leaves the archive in place.
    fn offload_cold(&self, id: &str) -> Result<Option<u64>> {
        self.inner.offload_cold(id)
    }
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        self.inner.register_cloud_root()
    }
    fn cloud_configured(&self) -> bool {
        self.inner.cloud_configured()
    }
    fn offloaded(&self, id: &str) -> bool {
        self.inner.offloaded(id)
    }
    fn on_rehydrate(&self, hook: RehydrateHook) {
        self.inner.on_rehydrate(hook)
    }
    /// A cold segment keeps every byte and reads back in place (`store/cold_segments.rs`): a fork
    /// that shows the chat's records keeps its reference and reads them through the archive.
    /// Segment `000000`, a fork's history, goes cold too (`agents.chats.coldSegmentsHistory`).
    fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        self.inner.stage_cold_segments(id, max, level)
    }
    fn prepare_cold_segments(&self, id: &str, staged: &StagedColdSegments) -> Result<bool> {
        self.inner.prepare_cold_segments(id, staged)
    }
    fn commit_cold_segments(&self, id: &str, staged: StagedColdSegments) -> Result<ColdMoved> {
        self.inner.commit_cold_segments(id, staged)
    }
    fn settle_cold_segments(&self, id: &str) -> Result<()> {
        self.inner.settle_cold_segments(id)
    }
    fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        self.inner.warm_cold_segments(id)
    }
    fn on_segment_sealed(&self, hook: SealHook) {
        self.inner.on_segment_sealed(hook)
    }
    fn on_log_grown(&self, hook: SealHook) {
        self.inner.on_log_grown(hook)
    }
    /// Under `dropping`, as a reservation is: one that came first is written in here (or, still
    /// being made, fails this), and one after is refused until `end_release`.
    fn release_history(&self, id: &str) -> Result<()> {
        let started = std::time::Instant::now();
        let mut split = FenceSplit::default();
        // `exclusive_awaiting_forks` takes `dropping` before each try: a try's lock wait runs from
        // the end of the one before (`after`) to the start of its closure.
        let mut after = started;
        let out = self.exclusive_awaiting_forks(|| {
            split.lock_wait += after.elapsed();
            split.tries += 1;
            let forks = self.forks_of_timed(id, &mut split);
            let forks = match forks {
                Ok(forks) => forks,
                Err(e) => {
                    after = std::time::Instant::now();
                    return Err(e);
                }
            };
            split.forks = forks.len();
            let writing = std::time::Instant::now();
            let wrote = forks.iter().try_for_each(|fork| self.materialize_locked(fork));
            split.materialize += writing.elapsed();
            after = std::time::Instant::now();
            wrote?;
            // Under the same hold as the writes: no fork reserves between them and the fence.
            *self
                .refs
                .write()
                .unwrap_or_else(|e| e.into_inner())
                .fenced
                .entry(id.to_owned())
                .or_default() += 1;
            Ok(())
        });
        split.keep(id, started.elapsed());
        out
    }
    fn end_release(&self, id: &str) {
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        if let Some(held) = refs.fenced.get_mut(id) {
            *held -= 1;
            if *held == 0 {
                refs.fenced.remove(id);
            }
        }
    }
    /// A chat that forks reference goes only once each holds its history itself. Under
    /// `dropping`, as a reservation is: a fork being made is either known here or refused.
    fn delete(&self, id: &str) -> Result<()> {
        self.exclusive_awaiting_forks(|| {
            for fork in self.forks_of(id)? {
                self.materialize_locked(&fork)?;
            }
            self.inner.delete(id)?;
            self.refs.write().unwrap_or_else(|e| e.into_inner()).by_fork.remove(id);
            Ok(())
        })
    }
    /// Its files as files: a fork's history is in them first. None when it cannot be written
    /// there: a caller that read, moved or removed the files would take a fork without its
    /// history, so it gets no files at all.
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        if let Err(e) = self.materialize(id) {
            tracing::warn!(session = %id, "fork history not written, so its files are not given: {e}");
            return None;
        }
        self.inner.session_dir(id)
    }
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        self.inner.session_path(id)
    }
    fn handoff_dir(&self) -> Option<PathBuf> {
        self.inner.handoff_dir()
    }
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        self.inner.peer_cache_dir()
    }
    fn briefs_path(&self) -> Option<PathBuf> {
        self.inner.briefs_path()
    }
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        self.inner.usage_tracker_dir()
    }
    fn writes_history(&self) -> bool {
        self.inner.writes_history()
    }
    /// Under `dropping`, as a delete or compaction of the chat is: one that came first is seen
    /// here (the chat is gone, or its records trimmed as a copy made now would read them), and
    /// one after writes the history into the fork first (review of #37020: the reference was
    /// known only once the fork's meta was saved, after a delete or compaction could pass it).
    fn reserve_reference(&self, fork: &str, reference: &HistoryRef) -> Result<()> {
        // Its folder is being replaced or removed: a fork now would read what comes after. A
        // move ends in moments, so the fork waits for it; after a delete the chat is gone.
        let _dropping = self.exclusive_unfenced(&reference.session)?;
        anyhow::ensure!(self.inner.load(&reference.session)?.is_some(), "the chat is gone");
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        anyhow::ensure!(
            !refs.fenced.contains_key(&reference.session),
            "the chat is being moved or deleted, so it cannot be forked now"
        );
        refs.known.insert(fork.to_owned());
        refs.by_fork.insert(fork.to_owned(), reference.clone());
        Ok(())
    }
    fn forget_reference(&self, fork: &str) {
        self.refs.write().unwrap_or_else(|e| e.into_inner()).by_fork.remove(fork);
    }
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.inner.history_writer(id)
    }
}

impl ForkView {
    /// The inner store's `scan_back` (`indexed`: its `scan_back_indexed`).
    fn inner_back(
        &self,
        read: Back,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: Option<&dyn Fn(&[u8], &[u8], &[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        match may_match {
            _ if read == Back::Checked => {
                self.inner.scan_back_checked(id, after, before, skip, visit)
            }
            _ if read == Back::Indexed => {
                self.inner.scan_back_indexed(id, after, before, skip, visit)
            }
            Some(may_match) => {
                self.inner.scan_back_matching(id, after, before, skip, may_match, visit)
            }
            None => self.inner.scan_back(id, after, before, skip, visit),
        }
    }

    /// `scan_back` (`read`: `scan_back_indexed` or `scan_back_checked`; `may_match`:
    /// `scan_back_matching`): the fork's
    /// own records, then its chat's history before the fork point.
    #[allow(clippy::too_many_arguments)]
    fn back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: Option<&dyn Fn(&[u8], &[u8], &[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
        read: Back,
    ) -> Result<()> {
        let _held = self.shared();

        let Some(r) = self.reference(id)? else {
            return self.inner_back(read, id, after, before, skip, may_match, visit);
        };
        let mut going = true;
        if before > r.through_seq + 1 {
            self.inner_back(
                read,
                id,
                after.max(r.through_seq),
                before,
                skip,
                may_match,
                &mut |rec| {
                    going = visit(rec);
                    going
                },
            )?;
        }
        if !going || after >= r.through_seq {
            return Ok(());
        }
        let skip_other = |dir: &[u8], kind: &[u8]| {
            skip(dir, kind) || !HISTORY_KINDS.iter().any(|k| k.as_bytes() == kind)
        };
        self.back(
            &r.session,
            after,
            before.min(r.through_seq + 1),
            &skip_other,
            may_match,
            &mut |rec| !is_history(&rec.kind) || visit(rec),
            read,
        )
    }
}

impl ForkView {
    /// Visits the history `r` shows past `after`, oldest first; false when `visit` stopped.
    fn prefix(
        &self,
        r: &HistoryRef,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<bool> {
        let mut going = true;
        if after < r.through_seq {
            self.scan(&r.session, after, &mut |rec| {
                if rec.seq > r.through_seq {
                    return false;
                }
                if is_history(&rec.kind) {
                    going = visit(rec);
                }
                going
            })?;
        }
        Ok(going)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "fork_view_tests.rs"]
mod tests;
