//! An agent CLI's own OSC 7501 finish beside the finish its hooks report: the
//! hooks' finish (with the last message) is the turn's one notification.

use super::*;

/// How long after an agent's hooks report a turn's end an OSC 7501 finish
/// from its terminal is that same turn's (Claude Code writes its record about
/// 1 ms from its Stop hook).
const HOOK_FINISH_SPAN_MS: u64 = 10_000;

impl Mux {
    /// Whether an agent's hooks report the turn an OSC 7501 finish on
    /// `surface`'s terminal at `now_ms` ends. The terminal's agent record
    /// comes from hooks, and either that turn is open (working or waiting, in
    /// a hook session that has not ended), or the hooks reported its end
    /// within `HOOK_FINISH_SPAN_MS`. A program that finishes later in the same
    /// terminal (the agent quit; a hook session that never sent its end) is
    /// not covered, and its finish posts.
    pub(super) fn hooks_report_turn_end(&self, surface: SurfaceId, now_ms: u64) -> bool {
        let Some(terminal) = self.terminal_of_surface(surface) else { return false };
        let live_session = self
            .agent_hook_fences
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&terminal)
            .is_some_and(|fence| !fence.ended);
        let records = self.agent_records.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(record) =
            records.get(&terminal).filter(|record| record.source == AgentSource::Hook)
        else {
            return false;
        };
        match record.state {
            AgentState::Working | AgentState::Blocked => live_session,
            AgentState::Idle | AgentState::Done => {
                now_ms.saturating_sub(record.since_ms) <= HOOK_FINISH_SPAN_MS
            }
            AgentState::Unknown => false,
        }
    }

    /// `Surface::admit_program_finish` for `surface`, when it is a terminal.
    pub(super) fn admit_program_finish(
        &self,
        surface: SurfaceId,
        notification: &crate::terminal_metadata::TerminalNotification,
    ) -> bool {
        let runtime = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.surfaces.get(&surface).or_else(|| state.terminal_runtime_by_id(surface)).cloned()
        };
        runtime.is_none_or(|runtime| runtime.admit_program_finish(notification))
    }
}
