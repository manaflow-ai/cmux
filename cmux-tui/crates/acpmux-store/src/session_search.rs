use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::store::EventRecord;

/// One message's indexed text is at most this many bytes; the rest is left out.
pub const MAX_TEXT: usize = 64 * 1024;
/// Hits returned when the query names no limit, and the most it may name.
pub const DEFAULT_LIMIT: usize = 20;
pub const MAX_LIMIT: usize = 200;

/// The record kinds a message is read from, or that end the agent's message being written.
pub const KINDS: &[&str] =
    &["user_message", "agent_message_chunk", "tool_call", "turn_started", "turn_result"];

/// Who a message is from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    User,
    Assistant,
    Tool,
}

impl Role {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "user" => Some(Self::User),
            "assistant" => Some(Self::Assistant),
            "tool" => Some(Self::Tool),
            _ => None,
        }
    }
}

/// One searchable message: where it starts in the log, and its text.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub seq: u64,
    pub at: u64,
    pub role: Role,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub steer: bool,
    pub text: String,
}

/// Turns log records, in order, into [`Entry`]s. The agent's chunks join into one message until
/// another `messageId`, a prompt, a tool call or a turn's start or end.
#[derive(Debug, Default)]
pub struct Projector {
    pub entries: Vec<Entry>,
    /// The `messageId` ("" when the chunks carry none) of the last entry while it still takes
    /// chunks.
    pub open: Option<String>,
}

impl Projector {
    pub fn feed(&mut self, rec: &EventRecord) {
        if rec.kind.ends_with(".replay") {
            return;
        }
        match rec.kind.as_str() {
            // A line the harness wrote into a turn: not the person's words.
            "user_message"
                if rec
                    .msg
                    .pointer("/_meta/lineOrigin")
                    .and_then(Value::as_str)
                    .is_some_and(|o| o != "person") => {}
            "user_message" => {
                self.open = None;
                if let Some(text) = rec.msg.get("text").and_then(Value::as_str) {
                    self.push(rec, Role::User, text);
                }
            }
            "agent_message_chunk" if rec.dir == "in" => {
                let Some(params) = rec.msg.get("params") else { return };
                // A subagent's text is the subagent's, as the transcript leaves it out.
                if params.pointer("/_meta/acpmux/subagent").is_some() {
                    return;
                }
                let Some(text) = params.pointer("/update/content/text").and_then(Value::as_str)
                else {
                    return;
                };
                let id =
                    params.pointer("/update/messageId").and_then(Value::as_str).unwrap_or_default();
                if self.open.as_deref() == Some(id)
                    && let Some(last) = self.entries.last_mut()
                {
                    push_capped(&mut last.text, text);
                } else {
                    self.push(rec, Role::Assistant, text);
                    self.open = Some(id.to_owned());
                }
            }
            "tool_call" if rec.dir == "in" => {
                let Some(params) = rec.msg.get("params") else { return };
                if params.pointer("/_meta/acpmux/subagent").is_some() {
                    return;
                }
                self.open = None;
                if let Some(title) = params.pointer("/update/title").and_then(Value::as_str) {
                    self.push(rec, Role::Tool, title);
                }
            }
            "turn_started" | "turn_result" => self.open = None,
            _ => {}
        }
    }

    fn push(&mut self, rec: &EventRecord, role: Role, text: &str) {
        let steer = role == Role::User && rec.msg.get("steer") == Some(&Value::Bool(true));
        let mut entry = Entry { seq: rec.seq, at: rec.at, role, steer, text: String::new() };
        push_capped(&mut entry.text, text);
        self.entries.push(entry);
    }
}

/// Project a cold archive or a fork directly, keeping only the reply still being written.
pub fn project_records(
    scan: impl FnOnce(&mut dyn FnMut(EventRecord)) -> anyhow::Result<()>,
    visit: &mut dyn FnMut(Entry),
) -> anyhow::Result<()> {
    let mut projector = Projector::default();
    scan(&mut |record| {
        projector.feed(&record);
        let ready = projector.entries.len().saturating_sub(usize::from(projector.open.is_some()));
        projector.entries.drain(..ready).for_each(&mut *visit);
    })?;
    projector.entries.into_iter().for_each(visit);
    Ok(())
}

/// `text` appended to `to` up to [`MAX_TEXT`] bytes, cut at a character boundary.
fn push_capped(to: &mut String, text: &str) {
    let room = MAX_TEXT.saturating_sub(to.len());
    if text.len() <= room {
        to.push_str(text);
        return;
    }
    let mut end = room;
    while end > 0 && !text.is_char_boundary(end) {
        end = end.saturating_sub(1);
    }
    to.push_str(text.get(..end).unwrap_or_default());
}

