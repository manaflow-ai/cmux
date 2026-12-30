//! Part of `Hub`; see `hub/mod.rs`. A prompt that comes while the agent waits on a permission or
//! a question.
//!
//! Antigravity refuses a `session/prompt` while its running prompt waits on an answer ("the
//! running prompt is waiting for a permission or question answer; answer it or send
//! session/cancel, then send this prompt again"), and acpmux showed that refusal as the turn's
//! error. It came when acpmux had ended a turn (superseded after a host adoption) while the
//! agent's question stayed open, and a new prompt (an inbox notice) started the next turn.
//! Leo, 2026-12-13: "this is really annoying in antigravity to hae an error".
//!
//! Now, for every harness:
//! - the person's own prompt while one single-item question is pending is that question's
//!   answer ([`Hub::prompt_answers_question`]): an option it names, or its words when the
//!   question takes other answers;
//! - any other new turn waits to write its prompt until nothing is pending
//!   ([`Hub::hold_while_asking`]), as Claude Code takes a message only once the permission it
//!   waits on is answered.

use super::*;

/// How often a held prompt looks again. A pending ask leaves from many places (answers,
/// withdrawals, cancels, a host's exit), so this looks rather than waits on one signal.
const TICK: std::time::Duration = std::time::Duration::from_millis(100);

impl Session {
    /// A pending ask the agent waits on: any but an async question
    /// (`questions::is_async`), which leaves the agent working.
    pub(crate) fn has_blocking_permissions(&self) -> bool {
        self.permissions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pending
            .values()
            .any(|p| !crate::questions::is_async(&p.request))
    }
}

/// The text of a prompt's text blocks, trimmed.
fn words(blocks: &[Value]) -> String {
    let parts: Vec<&str> =
        blocks.iter().filter(|b| b["type"] == "text").filter_map(|b| b["text"].as_str()).collect();
    parts.join("\n").trim().to_owned()
}

/// The answer `text` gives `item`: the option it names, else its words when the item takes
/// other answers. None for a multi-select item, or words it does not take.
fn item_answer(item: &Value, text: &str) -> Option<Value> {
    if item["multiSelect"] == true {
        return None;
    }
    let named = item["options"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|o| o["label"].as_str())
        .find(|l| l.trim().eq_ignore_ascii_case(text));
    match named {
        Some(label) => Some(json!(label)),
        None if item["allowsOther"] != false => Some(json!(text)),
        None => None,
    }
}

impl Hub {
    /// The person's prompt `blocks` while exactly one question with one item is pending: given
    /// to it as its answer. The answered permission's id, or None to run the prompt as before.
    pub(super) async fn prompt_answers_question(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: &[Value],
        control: Control,
    ) -> Option<String> {
        let text = words(blocks);
        if text.is_empty() {
            return None;
        }
        let (id, option, answers) = {
            let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            if state.pending.len() != 1 {
                return None;
            }
            let (id, pending) = state.pending.iter().next()?;
            // A normal prompt moves on from a nonblocking card. Only the card
            // sends an answer, even if a prompt happens to match an option.
            if crate::questions::is_async(&pending.request) {
                return None;
            }
            let question = crate::questions::question(&pending.request)?;
            let [item] = question["items"].as_array()?.as_slice() else { return None };
            let option = super::subsession_answer::answer_option(&pending.request)?;
            let answer = item_answer(item, &text)?;
            let key = item["id"].as_str().or_else(|| item["prompt"].as_str())?.to_owned();
            let answers = super::subsession_answer::harness_answers(question, json!({key: answer}));
            (id.clone(), option, answers)
        };
        let answerer = super::person::Answerer { person: true, ..Default::default() };
        let answered = self
            .respond_permission(session, &id, Some(option), Some(answers), None, answerer, control)
            .await;
        match answered {
            Ok(()) => Some(id),
            Err(e) => {
                tracing::debug!(session = %session.id, permission = %id, error = %e.message, "prompt did not answer the pending question");
                None
            }
        }
    }

    /// Waits until `session` has no pending permission or question, so a new turn's prompt is
    /// not written to an agent that still waits on an answer. An async question (Codex's
    /// `request_user_input_async`) holds nothing: the agent does not wait on it, and the new
    /// turn expires it (cmux-codex-acp withdraws its card).
    pub(super) async fn hold_while_asking(&self, session: &Session) {
        let mut logged = false;
        while session.has_blocking_permissions() {
            if !logged {
                tracing::info!(session = %session.id, "new prompt held until the pending ask is answered");
                logged = true;
            }
            tokio::time::sleep(TICK).await;
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    #[test]
    fn an_option_named_is_its_label_else_words_when_other_answers_go() {
        let item = json!({"id": "q1", "prompt": "Go?", "options": [{"label": "Submit"}, {"label": "Skip"}]});
        assert_eq!(item_answer(&item, "submit"), Some(json!("Submit")));
        assert_eq!(item_answer(&item, "do it later"), Some(json!("do it later")));
        let only = json!({"options": [{"label": "Yes"}], "allowsOther": false});
        assert_eq!(item_answer(&only, "maybe"), None);
        assert_eq!(item_answer(&json!({"multiSelect": true}), "a"), None);
    }
}
