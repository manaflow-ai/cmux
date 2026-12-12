//! Part of `Hub` (`hub/views.rs`): its sessions as the restart count reads them (`update_turns.rs`).

use super::super::*;

impl Hub {
    /// Every session in memory, mid-turn or not, as [`crate::update_turns::Row`]s.
    pub(crate) fn update_turn_rows(&self) -> Vec<crate::update_turns::Row> {
        self.session_handles()
            .iter()
            .map(|s| crate::update_turns::Row {
                id: s.id.clone(),
                name: s.read_meta(|m| m.name.clone()),
                status: s.status().as_str(),
                mid_turn: s.turn().is_some()
                    || s.harness_turn.load(std::sync::atomic::Ordering::SeqCst)
                    || s.has_pending_permissions(),
            })
            .collect()
    }

    /// Writes the restart's pause line (`update_turns::pause_line`) into every chat the restart
    /// `last` handed over, so its turn reads as one turn with a pause, never a stop. Nothing when
    /// the pause was too short to see. Returns how many chats got it.
    pub(crate) fn append_restart_pauses(&self, last: &serde_json::Value) -> usize {
        let Some(line) = crate::update_turns::pause_line(last) else { return 0 };
        let mut n = 0;
        for id in crate::update_turns::kept_ids(last) {
            let Some(session) = self.session_by_id(&id) else { continue };
            if session.status().as_str() == "closed" {
                continue;
            }
            self.append(&session, "mux", crate::update_turns::PAUSE_KIND, line.clone());
            n += 1;
        }
        n
    }
}
