//! Part of `Hub`; see `hub/mod.rs`. The index of sessions that are not closed, which hot paths
//! read instead of the whole session map (moved out of `hub/mod.rs`, which is over its size cap).

use super::*;

impl Hub {
    /// Keep the hot-path index in step with a session's status. The complete session map is
    /// intentionally retained so an explicit history/restore lookup can still load a closed chat.
    pub(super) fn update_live_session_index(&self, session: &Session) {
        let mut live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner());
        if session.status() == SessionStatus::Closed {
            live.remove(&session.id);
        } else {
            live.insert(session.id.clone());
        }
    }

    pub(super) fn remove_live_session_index(&self, id: &str) {
        self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // A purged session leaves the map; a replacement may take its id.
        self.chat_activity_cache.invalidate();
    }

    /// The sessions the daemon may need to summarize on a hot path. Closed records are looked up
    /// from `sessions` only by an explicit id/name request.
    pub(super) fn indexed_live_sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.live_session_handles())
    }

    /// The sessions that are not closed, in no order and with no metadata read: the ones that
    /// may hold an agent or run a turn (a close ends both before its status). A timer that takes
    /// the first deadline of these reads them, not every closed record too.
    pub(super) fn live_session_handles(&self) -> Vec<Arc<Session>> {
        // The ids are copied and that lock let go at the end of this statement, before `sessions`
        // is taken: never both at once, so no order against a purge (which holds `sessions`
        // while it updates the index) can deadlock.
        let ids: Vec<String> = self
            .live_session_ids
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect();
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        ids.into_iter().filter_map(|id| sessions.get(&id).cloned()).collect()
    }

    /// How many sessions the map holds, and how many of them are not closed, each read under
    /// its own lock (never both at once, as [`Hub::live_session_handles`]): not one snapshot.
    pub(super) fn session_counts(&self) -> (usize, usize) {
        let live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).len();
        let all = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len();
        // An evicted chat counts as it did in memory: live unless closed (`evict.rs`).
        (all + self.evicted.len(), live + self.evicted.live_len())
    }
}
