use super::*;
/// One transcript item as a read returns it.
#[derive(Debug)]
struct Item {
    /// The acpmux event sequence number that started it.
    id: u64,
    role: &'static str,
    text: String,
    extra: Map<String, Value>,
}

impl Item {
    fn json(&self, partial: bool) -> Value {
        let mut value = Map::new();
        value.insert("id".into(), json!(self.id));
        value.insert("role".into(), json!(self.role));
        let text = visible_text(&self.text, partial);
        let mut end = text.len().min(MAX_ITEM_TEXT_BYTES);
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        value.insert("text".into(), json!(&text[..end]));
        if end < text.len() {
            value.insert("truncated".into(), json!(true));
        }
        value.extend(self.extra.clone());
        if partial {
            value.insert("partial".into(), json!(true));
        }
        Value::Object(value)
    }
}

/// An item's text as another chat's agent may see it: every secret
/// `secret_scan` finds masked (as `cmux-sessions` masks `read_session`), so
/// a key pasted into one chat does not reach another chat's agent. Masked
/// whole, before the cut, so the cut cannot split a secret past the masker.
/// An unfinished answer drops its last word, which may be a secret only
/// partly written; it comes back whole on the next read.
fn visible_text(text: &str, partial: bool) -> String {
    let masked = acpmux::secret_scan::mask(text);
    if !partial {
        return masked;
    }
    let end = masked.rfind(char::is_whitespace).unwrap_or(0);
    masked[..end].to_owned()
}

/// A chat's acpmux events as plain items: the person's or another agent's
/// prompts (`user`), the agent's text (`assistant`, its chunks joined), each
/// tool call as one summary (`tool`: kind and status only; never its
/// title, which harnesses fill with the input, such as a command or a path,
/// nor its input or output) and each turn's end (`turn_end`). Thoughts,
/// plans and acpmux bookkeeping are left out.
#[derive(Default)]
pub(super) struct Transcript {
    items: Vec<Item>,
    /// The item the next text chunk extends.
    open_text: Option<usize>,
    tools: HashMap<String, usize>,
    /// The last `turn_end` item; a tool call before it is finished.
    last_turn_end: Option<usize>,
    text_bytes: usize,
}

impl Transcript {
    pub(super) fn apply(&mut self, event: &Value) {
        let seq = event["seq"].as_u64().unwrap_or(0);
        let msg = &event["msg"];
        let kind = event["kind"].as_str().unwrap_or_default();
        match event["dir"].as_str() {
            Some("mux") => match kind {
                "user_message" => {
                    let mut extra = Map::new();
                    if msg["steer"] == true {
                        extra.insert("steer".into(), json!(true));
                    }
                    // Only another agent's message; the hub's own prompts
                    // (`auto_resume`, `offer_result`) carry provenance too.
                    let provenance = &msg["_meta"]["provenance"];
                    if provenance["kind"] == "agent_message" {
                        extra.insert("origin".into(), json!("agent_message"));
                        for (from, to) in
                            [("from", "from"), ("fromName", "from_name"), ("msgId", "message_id")]
                        {
                            if let Some(value) = provenance[from].as_str() {
                                extra.insert(to.into(), json!(acpmux::secret_scan::mask(value)));
                            }
                        }
                    }
                    // Several agents' messages that went in as one turn (acpmux `hub/digest.rs`).
                    if provenance["kind"] == "agent_digest" {
                        extra.insert("origin".into(), json!("agent_digest"));
                        let senders: Vec<Value> = provenance["messages"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|m| m["from"].as_str())
                            .map(|from| json!(acpmux::secret_scan::mask(from)))
                            .collect();
                        extra.insert("senders".into(), Value::Array(senders));
                    }
                    let text = msg["text"].as_str().unwrap_or_default().to_owned();
                    self.push(seq, "user", text, extra);
                }
                "turn_result" => {
                    let status = msg["status"].as_str().unwrap_or("completed");
                    let mut extra = Map::new();
                    extra.insert("status".into(), json!(status));
                    // Why a turn failed travels with its end, masked: `chat send --wait`'s
                    // `chat.turn_failed` and every reader of the item say it.
                    extra.extend(turn_failure(msg));
                    self.push(seq, "turn_end", String::new(), extra);
                }
                _ => {}
            },
            Some("in") if !kind.ends_with(".replay") && msg["method"] == "session/update" => {
                // A subagent's words (`_meta.acpmux.subagent`) are its own, never the chat's answer.
                let words = matches!(
                    msg["params"]["update"]["sessionUpdate"].as_str(),
                    Some("agent_message_chunk" | "agent_thought_chunk")
                );
                if !words || msg["params"]["_meta"]["acpmux"]["subagent"].is_null() {
                    self.apply_update(seq, &msg["params"]["update"]);
                }
            }
            _ => {}
        }
    }

    fn apply_update(&mut self, seq: u64, update: &Value) {
        match update["sessionUpdate"].as_str().unwrap_or_default() {
            "agent_message_chunk" => {
                let text = update["content"]["text"].as_str().unwrap_or_default();
                match self.open_text {
                    Some(index) => {
                        self.text_bytes += text.len();
                        self.items[index].text.push_str(text);
                    }
                    None => {
                        self.push(seq, "assistant", text.to_owned(), Map::new());
                        self.open_text = Some(self.items.len() - 1);
                    }
                }
            }
            "tool_call" => {
                let id = update["toolCallId"].as_str().unwrap_or_default().to_owned();
                let tool = json!({
                    "id": id,
                    "kind": update["kind"].as_str().unwrap_or("other"),
                    "status": update["status"].as_str().unwrap_or("pending"),
                });
                let mut extra = Map::new();
                extra.insert("tool".into(), tool);
                self.push(seq, "tool", String::new(), extra);
                self.tools.insert(id, self.items.len() - 1);
            }
            "tool_call_update" => {
                let id = update["toolCallId"].as_str().unwrap_or_default();
                let Some(&index) = self.tools.get(id) else { return };
                let item = &mut self.items[index];
                if let Some(status) = update["status"].as_str() {
                    item.extra.set_path(&["tool", "status"], json!(status));
                }
            }
            _ => {}
        }
    }

    fn push(&mut self, id: u64, role: &'static str, text: String, extra: Map<String, Value>) {
        self.open_text = None;
        self.text_bytes += text.len();
        if role == "turn_end" {
            self.last_turn_end = Some(self.items.len());
        }
        self.items.push(Item { id, role, text, extra });
    }

    /// Whether item `index` is finished: an answer once another item
    /// follows it, a tool call once it completed or failed, or once its turn
    /// ended (a stopped turn, or a harness that never sent the last update).
    fn complete(&self, index: usize) -> bool {
        let item = &self.items[index];
        match item.role {
            "assistant" => self.open_text != Some(index),
            "tool" => {
                matches!(item.extra["tool"]["status"].as_str(), Some("completed" | "failed"))
                    || self.last_turn_end.is_some_and(|end| end > index)
            }
            _ => true,
        }
    }

    /// Whether a read returns an unfinished tool call, which holds its
    /// `next_after`: the read loads on, so a turn end that settles it is
    /// seen. A tool call past the returned items holds nothing.
    fn held_on_tool(&self, after: u64, limit: usize) -> bool {
        self.returned(after, limit)
            .into_iter()
            .any(|index| self.items[index].role == "tool" && !self.complete(index))
    }

    /// The indices of the items a read after `after` returns: at most
    /// `limit`, and no more once they pass `MAX_READ_TEXT_BYTES`. Counted
    /// as JSON, escapes included, so the page stays under the MCP result cap
    /// and `fit` never drops items `next_after` passed.
    fn returned(&self, after: u64, limit: usize) -> Vec<usize> {
        let mut indices = Vec::new();
        let mut bytes = 0;
        for (index, item) in self.items.iter().enumerate().filter(|(_, item)| item.id > after) {
            if indices.len() == limit || (!indices.is_empty() && bytes > MAX_READ_TEXT_BYTES) {
                break;
            }
            bytes += item.json(!self.complete(index)).to_string().len();
            indices.push(index);
        }
        indices
    }

    /// The items after `after`, at most `limit`. `next_after` never passes
    /// an unfinished item (an answer being written, a tool call running), so
    /// it is read again whole next time, with what follows it. When every
    /// item read is finished and returned, it moves to `scanned`, the last
    /// event read, so a long run of events with no item is not read again.
    pub(super) fn page(&self, chat: &str, after: u64, limit: usize, more_events: bool, scanned: u64) -> Value {
        let candidates = self.items.iter().filter(|item| item.id > after).count();
        let returned = self.returned(after, limit);
        let mut items = Vec::new();
        let mut next_after = after;
        let mut settled = true;
        for &index in &returned {
            let item = &self.items[index];
            let complete = self.complete(index);
            settled &= complete;
            if settled {
                next_after = item.id;
            }
            items.push(item.json(!complete));
        }
        let returned = returned.len();
        if settled && returned == candidates {
            next_after = next_after.max(scanned);
        }
        json!({
            "schema_version": 1,
            "chat": chat,
            "items": items,
            "next_after": next_after,
            "has_more": returned < candidates || more_events,
        })
    }
}
