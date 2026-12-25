//! Part of the continuation of a turn whose agent process died (`auto_resume.rs`): the messages
//! steered into that turn that the agent never read go into the continuation, quoted.
//!
//! Claude Code holds a steer until the turn's next tool step and writes it to its conversation
//! only then (`claude_stdio/steer_batch.rs`); an agent that died before that step took the steer
//! with it, and the resumed conversation has no trace of it. The person saw it go in, and the
//! continuation only said "continue": the message was lost. A daemon restart's continuation
//! quotes every steer of the cut turn already (`restart_resume.rs`); this is the agent-exit side.
//!
//! A steer counts as read once the log says so (`steer_read`), and as gone once it was withdrawn
//! (`steer_withdrawn`) or went back to the queue (`steer_returned`): none of those is quoted. Read
//! newest first, back to the cut turn's start only, so a long chat costs only its last turn.

use super::{Hub, Session};
use crate::store::EventRecord;
use serde_json::Value;

/// Longest quote of one steer, in characters. Every unread steer is quoted: each is a message
/// the person sent into the turn.
const MAX_QUOTE_CHARS: usize = 4_000;

/// The record kinds the scan reads; every other line is passed without parsing.
const KINDS: [&[u8]; 9] = [
    b"user_message",
    b"turn_started",
    b"steer_read",
    b"steer_withdrawn",
    b"steer_returned",
    b"prompt_stop_requested",
    b"queued",
    b"queue_removed",
    b"prompt_refused",
];

impl Hub {
    /// The texts of the steers into `turn_id` its agent never read, oldest first.
    pub(super) fn unread_steers(&self, session: &Session, turn_id: &str) -> Vec<String> {
        let mut settled = std::collections::HashSet::<String>::new();
        let mut stopped = std::collections::HashSet::new();
        let mut settled_seqs = std::collections::HashSet::new();
        let mut unread: Vec<(String, String)> = Vec::new();
        let _ = self.store.scan_back(
            &session.id,
            0,
            u64::MAX,
            &|_, kind| !KINDS.contains(&kind),
            &mut |e: EventRecord| {
                let field = |k: &str| e.msg.get(k).and_then(Value::as_str);
                let prompt_id = field("promptId").map(str::to_owned);
                match e.kind.as_str() {
                    "turn_started" => return field("turnId") != Some(turn_id),
                    "prompt_stop_requested" if e.dir == "mux" => {
                        if let Some(id) = prompt_id {
                            stopped.insert(super::split_attempt(&id).0.to_owned());
                        }
                    }
                    // A returned steer is now a separate prompt. The
                    // queue owns its delivery and any later withdrawal.
                    "queued" | "queue_removed" | "steer_returned" if e.dir == "mux" => {
                        settled.extend(prompt_id);
                    }
                    // A queue wrapper can fail after admitting its steer.
                    // Its refusal names the same prompt but a different turn.
                    "steer_read" | "steer_withdrawn" | "prompt_refused" if e.dir == "mux" => {
                        let target = field("steerTurnId").or_else(|| field("turnId"));
                        if let Some(seq) = e.msg.get("steerSeq").and_then(Value::as_u64) {
                            settled_seqs.insert(seq);
                        } else if target == Some(turn_id)
                            || (target.is_none() && e.kind != "prompt_refused")
                        {
                            settled.extend(prompt_id);
                        }
                    }
                    "user_message"
                        if e.msg.get("steer").and_then(Value::as_bool) == Some(true)
                            && !settled_seqs.contains(&e.seq)
                            && e.msg.get("hiddenContext").is_none()
                            && field("turnId") == Some(turn_id) =>
                    {
                        let Some(id) = prompt_id.filter(|id| !settled.contains(id)) else {
                            return true;
                        };
                        let images =
                            e.msg.get("images").and_then(Value::as_array).map_or(0, Vec::len);
                        let text = field("text").filter(|t| !t.trim().is_empty());
                        let quoted = match text {
                            Some(t) => Some(t.chars().take(MAX_QUOTE_CHARS).collect()),
                            None => (images > 0).then(|| format!("({images} image(s))")),
                        };
                        if let Some(quote) = quoted {
                            unread.push((id, quote));
                        }
                    }
                    _ => {}
                }
                true
            },
        );
        // Cancellation can win before the steer is recorded. Finish the
        // reverse scan first. The durable root also covers an earlier turn.
        unread
            .into_iter()
            .rev()
            .filter_map(|(id, quote)| {
                (!stopped.contains(super::split_attempt(&id).0)
                    && matches!(self.prompt_is_stopped(session, &id), Ok(false)))
                .then_some(quote)
            })
            .collect()
    }

    /// Only the retry of an exited agent loses unread corrections. Take
    /// the snapshot after admission, so a Stop during dispatch still wins.
    pub(in crate::hub) fn quote_after_exit(
        &self,
        session: &Session,
        cut: Option<&str>,
        provenance: Option<&Value>,
        blocks: &mut [Value],
        text: &mut String,
    ) -> bool {
        let Some(turn) = cut else { return false };
        if !provenance.is_some_and(|p| p["kind"] == "auto_resume" && p["reason"] == "agent_exited")
        {
            return false;
        }
        let unread = self.unread_steers(session, turn);
        if unread.is_empty() {
            return false;
        }
        let Some(block) = blocks
            .iter_mut()
            .find(|b| !crate::prompt_context::is_context(b) && b["text"].is_string())
        else {
            return false;
        };
        block["text"] = Value::String(with_unread(
            block["text"].as_str().unwrap_or_default().to_owned(),
            &unread,
        ));
        *text = super::super::session::prompt_text(blocks);
        true
    }
}

/// `text` with the unread steers quoted after it.
pub(super) fn with_unread(mut text: String, steers: &[String]) -> String {
    if steers.is_empty() {
        return text;
    }
    text.push_str(
        "\n\nThese messages were sent into that turn, and you may not have read them before it \
         was cut off. Act on any you have not acted on:",
    );
    for steer in steers {
        text.push_str(&format!("\n<message>\n{steer}\n</message>"));
    }
    text
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "unread_steers_tests.rs"]
mod tests;
