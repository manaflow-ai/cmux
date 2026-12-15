//! What the `chat` bytes are (2026-12-10): the `acpmux` channel's messages to the phone by
//! kind and by chat, logged once a minute beside `traffic.rs`'s line.
//!
//! `traffic.rs` said a Mac sent its phone 50 to 170 KB/s of `chat` while the phone showed no
//! chat, and nothing said what the bytes were: a list page, a transcript, every chat's row. This
//! counts each message the host sends the phone on an `acpmux` channel under a short label:
//!
//! - a notification by its method without the `_acpmux/` prefix, and for a row or an event its
//!   kind: `session_changed:row`, `session_changed:status`, `event:agent_message_chunk`;
//! - a reply by the method the phone asked: `reply:watch`, `reply:attach`, `reply:events` (a watch
//!   that follows the chat list from a cursor is `reply:watch:follow`, one that reads it
//!   `reply:watch`);
//!
//! with the message count, the JSON text's bytes and the bytes that went onto the link (after
//! `link_deflate`), and the three chats that cost the most, by the first 8 characters of their
//! id. One line a minute, only when there was traffic:
//!
//! ```text
//! chat traffic over the last 60 s total_text=7421332 total_link=1310224
//!   kinds="session_changed:row n=612 text=5120331B link=901223B, event:agent_message_chunk n=1200 ..."
//!   chats="01a24f0f 6100212B, 01a24cf2 801331B, 01a25e94 12003B" chats_heard=5
//! ```
//!
//! Cost: one pass over each message that keeps three short strings (`serde` skips the rest
//! without building it), about a microsecond per KB, on a path that already parses every message
//! for the phone's exposure rules (`acpmux_policy`).

use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, PoisonError};

use serde::Deserialize;

/// Labels and chats kept per minute; past them a message counts under `other`.
const LABELS_MOST: usize = 96;
const CHATS_MOST: usize = 2048;
/// Requests of one channel whose reply is still to come, by id.
const WAITING_MOST: usize = 512;

#[derive(Deserialize)]
struct Request {
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    id: Option<serde_json::Value>,
    #[serde(default)]
    params: Option<RequestParams>,
}

#[derive(Deserialize)]
struct RequestParams {
    #[serde(default, rename = "afterSeq")]
    after: Option<serde::de::IgnoredAny>,
}

/// One channel's requests waiting for a reply: what a reply is the answer to.
#[derive(Default)]
pub struct Asked(HashMap<String, String>);

impl Asked {
    /// A request the phone sent.
    pub fn note(&mut self, text: &str) {
        let Ok(request) = serde_json::from_str::<Request>(text) else { return };
        if let (Some(method), Some(id)) = (request.method, request.id)
            && self.0.len() < WAITING_MOST
        {
            // A watch that follows the chat list from a cursor (`acpmux_list_follow.rs`) is
            // counted apart from one that reads the list: `reply:watch:follow`.
            let follows =
                method == "_acpmux/watch" && request.params.is_some_and(|params| params.after.is_some());
            let label = if follows { "watch:follow".to_owned() } else { short(&method).to_owned() };
            self.0.insert(id.to_string(), label);
        }
    }
}

fn short(method: &str) -> &str {
    method.strip_prefix("_acpmux/").unwrap_or(method)
}

/// A message's label and the chat it is about.
pub fn label(text: &str, asked: &mut Asked) -> (String, Option<String>) {
    #[derive(Deserialize)]
    struct Owned {
        #[serde(default)]
        method: Option<String>,
        #[serde(default)]
        id: Option<serde_json::Value>,
        #[serde(default)]
        params: Option<OwnedParams>,
    }
    #[derive(Deserialize)]
    struct OwnedParams {
        #[serde(default)]
        kind: Option<String>,
        #[serde(default, rename = "sessionId")]
        session: Option<String>,
    }
    let Ok(head) = serde_json::from_str::<Owned>(text) else { return ("unparsed".to_owned(), None) };
    let (kind, session) = head.params.map(|p| (p.kind, p.session)).unwrap_or_default();
    match (head.method, head.id) {
        (Some(method), _) => {
            let method = short(&method);
            let label = match (method, kind) {
                ("session_changed" | "event" | "session_patch", Some(kind)) => format!("{method}:{kind}"),
                _ => method.to_owned(),
            };
            (label, session)
        }
        (None, Some(id)) => {
            let method = asked.0.remove(&id.to_string());
            (format!("reply:{}", method.as_deref().unwrap_or("?")), None)
        }
        (None, None) => ("other".to_owned(), None),
    }
}

#[derive(Default, Clone, Copy, PartialEq, Eq, Debug)]
pub struct Cost {
    pub messages: u64,
    pub text: u64,
    pub link: u64,
}

#[derive(Default)]
pub struct Detail {
    kinds: HashMap<String, Cost>,
    chats: HashMap<String, u64>,
}

impl Detail {
    pub fn add(&mut self, label: String, chat: Option<String>, text: usize, link: usize) {
        let label = if self.kinds.len() >= LABELS_MOST && !self.kinds.contains_key(&label) {
            "other".to_owned()
        } else {
            label
        };
        let cost = self.kinds.entry(label).or_default();
        cost.messages += 1;
        cost.text += text as u64;
        cost.link += link as u64;
        if let Some(chat) = chat
            && (self.chats.len() < CHATS_MOST || self.chats.contains_key(&chat))
        {
            *self.chats.entry(chat).or_default() += link as u64;
        }
    }

    /// The minute's line: totals, the kinds by link bytes (the first 12), the three chats that
    /// cost the most and how many chats were heard of. None when nothing was sent.
    pub fn line(&self) -> Option<(u64, u64, String, String, usize)> {
        if self.kinds.is_empty() {
            return None;
        }
        let mut kinds: Vec<(&String, &Cost)> = self.kinds.iter().collect();
        kinds.sort_by(|a, b| b.1.link.cmp(&a.1.link).then(a.0.cmp(b.0)));
        let total_text = kinds.iter().map(|(_, c)| c.text).sum();
        let total_link = kinds.iter().map(|(_, c)| c.link).sum();
        let kinds_text = kinds
            .iter()
            .take(12)
            .map(|(label, c)| format!("{label} n={} text={}B link={}B", c.messages, c.text, c.link))
            .collect::<Vec<_>>()
            .join(", ");
        let mut chats: Vec<(&String, &u64)> = self.chats.iter().collect();
        chats.sort_by(|a, b| b.1.cmp(a.1).then(a.0.cmp(b.0)));
        let chats_text = chats
            .iter()
            .take(3)
            .map(|(chat, bytes)| format!("{} {bytes}B", chat.chars().take(8).collect::<String>()))
            .collect::<Vec<_>>()
            .join(", ");
        Some((total_text, total_link, kinds_text, chats_text, self.chats.len()))
    }
}

/// This process's chat detail since the last line.
pub static DETAIL: LazyLock<Mutex<Detail>> = LazyLock::new(Mutex::default);

/// Counts one message the host sends the phone on an `acpmux` channel.
pub fn count(text: &str, link_bytes: usize, asked: &mut Asked) {
    let (label, chat) = label(text, asked);
    DETAIL.lock().unwrap_or_else(PoisonError::into_inner).add(label, chat, text.len(), link_bytes);
}

/// Logs the minute's detail and starts the next (`traffic::run_sampler` calls it once a minute).
pub fn log_minute() {
    let detail = std::mem::take(&mut *DETAIL.lock().unwrap_or_else(PoisonError::into_inner));
    if let Some((total_text, total_link, kinds, chats, chats_heard)) = detail.line() {
        tracing::info!(total_text, total_link, kinds, chats, chats_heard, "chat traffic over the last 60 s");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_row_an_event_and_a_reply_get_their_labels() {
        let mut asked = Asked::default();
        asked.note(
            r#"{"jsonrpc":"2.0","id":7,"method":"_acpmux/watch","params":{"enabled":true,"limit":100}}"#,
        );
        asked.note(r#"{"jsonrpc":"2.0","id":"a-1","method":"session/prompt","params":{}}"#);
        let row = r#"{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{"sessionId":"01a24f0f-392c","session":{"sessionId":"01a24f0f-392c","kind":"not this one","preview":"x"},"kind":"row","recordKind":"row","seq":4}}"#;
        assert_eq!(
            label(row, &mut asked),
            ("session_changed:row".to_owned(), Some("01a24f0f-392c".to_owned()))
        );
        let event = r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":9,"kind":"agent_message_chunk","msg":{"kind":"inner"}}}"#;
        assert_eq!(label(event, &mut asked).0, "event:agent_message_chunk");
        assert_eq!(
            label(r#"{"jsonrpc":"2.0","id":7,"result":{"sessions":[]}}"#, &mut asked).0,
            "reply:watch"
        );
        assert_eq!(
            label(r#"{"jsonrpc":"2.0","id":"a-1","result":{}}"#, &mut asked).0,
            "reply:session/prompt"
        );
        asked.note(r#"{"jsonrpc":"2.0","id":8,"method":"_acpmux/watch","params":{"enabled":true,"limit":100,"afterSeq":812,"listEpoch":"e"}}"#);
        assert_eq!(
            label(r#"{"jsonrpc":"2.0","id":8,"result":{"follow":true,"sessions":[]}}"#, &mut asked).0,
            "reply:watch:follow"
        );
        // Answered once: a second reply to the same id is not known.
        assert_eq!(label(r#"{"jsonrpc":"2.0","id":7,"result":{}}"#, &mut asked).0, "reply:?");
        assert_eq!(
            label(r#"{"jsonrpc":"2.0","method":"_acpmux/lagged","params":{"dropped":3}}"#, &mut asked).0,
            "lagged"
        );
        assert_eq!(label("not json", &mut asked).0, "unparsed");
    }

    #[test]
    fn the_line_ranks_kinds_and_chats_by_link_bytes() {
        let mut detail = Detail::default();
        assert!(detail.line().is_none());
        for _ in 0..3 {
            detail.add("session_changed:row".into(), Some("01a24f0f-392c-726f".into()), 8000, 2000);
        }
        detail.add("event:agent_message_chunk".into(), Some("01a24cf2-70f1".into()), 300, 300);
        detail.add("reply:watch".into(), None, 270_000, 45_000);
        let (text, link, kinds, chats, heard) = detail.line().unwrap();
        assert_eq!((text, link, heard), (294_300, 51_300, 2));
        assert!(
            kinds.starts_with(
                "reply:watch n=1 text=270000B link=45000B, session_changed:row n=3 text=24000B link=6000B"
            ),
            "{kinds}"
        );
        assert_eq!(chats, "01a24f0f 6000B, 01a24cf2 300B");
    }

    #[test]
    fn labels_past_the_bound_count_as_other() {
        let mut detail = Detail::default();
        for i in 0..LABELS_MOST + 10 {
            detail.add(format!("m{i}"), None, 1, 1);
        }
        assert!(detail.kinds.len() <= LABELS_MOST + 1);
        assert_eq!(detail.kinds.get("other").map(|c| c.messages), Some(10));
    }
}
