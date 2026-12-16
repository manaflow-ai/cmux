//! The Chief end of a call: a settled caller line goes into the owner's local Chief conversation
//! (`conversation-op` `message.send`, its part marked `via: "call"`), and the Chief's reply turn
//! comes back as it is posted.
//!
//! The Chief conversation is the one the Mac's Home shows as Chief: the oldest with `agent_mux`
//! and `user_local` in it (`ChiefWire.chiefConversation` on the phone). Its reply turn: the
//! Chief's messages after ours that answer it (`answers` names ours, or names nothing, from an
//! older brain), until the Chief stops typing after one came (cmux-tui `cli/chief/turn.rs` reads
//! a turn the same way).

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::mpsc;

use super::BoxFuture;

/// The Chief's participant id.
pub const CHIEF: &str = "agent_mux";
/// The person's participant id on their own Mac.
pub const ME: &str = "user_local";
/// A reply turn that has posted nothing for this long after its last reply has ended.
const QUIET_AFTER_REPLY: Duration = Duration::from_secs(20);
/// The longest a turn is followed.
const TURN_LIMIT: Duration = Duration::from_secs(300);
/// One request's answer.
const ROUND_TRIP: Duration = Duration::from_secs(10);

/// A file to attach to a posted message.
#[derive(Debug, Clone)]
pub struct Attachment {
    pub name: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
    pub duration_ms: Option<u64>,
}

/// The owner's Chief, as a call talks to it.
pub trait Chief: Send + Sync {
    /// Sends `line` (marked `via`) and returns the Chief's reply texts (Markdown) as they are
    /// posted; the channel closes when the reply turn ends.
    fn ask(&self, line: String, via: &'static str) -> BoxFuture<'_, Result<mpsc::Receiver<String>>>;
    /// Posts `text` (and `attachment`) without waiting for a reply.
    fn post(
        &self,
        text: String,
        via: &'static str,
        attachment: Option<Attachment>,
    ) -> BoxFuture<'_, Result<()>>;
}

/// The Chief conversation owner on this Mac.
#[derive(Debug)]
pub struct DaemonChief {
    /// The owner's socket hostd was started with (`ServiceConfig::chief_socket`); the app's word
    /// about it wins (`chief_place`).
    pub configured: PathBuf,
    conversation: Mutex<Option<String>>,
}

impl DaemonChief {
    pub fn new(configured: PathBuf) -> Self {
        Self { configured, conversation: Mutex::new(None) }
    }

    async fn connect(&self) -> Result<Lines> {
        let path = crate::chief_place::socket(&self.configured).await;
        Lines::connect(&path).await
    }

    async fn conversation(&self, lines: &mut Lines) -> Result<String> {
        if let Some(id) = self.conversation.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
        {
            return Ok(id);
        }
        let list = lines.call(json!({"cmd": "conversation-list"})).await?;
        let id = chief_conversation(list.pointer("/data/conversations").unwrap_or(&Value::Null))
            .ok_or_else(|| anyhow!("this Mac has no Chief conversation yet"))?;
        *self.conversation.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(id.clone());
        Ok(id)
    }

    async fn ask_inner(&self, line: String, via: &'static str) -> Result<mpsc::Receiver<String>> {
        let mut lines = self.connect().await?;
        lines.call(json!({"cmd": "subscribe"})).await?;
        let conversation = self.conversation(&mut lines).await?;
        let sent = lines.call(send_op(&conversation, vec![text_part(&line, via)])).await?;
        let seq = sent.pointer("/data/seq").and_then(Value::as_u64).unwrap_or(0);
        let id =
            sent.pointer("/data/change/message/id").and_then(Value::as_str).unwrap_or_default().to_owned();
        let mut watch = ReplyWatch::new(conversation, id, seq);
        let early = std::mem::take(&mut lines.events);
        let (tx, rx) = mpsc::channel(16);
        tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + TURN_LIMIT;
            let mut quiet_until: Option<tokio::time::Instant> = None;
            let mut pending = early.into_iter();
            loop {
                let event = match pending.next() {
                    Some(event) => event,
                    None => {
                        let until = quiet_until.map_or(deadline, |q| q.min(deadline));
                        match tokio::time::timeout_at(until, lines.next_event()).await {
                            Ok(Ok(event)) => event,
                            Ok(Err(_)) | Err(_) => return,
                        }
                    }
                };
                let step = watch.on(&event);
                for text in step.replies {
                    quiet_until = Some(tokio::time::Instant::now() + QUIET_AFTER_REPLY);
                    if tx.send(text).await.is_err() {
                        return;
                    }
                }
                if step.done {
                    return;
                }
            }
        });
        Ok(rx)
    }

    async fn post_inner(
        &self,
        text: String,
        via: &'static str,
        attachment: Option<Attachment>,
    ) -> Result<()> {
        let mut lines = self.connect().await?;
        let conversation = self.conversation(&mut lines).await?;
        let mut parts = Vec::new();
        if let Some(file) = attachment {
            match upload(&mut lines, &conversation, &file).await {
                Ok(part) => parts.push(part),
                // The words still reach the Chief; the audio stays on the server for a retry.
                Err(error) => tracing::warn!("chief phone: attachment not uploaded: {error:#}"),
            }
        }
        parts.push(text_part(&text, via));
        lines.call(send_op(&conversation, parts)).await.map(|_| ())
    }
}

impl Chief for DaemonChief {
    fn ask(&self, line: String, via: &'static str) -> BoxFuture<'_, Result<mpsc::Receiver<String>>> {
        Box::pin(self.ask_inner(line, via))
    }

    fn post(
        &self,
        text: String,
        via: &'static str,
        attachment: Option<Attachment>,
    ) -> BoxFuture<'_, Result<()>> {
        Box::pin(self.post_inner(text, via, attachment))
    }
}

/// A text part marked with where it came from (`via`: `call` or `voicemail`). An owner that does
/// not keep the field yet drops it and keeps the text.
pub fn text_part(text: &str, via: &str) -> Value {
    json!({"type": "text", "text": text, "via": via})
}

fn send_op(conversation: &str, parts: Vec<Value>) -> Value {
    let key = format!("chief-phone-{}", uuid::Uuid::new_v4().simple());
    json!({"cmd": "conversation-op", "conversation": conversation, "idempotency_key": key,
           "op": {"kind": "message.send", "client_msg_id": key, "parts": parts}})
}

/// The conversation the Mac's Home shows as Chief: the oldest with Chief and the person in it.
pub fn chief_conversation(summaries: &Value) -> Option<String> {
    summaries
        .as_array()?
        .iter()
        .filter(|summary| {
            let ids: Vec<&str> = summary
                .get("participants")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|p| p.get("id").and_then(Value::as_str))
                .collect();
            ids.contains(&CHIEF) && ids.contains(&ME)
        })
        .min_by(|a, b| {
            let key = |s: &Value| {
                (
                    s.get("created_at").and_then(Value::as_str).unwrap_or_default().to_owned(),
                    s.get("id").and_then(Value::as_str).unwrap_or_default().to_owned(),
                )
            };
            key(a).cmp(&key(b))
        })
        .and_then(|summary| summary.get("id").and_then(Value::as_str).map(str::to_owned))
}

/// What one event did to the watched turn.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Step {
    pub replies: Vec<String>,
    pub done: bool,
}

/// Follows the Chief's reply turn to one message.
#[derive(Debug)]
pub struct ReplyWatch {
    conversation: String,
    id: String,
    seq: u64,
    typing: bool,
    replied: bool,
    seen: Vec<u64>,
}

impl ReplyWatch {
    pub fn new(conversation: String, id: String, seq: u64) -> Self {
        Self { conversation, id, seq, typing: false, replied: false, seen: Vec::new() }
    }

    pub fn on(&mut self, event: &Value) -> Step {
        let mut step = Step::default();
        if event.get("conversation").and_then(Value::as_str) != Some(self.conversation.as_str()) {
            return step;
        }
        match event.get("event").and_then(Value::as_str) {
            Some("conversation-typing")
                if event.get("participant").and_then(Value::as_str) == Some(CHIEF) =>
            {
                self.typing = event.get("on").and_then(Value::as_bool).unwrap_or(false);
                step.done = !self.typing && self.replied;
            }
            Some("conversation-changed")
                if event.pointer("/change/kind").and_then(Value::as_str) == Some("message") =>
            {
                let Some(message) = event.pointer("/change/message") else { return step };
                let seq = message.get("seq").and_then(Value::as_u64).unwrap_or(0);
                if message.get("author").and_then(Value::as_str) != Some(CHIEF)
                    || seq <= self.seq
                    || self.seen.contains(&seq)
                {
                    return step;
                }
                self.seen.push(seq);
                let ids = |key: &str| -> Vec<String> {
                    message
                        .get(key)
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                        .filter_map(|v| v.as_str().map(str::to_owned))
                        .collect()
                };
                let answers = ids("answers");
                if !answers.is_empty() && !answers.contains(&self.id) {
                    // A reply to another message.
                    return step;
                }
                let text = message_text(message);
                if !text.trim().is_empty() {
                    step.replies.push(text);
                }
                self.replied = true;
                // Posted after the turn's typing went off (a held reply): the turn has ended.
                step.done = !self.typing && answers.contains(&self.id);
            }
            _ => {}
        }
        step
    }
}

/// The text parts of a message, one per line.
pub fn message_text(message: &Value) -> String {
    message
        .get("parts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|part| part.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|part| part.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n")
}

/// Uploads `file` into `conversation`; its `attachment` part.
async fn upload(lines: &mut Lines, conversation: &str, file: &Attachment) -> Result<Value> {
    use base64::Engine as _;
    use sha2::Digest as _;
    let hash: String = sha2::Sha256::digest(&file.bytes).iter().map(|b| format!("{b:02x}")).collect();
    let mut begin = json!({"cmd": "conversation-attachment-upload", "op": "begin", "conversation": conversation,
        "sha256": hash, "byte_count": file.bytes.len(), "mime_type": file.mime_type, "name": file.name});
    if let Some(ms) = file.duration_ms {
        begin["duration_ms"] = json!(ms);
    }
    let begun = lines.call(begin).await?;
    if let Some(upload) = begun.pointer("/data/upload").and_then(Value::as_str) {
        let upload = upload.to_owned();
        let mut offset = 0usize;
        for chunk in file.bytes.chunks(1 << 20) {
            let data = base64::engine::general_purpose::STANDARD.encode(chunk);
            lines
                .call(json!({"cmd": "conversation-attachment-upload", "op": "chunk", "upload": upload,
                    "piece": "original", "offset": offset, "data": data}))
                .await?;
            offset += chunk.len();
        }
        lines
            .call(json!({"cmd": "conversation-attachment-upload", "op": "commit", "upload": upload}))
            .await?;
    }
    let mut part = json!({"type": "attachment", "hash": hash, "name": file.name, "mime_type": file.mime_type,
        "byte_count": file.bytes.len()});
    if let Some(ms) = file.duration_ms {
        part["duration_ms"] = json!(ms);
    }
    Ok(part)
}

/// A newline-delimited JSON connection to the owner: requests by id, events kept in order.
struct Lines {
    reader: BufReader<tokio::net::unix::OwnedReadHalf>,
    writer: tokio::net::unix::OwnedWriteHalf,
    next: u64,
    /// Events read while waiting for an answer.
    events: Vec<Value>,
}

impl Lines {
    async fn connect(path: &std::path::Path) -> Result<Self> {
        let socket = UnixStream::connect(path)
            .await
            .with_context(|| format!("the Chief owner's socket {}", path.display()))?;
        let (read, writer) = socket.into_split();
        Ok(Self { reader: BufReader::new(read), writer, next: 0, events: Vec::new() })
    }

    async fn read(&mut self) -> Result<Value> {
        loop {
            let mut line = Vec::new();
            if self.reader.read_until(b'\n', &mut line).await? == 0 {
                bail!("the Chief owner closed the connection");
            }
            if let Ok(value) = serde_json::from_slice::<Value>(&line) {
                return Ok(value);
            }
        }
    }

    async fn next_event(&mut self) -> Result<Value> {
        loop {
            let value = self.read().await?;
            if value.get("event").is_some() {
                return Ok(value);
            }
        }
    }

    /// Sends `request` with a fresh id; its answer, or the owner's refusal as an error.
    async fn call(&mut self, mut request: Value) -> Result<Value> {
        self.next += 1;
        let id = format!("chief-phone-{}", self.next);
        request["id"] = Value::String(id.clone());
        let mut bytes = serde_json::to_vec(&request)?;
        bytes.push(b'\n');
        self.writer.write_all(&bytes).await?;
        let answer = tokio::time::timeout(ROUND_TRIP, async {
            loop {
                let value = self.read().await?;
                if value.get("id").and_then(Value::as_str) == Some(id.as_str()) {
                    return Ok::<_, anyhow::Error>(value);
                }
                if value.get("event").is_some() {
                    self.events.push(value);
                }
            }
        })
        .await
        .map_err(|_| anyhow!("the Chief owner did not answer {}", request["cmd"]))??;
        if answer.get("ok").and_then(Value::as_bool) == Some(false) {
            let why = answer.get("error").map_or_else(|| answer.to_string(), Value::to_string);
            bail!("the Chief owner refused {}: {why}", request["cmd"]);
        }
        Ok(answer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_chief_conversation_is_the_oldest_with_chief_and_me() {
        let list = json!([
            {"id": "conv_B", "created_at": "2026-12-02T00:00:00.000Z", "participants": [{"id": "user_local"}, {"id": "agent_mux"}]},
            {"id": "conv_A", "created_at": "2026-12-01T00:00:00.000Z", "participants": [{"id": "user_local"}, {"id": "agent_other"}]},
            {"id": "conv_C", "created_at": "2026-12-01T09:00:00.000Z", "participants": [{"id": "agent_mux"}, {"id": "user_local"}]},
        ]);
        assert_eq!(chief_conversation(&list).as_deref(), Some("conv_C"));
        assert_eq!(chief_conversation(&json!([])), None);
    }

    fn message(seq: u64, author: &str, text: &str, answers: &[&str]) -> Value {
        json!({"event": "conversation-changed", "conversation": "conv_C", "rev": seq,
            "change": {"kind": "message", "message": {"id": format!("msg_{seq}"), "seq": seq, "author": author,
                "parts": [{"type": "text", "text": text}], "answers": answers}}})
    }

    fn typing(on: bool) -> Value {
        json!({"event": "conversation-typing", "conversation": "conv_C", "participant": "agent_mux", "on": on})
    }

    #[test]
    fn the_reply_turn_is_the_chiefs_answers_to_our_message_until_it_stops_typing() {
        let mut watch = ReplyWatch::new("conv_C".into(), "msg_5".into(), 5);
        assert_eq!(watch.on(&message(5, "user_local", "hi", &[])), Step::default());
        assert_eq!(watch.on(&typing(true)), Step::default());
        // A reply to an earlier message is not ours.
        assert_eq!(watch.on(&message(6, "agent_mux", "old answer", &["msg_4"])), Step::default());
        assert_eq!(watch.on(&message(7, "agent_mux", "Looking.", &["msg_5"])).replies, ["Looking."]);
        // Another conversation's events change nothing.
        let mut elsewhere = typing(false);
        elsewhere["conversation"] = json!("conv_X");
        assert_eq!(watch.on(&elsewhere), Step::default());
        let step = watch.on(&message(8, "agent_mux", "Both merged.", &[]));
        assert_eq!(step, Step { replies: vec!["Both merged.".into()], done: false });
        assert_eq!(watch.on(&typing(false)), Step { replies: vec![], done: true });
    }

    #[test]
    fn a_reply_posted_after_typing_ended_ends_the_turn() {
        let mut watch = ReplyWatch::new("conv_C".into(), "msg_5".into(), 5);
        watch.on(&typing(true));
        assert_eq!(watch.on(&typing(false)), Step::default());
        assert_eq!(
            watch.on(&message(6, "agent_mux", "Held reply.", &["msg_5"])),
            Step { replies: vec!["Held reply.".into()], done: true }
        );
    }
}
