//! The thread-safe facade: one `OptChat` per chat directory per machine.

use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

use optchat_core::{
    render_view, zoom, Frozen, Kind, NodeId, RenderedView, Store, TurnInput, ZoomError,
};

use crate::anthropic::AnthropicModel;
use crate::cap::cap_tool_result;
use crate::clock::{Clock, SystemClock};
use crate::compactor::{drive, Shared, State};
use crate::config::Config;
use crate::db::{self, Appended, Db, NewMessage, StateWrite};
use crate::lines;
use crate::lock::{ChatLock, LockError};
use crate::model::CompactModel;
use crate::report::Report;

#[derive(Debug)]
pub enum Error {
    /// Another process (or another `OptChat` here) holds this chat's lock.
    Locked,
    /// `shutdown` ran.
    Closed,
    /// A write failed earlier; restart to repair and continue.
    Fatal(String),
    Io(io::Error),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Locked => f.write_str("the chat is open in another process"),
            Error::Closed => f.write_str("the chat is shut down"),
            Error::Fatal(e) => write!(f, "the chat stopped writing: {e}"),
            Error::Io(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

/// A compactor node whose last call failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub node: NodeId,
    /// Its latest error; a setup error stays over a later ordinary one.
    /// Only the first is reported.
    pub error: String,
}

/// A snapshot for status lines and dashboards.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Status {
    /// Number of messages, T.
    pub messages: u64,
    pub view_lines: usize,
    /// Bytes of the view's line texts (placeholders included).
    pub view_size: usize,
    pub budget: usize,
    /// View lines not summarized yet; a turn waits until this is 0.
    pub unbuilt: usize,
    /// Stored tree nodes.
    pub built: usize,
    /// Nodes with a model call running or waiting to retry.
    pub busy: Vec<NodeId>,
    pub failures: Vec<Failure>,
    /// Failing nodes turns no longer wait for (a setup error, a repeating
    /// request error, or a transient one past `COMPACT_TRIES`).
    pub stuck: Vec<NodeId>,
    /// Every stuck node was built since the last one got stuck.
    pub recovered: bool,
    pub fatal: Option<String>,
    pub closed: bool,
}

/// A week after the migration, checks the copy of the old files again (a
/// full import into a scratch database, on its own thread so the start
/// does not wait) and deletes it when its counts and hash match the
/// migration's; the record says so in the same write.
fn retire_backup(shared: &Arc<Shared>, record: String, db: PathBuf) {
    let now = chrono::Local::now().fixed_offset();
    let Some(backup) = db::backup_due(&record, now) else {
        return;
    };
    let shared = Arc::downgrade(shared);
    let _ = std::thread::Builder::new()
        .name("optchat-retire-backup".into())
        .spawn(move || {
            let scratch = db.with_file_name("memory-verify.sqlite3");
            let checked = db::verify_backup(&record, &backup, &scratch);
            let Some(shared) = shared.upgrade() else {
                return;
            };
            let mut st = shared.lock();
            if !st.writable() {
                return;
            }
            let report = match checked {
                Ok(imported) => {
                    // Deleted first: a record written before a failed delete
                    // would say the copy is gone while it is not.
                    let deleted = std::fs::remove_dir_all(&backup).and_then(|()| {
                        st.store.put_state(&[(
                            db::MIGRATION_KEY.to_owned(),
                            Some(db::retired_record(&record, &imported)),
                        )])
                    });
                    match deleted {
                        Ok(()) => Report::BackupRetired {
                            backup,
                            messages: imported.messages,
                            nodes: imported.nodes,
                        },
                        Err(e) => Report::BackupKept {
                            backup,
                            why: e.to_string(),
                        },
                    }
                }
                Err(why) => Report::BackupKept { backup, why },
            };
            st.reports.push(report);
            shared.unlock(st);
        });
}

/// Stops a `settle` or `wait_idle` from another thread.
#[derive(Clone)]
pub struct Cancel {
    flag: Arc<AtomicBool>,
    shared: Weak<Shared>,
}

impl Cancel {
    pub fn cancel(&self) {
        self.flag.store(true, Ordering::SeqCst);
        if let Some(sh) = self.shared.upgrade() {
            // Taking the lock orders the flag before the waiter's next check.
            drop(sh.lock());
            sh.changed.notify_all();
        }
    }

    pub fn is_canceled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
}

/// The database file's name next to the chat directory's contents when the
/// config names none (`Config::db`).
pub const DB_FILE: &str = "memory.sqlite3";

/// One open chat: the lock, the store, the memory and the compactor.
pub struct OptChat {
    shared: Arc<Shared>,
    lock: Mutex<Option<ChatLock>>,
    loaded: db::checkpoint::Loaded,
}

impl OptChat {
    /// Opens `dir` with the Anthropic compactor model (and its refusal
    /// fallback, when configured) and real time.
    pub fn open(dir: impl AsRef<Path>, config: Config) -> Result<OptChat, Error> {
        let model = Arc::new(AnthropicModel::new(&config));
        let fallback = config
            .fallback_model
            .as_deref()
            .map(|m| Arc::new(AnthropicModel::with_model(&config, m)) as Arc<dyn CompactModel>);
        OptChat::open_with_fallback(dir, config, model, fallback, Arc::new(SystemClock))
    }

    /// `open_with` without a refusal fallback.
    pub fn open_with(
        dir: impl AsRef<Path>,
        config: Config,
        model: Arc<dyn CompactModel>,
        clock: Arc<dyn Clock>,
    ) -> Result<OptChat, Error> {
        OptChat::open_with_fallback(dir, config, model, None, clock)
    }

    /// Opens `dir`: takes the lock (a socket in `dir`), opens the database
    /// (`config.db`, else `dir/memory.sqlite3`), imports the old JSONL
    /// files under `dir` once if the database is new (`db::migrate_legacy`),
    /// folds the view again from message 0 (section 5.2) and starts the
    /// compactor. `fallback` builds the nodes `model` declines. `dir` is also
    /// where the text export goes (`db::Exporter`).
    pub fn open_with_fallback(
        dir: impl AsRef<Path>,
        config: Config,
        model: Arc<dyn CompactModel>,
        fallback: Option<Arc<dyn CompactModel>>,
        clock: Arc<dyn Clock>,
    ) -> Result<OptChat, Error> {
        let dir = dir.as_ref();
        db::private_dir(dir)?;
        let lock = match ChatLock::acquire(dir) {
            Ok(l) => l,
            Err(LockError::Held) => return Err(Error::Locked),
            Err(LockError::Io(e)) => return Err(Error::Io(e)),
        };
        let path = config.db.clone().unwrap_or_else(|| dir.join(DB_FILE));
        let mut reports = Vec::new();
        let loaded = Db::open(&path).and_then(|mut store| {
            let built = db::migrate_legacy(&mut store, dir, &mut reports)?.map(|(_, b)| b);
            let (mut memory, how) = db::checkpoint::load(&mut store, built, config.budget)?;
            if let Some(text) = store.state(db::IMPORTED_KEY)? {
                memory.set_imported(db::decode_imported(&text));
            }
            Ok((store, memory, how))
        });
        for r in &reports {
            (config.reporter)(r);
        }
        let (store, memory, loaded) = loaded?;
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                memory,
                store,
                appended: 0,
                failing: BTreeMap::new(),
                stuck: Default::default(),
                turn_active: false,
                recovered: false,
                generation: 0,
                started: false,
                verified: false,
                observer: None,
                tries: BTreeMap::new(),
                closed: false,
                fatal: None,
                reports: Vec::new(),
            }),
            changed: Condvar::new(),
            compactor_jobs: config.compactor_jobs,
            model,
            fallback,
            clock,
            system: config.prompt.text(&config.agent),
            retry: config.retry,
            reporter: config.reporter.clone(),
            flight: Default::default(),
        });
        let mut st = shared.lock();
        drive(&shared, &mut st);
        let record = st.store.state(db::MIGRATION_KEY).ok().flatten();
        shared.unlock(st);
        if let Some(record) = record {
            retire_backup(&shared, record, path);
        }
        Ok(OptChat {
            shared,
            lock: Mutex::new(Some(lock)),
            loaded,
        })
    }

    /// How the memory was loaded at open: from its checkpoint, or folded
    /// from message 0 (the first start after an import or an upgrade).
    pub fn loaded(&self) -> db::checkpoint::Loaded {
        self.loaded
    }

    /// Logs one message (on disk when it returns) and returns its id. Tool
    /// results (`Echo`) are capped at `CAP` characters first (section 7).
    pub fn append(&self, kind: Kind, text: &str) -> Result<u64, Error> {
        let done = self.append_with(&[NewMessage::new(kind, text)], |_| Vec::new())?;
        Ok(done.ids[0])
    }

    /// Logs an imported message with the ISO (RFC 3339) time it was first
    /// written (section 10: old chats imported as messages), so `date(id)`
    /// tells when it was said, not when it was imported. Any other date is
    /// refused and nothing is logged.
    pub fn append_dated(&self, kind: Kind, text: &str, date: &str) -> Result<u64, Error> {
        self.append_imported(kind, text, Some(date))
    }

    /// Logs an imported message (section 10), with its own date when it has
    /// one: its lines never hold a turn (`Memory::turn_ready`).
    pub fn append_imported(
        &self,
        kind: Kind,
        text: &str,
        date: Option<&str>,
    ) -> Result<u64, Error> {
        if let Some(date) = date {
            if !lines::is_iso(date) {
                return Err(Error::Io(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("not an RFC 3339 date: {date:?}"),
                )));
            }
        }
        let message = NewMessage {
            date,
            imported: true,
            ..NewMessage::new(kind, text)
        };
        let done = self.append_with(&[message], |_| Vec::new())?;
        Ok(done.ids[0])
    }

    /// Logs `messages` and writes the state `state` returns in ONE
    /// transaction (section 7's bookkeeping moves with the log: a crash
    /// leaves both or neither). `state` runs under the chat's lock with the
    /// ids and dates, and must not call back into the chat. A message whose
    /// key is already logged is not logged again (`Appended::fresh`).
    pub fn append_with(
        &self,
        messages: &[NewMessage<'_>],
        state: impl FnOnce(&Appended) -> Vec<StateWrite>,
    ) -> Result<Appended, Error> {
        let capped: Vec<std::borrow::Cow<'_, str>> = messages
            .iter()
            .map(|m| {
                if m.kind == Kind::Echo {
                    cap_tool_result(m.text)
                } else {
                    m.text.into()
                }
            })
            .collect();
        let messages: Vec<NewMessage<'_>> = messages
            .iter()
            .zip(&capped)
            .map(|(m, text)| NewMessage {
                kind: m.kind,
                text: text.as_ref(),
                key: m.key.clone(),
                date: m.date,
                imported: m.imported,
            })
            .collect();
        let mut st = self.shared.lock();
        if st.closed {
            return Err(Error::Closed);
        }
        if let Some(e) = &st.fatal {
            return Err(Error::Fatal(e.clone()));
        }
        // Spec 3.2 (gist 3c190e0): the view is saved with the message, in
        // its own transaction, so a crash right after it never replays the
        // message into a view the live chat did not have. The memory after
        // each count of fresh messages is computed first (node sizes come
        // from the store; the new lines are unbuilt), and the transaction
        // writes the checkpoint of the count it actually logged (a keyed
        // message already in the log is not logged again).
        let mut after = Vec::with_capacity(messages.len() + 1);
        {
            let st = &*st;
            let mut m = st.memory.clone();
            after.push(m.clone());
            for message in &messages {
                let id = m.append_in(&st.store);
                if message.imported {
                    m.mark_imported(id);
                }
                after.push(m.clone());
            }
        }
        let checkpoints: Vec<String> = after
            .iter()
            .map(|m| db::checkpoint::encode(&m.checkpoint()))
            .collect();
        let done = match st.store.append(&messages, |done| {
            let fresh = done.fresh.iter().filter(|f| **f).count();
            let mut writes = state(done);
            if fresh > 0 {
                writes.push((
                    db::checkpoint::CHECKPOINT_KEY.to_owned(),
                    Some(checkpoints[fresh].clone()),
                ));
                if after[fresh].imported() != after[0].imported() {
                    writes.push((
                        db::IMPORTED_KEY.to_owned(),
                        Some(db::encode_imported(after[fresh].imported())),
                    ));
                }
            }
            writes
        }) {
            Ok(done) => {
                crate::fault::fault("append:after-commit");
                done
            }
            Err(e) => {
                st.set_fatal(format!("writing messages: {e}"));
                self.shared.changed.notify_all();
                self.shared.unlock(st);
                return Err(Error::Io(e));
            }
        };
        {
            let fresh = done.fresh.iter().filter(|f| **f).count();
            debug_assert_eq!(
                done.ids
                    .iter()
                    .zip(&done.fresh)
                    .filter(|(_, f)| **f)
                    .map(|(i, _)| *i)
                    .next_back(),
                (fresh > 0).then(|| after[fresh].len() - 1)
            );
            st.memory = after.swap_remove(fresh);
            st.appended = 0;
        }
        drive(&self.shared, &mut st);
        self.shared.unlock(st);
        Ok(done)
    }

    /// Writes state keys (one transaction).
    pub fn put_state(&self, writes: &[StateWrite]) -> Result<(), Error> {
        let mut st = self.shared.lock();
        if st.closed {
            return Err(Error::Closed);
        }
        let result = st.store.put_state(writes).map_err(Error::Io);
        self.shared.unlock(st);
        result
    }

    /// Release reused conversation keys and persist the new read position
    /// together. The memory lines themselves stay in the log.
    pub fn rewind_conversation(
        &self,
        conversation: &str,
        cursor: u64,
        writes: &[StateWrite],
    ) -> Result<(), Error> {
        let mut st = self.shared.lock();
        if st.closed {
            return Err(Error::Closed);
        }
        if let Some(e) = &st.fatal {
            return Err(Error::Fatal(e.clone()));
        }
        let result = st
            .store
            .rewind_conversation(conversation, cursor, writes)
            .map_err(Error::Io);
        self.shared.unlock(st);
        result
    }

    /// One state value.
    pub fn state(&self, key: &str) -> Result<Option<String>, Error> {
        let st = self.shared.lock();
        st.store.state(key).map_err(Error::Io)
    }

    /// Every state key that starts with `prefix`, in key order.
    pub fn state_prefix(&self, prefix: &str) -> Result<Vec<(String, String)>, Error> {
        let st = self.shared.lock();
        st.store.state_prefix(prefix).map_err(Error::Io)
    }

    /// Imports a JSONL layout (an old home's `main/` and `tree/`, or a text
    /// export) into this chat, which must be empty, in one verified
    /// transaction (`db::import_legacy`); the view is folded again.
    pub fn import_jsonl(&self, from: &Path) -> Result<db::Imported, Error> {
        let mut st = self.shared.lock();
        if !st.writable() {
            let e = if st.closed {
                Error::Closed
            } else {
                Error::Fatal(st.fatal.clone().unwrap_or_default())
            };
            self.shared.unlock(st);
            return Err(e);
        }
        let mut reports = Vec::new();
        let result = db::import_legacy(&mut st.store, from, &mut reports, None);
        st.reports.extend(reports);
        let result = match result {
            Ok((imported, built)) => {
                let budget = st.memory.budget();
                // Every message of the empty chat came from the import.
                let ranges = vec![(0, imported.messages)];
                let saved = st.store.put_state(&[(
                    db::IMPORTED_KEY.to_owned(),
                    Some(db::encode_imported(&ranges)),
                )]);
                match saved.and_then(|()| db::checkpoint::load(&mut st.store, Some(built), budget))
                {
                    Ok((mut memory, _)) => {
                        memory.set_imported(ranges);
                        st.memory = memory;
                        drive(&self.shared, &mut st);
                        Ok(imported)
                    }
                    Err(e) => Err(Error::Io(e)),
                }
            }
            Err(e) => Err(Error::Io(e)),
        };
        self.shared.unlock(st);
        result
    }

    /// The database file.
    pub fn db_path(&self) -> PathBuf {
        let st = self.shared.lock();
        st.store.path().to_owned()
    }

    /// A cancel handle for `settle` and `wait_idle`.
    pub fn cancel_handle(&self) -> Cancel {
        Cancel {
            flag: Arc::new(AtomicBool::new(false)),
            shared: Arc::downgrade(&self.shared),
        }
    }

    /// Blocks until every view line of the chat's own side is a summary
    /// (section 6; an imported line does not hold a turn), woken on every
    /// change. False if canceled, timed out, shut down or stopped by a failed write.
    /// A view line whose node is stuck (its call fails with a request error
    /// that repeats on every try, or a setup error such as a missing preset)
    /// does not hold the turn: the turn reads it unbuilt (`PLACEHOLDER`,
    /// which `zoom` opens) rather than wait forever. Chief 2026-10-10: a user
    /// turn never waits more than 10 s on compaction, so a caller passes a
    /// bound and starts the turn with lines still building when it expires.
    pub fn settle(&self, cancel: Option<&Cancel>, timeout: Option<Duration>) -> bool {
        self.wait(cancel, timeout, State::turn_ready)
    }

    /// Whether a turn may start now: what `settle` waits for (every view
    /// line built, stuck, or imported).
    pub fn turn_ready(&self) -> bool {
        let st = self.shared.lock();
        let ready = st.turn_ready();
        self.shared.unlock(st);
        ready
    }

    /// Blocks until the compactor has nothing running or waiting to retry and
    /// the view is settled: everything buildable now is built.
    pub fn wait_idle(&self, cancel: Option<&Cancel>, timeout: Option<Duration>) -> bool {
        self.wait(cancel, timeout, |st| {
            st.memory.settled() && st.memory.busy().next().is_none()
        })
    }

    fn wait(
        &self,
        cancel: Option<&Cancel>,
        timeout: Option<Duration>,
        done: impl Fn(&State) -> bool,
    ) -> bool {
        let end = timeout.map(|t| Instant::now() + t);
        let mut st = self.shared.lock();
        loop {
            if done(&st) {
                return true;
            }
            if !st.writable() || cancel.is_some_and(Cancel::is_canceled) {
                return false;
            }
            st = match end {
                None => self
                    .shared
                    .changed
                    .wait(st)
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
                Some(end) => {
                    let left = end.saturating_duration_since(Instant::now());
                    if left.is_zero() {
                        return false;
                    }
                    self.shared
                        .changed
                        .wait_timeout(st, left)
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .0
                }
            };
        }
    }

    /// The view as the agent reads it, with its cache marks (sections 5.1, 8).
    pub fn render_view(&self) -> RenderedView {
        let st = self.shared.lock();
        render_view(&st.memory, &st.store)
    }

    /// The compaction view (spec 4) rendered as ``render_view`` renders the
    /// view: the same summary tree merged coarser (an eighth to a quarter of
    /// the budget, 16-32 KB at 128 KB), every line still zoomable. A
    /// subagent reads it instead of the whole view (acp-chief-issues.md
    /// #12: the view was ~40k of a subagent's ~108k first-turn tokens).
    pub fn render_compact_view(&self) -> RenderedView {
        let st = self.shared.lock();
        optchat_core::render_compact_view(&st.memory, &st.store)
    }

    /// A view recorded by its parts (a past turn's), rendered from the stored
    /// node texts: byte for byte what that turn read (nodes never change).
    pub fn render_parts(&self, parts: &[NodeId]) -> RenderedView {
        let st = self.shared.lock();
        optchat_core::render_parts(parts, &st.store)
    }

    /// A turn's input after the system prompt (spec 5a, optchat-core
    /// `turn_input`): the frozen view `frozen` and the delta after it, or a
    /// new view. `first_new`: the log id of the turn's first new entry (logged
    /// before this call); the count of new entries is taken under the same
    /// lock as the input, so an entry logged meanwhile cannot shift it. Also
    /// the log length the delta runs to.
    pub fn turn_input(&self, frozen: Option<&Frozen>, first_new: u64) -> (TurnInput, u64) {
        let st = self.shared.lock();
        let new = st.memory.len().saturating_sub(first_new);
        let input = optchat_core::turn_input(&st.memory, &st.store, frozen, new);
        (input, st.memory.len())
    }

    /// A traced turn's frozen view text and delta (`front..end`, new
    /// messages from `new_from`), shown again by the inspector.
    pub fn turn_input_at(&self, frozen: &Frozen, new_from: u64, end: u64) -> (String, Vec<String>) {
        let st = self.shared.lock();
        // An Inspector trace can outlive part of its log after a restore.
        // Missing rows are placeholders, never calls to Store::message.
        let mut available;
        let view = if frozen.front > st.memory.len() {
            available = frozen.clone();
            available.previews.retain(|id| id.i < st.memory.len());
            &available
        } else {
            frozen
        };
        (
            optchat_core::frozen_text(view, &st.store),
            optchat_core::delta_range(
                &st.memory,
                &st.store,
                frozen.front,
                new_from,
                end,
                &frozen.cuts,
                &frozen.starts,
            ),
        )
    }

    /// The log id of the conversation message `key` (`<conversation>#<seq>`),
    /// when it was logged.
    pub fn logged_id(&self, key: &str) -> Option<u64> {
        let st = self.shared.lock();
        st.store.logged_id(key)
    }

    /// The key message `id` was logged with (`<conversation>#<seq>`), if any.
    pub fn logged_key(&self, id: u64) -> Option<String> {
        let st = self.shared.lock();
        st.store.logged_key(id)
    }

    /// The agent's `zoom(id, n)` tool (section 7.1).
    pub fn zoom(&self, id: u64, n: u64) -> Result<String, ZoomError> {
        let st = self.shared.lock();
        zoom(&st.memory, &st.store, id, n)
    }

    /// The agent's `date(id)` tool: local date and time of message `id`.
    pub fn date(&self, id: u64) -> Option<String> {
        let st = self.shared.lock();
        st.store.date(id).map(|iso| lines::local_date(&iso))
    }

    /// The agent's `recall(query)` tool: the logged messages that best match
    /// any word of `query`, one per line with their id, local day and time
    /// and kind, best first; on a read-only connection, so the writer and
    /// the compactor never wait for it.
    pub fn recall(&self, query: &str, limit: usize, all_kinds: bool) -> Result<String, Error> {
        let db = db::ReadOnly::open(&self.db_path())?;
        let hits = db.recall(query, limit, all_kinds)?;
        if hits.is_empty() {
            return Ok(format!(
                "No message matches {query:?}. Try other words (a name, a number, a rare word), or zoom the view lines of that time."
            ));
        }
        let mut out: Vec<String> = hits
            .iter()
            .map(|h| {
                let when = lines::local_day_time(&h.date);
                let snippet = h.snippet.split_whitespace().collect::<Vec<_>>().join(" ");
                format!("{} {when} {}: {snippet}", h.id, h.kind)
            })
            .collect();
        out.push(
            "(id, local time, kind: the matching part. zoom(id, 1) gives a message whole.)".into(),
        );
        Ok(out.join("\n"))
    }

    /// The stored ISO time of message `id` (millisecond precision, local
    /// offset), as written when it was logged. It tells two messages with the
    /// same id apart across a memory reset or a restored backup.
    pub fn stamp(&self, id: u64) -> Option<String> {
        let st = self.shared.lock();
        st.store.date(id)
    }

    /// The text of node `id`, if it is built (for browsing the tree, section 10).
    pub fn node(&self, id: NodeId) -> Option<String> {
        let st = self.shared.lock();
        st.store.node(id)
    }

    /// Kind and whole text of message `id`, if it exists.
    pub fn message(&self, id: u64) -> Option<(Kind, String)> {
        let st = self.shared.lock();
        (id < st.store.len()).then(|| st.store.message(id))
    }

    /// Replaces message `id`'s text in place (the owner's edit or delete in
    /// the memory inspector); returns the old text, None when there is no
    /// such message. The nodes above it keep their old text until the host
    /// builds them again (`rebuild_node`).
    pub fn rewrite_message(&self, id: u64, text: &str) -> Result<Option<String>, Error> {
        let mut st = self.shared.lock();
        let result = match (&st.fatal, st.closed) {
            (_, true) => Err(Error::Closed),
            (Some(e), _) => Err(Error::Fatal(e.clone())),
            _ => st.store.rewrite_message(id, text).map_err(Error::Io),
        };
        self.shared.changed.notify_all();
        self.shared.unlock(st);
        result
    }

    /// Replaces built node `node`'s text in place; returns the old text,
    /// None when it is not built. The core's view sizes follow.
    pub fn rewrite_node(&self, node: NodeId, text: &str) -> Result<Option<String>, Error> {
        let mut st = self.shared.lock();
        let result = rewrite_node_locked(&mut st, node, text);
        self.shared.changed.notify_all();
        self.shared.unlock(st);
        result
    }

    /// Builds node `node` again from its current source, as the compactor
    /// would: free text when it fits (no model call), else one model call
    /// (the same request and size loop; the fallback model on a refusal)
    /// without the lock. Replaces the stored text when the node's text did
    /// not change meanwhile. Returns (old, new); None when it is not built
    /// or changed while the model ran.
    pub fn rebuild_node(&self, node: NodeId) -> Result<Option<(String, String)>, Error> {
        let st = self.shared.lock();
        let before = if st.memory.is_built(node) {
            st.store.node(node)
        } else {
            None
        };
        let Some(before) = before else {
            self.shared.unlock(st);
            return Ok(None);
        };
        let source = match optchat_core::free_node_text(node, &st.store) {
            Some(text) => Ok(text),
            None => Err(optchat_core::compact_request(
                &st.memory,
                &st.store,
                node,
                self.shared.system.clone(),
            )),
        };
        self.shared.unlock(st);
        let text = match source {
            Ok(text) => text,
            Err(Err(missing)) => return Err(Error::Fatal(missing.to_string())),
            Err(Ok(request)) => {
                let built = match crate::compactor::run_node(&*self.shared.model, &request) {
                    Err(declined) if declined.refused => match &self.shared.fallback {
                        Some(fallback) => crate::compactor::run_node(&**fallback, &request),
                        None => Err(declined),
                    },
                    other => other,
                };
                built.map_err(|e| Error::Io(io::Error::other(e.message)))?
            }
        };
        let mut st = self.shared.lock();
        if st.store.node(node).as_deref() != Some(before.as_str()) {
            // Changed while the model ran: whoever changed it rebuilds it.
            self.shared.unlock(st);
            return Ok(None);
        }
        let result = rewrite_node_locked(&mut st, node, &text);
        self.shared.changed.notify_all();
        self.shared.unlock(st);
        Ok(result?.map(|old| (old, text)))
    }

    /// A consistent copy of the database at `to` (0600), read without
    /// holding the writer: the backup before an owner's first change.
    pub fn snapshot(&self, to: &Path) -> Result<(), Error> {
        db::ReadOnly::snapshot(&self.db_path(), to).map_err(Error::Io)
    }

    /// Let interactive work take priority, without interrupting summaries
    /// already running. Refill the pool as soon as the turn ends.
    pub fn set_turn_active(&self, active: bool) {
        if self.shared.compactor_jobs.is_none() {
            return;
        }
        let mut st = self.shared.lock();
        if st.turn_active == active {
            return;
        }
        st.turn_active = active;
        if !active {
            drive(&self.shared, &mut st);
        }
        self.shared.unlock(st);
    }

    /// Call only after a committed change of the effective summary route.
    /// Outstanding requests finish once. The old account's errors and
    /// backoff must not make the replacement wait or look broken.
    pub fn compactor_changed(&self) {
        let mut st = self.shared.lock();
        st.generation = st.generation.wrapping_add(1);
        st.verified = false;
        st.recovered = false;
        st.tries.clear();
        st.failing.clear();
        st.stuck.clear();
        self.shared.changed.notify_all();
        drop(st);
        self.shared.model.route_changed();
        crate::rate::wake_background();
    }

    /// A real summary already exercises the account. A startup probe of
    /// the initial route cannot speak for a subsequent selection.
    pub fn needs_compactor_probe(&self) -> bool {
        let st = self.shared.lock();
        st.writable() && st.generation == 0 && !st.started
    }

    /// At least one committed model summary from the current route and
    /// no outstanding model failures. Stand-ins do not prove recovery.
    pub fn summaries_verified(&self) -> bool {
        let st = self.shared.lock();
        st.writable() && st.verified && st.failing.is_empty()
    }

    /// Wake the host on a health transition, including while the chat
    /// is idle. The observer reads a fresh snapshot outside the chat lock.
    pub fn observe_summaries(&self, observer: Arc<dyn Fn() + Send + Sync>) {
        let mut st = self.shared.lock();
        let notify = st.verified || !st.stuck.is_empty();
        st.observer = Some(observer.clone());
        drop(st);
        if notify {
            observer();
        }
    }

    pub fn status(&self) -> Status {
        let st = self.shared.lock();
        let memory = &st.memory;
        let mut busy: Vec<NodeId> = memory.busy().copied().collect();
        busy.sort();
        Status {
            messages: memory.len(),
            view_lines: memory.view().len(),
            view_size: memory.view_size(),
            budget: memory.budget(),
            unbuilt: memory
                .view()
                .iter()
                .filter(|p| !memory.is_built(**p))
                .count(),
            built: st.store.node_count(),
            busy,
            failures: st
                .failing
                .iter()
                .map(|(node, error)| Failure {
                    node: *node,
                    error: error.clone(),
                })
                .collect(),
            stuck: st.stuck.iter().copied().collect(),
            recovered: st.recovered,
            fatal: st.fatal.clone(),
            closed: st.closed,
        }
    }

    /// Stops writing and releases the lock. Model calls still running finish
    /// in their threads and are dropped: every write checks `closed` under the
    /// same mutex, and the lock is released only after `closed` is set, so no
    /// write can follow another process taking the chat. Idempotent.
    pub fn shutdown(&self) {
        let mut st = self.shared.lock();
        if st.writable() && st.appended > 0 {
            st.save_checkpoint();
        }
        st.closed = true;
        self.shared.changed.notify_all();
        self.shared.unlock(st);
        drop(
            self.lock
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
        );
    }
}

impl Drop for OptChat {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// `OptChat::rewrite_node` with the lock held.
fn rewrite_node_locked(st: &mut State, node: NodeId, text: &str) -> Result<Option<String>, Error> {
    if st.closed {
        return Err(Error::Closed);
    }
    if let Some(e) = &st.fatal {
        return Err(Error::Fatal(e.clone()));
    }
    if !st.memory.is_built(node) {
        return Ok(None);
    }
    let old = st.store.rewrite_node(node, text).map_err(Error::Io)?;
    if let Some(old) = &old {
        st.memory.resized(node, old.len(), text.len());
    }
    Ok(old)
}
