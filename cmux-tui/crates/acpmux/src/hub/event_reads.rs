//! Reading a session's stored events.
//! Moved out of `hub/mod.rs` unchanged (only visibility kept equal: `pub(super)` there is `pub(crate)` here).

use super::*;

impl Hub {
    pub fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.warm_chat_id(id);
        self.store.events(id, after, limit)
    }

    /// Visits the records past `after` in order, one at a time, until `visit` returns false. A
    /// caller sends each record as it reads it (`session/load`'s replay), so the visit stops at
    /// the chat's `last_seq` read first: a line the log holds before its journal record is
    /// appended (R-DURABILITY S2c) is never sent ahead of that record. A chat no session holds
    /// takes no appends: read to the end.
    pub fn scan_events(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        // An evicted chat comes back first (`evict.rs`): its log may be cold-archived.
        let live = self.session_get(id);
        let Some(session) = live else {
            return self.store.scan(id, after, visit);
        };
        // A cold-archived chat's log comes back first, and its preview goes (`cold_archive.rs`).
        self.warm_chat(&session);
        // After a hard stop the log can be ahead of the saved `lastSeq`, until the chat's log is
        // loaded (`load_logs`, after the daemon's ready line) or its first append: its tail is
        // counted first, so the cap below leaves out only a line whose record is not appended
        // yet. A caught-up chat takes no lock here (a replay never waits for an append).
        self.catch_up_tail(&session);
        let last = session.read_meta(|m| m.last_seq);
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_BEFORE_REPLAY_SCAN, "scans the log");
        self.store.scan(id, after, &mut |record| record.seq <= last && visit(record))
    }

    /// Where a replay of chat `id`'s newest `n` records starts ([`crate::store::NewestWindow`]),
    /// read up to the same `last_seq` [`Self::scan_events`] stops at: `scan_events` from its
    /// `after` sends those `n` and the few appended since. Costs `n` line heads read back from
    /// the end however long the log is.
    pub fn newest_window(&self, id: &str, n: u64) -> Result<crate::store::NewestWindow> {
        let live = self.session_get(id);
        let Some(session) = live else { return self.store.newest_window(id, u64::MAX, n) };
        self.warm_chat(&session);
        self.catch_up_tail(&session);
        let last = session.read_meta(|m| m.last_seq);
        self.store.newest_window(id, last.saturating_add(1), n)
    }

    /// Counts `session`'s log tail past its saved `lastSeq` if no one has yet ([`Self::catch_up`]):
    /// a read that compares a client's cursor with `lastSeq` (`_acpmux/events`) reads it after
    /// this, or after a hard stop it refuses the records the log holds and the saved session does
    /// not (`cursor_future`) until the chat's log loads. A caught-up chat takes no lock.
    pub(crate) fn catch_up_tail(&self, session: &Session) {
        if !session.caught_up.load(Ordering::SeqCst) {
            self.catch_up(session);
        }
    }

    pub fn session_dir(&self, id: &str) -> Option<PathBuf> {
        self.store.session_dir(id)
    }
}
