//! Hub entry points tests outside the hub use to make and edit sessions (moved from `hub/mod.rs`).

use super::*;

impl Hub {
    /// Changes a session's metadata in place, with no record or save (tests outside the hub).
    #[cfg(test)]
    pub(crate) fn edit_test_meta(&self, session: &Session, edit: impl FnOnce(&mut SessionMeta)) {
        edit(&mut session.meta.lock_or_recover());
        // A change no record carries, as any direct metadata write is (`list_order.rs`).
        self.events.row_changed(session);
    }

    #[cfg(any(test, feature = "test-support"))]
    pub(crate) fn insert_test_session(&self, meta: SessionMeta) -> Arc<Session> {
        let id = meta.id.clone();
        let session = self.make_session(meta);
        self.sessions.lock_or_recover().insert(id, session.clone());
        self.update_live_session_index(&session);
        self.session_came(&session);
        session
    }

    /// Starts (`Some`) or ends a turn on a session, its status Running or Idle as a prompt sets
    /// it (tests outside the hub).
    #[cfg(test)]
    pub(crate) fn set_test_turn(&self, session: &Session, turn: Option<(&str, u64)>) {
        let status = if turn.is_some() { NotWaiting::Running } else { NotWaiting::Idle };
        *session.turn.lock_or_recover() = turn.map(|(turn_id, started_at)| TurnInfo {
            trigger: false,
            started_at,
            client: "test".into(),
            prompt_preview: String::new(),
            masked_preview: String::new(),
            turn_id: turn_id.into(),
            prompt_id: format!("prompt-{turn_id}"),
            turn_seq: 1,
            control: Control::Local,
            doing: Default::default(),
            notice: false,
            persons: false,
            accepted: true,
            device: None,
        });
        self.set_status(session, status);
    }
}
