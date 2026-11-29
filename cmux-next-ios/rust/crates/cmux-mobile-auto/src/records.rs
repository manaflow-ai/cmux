//! A stored event as the record the phone's chat view already draws.
//!
//! The store keeps a chat's log records as its holder wrote them: acpmux's
//! `{sessionId, seq, at, dir, kind, msg}`, the records a chat on a paired Mac sends the phone.
//! The phone's chat view maps those to its transcript (`AcpmuxRecords` in the app), so an Auto
//! chat goes through the same mapping: this module only makes each stored event one of those
//! records, and writes the two records the phone adds itself for a message it sent.

use cmux_auto_session::wire::SeqRecord;
use serde_json::{Value, json};

/// The stored event as a transcript record, or None for one that is no log record (no `dir`
/// or `kind`). The chat's id and the store's seq are written over the record's own, so a
/// record a former holder numbered differently still sorts where the store has it.
pub fn transcript_record(chat: &str, event: &SeqRecord) -> Option<Value> {
    let fields = event.record.as_object()?;
    fields.get("dir")?.as_str()?;
    fields.get("kind")?.as_str()?;
    let mut record = fields.clone();
    record.insert("sessionId".to_owned(), Value::from(chat));
    record.insert("seq".to_owned(), Value::from(event.seq));
    Some(Value::Object(record))
}

/// The prompt a record shows: its id and its text. A `user_message` (the prompt ran) or a
/// `queued` (it waits); anything else is None. A `user_message` with no prompt id is named by
/// its turn, as the chat view names it.
pub fn prompt_of(record: &Value) -> Option<(&str, &str)> {
    if record.get("dir")?.as_str()? != "mux" {
        return None;
    }
    let msg = record.get("msg")?;
    let id = match record.get("kind")?.as_str()? {
        "user_message" => msg.get("promptId").or_else(|| msg.get("turnId"))?.as_str()?,
        "queued" => msg.get("promptId")?.as_str()?,
        _ => return None,
    };
    Some((id, msg.get("text").and_then(Value::as_str).unwrap_or_default()))
}

/// The record the phone adds for a message it sent and the chat has not shown yet: it waits,
/// as a queued prompt does. It has no seq of the store's.
pub fn waiting(chat: &str, id: &str, text: &str, position: usize) -> Value {
    json!({
        "sessionId": chat, "seq": 0, "dir": "mux", "kind": "queued",
        "msg": { "promptId": id, "text": text, "position": position },
    })
}

/// The record that takes [`waiting`] away again, once the chat's own records show the message.
pub fn shown(chat: &str, id: &str) -> Value {
    json!({ "sessionId": chat, "seq": 0, "dir": "mux", "kind": "dequeued", "msg": { "promptId": id } })
}

#[cfg(test)]
#[path = "records_tests.rs"]
mod tests;
