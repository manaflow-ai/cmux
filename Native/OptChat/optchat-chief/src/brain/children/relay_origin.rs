//! Identify a single, otherwise unrouted Home handoff after an upgrade.
//! A retained session can have worked on more than one conversation.

use super::{Brain, SessionSummary};
use crate::state::LegacyRelayCheck;
use serde_json::Value;

/// Startup, Claude cache fallback, and capacity retry IDs from the old host.
fn opening(prompt: &str) -> Option<u64> {
    let mut parts = prompt.strip_prefix("optchat:")?.split(':');
    let line = parts.next()?;
    if !line.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    match (parts.next(), parts.next()) {
        (None | Some("5m" | "1h" | "unmarked"), None) => {}
        (Some(suffix), None) => {
            let n = suffix.strip_prefix("capacity")?;
            if !n.bytes().all(|b| b.is_ascii_digit()) || n.parse::<u32>().ok()? == 0 {
                return None;
            }
        }
        _ => return None,
    }
    line.parse().ok()
}

impl Brain {
    /// Legacy state has no session-to-conversation mapping. Match a
    /// retained session by its most recent opening, not its first name.
    pub(super) fn legacy_relay_matches(
        &mut self,
        session: &SessionSummary,
        check: &LegacyRelayCheck,
    ) -> Result<bool, String> {
        if !self.is_own_turn_session(session) || session.session_id != check.session {
            return Ok(false);
        }
        let mut history = crate::fold::TurnFold::default();
        self.agents.recovery_pages(
            &session.session_id,
            0,
            crate::acpmux::HistoryPass::Origin,
            &mut history,
            &mut |fold, page| {
                for event in page {
                    if event.valid && event.dir == "mux" && event.kind == "turn_started" {
                        fold.origin_prompt.0 += 1;
                        fold.origin_prompt.1 = event
                            .msg
                            .get("promptId")
                            .and_then(Value::as_str)
                            .map(str::to_owned);
                    }
                }
            },
        )?;
        // An older name is no fallback for a second anonymous turn.
        let (starts, prompt) = history.origin_prompt;
        let first = match prompt.as_deref() {
            Some(prompt) => opening(prompt),
            None if starts <= 1 && session.turn_count.is_none_or(|count| count <= 1) => session
                .name
                .strip_prefix(&self.settings.turn_prefix)
                .and_then(|s| s.strip_prefix('-'))
                .and_then(|s| s.parse().ok()),
            None => None,
        };
        let Some(key) = first.and_then(|id| self.chat.logged_key(id)) else {
            return Ok(false);
        };
        let Some((home, seq)) = key.rsplit_once('#') else {
            return Ok(false);
        };
        let Ok(seq) = seq.parse::<u64>() else {
            return Ok(false);
        };
        if home != check.home {
            return Ok(false);
        }
        if check.sequences.contains(&seq) {
            return Ok(true);
        }

        // A previously accepted progress post may have removed its
        // awaiting row. Verify the saved answer ID, never a text match.
        if self.state.conversation.as_deref() != Some(home) {
            return Ok(false);
        }
        let Some(daemon) = self.daemon.as_mut() else {
            return Err(crate::acpmux::READING.into());
        };
        match daemon.history(home, seq.saturating_add(1), 1) {
            Ok(messages) => Ok(messages
                .iter()
                .any(|m| m.conversation == home && m.seq == seq && check.answers.contains(&m.id))),
            Err(crate::daemon::OpError::Rejected(_)) => Ok(false),
            Err(crate::daemon::OpError::Transport(_)) => {
                self.drop_daemon();
                Err(crate::acpmux::READING.into())
            }
        }
    }
}

#[test]
fn legacy_relay_openings_recognize_only_known_retry_forms() {
    for id in [
        "optchat:7",
        "optchat:7:5m",
        "optchat:7:1h",
        "optchat:7:unmarked",
        "optchat:7:capacity2",
    ] {
        assert_eq!(opening(id), Some(7), "{id}");
    }
    for id in [
        "optchat:7:capacity0",
        "optchat:7:capacity+1",
        "optchat:7:capacity1:2",
        "optchat:7:custom",
        "optchat:7x",
        "other:7",
        "optchat:+7",
    ] {
        assert_eq!(opening(id), None, "{id}");
    }
}
