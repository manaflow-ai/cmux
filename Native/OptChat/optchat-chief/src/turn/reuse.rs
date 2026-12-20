//! Read the gap between prompts on the turn thread. A missed wake must
//! neither hide an earlier report nor make it the answer to the new prompt.

use super::{Reuse, append_folded, between_turn_entries};
use crate::acpmux::AgentPort;
use crate::brain::Input;
use cmux_chief::acp::{AcpmuxEvent, SessionStatus};
use optchat_host::OptChat;

impl Reuse {
    /// Hand an unfinished or unreadable gap to the normal independent
    /// reader. A wholly closed bracket can be delivered without losing
    /// the harness context. Other agents' unbracketed messages stay notes
    /// as before (issue 74440).
    pub(super) fn before_prompt(
        &self,
        agents: &dyn AgentPort,
        chat: &OptChat,
        key: &str,
        log: &dyn Fn(&str),
    ) -> Option<u64> {
        let session = &self.kept.session;
        let after = self.kept.after;
        let hand_off = |completed| {
            let _ = self.reports.send(Input::BetweenPrompts {
                session: session.clone(),
                after,
                conversation: self.conversation.clone(),
                completed,
            });
        };
        let ready = matches!(
            agents.session(session),
            Ok(Some(s)) if matches!(s.status, SessionStatus::Ready | SessionStatus::Idle)
        );
        if !ready {
            log(&format!(
                "turn {key}: kept session {session} unavailable, following it separately"
            ));
            hand_off(None);
            return None;
        }
        let events = match agents.events(session, after) {
            Ok(events) => events,
            Err(e) => {
                log(&format!(
                    "turn {key}: reading the kept session's events: {e}"
                ));
                hand_off(None);
                return None;
            }
        };
        let Some(last) = events.iter().map(|e| e.seq).max().filter(|s| *s > after) else {
            return Some(after);
        };
        let Some(closed) = closed_reports(&events, after) else {
            hand_off(None);
            return None;
        };
        let entries = between_turn_entries(&events, after);
        if append_folded(chat, session, &entries, last, Vec::new(), log).is_err() {
            hand_off(None);
            return None;
        }
        if closed {
            hand_off(Some(events));
        }
        Some(last)
    }
}

/// None means the session may still be busy. A process can outlive a
/// complete report from another tool, so always follow it independently.
fn closed_reports(events: &[AcpmuxEvent], after: u64) -> Option<bool> {
    let mut ordinary = false;
    let mut open = false;
    let mut closed = false;
    for e in events
        .iter()
        .filter(|e| e.valid && e.seq > after && e.dir == "mux")
    {
        match e.kind.as_str() {
            "user_message" | "turn_started" if !open => ordinary = true,
            "turn_end" | "turn_error" if !open => ordinary = false,
            "process_update"
                if e.msg
                    .get("process")
                    .is_some_and(crate::fold::follows_process) =>
            {
                return None;
            }
            "background_turn" => match e.msg["state"].as_str() {
                Some("started") if !open => open = true,
                Some("ended") if open => {
                    open = false;
                    closed = true;
                }
                _ => return None,
            },
            _ => {}
        }
    }
    (!open && !ordinary).then_some(closed)
}
