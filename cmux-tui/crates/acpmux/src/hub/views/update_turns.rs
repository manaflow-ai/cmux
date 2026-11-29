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
}
