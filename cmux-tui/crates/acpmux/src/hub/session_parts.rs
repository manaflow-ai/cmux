//! Small types a [`Session`] holds, apart from its own state (`session.rs`).

use super::*;

/// A chat's inbound channel ([`Session::inbound`]).
pub(in crate::hub) struct InboundChannel {
    pub(in crate::hub) tx: mpsc::Sender<Inbound>,
    pub(in crate::hub) rx: Mutex<Option<mpsc::Receiver<Inbound>>>,
}

/// A chat's state that only a running turn writes, made at its first use. A chat that is only
/// loaded from the store and listed holds one pointer for it instead of the whole value: at
/// 1,000 idle chats the `Session` inline size is most of `make_session`'s heap
/// (goals/infinite-items-flat). Reads and writes go through `Deref`, so call sites are unchanged.
pub(in crate::hub) struct OnFirstUse<T>(std::sync::OnceLock<Box<T>>);

impl<T> Default for OnFirstUse<T> {
    fn default() -> Self {
        Self(std::sync::OnceLock::new())
    }
}

impl<T: Default> std::ops::Deref for OnFirstUse<T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.0.get_or_init(|| Box::new(T::default()))
    }
}

/// What acpmux last set on a session (`Session::applied`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(in crate::hub) struct Applied {
    pub model: Option<String>,
    pub effort: Option<String>,
    /// The approval digest of the preset contents `session/new` resolved
    /// with, and the one its harness last spawned with
    /// (`start_gate/preset_bind.rs`).
    pub preset_resolved: Option<String>,
    pub preset_spawned: Option<String>,
    /// Its agent was started with OpenCode asked to ask before every tool
    /// (`opencode_ask.rs`); false for an agent host reached again after a
    /// daemon restart, which a narrower policy restarts (`policy_mode.rs`).
    pub opencode_asks: bool,
    /// The mode acpmux had put the last agent in (`SessionMeta::mode_set_by_cmux`):
    /// marked again only once acpmux puts this agent in it (`restore_mode_mark`).
    pub replay_mark: Option<String>,
}

/// `sessions` newest first. Each session's `updated_at` is read once: other
/// tasks move it at any time (every logged event), and a key that is read
/// again on each comparison is not a total order, which makes Rust's sort
/// panic (the Chief daemon, 2026-10-14). Ties keep the session id order, so
/// the list is the same for the same values.
pub(crate) fn newest_first(sessions: Vec<Arc<Session>>) -> Vec<Arc<Session>> {
    let mut keyed: Vec<_> = sessions
        .into_iter()
        .map(|s| {
            let at = s.meta.lock().unwrap_or_else(|e| e.into_inner()).updated_at;
            (at, s)
        })
        .collect();
    keyed.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.id.cmp(&b.1.id)));
    keyed.into_iter().map(|(_, s)| s).collect()
}

/// A session's agent output streams, one per agent generation and pipe (`Inbound::Stderr`). Only a
/// stream inside a string control is kept (a closed one is the same as a new one), and it is kept
/// until its own terminator arrives, after its agent exited too: its reader may still be draining,
/// and a late line read as a fresh stream would show payload. Nothing is evicted: an entry is a
/// source and one control kind, left only by an agent that stopped inside a control.
#[derive(Debug, Default)]
pub(crate) struct SessionStderr {
    open: std::collections::HashMap<(u64, crate::agent::StderrPipe), crate::stderr::StderrStream>,
}

impl SessionStderr {
    /// `line` from `source` (an agent generation and its pipe), cleaned in that source's stream.
    pub(crate) fn clean_line(
        &mut self,
        source: (u64, crate::agent::StderrPipe),
        line: &str,
    ) -> String {
        let mut stream = self.open.remove(&source).unwrap_or_default();
        let clean = stream.clean_line(line);
        if stream.is_open() {
            self.open.insert(source, stream);
        }
        clean
    }
}

/// A held `spawn_lock` that a list sees: taking it and letting it go each change the row
/// (`list_guard::Events::row_changed`), told before the next list read, so a follow never misses a
/// start that began or ended. A row's `starting` reads the lease; an update waits on it.
pub(in crate::hub) struct SpawnLease<'a> {
    guard: Option<tokio::sync::MutexGuard<'a, ()>>,
    session: &'a Session,
    events: &'a super::list_guard::Events,
}

impl Drop for SpawnLease<'_> {
    fn drop(&mut self) {
        // Released first, then marked: a row built after the mark reads it free.
        drop(self.guard.take());
        self.events.row_changed(self.session);
    }
}

impl Hub {
    /// `session.spawn_lock`, held as a [`SpawnLease`].
    pub(in crate::hub) async fn spawn_lease<'a>(&'a self, session: &'a Session) -> SpawnLease<'a> {
        let guard = session.spawn_lock.lock().await;
        self.events.row_changed(session);
        SpawnLease { guard: Some(guard), session, events: &self.events }
    }
}
