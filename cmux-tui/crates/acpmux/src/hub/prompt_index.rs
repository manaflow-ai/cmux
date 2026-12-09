//! Prompt index and reply previews for the thread scroll rail (`hub/paging.rs`).

use super::*;

/// How much of a prompt's text an entry of the prompt index keeps: the rail's hover card title
/// clamps to three lines, so a pasted log never travels whole.
pub(crate) const PROMPT_INDEX_TEXT_CHARS: usize = 240;

/// How much of a turn's reply an entry of the prompt index keeps (`msg.reply`): the rail's hover
/// card shows a few blocks of the reply's start (webviews `replyPreview`), so the first agent
/// message travels cut, never whole (RFD 0199 §1).
pub(super) const PROMPT_INDEX_REPLY_CHARS: usize = 600;

/// The most log bytes one prompt index page reads back for its prompts' replies. The prompts come
/// from the log's copies of them (`store/kind_index.rs`), but the replies are the agent's
/// `agent_message_chunk` records, which no copy holds: their read walks the log itself, so it is
/// bounded by bytes, never by the chat's length. A prompt past it carries no `reply`, and the rail
/// reads that turn's preview when its card opens (RFD 0199 §1, step 3b).
pub(super) const PROMPT_INDEX_REPLY_SCAN_BYTES: usize = 4 << 20;

/// Provenance kinds that are internal acpmux bookkeeping continuations (matching
/// `acpmux-book/src/translate/user.rs` `BOOKKEEPING_KINDS` and `direct.ts` `isRetryContinuation` /
/// `isCacheCompaction`). They render as `incoming: { kind: "hidden" }` (no transcript bubble) and
/// must never produce rail ticks.
const HIDDEN_PROVENANCE_KINDS: &[&str] =
    &["auto_resume", "cache_compact", "subagent_retry", "subagent_resume"];

/// Whether `pid` is an auto-resume retry id (`<root>~resume-<n>`).
pub(crate) fn is_auto_resume_prompt_id(pid: &str) -> bool {
    let Some((_, tail)) = pid.rsplit_once("~resume-") else {
        return false;
    };
    !tail.is_empty() && tail.bytes().all(|b| b.is_ascii_digit())
}

/// Whether `text` is an internal acpmux auto-resume instruction written into native transcripts.
/// Matches both full strings and 240-char truncated previews where a long `{error}` pushes
/// `"Check what already"` past `PROMPT_INDEX_TEXT_CHARS`.
pub(crate) fn is_auto_resume_prompt_text(text: &str) -> bool {
    let trimmed = text.trim_start();
    if !trimmed.starts_with("Your previous turn was cut off by ") {
        return false;
    }
    trimmed.contains("Check what already")
        || trimmed.contains("the provider returned:")
        || trimmed.contains("a capacity error upstream")
        || trimmed.contains("a rate limit")
        || trimmed.contains("a transient ")
        || trimmed.contains("an upstream ")
        || trimmed.contains("a connection error")
        || trimmed.contains("a gateway error")
}

/// Whether a `user_message` record is hidden bookkeeping that renders no bubble in the transcript
/// and must be excluded from the prompt index / timeline rail.
pub(crate) fn is_hidden_prompt_record(msg: &Value) -> bool {
    // Harness-injected work lines inside a turn (`_meta.lineOrigin != "person"`, e.g.
    // `task-notification`, `peer`, `other`) are folded as turn work, never prompt rail ticks
    // (matching `transcript.rs`, `stats.rs`, and `session_search.rs`).
    if crate::adopt_replay::harness_row(msg) {
        return true;
    }
    let prov = msg.pointer("/_meta/provenance");
    let kind = prov.and_then(|p| p.get("kind")).and_then(Value::as_str);
    if kind.is_some_and(|k| HIDDEN_PROVENANCE_KINDS.contains(&k)) {
        return true;
    }
    let pid = msg.get("promptId").and_then(Value::as_str).unwrap_or("");
    if is_auto_resume_prompt_id(pid) {
        return true;
    }
    if pid.starts_with("bg-done-")
        && (kind == Some("notice")
            || prov.and_then(|p| p.get("bgTaskId")).and_then(Value::as_str).is_some())
    {
        return true;
    }
    if kind == Some("offer_result") {
        return false;
    }
    let text = msg.get("text").and_then(Value::as_str).unwrap_or("");
    if is_auto_resume_prompt_text(text) {
        return true;
    }
    let has_images = msg.get("images").and_then(Value::as_array).is_some_and(|a| !a.is_empty());
    let has_non_text = |key: &str| {
        msg.get(key).and_then(Value::as_array).is_some_and(|parts| {
            parts.iter().any(|p| p.get("kind").and_then(Value::as_str) != Some("text"))
        })
    };
    let has_pasted = msg.get("pasted").and_then(Value::as_array).is_some_and(|a| !a.is_empty());
    text.trim().is_empty()
        && !has_images
        && !has_non_text("inlineParts")
        && !has_non_text("parts")
        && !has_pasted
}

/// A prompt's record as the prompt index carries it: its id, whether it was a steer or went on
/// with a turn, the start of its text, and `others` when the person did not type it
/// (`prompt_provenance::persons_prompt_record`): the scroll rail ticks only the person's prompts.
/// Nothing else (images, pastes, `_meta`).
pub(super) fn prompt_index_msg(msg: &Value) -> Value {
    let mut out = serde_json::Map::new();
    for key in ["promptId", "steer", "turnId", "continues"] {
        if let Some(value) = msg.get(key) {
            out.insert(key.to_owned(), value.clone());
        }
    }
    if let Some(text) = msg.get("text").and_then(Value::as_str) {
        // Trim before slicing so native scanner previews (which trim before taking 240 chars)
        // match events-index previews identically during Codex cutoff deduplication.
        let cut: String = text.trim().chars().take(PROMPT_INDEX_TEXT_CHARS).collect();
        out.insert("text".to_owned(), Value::String(cut));
    }
    if !crate::prompt_provenance::persons_prompt_record(msg) {
        out.insert("others".to_owned(), Value::Bool(true));
    }
    Value::Object(out)
}

fn steer_prompt_id(msg: &Value) -> Option<&str> {
    if msg.get("steer") != Some(&Value::Bool(true)) {
        return None;
    }
    msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
}

impl Hub {
    /// The newest `user_message` before seq `before` that `opens` takes, among the newest `read`
    /// of them: the prompt that opened the turn an attach page starts inside
    /// (`server/requests/turn_opener.rs`). It reads the log's copies of its prompts
    /// (`store/kind_index.rs`) back from the end and stops at the first one `opens` takes, so it
    /// costs one turn's records, not `read` turns': a page of the 16 newest prompts read 16
    /// turns of a long chat on every attach, the whole log of a short one, and the warm attach
    /// grew with the chat (`chat_size_sweep` `/attachUs/p50`, 1M→100M→1G 5541→8785→8654 us;
    /// goal infinite-chats, Leo, 2026-11-19: "we need to be able to have infinite chats,
    /// infinitely long chats").
    pub fn newest_prompt_where(
        &self,
        id: &str,
        before: u64,
        read: usize,
        opens: &dyn Fn(&EventRecord) -> bool,
    ) -> Result<Option<EventRecord>> {
        let session = self.session_get(id);
        let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
        let mut seen = 0usize;
        let mut found = None;
        self.store.scan_back_indexed(id, 0, before, &skip, &mut |mut rec| {
            if rec.seq >= before || rec.dir != "mux" || rec.kind != "user_message" {
                return true;
            }
            seen += 1;
            if opens(&rec) {
                self.display_logged(session.as_deref(), &mut rec);
                found = Some(rec);
                return false;
            }
            seen < read
        })?;
        Ok(found)
    }

    /// The newest prompts (`user_message`) of a session's log before `before`, oldest first, each
    /// cut to [`prompt_index_msg`], at most `limit` of them and about `max_bytes` of JSON (always
    /// one): the thread rail lays out a long chat's every turn from its first frame instead of
    /// growing as history pages in (Leo, 2026-10-31), and reads the older pages by `hasMore`, each
    /// from the first prompt it holds (direct.ts `readPromptIndex`). It reads the log's copies of
    /// its prompts (`store/kind_index.rs`) back from the end, and stops at the page: a scan of the
    /// whole log for its prompts took 10 s on a 566 MB chat and held the rail's pending ticks
    /// blank (Leo, 2026-11-03: "the hover previews ... aren't loading past the first bits"), and
    /// one reply of every prompt cost 113 ms on a 1 GB chat against 0.2 ms on a 1 MB one, a page
    /// of each from the whole log (goal infinite-chats, `chat_size_sweep`: Leo, 2026-11-19, "we
    /// need to be able to have infinite chats, infinitely long chats").
    pub fn prompt_index(
        &self,
        id: &str,
        before: Option<u64>,
        limit: usize,
        max_bytes: Option<usize>,
    ) -> Result<EventPage> {
        self.prompt_index_with_options(id, before, limit, max_bytes, true)
    }

    /// Like [`Self::prompt_index`], with `include_replies: false` skipping the raw-log reply scan
    /// so a long chat's full prompt rail skeleton loads from `kind_index` alone in one fast read.
    pub fn prompt_index_with_options(
        &self,
        id: &str,
        before: Option<u64>,
        limit: usize,
        max_bytes: Option<usize>,
        include_replies: bool,
    ) -> Result<EventPage> {
        let initial_before = before.unwrap_or(u64::MAX);
        let limit = limit.max(1);
        let mut withdrawn = std::collections::HashSet::<String>::new();
        let mut checked_cross_page = initial_before == u64::MAX;
        let mut cursor_before = initial_before;
        let mut page = EventPage::default();

        loop {
            page.events.clear();
            page.has_more = false;
            let mut bytes = 0usize;
            let skip = |dir: &[u8], kind: &[u8]| {
                dir != b"mux" || (kind != b"user_message" && kind != b"steer_withdrawn")
            };
            self.store.scan_back_indexed(id, 0, cursor_before, &skip, &mut |mut rec| {
                if rec.seq >= cursor_before || rec.dir != "mux" {
                    return true;
                }
                if rec.kind == "steer_withdrawn" {
                    if let Some(pid) =
                        rec.msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
                    {
                        withdrawn.insert(pid.to_owned());
                    }
                    return true;
                }
                if rec.kind != "user_message" {
                    return true;
                }
                if steer_prompt_id(&rec.msg).is_some_and(|pid| withdrawn.contains(pid)) {
                    return true;
                }
                if is_hidden_prompt_record(&rec.msg) {
                    return true;
                }
                rec.msg = prompt_index_msg(&rec.msg);
                let rec_bytes = record_bytes(&rec);
                let found = page.events.len();
                if found == limit
                    || (found > 0 && max_bytes.is_some_and(|max| bytes + rec_bytes > max))
                {
                    page.has_more = true;
                    return false;
                }
                bytes += rec_bytes;
                page.events.push(rec);
                true
            })?;
            page.events.reverse();

            // When paging before a boundary (`before < u64::MAX`), a steer near the end of this
            // page may have been withdrawn at a seq >= `before` (which the backward scan did not
            // see). Only scan forward when this page actually holds a surviving steer so steer-free
            // pages do zero extra I/O.
            if !checked_cross_page {
                checked_cross_page = true;
                let has_steer = page.events.iter().any(|rec| steer_prompt_id(&rec.msg).is_some());
                if has_steer {
                    let mut turns_seen = 0usize;
                    self.store.scan_kinds_after(
                        id,
                        initial_before.saturating_sub(1),
                        &["steer_withdrawn", "turn_result"],
                        &mut |rec| {
                            if rec.dir != "mux" {
                                return true;
                            }
                            if rec.kind == "steer_withdrawn" {
                                if let Some(pid) = rec
                                    .msg
                                    .get("promptId")
                                    .and_then(Value::as_str)
                                    .filter(|s| !s.is_empty())
                                {
                                    withdrawn.insert(pid.to_owned());
                                }
                                return true;
                            }
                            if rec.kind == "turn_result" {
                                turns_seen += 1;
                                return turns_seen < 2;
                            }
                            true
                        },
                    )?;
                    let oldest_seq = page.events.first().map(|rec| rec.seq);
                    let before_len = page.events.len();
                    page.events.retain(|rec| {
                        !steer_prompt_id(&rec.msg).is_some_and(|pid| withdrawn.contains(pid))
                    });
                    if page.events.is_empty()
                        && before_len > 0
                        && page.has_more
                        && let Some(next_before) = oldest_seq
                    {
                        cursor_before = next_before;
                        continue;
                    }
                }
            }
            break;
        }

        if include_replies {
            self.attach_prompt_replies(id, initial_before, &mut page.events, &withdrawn)?;
            // A reply makes its prompt's entry longer: the page keeps its newest prompts within
            // `max_bytes` (always one), and the older ones go on the next page, read from the first
            // prompt this one holds.
            if let Some(max) = max_bytes {
                let mut total: usize = page.events.iter().map(record_bytes).sum();
                let mut cut = 0;
                while total > max && page.events.len().saturating_sub(cut) > 1 {
                    let Some(event) = page.events.get(cut) else { break };
                    total = total.saturating_sub(record_bytes(event));
                    cut += 1;
                }
                if cut > 0 {
                    page.events.drain(..cut);
                    page.has_more = true;
                }
            }
        }
        Ok(page)
    }

    /// Sets `msg.reply` on each prompt of `prompts` (oldest first, all before `before`): the start
    /// of the first agent message that follows it, before a tool call, another message or the
    /// next prompt ([`PROMPT_INDEX_REPLY_CHARS`]). One read of the log back from `before` to the
    /// oldest prompt, at most [`PROMPT_INDEX_REPLY_SCAN_BYTES`] of it, parsing only the prompts,
    /// the agent's own message chunks and its tool calls; the newest prompts are reached first.
    fn attach_prompt_replies(
        &self,
        id: &str,
        before: u64,
        prompts: &mut [EventRecord],
        extra_withdrawn: &std::collections::HashSet<String>,
    ) -> Result<()> {
        let Some(oldest) = prompts.first().map(|rec| rec.seq) else { return Ok(()) };
        let wanted = |dir: &[u8], kind: &[u8]| match dir {
            b"mux" => kind == b"user_message" || kind == b"steer_withdrawn",
            b"in" => kind == b"agent_message_chunk" || kind == b"tool_call",
            _ => false,
        };
        let read = std::cell::Cell::new(0usize);
        let spent = || read.get() > PROMPT_INDEX_REPLY_SCAN_BYTES;
        // Every line passes `skip`, so `may_match` sees its bytes: past the budget a line is let
        // through to `visit`, which ends the read.
        let may = |line: &[u8], dir: &[u8], kind: &[u8]| {
            read.set(read.get() + line.len() + 1);
            spent() || wanted(dir, kind)
        };
        let mut replies = std::collections::HashMap::<u64, String>::new();
        let mut withdrawn = extra_withdrawn.clone();
        // The message being read back: its id and the chunks seen so far, newest first, trimmed to
        // those that can still hold its first `PROMPT_INDEX_REPLY_CHARS` characters.
        let mut open: Option<String> = None;
        let mut chunks = std::collections::VecDeque::<String>::new();
        let mut held = 0usize;
        self.store.scan_back_matching(
            id,
            oldest.saturating_sub(1),
            before,
            &|_, _| false,
            &may,
            &mut |rec| {
                if spent() {
                    return false;
                }
                if !wanted(rec.dir.as_bytes(), rec.kind.as_bytes()) {
                    return true;
                }
                if rec.kind == "steer_withdrawn" {
                    if let Some(pid) =
                        rec.msg.get("promptId").and_then(Value::as_str).filter(|s| !s.is_empty())
                    {
                        withdrawn.insert(pid.to_owned());
                    }
                    return true;
                }
                if rec.kind == "user_message" {
                    if is_hidden_prompt_record(&rec.msg)
                        || (rec.msg.get("steer") == Some(&Value::Bool(true))
                            && (!crate::prompt_provenance::persons_prompt_record(&rec.msg)
                                || steer_prompt_id(&rec.msg)
                                    .is_some_and(|pid| withdrawn.contains(pid))))
                    {
                        return true;
                    }
                    if !chunks.is_empty() {
                        let text: String = chunks.iter().rev().map(String::as_str).collect();
                        let cut: String =
                            text.trim_start().chars().take(PROMPT_INDEX_REPLY_CHARS).collect();
                        if !cut.trim().is_empty() {
                            replies.insert(rec.seq, cut);
                        }
                    }
                    chunks.clear();
                    held = 0;
                    open = None;
                    return true;
                }
                let Some(params) = rec.msg.get("params") else { return true };
                if crate::subagents::is_subagents(params) {
                    return true;
                }
                if rec.kind == "tool_call" {
                    // A tool call ends the message before it: the next chunk back starts another.
                    open = None;
                    return true;
                }
                let Some(text) = params.pointer("/update/content/text").and_then(Value::as_str)
                else {
                    return true;
                };
                let message =
                    params.pointer("/update/messageId").and_then(Value::as_str).unwrap_or("");
                if open.as_deref() != Some(message) {
                    // An earlier message: the turn's first reply is the earliest one.
                    chunks.clear();
                    held = 0;
                    open = Some(message.to_owned());
                }
                held += text.chars().count();
                chunks.push_back(text.to_owned());
                while chunks.len() > 1
                    && held - chunks.front().map_or(0, |c| c.chars().count())
                        >= PROMPT_INDEX_REPLY_CHARS
                {
                    held -= chunks.pop_front().map_or(0, |c| c.chars().count());
                }
                true
            },
        )?;
        for rec in prompts.iter_mut() {
            if let (Some(reply), Some(msg)) = (replies.remove(&rec.seq), rec.msg.as_object_mut()) {
                msg.insert("reply".to_owned(), Value::String(reply));
            }
        }
        Ok(())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "prompt_index_tests.rs"]
mod prompt_index_tests;
