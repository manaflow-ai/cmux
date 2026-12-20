//! Part of `Hub`; see `hub/mod.rs`. Watches the agent's `session/update`
//! stream for harness signals that a client cannot interpret on its own:
//! an abandoned partial message that the harness redelivers, and error text
//! a failed turn streamed as an ordinary message.

use super::*;

/// What the agent's stream says about the current assistant message, used
/// to record `message_superseded` and to attach streamed error text to
/// `turn_result`.
#[derive(Debug, Default)]
pub(super) struct StreamState {
    pub(super) capacity_retries: capacity_retry::Retries,
    /// `messageId` of the assistant message streaming now.
    pub(super) open_message: Option<String>,
    /// Set by a harness retry signal while `open_message` was streaming:
    /// (abandoned messageId, the retry notice text).
    pub(super) retry_from: Option<(String, String)>,
    /// A terminal error the harness reported in-band during this turn.
    pub(super) harness_error: Option<Value>,
    /// Text and sequences of the trailing `agent_message_chunk` records of
    /// the current message; compared with the error text when a turn fails.
    pub(super) trailing_text: String,
    pub(super) trailing_seqs: Vec<u64>,
    pub(super) trailing_overflow: bool,
    /// Text and sequence of the most recent `agent_message_chunk` in the current
    /// message segment, so an in-band Antigravity `"\n⚠ <error>\n"` chunk is still
    /// caught when it follows partial streamed text.
    pub(super) last_chunk_text: String,
    pub(super) last_chunk_seq: Option<u64>,
    /// The reply segment streaming now (`stream.rs` `reply_segment`): the id stamped on each of
    /// its `agent_message_chunk` records, until a new message or a prompt (a steer) ends it.
    pub(super) reply_segment: Option<String>,
    /// Reply segments started in this turn, which numbers the next one.
    pub(super) reply_segments: u32,
    /// Reply segments started outside any turn since the daemon started (`reply_segment_for`):
    /// never reset, so text between turns never reuses an earlier id.
    pub(super) loose_segments: u32,
    /// The turn `reply_segments` counts in, and the `messageId` of the segment streaming now.
    pub(super) segment_turn: Option<String>,
    pub(super) segment_message: Option<String>,
    /// Last named reply message (`(messageId, segment)`): preserved across `cuts_reply` so an
    /// interleaved tool call, permission, or subagent update cannot split one assistant message
    /// mid-word into two Markdown segments. Replaced when a different `messageId` or unnamed
    /// reply starts.
    pub(super) last_message_segment: Option<(String, String)>,
    /// This turn's agent thought or called a tool (`stream.rs`), and how much reply
    /// text it streamed (`after_agent_update`): what `unstored_turn_worked` reads.
    pub(super) agent_worked: bool,
    pub(super) reply_chars: usize,
    /// Whether the current `reply_segment` is actively streaming text (set on `agent_message_chunk`,
    /// cleared on a step-boundary `usage_update` or `cuts_reply`).
    pub(super) reply_streaming_active: bool,
    /// When the most recent `agent_message_chunk` arrived in the active reply stream.
    pub(super) last_reply_chunk_at: Option<std::time::Instant>,
    /// Deferred `steer_read` announcements (`(turn_id, prompt_id)`) for an Antigravity mid-turn
    /// steer handoff (`handoff.rs`) that arrived while `reply_segment` was actively streaming.
    /// Flushed once `cuts_reply` or a step-boundary `usage_update` ends the streaming reply instead
    /// of splitting it mid-word.
    pub(super) deferred_handoff_steer_reads: Vec<(String, String)>,
}

/// Largest trailing message text kept for the error comparison.
const TRAILING_LIMIT: usize = 64 * 1024;

/// How long after the most recent `agent_message_chunk` an Antigravity reply segment is still
/// considered actively streaming when no step-boundary `usage_update` or `cuts_reply` has arrived
/// yet. Live AGY intra-segment chunk gaps are p50=138ms, p95=369ms, p99=664ms; pauses while waiting
/// on background subagents last 10s-4m.
const AGY_ACTIVE_STREAM_WINDOW: std::time::Duration = std::time::Duration::from_secs(2);

/// Updates that neither end nor continue the message that is streaming.
const NEUTRAL_UPDATES: &[&str] = &[
    "usage_update",
    "available_commands_update",
    "current_mode_update",
    "config_option_update",
    "session_info_update",
    "agent_thought_chunk",
    // A background shell's end is a note beside the message (cx-ncc.84).
    "background_task_update",
    // A compaction is a note between messages; its summary is not shown.
    "compaction",
    "compaction_summary",
    // A subagent's spawn and end belong to the subagent (`crate::subagents`).
    "subagent_spawned",
    "subagent_state_update",
    // A predicted next prompt comes after the turn's answer (`claude_stdio/prompt_suggestions.rs`).
    "prompt_suggestion",
];

/// Codex (`codex-acp`) reports stream trouble as
/// `session_info_update._meta.codex.error`. `willRetry: true` means the
/// harness drops the partial answer and streams it again under a new
/// messageId; `willRetry: false` is a terminal error for the turn.
fn codex_error(update: &Value) -> Option<(bool, Value)> {
    let err = update.pointer("/_meta/codex/error")?;
    if !err.is_object() {
        return None;
    }
    let will_retry = err.get("willRetry").and_then(Value::as_bool).unwrap_or(false);
    Some((will_retry, err.clone()))
}

/// Whether `meta` belongs to an Antigravity ACP session (`agy acp` / `agy_acp_server`).
pub(super) fn is_antigravity_meta(meta: &crate::store::SessionMeta) -> bool {
    meta.family.as_deref() == Some("antigravity")
        || meta.harness.eq_ignore_ascii_case("antigravity")
        || meta
            .agent_info
            .as_ref()
            .and_then(|v| v.get("name"))
            .and_then(Value::as_str)
            .is_some_and(|name| name.to_ascii_lowercase().contains("antigravity"))
}

/// Strips Antigravity ACP Server's synthetic error framing (`"\n⚠ <error>\n"` or
/// `"\n⚠️ <error>\n"`) and returns the trimmed error message.
pub(super) fn strip_antigravity_warning(raw: &str) -> Option<&str> {
    let rest =
        raw.strip_prefix("\n\u{26a0}\u{fe0f} ").or_else(|| raw.strip_prefix("\n\u{26a0} "))?;
    let body = rest.strip_suffix('\n')?.trim();
    (!body.is_empty()).then_some(body)
}

/// Whether `body` carries a recognized Antigravity/provider error signature when it follows
/// partial assistant text in the same segment (avoiding false positives on a normal reply
/// that happens to end with a warning line).
fn looks_like_antigravity_error(body: &str) -> bool {
    let lower = body.to_ascii_lowercase();
    let grpc_status = [
        "NOT_FOUND",
        "RESOURCE_EXHAUSTED",
        "INTERNAL",
        "UNAVAILABLE",
        "DEADLINE_EXCEEDED",
        "PERMISSION_DENIED",
        "UNAUTHENTICATED",
        "INVALID_ARGUMENT",
        "FAILED_PRECONDITION",
        "ABORTED",
        "UNKNOWN",
    ]
    .iter()
    .any(|status| {
        body.strip_prefix(status)
            .is_some_and(|rest| rest.starts_with(" (code ") || rest.starts_with(':'))
    });
    grpc_status
        || lower.contains("agent executor error")
        || lower.contains("failed to construct executor")
        || lower.contains("network issue connecting to the server")
        || crate::turn_errors::transient_cause(body).is_some()
        || crate::turn_errors::is_limit_error(body)
        || crate::turn_errors::is_refused_request(body)
        || crate::turn_errors::is_context_overflow(body)
        || crate::model_catalog::is_model_error(body)
        || crate::recovery::auth_kind(body).is_some()
}

/// Discovery tools that only load deferred schemas (the pane's `hiddenTools.ts` PLUMBING_TOOLS): the
/// pane keeps one message in one row across such a call, so it does not end a reply segment.
const PLUMBING_TOOLS: &[&str] = &["ToolSearch", "tool_search", "load_tools"];

/// Whether `update` is where the pane cuts a reply's row (direct.ts `endAssistantSegment`), so
/// the next reply text is another segment: a thought, a new tool call the person sees and a
/// compaction note. Not a call the pane folds into the message (plumbing), nor a
/// background task's note or a subagent's update, beside which the message goes on in its row
/// (Leo, 2026-11-03: "this chat's text stream got cut in the middle by a tool call which is
/// weird"). The pane cuts in a few rarer places too (a permission card, an offer); a row after one
/// is named by its first chunk read.
fn cuts_reply(kind: &str, update: &Value) -> bool {
    match kind {
        "agent_thought_chunk" => update.get("content").is_some_and(has_text),
        "compaction" => true,
        "tool_call" => {
            let tool = update
                .pointer("/_meta/claude/tool")
                .or_else(|| update.pointer("/_meta/claudeCode/toolName"))
                .and_then(Value::as_str);
            !tool.is_some_and(|t| PLUMBING_TOOLS.contains(&t))
        }
        _ => false,
    }
}

/// Whether ACP content holds any text, in each form the pane reads (direct.ts `textFromContent`).
fn has_text(content: &Value) -> bool {
    match content {
        Value::String(text) => !text.is_empty(),
        Value::Array(items) => items.iter().any(has_text),
        Value::Object(_) => match content.get("type").and_then(Value::as_str) {
            Some("text") => {
                content.get("text").and_then(Value::as_str).is_some_and(|t| !t.is_empty())
            }
            Some("content") => content.get("content").is_some_and(has_text),
            _ => false,
        },
        _ => false,
    }
}

/// The characters of `text` that are not whitespace: what a reply said (`unstored_turn_worked`).
fn visible_chars(text: &str) -> usize {
    text.chars().filter(|c| !c.is_whitespace()).count()
}

/// This daemon run's mark in every reply segment id (`reply_segment`): segment numbers start
/// again after a restart, and an id minted before it must never name a reply minted after.
fn segment_boot() -> &'static str {
    static BOOT: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    BOOT.get_or_init(|| {
        let ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_millis());
        format!("{ms:x}")
    })
}

/// Stamps `segment` on a reply chunk's record, as `_meta.acpmux.segment` beside the agent's own
/// `_meta` (a client reads it with the record's `msg.params`).
pub(super) fn stamp_reply_segment(value: &mut Value, segment: &str) {
    if let Some(params) = value.get_mut("params") {
        super::merge_mux_meta(params, json!({ "segment": segment }));
    }
}

impl StreamState {
    /// Whether a reply segment is actively streaming text right now: open segment, not ended by a
    /// step-boundary `usage_update` or `cuts_reply`, and a chunk arrived within
    /// [`AGY_ACTIVE_STREAM_WINDOW`].
    pub(super) fn is_reply_streaming_actively(&self) -> bool {
        self.reply_segment.is_some()
            && self.reply_streaming_active
            && self.last_reply_chunk_at.is_some_and(|t| t.elapsed() < AGY_ACTIVE_STREAM_WINDOW)
    }

    /// The reply segment of an `agent_message_chunk` of message `id` in turn `turn` (None: no
    /// turn, the agent's own text between turns), starting a new one when the message or the turn
    /// changed or the last one was cut. Numbered within the turn, a turn's ids are unique by its
    /// id. Text with no turn is numbered on its own count, which no turn resets: numbered from 1
    /// again after every turn, a later reply took an earlier one's id (`-.<boot>.1` named "The
    /// reviewer returned FIX" and, an hour later, "The review is FIX"), so a page of the log that
    /// held only the later one named its row by that id, and the page before it, once read, gave
    /// the id to the earlier reply: the chat drew the old reply over the new rows (cmux#48659).
    pub(super) fn reply_segment_for(
        &mut self,
        turn: Option<&str>,
        id: Option<&str>,
        boot: &str,
    ) -> String {
        let key = turn.unwrap_or("-");
        let id = id.filter(|s| !s.is_empty());
        // One message is one segment, whatever turn it is read in: a prompt that ends a background
        // turn mid-message, or a turn that starts under it, names the same reply, and a new segment
        // drew its rest as a second bubble cut mid-sentence (Leo, 2026-11-22: "ok, well. this
        // happened again. you need to help decide what goes on in this case and perfect it.").
        // The same holds when an interleaved tool call / update lands mid-stream under the exact
        // same `messageId` (Leo, 2026-12-18: "oh gosh the formatting messed up again!").
        // Chunks with no messageId still start again at a cut or a turn change: a turn the agent
        // started on its own has no prompt to end the last one's.
        if let Some(msg_id) = id
            && let Some((last_id, last_segment)) = &self.last_message_segment
            && last_id == msg_id
        {
            let segment = last_segment.clone();
            self.reply_segment = Some(segment.clone());
            self.segment_message = Some(msg_id.to_owned());
            return segment;
        }
        if let Some(open) = &self.reply_segment
            && id == self.segment_message.as_deref()
            && (id.is_some() || self.segment_turn.as_deref() == Some(key))
        {
            return open.clone();
        }
        // Numbered within the turn: a new turn starts again at 1.
        if self.segment_turn.as_deref() != Some(key) {
            self.segment_turn = Some(key.to_owned());
            self.reply_segments = 0;
        }
        let number = if turn.is_some() {
            self.reply_segments += 1;
            self.reply_segments
        } else {
            self.loose_segments += 1;
            self.loose_segments
        };
        let segment = format!("{key}.{boot}.{number}");
        self.reply_segment = Some(segment.clone());
        self.segment_message = id.map(str::to_owned);
        self.last_message_segment = id.map(|msg_id| (msg_id.to_owned(), segment.clone()));
        segment
    }
}

impl Hub {
    /// Called for a live agent `session/update` before it is recorded.
    /// Appends `message_superseded` ahead of the redelivered message.
    ///
    /// Returns the reply segment of an `agent_message_chunk`: one id for every chunk of one
    /// message (the same `messageId`; with none, the run of chunks with none) in one turn, until
    /// what the pane cuts a reply's row at (`cuts_reply`) ends it. A steer does not: the rest of a
    /// reply streaming when it lands stays in its row above it (direct.ts `holdAssistantSegment`;
    /// Leo, 2026-10-31: "why was i able to cut my prompt in between your messages"). The id is the
    /// turn's id, this daemon run's mark and the segment's number in the turn. Stamped on each
    /// chunk's record (`stamp_reply_segment`), it names the reply's row in a client whichever of its
    /// chunks a page of the log starts at, so a reply a page cut is never drawn again under another
    /// id when the page before it comes in, and a reconnect's page draws it under the id it had
    /// (Leo, 2026-11-11: "they just appear and disappear, and then they constantly load and
    /// reload"). Where the pane's cut depends on what its page holds (a first plan or todo call,
    /// a new subagent group, a permission card), the row after it is named by its first chunk read.
    pub(super) fn before_agent_update(
        &self,
        session: &Arc<Session>,
        params: Option<&Value>,
    ) -> Option<String> {
        let update = params.and_then(|p| p.get("update"))?;
        // A subagent's update (`<chat>/<child>`, `_meta.acpmux.subagent`, or Antigravity's
        // `<child_uuid>:<call_id>` tool call) is never the chat's own: its tool call does not cut
        // the chat's reply, and its text is not the chat's.
        let sid = params.and_then(|p| p.get("sessionId")).and_then(Value::as_str);
        if params.is_some_and(crate::subagents::is_subagents)
            || sid.is_some_and(|sid| crate::subagents::is_child_session(&session.id, sid))
            || crate::subagents::antigravity::is_antigravity_child_tool_call(update, sid)
        {
            return None;
        }
        let kind = update.get("sessionUpdate").and_then(Value::as_str).unwrap_or("");
        // The first token or tool result: the person no longer waits on a silent turn
        // (`cpu_pressure.rs`).
        let answered = match kind {
            "agent_message_chunk" | "agent_thought_chunk" => true,
            "tool_call_update" => {
                matches!(update.get("status").and_then(Value::as_str), Some("completed" | "failed"))
            }
            _ => false,
        };
        if answered {
            session.awaiting_reply.store(false, Ordering::SeqCst);
        }
        if kind == "compaction" {
            let fenced = session.compaction_metadata_fenced.load(Ordering::SeqCst);
            match update.get("state").and_then(Value::as_str) {
                Some("running") => session.compacting.store(true, Ordering::SeqCst),
                Some("completed") | Some("failed") if !fenced => {
                    session.compacting.store(false, Ordering::SeqCst)
                }
                _ => {}
            }
        }
        let mut superseded = None;
        let mut retrying = None;
        let mut segment = None;
        let mut deferred_steer_reads = Vec::new();
        // Read before the stream lock: the turn's lock is never taken under it.
        let turn_id =
            (kind == "agent_message_chunk").then(|| session.turn().map(|t| t.turn_id)).flatten();
        {
            let mut st = session.stream.lock().unwrap();
            if matches!(kind, "agent_thought_chunk" | "tool_call") {
                st.agent_worked = true;
            }
            match kind {
                "agent_message_chunk" => {
                    let id = update.get("messageId").and_then(Value::as_str);
                    segment = Some(st.reply_segment_for(turn_id.as_deref(), id, segment_boot()));
                    if update.get("content").is_some_and(has_text) {
                        st.reply_streaming_active = true;
                        st.last_reply_chunk_at = Some(std::time::Instant::now());
                    }
                    if let Some((old, notice)) = st.retry_from.take()
                        && let Some(new) = id
                        && new != old
                    {
                        superseded = Some((old, new.to_owned(), notice));
                    }
                    if id != st.open_message.as_deref() {
                        st.trailing_text.clear();
                        st.trailing_seqs.clear();
                        st.trailing_overflow = false;
                        st.last_chunk_text.clear();
                        st.last_chunk_seq = None;
                    }
                    st.open_message = id.map(str::to_owned);
                }
                "session_info_update" => {
                    // OpenCode retrying its provider: `_meta["opencode/retry"]` (`turn_retry.rs`).
                    if let Some(retry) = update
                        .pointer("/_meta/opencode~1retry")
                        .and_then(|r| super::turn_retry::opencode_retry(r, crate::store::now_ms()))
                    {
                        retrying = Some(retry);
                    }
                    if let Some((will_retry, err)) = codex_error(update) {
                        if will_retry {
                            retrying = Some(super::turn_retry::codex_retry(&err));
                            if let Some(open) = st.open_message.clone() {
                                let notice = err
                                    .get("message")
                                    .and_then(Value::as_str)
                                    .unwrap_or("")
                                    .to_owned();
                                st.retry_from = Some((open, notice));
                            }
                        } else {
                            let text = err
                                .get("additionalDetails")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                                .or_else(|| err.get("message").and_then(Value::as_str))
                                .unwrap_or("")
                                .to_owned();
                            st.harness_error = Some(json!({
                                "text": text,
                                "code": err.get("codexErrorInfo").cloned().unwrap_or(Value::Null),
                                "source": "codex",
                            }));
                        }
                    }
                }
                "usage_update" => {
                    // Step-boundary usage ends the active reply stream (e.g. Gemini pausing to
                    // wait on background subagents) so automatic steering resumes immediately.
                    // Keep `reply_segment` intact unless a deferred mid-stream steer handoff is
                    // waiting to cut it.
                    st.reply_streaming_active = false;
                    st.last_reply_chunk_at = None;
                    if !st.deferred_handoff_steer_reads.is_empty() {
                        st.reply_segment = None;
                        deferred_steer_reads.append(&mut st.deferred_handoff_steer_reads);
                    }
                }
                _ => {
                    if cuts_reply(kind, update) {
                        st.reply_segment = None;
                        st.reply_streaming_active = false;
                        st.last_reply_chunk_at = None;
                        deferred_steer_reads.append(&mut st.deferred_handoff_steer_reads);
                    }
                    if !NEUTRAL_UPDATES.contains(&kind) {
                        // A tool call or user chunk ends the message: a
                        // later retry does not abandon it.
                        st.open_message = None;
                        st.retry_from = None;
                        st.trailing_text.clear();
                        st.trailing_seqs.clear();
                        st.trailing_overflow = false;
                        st.last_chunk_text.clear();
                        st.last_chunk_seq = None;
                    }
                }
            }
        }
        // The model request failed and Codex or OpenCode tries again (`turn_retry.rs`).
        if let Some(retry) = retrying {
            self.end_capacity_retries(session, &retry);
            // An OpenCode provider that never answered ends the turn (`turn_retry.rs`).
            self.end_route_unanswered(session, &retry);
            self.turn_retrying(session, retry);
        }
        if let Some((old, new, notice)) = superseded {
            let turn_id = session.turn().map(|t| t.turn_id);
            self.append(
                session,
                "mux",
                "message_superseded",
                json!({"oldMessageId": old, "newMessageId": new, "reason": "harness_retry", "source": "codex", "notice": notice, "turnId": turn_id}),
            );
        }
        for (read_turn_id, prompt_id) in deferred_steer_reads {
            let msg = json!({"promptId": prompt_id, "turnId": read_turn_id});
            self.append(session, "mux", "steer_read", msg);
        }
        segment
    }

    /// Called after a live agent `session/update` is recorded.
    pub(super) fn after_agent_update(&self, session: &Session, rec: &EventRecord) {
        if rec.kind != "agent_message_chunk" {
            return;
        }
        let Some(text) = rec.msg.pointer("/params/update/content/text").and_then(Value::as_str)
        else {
            return;
        };
        let mut st = session.stream.lock().unwrap_or_else(|e| e.into_inner());
        st.reply_chars = st.reply_chars.saturating_add(visible_chars(text));
        if text.len() <= TRAILING_LIMIT {
            st.last_chunk_text.clear();
            st.last_chunk_text.push_str(text);
            st.last_chunk_seq = Some(rec.seq);
        } else {
            st.last_chunk_text.clear();
            st.last_chunk_seq = None;
        }
        if st.trailing_overflow {
            return;
        }
        if st.trailing_text.len() + text.len() > TRAILING_LIMIT {
            st.trailing_overflow = true;
            st.trailing_text.clear();
            st.trailing_seqs.clear();
            return;
        }
        st.trailing_text.push_str(text);
        st.trailing_seqs.push(rec.seq);
    }

    /// Antigravity ACP Server (`agy_acp_server`) emits fatal turn errors as a trailing
    /// `agent_message_chunk` framed `"\n⚠ <error>\n"` and still resolves `session/prompt`
    /// with `stopReason: "end_turn"`. Promote that trailing error into `harness_error` so
    /// `finish_turn` records a failed turn, marks its chunk(s) hidden, and lets `auto_resume`
    /// or `model_reroute` recover.
    pub(super) fn promote_antigravity_stream_error(&self, session: &Session) {
        if !session.read_meta(is_antigravity_meta) {
            return;
        }
        let mut st = session.stream.lock().unwrap_or_else(|e| e.into_inner());
        if st.harness_error.is_some() {
            return;
        }
        let detected = if !st.trailing_overflow && !st.trailing_seqs.is_empty() {
            strip_antigravity_warning(&st.trailing_text)
                .map(|text| (text.to_owned(), st.trailing_seqs.clone()))
                .or_else(|| {
                    let seq = st.last_chunk_seq?;
                    let text = strip_antigravity_warning(&st.last_chunk_text)?;
                    looks_like_antigravity_error(text).then(|| (text.to_owned(), vec![seq]))
                })
        } else {
            st.last_chunk_seq.and_then(|seq| {
                let text = strip_antigravity_warning(&st.last_chunk_text)?;
                looks_like_antigravity_error(text).then(|| (text.to_owned(), vec![seq]))
            })
        };
        let Some((text, chunk_seqs)) = detected else {
            return;
        };
        st.harness_error = Some(json!({
            "text": text,
            "code": Value::Null,
            "source": "antigravity",
            "chunkSeqs": chunk_seqs,
        }));
    }

    /// Whether a turn that failed with `error` did work (`SessionMeta::claude_unstored_work`):
    /// its agent thought, planned or called a tool, or streamed reply text other than `error`
    /// itself (a harness that streamed its error as a message, `turn_error_fields`).
    pub(super) fn unstored_turn_worked(&self, session: &Session, error: &str) -> bool {
        let st = session.stream.lock().unwrap_or_else(|e| e.into_inner());
        let echoed = !st.trailing_overflow
            && !st.trailing_seqs.is_empty()
            && !error.trim().is_empty()
            && st.trailing_text.trim() == error.trim();
        let echo = if echoed { visible_chars(&st.trailing_text) } else { 0 };
        st.agent_worked || st.reply_chars > echo
    }

    /// Forget per-turn stream state when a turn starts.
    pub(super) fn reset_stream(&self, session: &Session) {
        *session.stream.lock().unwrap_or_else(|e| e.into_inner()) = StreamState::default();
    }

    /// Whether an `answers_earlier_prompt_early` agent (`agy acp`) is actively streaming reply
    /// text right now: implicit mid-turn steers queue for after the turn instead of triggering an
    /// immediate RPC handoff while Gemini is mid-sentence with no `messageId`, while idle pauses
    /// after a step-boundary `usage_update` (e.g. waiting on subagents) still steer immediately.
    pub(super) fn agy_reply_streaming_held(
        session: &Session,
        send_now: bool,
        steer_only: bool,
    ) -> bool {
        !send_now
            && !steer_only
            && session.read_meta(|m| {
                super::steer_end::answers_earlier_prompt_early(m.agent_info.as_ref())
            })
            && session
                .stream
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_reply_streaming_actively()
    }

    /// Error fields for `turn_result`: the text and code of the failure, and
    /// the sequences of trailing `agent_message_chunk` records whose text is
    /// exactly that error (a harness that streamed the error as a message).
    pub(super) fn turn_error_fields(
        &self,
        session: &Session,
        error: Option<(&str, Value)>,
    ) -> serde_json::Map<String, Value> {
        let st = session.stream.lock().unwrap_or_else(|e| e.into_inner());
        let mut out = serde_json::Map::new();
        let (text, code, source, explicit_chunks) = match (error, &st.harness_error) {
            (Some((t, c)), _) => (t.to_owned(), c, "agent", None),
            (None, Some(h)) => (
                h.get("text").and_then(Value::as_str).unwrap_or("").to_owned(),
                h.get("code").cloned().unwrap_or(Value::Null),
                h.get("source").and_then(Value::as_str).unwrap_or("codex"),
                h.get("chunkSeqs")
                    .and_then(Value::as_array)
                    .filter(|seqs| !seqs.is_empty())
                    .cloned(),
            ),
            (None, None) => return out,
        };
        let streamed = !st.trailing_overflow
            && !st.trailing_seqs.is_empty()
            && !text.trim().is_empty()
            && st.trailing_text.trim() == text.trim();
        out.insert("errorText".into(), Value::String(text));
        out.insert("errorCode".into(), code);
        out.insert("errorSource".into(), Value::String(source.into()));
        if let Some(seqs) = explicit_chunks {
            out.insert("errorChunkSeqs".into(), Value::Array(seqs));
        } else if streamed {
            out.insert("errorChunkSeqs".into(), json!(st.trailing_seqs));
        }
        out
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stream_reply_segment_tests.rs"]
mod reply_segment_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stream_antigravity_error_tests.rs"]
mod antigravity_error_tests;
