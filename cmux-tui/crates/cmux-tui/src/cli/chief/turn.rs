//! When the Chief's answer to one message is complete (pipe mode).
//!
//! The brain moves its read cursor past a message when it starts the turn
//! that answers it, says it is typing, posts the reply, and stops typing at
//! the turn's end (in that order, on one connection). So the turn that
//! answers message `seq` is the one whose typing starts after the Chief's
//! cursor reached `seq`; its typing-off ends it. A turn the Chief was
//! already running when the message arrived either stops for it (that
//! turn's typing-off comes before the cursor moves) and does not count, or
//! takes it in (the brain steers it into the turn: the cursor passes it
//! while the Chief types), and then that turn's end answers it. A reply the
//! owner's rate limit holds past the typing-off still ends the turn.
//!
//! E22: a brain that names the messages each reply answers (`answers`)
//! decides it instead. Pipe mode keeps only the replies that answer its
//! own message, waits past a turn whose reply answers others, and (unless
//! `--no-wait-agents`) waits while the reply says that subagents the
//! message started still work (`answers_pending`), until the turn of the
//! last report ends. Replies without `answers` (an older brain) follow the
//! inference above.

use serde_json::Value;

use super::adapter::{AGENT_MUX, UiEvent};

#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct TurnWatch {
    /// The seq of the message sent.
    pub seq: u64,
    /// The Chief's cursor reached `seq`.
    pub read: bool,
    /// The Chief started typing after `read`.
    pub working: bool,
    pub done: bool,
    /// The turn's typing went off before any reply was posted: the reply
    /// may still come (the brain posts it when the owner's agent rate
    /// limit allows), and ends the turn when it does.
    pub ended: bool,
    /// The Chief is typing now (a turn runs).
    typing: bool,
    /// The Chief's messages after `seq`, in order.
    pub replies: Vec<Value>,
    /// Recent full answer batches, pending an explicit overflow receipt.
    /// Only the person can see a shared reply through that receipt.
    batches: std::collections::VecDeque<(String, Value)>,
    owner: bool,
    /// The id of the message sent (E22): set, replies that name what they
    /// answer count only when they answer it.
    id: Option<String>,
    /// Ignore untargeted tool posts while waiting for a verified question.
    pub exact_reply: bool,
    /// Wait for the subagents the message started (`--no-wait-agents`
    /// clears it).
    wait_agents: bool,
    /// A reply answered the message.
    answered: bool,
    /// Newest receipt, even when it was private to somebody else. The
    /// visible replies alone cannot deduplicate a snapshot after a gap.
    acknowledged_through: u64,
    /// The last reply that answered it says its subagents still work.
    open: bool,
    /// This turn's reply answered other messages only.
    foreign: bool,
    /// The chat's Chief (`backend::chief_of`); empty: `agent_mux`.
    chief: String,
}

impl TurnWatch {
    pub(super) fn new(seq: u64) -> Self {
        Self { seq, ..Self::default() }
    }

    /// Watches the turns of `chief`, the chat's Chief (another Chief than
    /// `agent_mux` answers in its own chat).
    pub(super) fn of_chief(mut self, chief: &str) -> Self {
        self.chief = chief.to_owned();
        self
    }

    fn chief(&self) -> &str {
        if self.chief.is_empty() { AGENT_MUX } else { &self.chief }
    }

    /// The Chief is in a turn now (typing): a message it has not read waits
    /// for that turn, and its brain is running.
    pub(super) fn chief_busy(&self) -> bool {
        self.typing
    }

    /// Watches for the replies that answer message `id` (E22).
    pub(super) fn answering(
        mut self,
        id: &str,
        wait_agents: bool,
        sender: Option<&super::AgentSender>,
    ) -> Self {
        self.owner = sender.is_none();
        self.id = Some(id.to_owned());
        self.wait_agents = wait_agents;
        self
    }

    /// The turn that answered the message ended: done, unless subagents it
    /// started still work (their reports start more turns).
    fn answered_turn_ended(&mut self) {
        self.working = false;
        self.ended = false;
        self.done = !self.open;
    }

    /// Feeds one event; returns the reply message it added, if any.
    pub(super) fn on(&mut self, event: &UiEvent) -> Option<Value> {
        if self.done {
            return None;
        }
        match event {
            UiEvent::Cursor { participant, seq } if participant == self.chief() => {
                if *seq >= self.seq {
                    self.read = true;
                    // Read while a turn runs: the brain steered the message
                    // into that turn, whose reply answers it.
                    self.working |= self.typing;
                }
                None
            }
            UiEvent::Typing { participant, on } if participant == self.chief() => {
                self.typing = *on;
                if *on {
                    self.foreign = false;
                    self.working |= self.read;
                } else if self.answered {
                    // The read cursor can stay behind a skipped report.
                    // A reply naming our ID already proves delivery.
                    self.answered_turn_ended();
                } else if self.working && self.foreign {
                    // That turn answered other messages: ours waits for
                    // the next one.
                    self.working = false;
                    self.foreign = false;
                } else if self.working && !self.exact_reply {
                    self.ended = true;
                    self.done = !self.replies.is_empty();
                }
                None
            }
            UiEvent::Snapshot { summary, messages, typing } => {
                let chief = self.chief().to_owned();
                self.typing = typing.contains(&chief);
                // A reopened stream after a gap: the state it missed.
                let cursor = summary
                    .get("read_cursors")
                    .and_then(|cursors| cursors.get(&chief))
                    .and_then(Value::as_u64);
                if cursor.is_some_and(|c| c >= self.seq) {
                    self.read = true;
                }
                for message in messages {
                    self.keep_reply(message);
                }
                // An explicit reply can arrive before the cursor catches
                // up. Active typing still owns the rest of that answer.
                if self.typing {
                    self.working |= self.read || self.answered;
                } else if self.answered {
                    self.answered_turn_ended();
                } else if self.read && !self.replies.is_empty() {
                    // Read, answered, and no longer typing: the turn ended
                    // while the stream was down.
                    self.done = true;
                }
                None
            }
            UiEvent::Message(message) => self.keep_reply(message),
            _ => None,
        }
    }

    /// Keeps `message` when it is a new Chief message after `seq`.
    fn keep_reply(&mut self, message: &Value) -> Option<Value> {
        let author = message.get("author").and_then(Value::as_str);
        let seq = message.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let known = self.replies.iter().any(|m| m.get("seq") == message.get("seq"));
        if author != Some(self.chief()) || seq <= self.seq || known {
            return None;
        }
        let ids = |key: &str| -> Vec<&str> {
            message
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect()
        };
        let answers = ids("answers");
        if (self.exact_reply || (!self.owner && self.id.is_some())) && answers.is_empty() {
            // The tool post does not answer this question or prove that
            // the turn belongs to somebody else. Keep waiting for the
            // matching answer until the caller's timeout or cancellation.
            return None;
        }
        if let Some(id) = self.id.as_deref()
            && !answers.is_empty()
        {
            if !answers.contains(&id) {
                // A reply to other messages: not ours, and its turn does
                // not end the wait (a late one undoes the typing-off).
                if self.owner
                    && !self.exact_reply
                    && answers.len() == cmux_conversation::MAX_ANSWERS
                    && let Some(key) = message.get("client_msg_id").and_then(Value::as_str)
                    && message["parts"]
                        .as_array()
                        .is_some_and(|parts| parts.iter().any(|p| p["type"] != "work"))
                {
                    let label = receipt_label(key);
                    self.batches.retain(|(old, _)| *old != label);
                    if self.batches.len() == 8 {
                        self.batches.pop_front();
                    }
                    self.batches.push_back((label, message.clone()));
                }
                self.foreign = true;
                if self.ended {
                    self.ended = false;
                    self.working = false;
                }
                return None;
            }
            if seq <= self.acknowledged_through {
                return None;
            }
            self.acknowledged_through = seq;
            // An older ID may be acknowledged separately from a full
            // visible post. Use its own pending bit, never the post's.
            let linked = if !self.owner || self.exact_reply {
                None
            } else {
                overflow_label(message)
                    .and_then(|label| self.batches.iter().find(|(k, _)| k == label).map(|(_, m)| m))
            };
            let reply = linked.unwrap_or(message);
            if linked.is_some() && self.replies.iter().any(|m| m.get("seq") == reply.get("seq")) {
                return None;
            }
            // A mixed batch acknowledges the agent's question but does
            // not authorize sharing the other participants' answers.
            let visible = self.owner
                || matches!(
                    message["answers"].as_array().map(Vec::as_slice),
                    Some([one]) if one.as_str() == Some(id)
                );
            let reply = visible.then(|| reply.clone());
            if let Some(reply) = &reply {
                self.replies.push(reply.clone());
            }
            self.answered = true;
            self.open = self.wait_agents && ids("answers_pending").contains(&id);
            if !self.typing {
                // Posted after its turn's typing-off (the owner's rate
                // limit held it): that turn has ended.
                self.answered_turn_ended();
            }
            return reply;
        }
        self.replies.push(message.clone());
        if self.ended {
            self.done = true;
        }
        Some(message.clone())
    }
}

// Matches optchat-chief's bounded_answers. The owner has already
// authenticated the post and selected this Chief and conversation.
fn receipt_label(key: &str) -> String {
    let hash = key
        .bytes()
        .fold(0xcbf29ce484222325_u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100000001b3));
    format!("chief-receipt-{hash:016x}")
}

fn overflow_label(message: &Value) -> Option<&str> {
    let [part] = message.get("parts")?.as_array()?.as_slice() else { return None };
    if part["type"] != "work" || part["status"] != "done" || !part["preview"].is_null() {
        return None;
    }
    let label = part.get("session")?.as_str()?;
    let index = message.get("client_msg_id")?.as_str()?.strip_prefix(label)?.strip_prefix('-')?;
    index.parse::<u64>().ok()?;
    Some(label)
}
