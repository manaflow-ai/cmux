//! An adopted chat shows its past at once (Lawrence P0 2026-10-11, "opening chat doesnt work").
//!
//! Adopting resumes a Claude Code or Codex conversation in a new acpmux session (`adopt.rs`).
//! Claude Code's `--resume` replays nothing to the client, so the pane showed an empty chat. This
//! reads the harness's own transcript (the file `adopt::find` found) into turns: each person
//! prompt, the tool calls the turn made (`adopt_tools.rs`) and the assistant text that answered
//! it. `Hub::replay_adopted` appends them as acpmux history (`turn_started`, `user_message`,
//! `tool_call` and `tool_call_update`, `agent_message_chunk`, `turn_end`) before the session
//! continues, the same records a live turn leaves, so every client draws them.

use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use serde_json::Value;

use crate::adopt_tools::{PastTool, ToolResult};

#[path = "adopt_replay_page.rs"]
mod page;
#[path = "transcript_page.rs"]
mod transcript_page;
pub use page::{
    ClaudePage, PAGE_MAX_BYTES, PAGE_TURNS, claude_page, claude_page_with_turns,
    newest_claude_page, newest_prompt_start,
};
pub(crate) use page::{claude_page_with_turns_open, newest_prompt_start_open};
pub(crate) use transcript_page::transcript_page_from;
pub use transcript_page::{TranscriptPage, transcript_page};

/// One past exchange: the person's prompt, the tool calls it led to, in order, and the
/// assistant's answer text.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PastTurn {
    pub prompt: String,
    pub tools: Vec<PastTool>,
    pub answer: String,
    /// When the prompt was sent and the answer last written (ms since the epoch), when recorded.
    pub prompt_at: Option<u64>,
    pub answer_at: Option<u64>,
    /// The lines Claude Code wrote into the turn itself (a task notification, a peer's message),
    /// in order among its tool calls: work of the turn, never a prompt of the person's.
    pub harness: Vec<PastHarness>,
    /// Ordered assistant text segments interleaved among [`Self::tools`] by [`PastText::after_tools`],
    /// preserving chronological order and whether each block was intermediate commentary
    /// (Claude `stop_reason == "tool_use"`, Codex `phase == "commentary"`, Pi `stopReason == "toolUse"`)
    /// vs the final answer.
    pub texts: Vec<PastText>,
}

/// One assistant text segment positioned in chronological order relative to the turn's tool calls.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PastText {
    pub text: String,
    pub at: Option<u64>,
    /// How many of the turn's tool calls came before this text segment.
    pub after_tools: usize,
    /// True when the harness explicitly marked this text as intermediate work narration
    /// (e.g. Claude `stop_reason == "tool_use"`, Codex `phase == "commentary"`, Pi `stopReason == "toolUse"`).
    pub commentary: bool,
}

/// A user line the harness wrote into a turn (`origin.kind` `task-notification` or `peer`). It
/// replays as a user row marked with its origin (`_meta.lineOrigin`), so the transcript folds it
/// as the turn's work by that mark, never by its text (Leo, 2026-11-24: "we can indeed treat them
/// as tool calls, even though they're bursted at the end/start of turns").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PastHarness {
    pub origin: LineOrigin,
    pub text: String,
    pub at: Option<u64>,
    /// How many of the turn's tool calls came before it.
    pub after_tools: usize,
}

/// At most this many turns (the newest) and this much text per answer: a long chat stays cheap.
pub(crate) const MAX_TURNS: usize = 200;
const MAX_ANSWER: usize = 20_000;
/// At most this many tool calls per turn (the first).
const MAX_TOOLS: usize = 400;
/// A transcript bigger than this is read for its newest part only.
pub(crate) const MAX_BYTES: u64 = 64 << 20;

/// The turns of `file`, a `family` (`claude`, `codex`) transcript; empty when unreadable.
pub fn read(family: &str, file: &Path) -> Vec<PastTurn> {
    let Ok(mut f) = std::fs::File::open(file) else { return Vec::new() };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    // A bigger transcript is read from its newest MAX_BYTES; the first, partial line is skipped.
    let skip_first = len > MAX_BYTES;
    if skip_first && f.seek(SeekFrom::Start(len - MAX_BYTES)).is_err() {
        return Vec::new();
    }
    // No further than the file was when opened: what the harness appends meanwhile waits for the
    // next read, so one read is bounded however fast the chat grows.
    let f = f.take(len.min(MAX_BYTES));
    let mut fold = Fold::new(family, true);
    let mut reader = BufReader::new(f);
    let mut line = Vec::new();
    let mut first = true;
    loop {
        line.clear();
        if !matches!(reader.read_until(b'\n', &mut line), Ok(n) if n > 0) {
            break;
        }
        if !std::mem::take(&mut first) || !skip_first {
            fold.line(&line);
        }
    }
    fold.finish()
}

/// What [`read`] makes of a transcript, one line at a time, so a reader that follows a growing
/// transcript (`chats/text.rs`) folds its new lines by the same rules.
#[derive(Debug)]
pub struct Fold {
    codex: bool,
    /// Tool calls are kept (a replay draws them; the chats page's text does not).
    tools: bool,
    turns: Vec<PastTurn>,
    // Codex's message items before its rollout turns current (items annotated with their kinds):
    // older Codex also wrote each turn as event messages, which are read instead, so no turn
    // shows twice; a rollout with no event messages at all is read from these.
    items: Vec<PastTurn>,
    /// How many turns and items [`Self::settle`] let go of, oldest first.
    turns_settled: usize,
    items_settled: usize,
    // Current Codex writes no event messages: from its first annotated item on (a chat begun on
    // an older Codex and resumed on a current one), items are the turns.
    current: bool,
    // Current Codex records each finished tool call as an `item_completed` event; older Codex
    // wrote `exec_command_end` and patch events, read until the first such item.
    tool_items: bool,
    answer_limit: usize,
    /// What the last line folded was, as a reader that starts later sees it ([`ItemLine`]).
    last: ItemLine,
    /// True when the last line folded was a Codex `event_msg` step (not `response_item`).
    last_from_event_msg: bool,
}

/// A Codex line, as it decides where a read that starts at a later line folds message items.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ItemLine {
    /// Neither below.
    Other,
    /// A message item annotated with its kinds: from it on, items are the turns.
    Annotated,
    /// A prompt item without kinds, folded as a turn only because an earlier line was
    /// annotated: a read that starts past every annotated line before it folds it as an item.
    PlainPrompt,
}

impl Fold {
    /// An empty fold of a `family` (`claude`, `codex`) transcript.
    pub fn new(family: &str, tools: bool) -> Self {
        Self::with_answer_limit(family, tools, MAX_ANSWER)
    }

    /// A fold for a terminal page. Terminal pages are searched independently and keep the
    /// complete answer text up to the page/reply bound rather than the adopted-chat preview cap.
    pub(crate) fn with_answer_limit(family: &str, tools: bool, answer_limit: usize) -> Self {
        Self {
            codex: family == "codex",
            tools,
            turns: Vec::new(),
            items: Vec::new(),
            turns_settled: 0,
            items_settled: 0,
            current: false,
            tool_items: false,
            answer_limit,
            last: ItemLine::Other,
            last_from_event_msg: false,
        }
    }

    /// Folds one line (a record; anything that does not parse is skipped).
    pub fn line(&mut self, line: &[u8]) {
        self.last = ItemLine::Other;
        self.last_from_event_msg = false;
        if let Ok(record) = serde_json::from_slice::<Value>(line) {
            self.record(&record);
        }
    }

    fn record(&mut self, record: &Value) {
        self.last = ItemLine::Other;
        self.last_from_event_msg = false;
        let answer_limit = self.answer_limit;
        let at = record.get("timestamp").and_then(Value::as_str).and_then(parse_ms);
        if !self.codex {
            for step in claude_steps(record, at) {
                // A harness line is the turn's work, as a tool call is: a replay draws it, the
                // chats page's text does not.
                if self.tools || matches!(step, Step::Prompt(_) | Step::Answer(_) | Step::Commentary(_)) {
                    add_limited(&mut self.turns, step, at, answer_limit);
                }
            }
            return;
        }
        let kinds = has_item_kinds(record);
        let was_current = self.current;
        self.current = self.current || kinds;
        if kinds {
            self.last = ItemLine::Annotated;
        }
        if let Some(step) = codex_tool_step(record, at, &mut self.tool_items) {
            if self.tools {
                let into = if self.current || self.turns_seen() > 0 {
                    &mut self.turns
                } else {
                    &mut self.items
                };
                add_limited(into, step, at, answer_limit);
            }
        } else if let Some(step) = codex_step(record) {
            self.last_from_event_msg = true;
            add_limited(&mut self.turns, step, at, answer_limit);
        } else if let Some(step) = codex_item_step(record) {
            if was_current && !kinds && matches!(step, Step::Prompt(_)) {
                self.last = ItemLine::PlainPrompt;
            }
            add_limited(
                if self.current { &mut self.turns } else { &mut self.items },
                step,
                at,
                answer_limit,
            );
        }
    }

    /// A Codex message item annotated with its kinds was folded: items are the turns from it on.
    pub fn current(&self) -> bool {
        self.current
    }

    /// What the last line folded was ([`ItemLine`]).
    pub fn last_line(&self) -> ItemLine {
        self.last
    }

    /// True when the last line folded was a Codex `event_msg` step (not `response_item`).
    pub fn last_from_event_msg(&self) -> bool {
        self.last_from_event_msg
    }

    /// Promotes Codex `items` into `turns` and switches the fold into `current` mode when a
    /// mid-file direct seek lands on an unannotated `response_item` before any annotated line.
    pub fn promote_codex_items_to_turns(&mut self) {
        if self.codex && self.turns.is_empty() && !self.items.is_empty() {
            self.turns = std::mem::take(&mut self.items);
            self.turns_settled = std::mem::take(&mut self.items_settled);
            self.current = true;
        }
    }

    /// How many turns (event messages, or Claude Code's) and Codex items were folded so far.
    pub fn turns_seen(&self) -> usize {
        self.turns_settled + self.turns.len()
    }

    pub fn items_seen(&self) -> usize {
        self.items_settled + self.items.len()
    }

    /// The held turns (`items`: Codex's items) and the number of the first among all folded.
    pub fn held(&self, items: bool) -> (usize, &[PastTurn]) {
        if items { (self.items_settled, &self.items) } else { (self.turns_settled, &self.turns) }
    }

    /// Lets go of every turn and item but the newest `keep` (at least one) of each: a later line
    /// changes only the newest (an answer, a tool call or its result joins it) or starts another.
    pub fn settle(&mut self, keep: usize) {
        let keep = keep.max(1);
        let turns = self.turns.len().saturating_sub(keep);
        self.turns.drain(..turns);
        self.turns_settled += turns;
        let items = self.items.len().saturating_sub(keep);
        self.items.drain(..items);
        self.items_settled += items;
    }

    /// How many turns and items are held (not let go of by [`Self::settle`]).
    pub fn held_len(&self) -> usize {
        self.turns.len().max(self.items.len())
    }

    /// The turns read, newest [`MAX_TURNS`]: the event-message turns, else Codex's items.
    pub fn finish(self) -> Vec<PastTurn> {
        let mut turns = if self.turns.is_empty() { self.items } else { self.turns };
        let skip = turns.len().saturating_sub(MAX_TURNS);
        turns.drain(..skip);
        turns
    }
}

/// What one transcript record adds: a person's prompt, or answer text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Prompt(String),
    Answer(String),
    /// Intermediate assistant text (e.g. Claude `stop_reason == "tool_use"`, Codex `phase == "commentary"`).
    Commentary(String),
    /// A user line Claude Code wrote itself, of an origin that is the turn's work
    /// ([`LineOrigin::is_tool_like`]).
    Harness(LineOrigin, String),
    Tool(PastTool),
    ToolResult(ToolResult),
}

/// The prompts and answer text one record of a transcript being followed adds (`hub/watch.rs`),
/// by the rules [`read`] uses; tool calls and results are left out. `codex_items` says the
/// rollout is a current Codex one, whose message items are its turns; a record annotated with
/// item kinds sets it.
pub fn record_steps(family: &str, record: &Value, codex_items: &mut bool) -> Vec<Step> {
    match family {
        "codex" => {
            *codex_items = *codex_items || has_item_kinds(record);
            codex_step(record)
                .or_else(|| codex_item_step(record).filter(|_| *codex_items))
                .into_iter()
                .collect()
        }
        _ => claude_steps(record, record_time(record))
            .into_iter()
            .filter(|step| {
                matches!(
                    step,
                    Step::Prompt(_) | Step::Answer(_) | Step::Commentary(_) | Step::Harness(..)
                )
            })
            .collect(),
    }
}

/// Whether `record` ends the turn it belongs to: Claude Code's assistant message stopped at the
/// end of its turn, Codex's task or turn completed.
pub fn ends_turn(family: &str, record: &Value) -> bool {
    match family {
        "codex" => {
            record.get("type").and_then(Value::as_str) == Some("event_msg")
                && matches!(
                    record.pointer("/payload/type").and_then(Value::as_str),
                    Some("task_complete" | "turn_complete")
                )
        }
        // Claude Code writes each content block of a message as its own line, all with the
        // message's stop reason (thinking first): the turn ends with its text.
        _ => {
            record.get("type").and_then(Value::as_str) == Some("assistant")
                && record.get("isSidechain").and_then(Value::as_bool) != Some(true)
                && matches!(
                    record.pointer("/message/stop_reason").and_then(Value::as_str),
                    Some("end_turn" | "stop_sequence")
                )
                && record.pointer("/message/content").and_then(Value::as_array).is_some_and(
                    |blocks| {
                        blocks.iter().any(|b| b.get("type").and_then(Value::as_str) == Some("text"))
                    },
                )
        }
    }
}

/// When `record` was written (its `timestamp`), in ms since the epoch.
pub fn record_time(record: &Value) -> Option<u64> {
    record.get("timestamp").and_then(Value::as_str).and_then(parse_ms)
}

/// A prompt starts a turn; an answer adds to the last one, capped at MAX_ANSWER; a tool call
/// joins the last one (once: a call recorded again replaces it), and a result settles its call.
fn add(turns: &mut Vec<PastTurn>, step: Step, at: Option<u64>) {
    add_limited(turns, step, at, MAX_ANSWER);
}

fn add_limited(turns: &mut Vec<PastTurn>, step: Step, at: Option<u64>, answer_limit: usize) {
    match step {
        Step::Prompt(text) => turns.push(PastTurn {
            prompt: text,
            tools: Vec::new(),
            answer: String::new(),
            prompt_at: at,
            answer_at: at,
            harness: Vec::new(),
            texts: Vec::new(),
        }),
        Step::Tool(tool) => {
            let Some(turn) = turns.last_mut() else { return };
            if let Some(known) = turn.tools.iter_mut().find(|t| t.id == tool.id) {
                *known = tool;
            } else if turn.tools.len() < MAX_TOOLS {
                turn.tools.push(tool);
            }
        }
        Step::ToolResult(result) => {
            let Some(turn) = turns.last_mut() else { return };
            if let Some(tool) = turn.tools.iter_mut().rev().find(|t| t.id == result.id) {
                tool.settle(&result, at);
            }
        }
        // A page that begins inside a turn has no turn yet to join: the line is left out with it.
        Step::Harness(origin, text) => {
            let Some(turn) = turns.last_mut() else { return };
            if turn.harness.len() < MAX_TOOLS {
                let after_tools = turn.tools.len();
                turn.harness.push(PastHarness { origin, text, at, after_tools });
            }
        }
        Step::Answer(text) => push_text(turns, text, at, answer_limit, false),
        Step::Commentary(text) => push_text(turns, text, at, answer_limit, true),
    }
}

fn push_text(
    turns: &mut [PastTurn],
    text: String,
    at: Option<u64>,
    answer_limit: usize,
    commentary: bool,
) {
    let Some(turn) = turns.last_mut() else { return };
    turn.answer_at = at.or(turn.answer_at);
    let after_tools = turn.tools.len();
    let mut seg = text.clone();
    if seg.len() > answer_limit {
        let mut cut = answer_limit;
        while !seg.is_char_boundary(cut) {
            cut -= 1;
        }
        seg.truncate(cut);
    }
    // Keep ordered segments (bounded in count and total bytes) so native replay preserves
    // exact chronological interleaving between narration, tool calls, and final answers.
    if turn.texts.len() < MAX_TOOLS {
        if let Some(prev) = turn.texts.last_mut()
            && prev.after_tools == after_tools
            && prev.commentary == commentary
        {
            if !prev.text.is_empty() {
                prev.text.push_str("\n\n");
            }
            prev.text.push_str(&seg);
            if prev.text.len() > answer_limit {
                let mut cut = answer_limit;
                while !prev.text.is_char_boundary(cut) {
                    cut -= 1;
                }
                prev.text.truncate(cut);
            }
            prev.at = at.or(prev.at);
        } else {
            turn.texts.push(PastText { text: seg, at, after_tools, commentary });
        }
    } else if !commentary {
        // Always keep the final answer even on giant turns with hundreds of narration segments.
        if let Some(last) = turn.texts.last_mut() {
            if last.after_tools == after_tools && !last.commentary {
                if !last.text.is_empty() {
                    last.text.push_str("\n\n");
                }
                last.text.push_str(&seg);
                if last.text.len() > answer_limit {
                    let mut cut = answer_limit;
                    while !last.text.is_char_boundary(cut) {
                        cut -= 1;
                    }
                    last.text.truncate(cut);
                }
                last.at = at.or(last.at);
            } else {
                *last = PastText { text: seg, at, after_tools, commentary: false };
            }
        }
    }
    // Keep `turn.answer` strictly for non-commentary answers so chat-list previews and legacy
    // answer-only callers are never polluted by mid-turn narration.
    if !commentary {
        if !turn.answer.is_empty() {
            turn.answer.push_str("\n\n");
        }
        turn.answer.push_str(&text);
        if turn.answer.len() > answer_limit {
            let mut cut = answer_limit;
            while !turn.answer.is_char_boundary(cut) {
                cut -= 1;
            }
            turn.answer.truncate(cut);
        }
    }
}

/// Claude Code: `{"type":"user","message":{"content":...}}` (a typed prompt: a string or text
/// blocks; tool results settle their calls, and meta lines are not prompts) and
/// `{"type":"assistant",...}` text and `tool_use` blocks.
fn claude_steps(record: &Value, at: Option<u64>) -> Vec<Step> {
    let flag = |key: &str| record.get(key).and_then(Value::as_bool) == Some(true);
    if flag("isSidechain") || flag("isCompactSummary") {
        return Vec::new();
    }
    // A line Claude Code wrote itself (a task notification; a peer's message, which it writes as
    // a meta line) is the turn's work, kept with its origin; never a prompt.
    let origin = line_origin(record);
    if origin.is_tool_like() {
        return (record.get("type").and_then(Value::as_str) == Some("user"))
            .then(|| record.pointer("/message/content").and_then(text_of))
            .flatten()
            .map(|text| Step::Harness(origin, text))
            .into_iter()
            .collect();
    }
    if flag("isMeta") || origin != LineOrigin::Person {
        return Vec::new();
    }
    let Some(content) = record.pointer("/message/content") else { return Vec::new() };
    match record.get("type").and_then(Value::as_str) {
        // A tool result is not a prompt, also beside text (as `hub::fork_at::is_prompt`).
        Some("user")
            if content.as_array().is_some_and(|blocks| {
                blocks.iter().any(|b| b.get("type").and_then(Value::as_str) == Some("tool_result"))
            }) =>
        {
            crate::adopt_tools::claude_tool_results(content, record.get("toolUseResult"))
                .into_iter()
                .map(Step::ToolResult)
                .collect()
        }
        Some("assistant") => {
            let stop_reason = record.pointer("/message/stop_reason").and_then(Value::as_str);
            let tool_uses = crate::adopt_tools::claude_tool_uses(content, at);
            let has_tools = !tool_uses.is_empty();
            // A Claude message with `stop_reason: "tool_use"` or containing `tool_use` blocks is
            // intermediate work narration, never the final assistant answer.
            let is_commentary = stop_reason == Some("tool_use") || has_tools;
            let mut steps = Vec::new();
            let mut tool_iter = tool_uses.into_iter().peekable();
            if let Some(blocks) = content.as_array() {
                let mut pending_text = String::new();
                let flush_text = |buf: &mut String, out: &mut Vec<Step>| {
                    let trimmed = buf.trim();
                    if !trimmed.is_empty() {
                        let s = trimmed.to_owned();
                        out.push(if is_commentary { Step::Commentary(s) } else { Step::Answer(s) });
                    }
                    buf.clear();
                };
                for block in blocks {
                    match block.get("type").and_then(Value::as_str) {
                        Some("text") => {
                            if let Some(t) = block.get("text").and_then(Value::as_str) {
                                if !pending_text.is_empty() {
                                    pending_text.push('\n');
                                }
                                pending_text.push_str(t);
                            }
                        }
                        Some("tool_use") => {
                            // `claude_tool_uses` intentionally skips TodoWrite and malformed blocks;
                            // match by tool call id so skipped blocks never pull later tools ahead
                            // of intermediate text.
                            let block_id = block.get("id").and_then(Value::as_str);
                            if let (Some(bid), Some(next)) = (block_id, tool_iter.peek())
                                && next.id == bid
                            {
                                flush_text(&mut pending_text, &mut steps);
                                if let Some(tool) = tool_iter.next() {
                                    steps.push(Step::Tool(tool));
                                }
                            }
                        }
                        _ => {}
                    }
                }
                flush_text(&mut pending_text, &mut steps);
                steps.extend(tool_iter.map(Step::Tool));
            } else {
                steps.extend(tool_iter.map(Step::Tool));
                if let Some(t) = text_of(content) {
                    steps.push(if is_commentary { Step::Commentary(t) } else { Step::Answer(t) });
                }
            }
            steps
        }
        Some("user") => claude_prompt(content).map(Step::Prompt).into_iter().collect(),
        _ => Vec::new(),
    }
}

/// A Claude Code prompt: a user message's text (or `[image]`/`[attachment]` for media-only
/// prompts, matching `prompt_index_scan`), unless it echoes a command/hook or marks an interruption.
fn claude_prompt(content: &Value) -> Option<String> {
    if let Some(text) = text_of(content) {
        let echo = ECHOES.iter().any(|prefix| text.trim_start().starts_with(prefix));
        return (!echo).then_some(text);
    }
    let blocks = content.as_array()?;
    let mut has_doc = false;
    for block in blocks {
        match block.get("type").and_then(Value::as_str) {
            Some("image") => return Some("[image]".to_owned()),
            Some("document") => has_doc = true,
            _ => {}
        }
    }
    has_doc.then(|| "[attachment]".to_owned())
}

/// What a Claude Code user line starts with when it echoes a command or a hook or marks an
/// interruption.
pub(crate) const ECHOES: [&str; 4] =
    ["<command-", "<local-command-", "<bash-", "[Request interrupted"];

/// What Claude Code queues by itself, not typed by the person: a finished background task or
/// subagent, another session's message.
const HARNESS_QUEUED: [&str; 3] =
    ["<task-notification>", "<agent-message", "<cross-session-message"];

/// Whether a prompt's text is a line Claude Code queued by itself ([`HARNESS_QUEUED`]): a finished
/// background task or subagent, another session's message.
pub(crate) fn harness_queued(text: &str) -> bool {
    let start = text.trim_start();
    HARNESS_QUEUED.iter().any(|prefix| start.starts_with(prefix))
}

/// What a person types for a slash command or a shell line: it runs as command echoes, never as
/// a prompt line.
const COMMANDS: [&str; 2] = ["/", "!"];

/// Whether the text of a Claude Code `queue-operation` `enqueue` line is a prompt the person
/// typed. The line carries no `origin` (`from_person`), so its text says: Claude Code queues
/// task notifications and other sessions' messages too, and those are no prompt of the person's.
/// A slash command or a shell line is not one either: no prompt line takes it out of the queue
/// (one that was a prompt after all shows when its line runs).
pub(crate) fn queued_by_person(text: &str) -> bool {
    let start = text.trim_start();
    !ECHOES
        .iter()
        .chain(HARNESS_QUEUED.iter())
        .chain(COMMANDS.iter())
        .any(|prefix| start.starts_with(prefix))
}

/// Whether a Claude Code line came from the person: it has no `origin`, or its `origin.kind` is
/// `human`. Claude Code also writes user lines itself (`task-notification` when a background task
/// or subagent finishes, `peer` for another session's `<cross-session-message>`).
pub(crate) fn from_person(record: &Value) -> bool {
    line_origin(record) == LineOrigin::Person
}

/// Who a Claude Code user line is from, decided by its `origin.kind` and never by its text. The one
/// classification the transcript model shares: a line from the harness (a task notification: a
/// subagent or background command ended; a peer's message) is a tool-call-like event of the turn it
/// came in, folded with the turn's work, not a message the person typed (Leo, 2026-11-24: "we can
/// indeed treat them as tool calls, even though they're bursted at the end/start of turns").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LineOrigin {
    /// No origin, or `human`: the person's own words, a fixed point that never folds.
    Person,
    /// `task-notification`: a subagent or background task ended; work of the turn.
    TaskNotification,
    /// `peer`: another session's `<cross-session-message>`.
    Peer,
    /// An origin this build does not know: never the person's.
    Other,
}

impl LineOrigin {
    /// Its name on a replayed user row (`_meta.lineOrigin`), which the web transcript reads
    /// (incomingMessage.ts `lineOrigin`): Claude Code's own `origin.kind` words.
    pub fn wire(self) -> &'static str {
        match self {
            LineOrigin::Person => "person",
            LineOrigin::TaskNotification => "task-notification",
            LineOrigin::Peer => "peer",
            LineOrigin::Other => "other",
        }
    }

    /// Whether the line is harness-injected work the transcript folds like a tool call.
    pub(crate) fn is_tool_like(self) -> bool {
        matches!(self, LineOrigin::TaskNotification | LineOrigin::Peer)
    }
}

/// Whether a logged `user_message` is a line the harness wrote into a turn (`_meta.lineOrigin`,
/// written by `native_history::turn_records` and `hub/watch.rs`): the turn's work, not a prompt,
/// so readers that count or quote prompts leave it out.
pub fn harness_row(msg: &Value) -> bool {
    msg.pointer("/_meta/lineOrigin").and_then(Value::as_str).is_some_and(|o| o != "person")
}

/// The origin of a Claude Code user line (`origin.kind`).
pub fn line_origin(record: &Value) -> LineOrigin {
    match record.pointer("/origin/kind") {
        None | Some(Value::Null) => LineOrigin::Person,
        Some(kind) => match kind.as_str() {
            Some("human") => LineOrigin::Person,
            Some("task-notification") => LineOrigin::TaskNotification,
            Some("peer") => LineOrigin::Peer,
            _ => LineOrigin::Other,
        },
    }
}

/// Read legacy tool events until the first current item-completed tool update.
fn codex_tool_step(record: &Value, at: Option<u64>, tool_items: &mut bool) -> Option<Step> {
    let (tool, item) = crate::adopt_tools::codex_tool(record, at)?;
    *tool_items |= item;
    (item || !*tool_items).then(|| tool.map_or_else(Step::ToolResult, Step::Tool))
}

/// Codex rollouts: `{"type":"event_msg","payload":{"type":"user_message"|"agent_message","message":...}}`.
fn codex_step(record: &Value) -> Option<Step> {
    if record.get("type").and_then(Value::as_str) != Some("event_msg") {
        return None;
    }
    let payload = record.get("payload")?;
    let kind = payload.get("type").and_then(Value::as_str)?;
    let text = payload
        .get("message")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    match kind {
        "user_message" => {
            if !text.is_empty() {
                Some(Step::Prompt(text))
            } else if payload.get("images").and_then(Value::as_array).is_some_and(|a| !a.is_empty())
            {
                Some(Step::Prompt("[image]".to_owned()))
            } else {
                None
            }
        }
        "agent_message" => (!text.is_empty()).then_some(Step::Answer(text)),
        _ => None,
    }
}

/// Current Codex rollouts carry no event messages, only `response_item` messages: a person's
/// prompt is a `user` message whose items are all `user.text` (AGENTS.md and environment context
/// arrive as `user` messages of other kinds), and the answer is the `assistant` message of phase
/// `final_answer` (`commentary` is progress narration). A rollout without these annotations
/// keeps every `user` text that is not a context block, and every `assistant` text.
fn codex_item_step(record: &Value) -> Option<Step> {
    if record.get("type").and_then(Value::as_str) != Some("response_item") {
        return None;
    }
    let payload = record.get("payload")?;
    if payload.get("type").and_then(Value::as_str) != Some("message") {
        return None;
    }
    let content = payload.get("content")?.as_array()?;
    let text: String = content
        .iter()
        .filter_map(|item| item.get("text").and_then(Value::as_str))
        .filter(|text| !crate::prompt_context::is_context_text(text))
        .collect::<Vec<_>>()
        .join("\n");
    let text = text.trim().to_owned();
    let has_image = content.iter().any(|item| {
        matches!(item.get("type").and_then(Value::as_str), Some("input_image" | "image"))
    });
    let role = payload.get("role").and_then(Value::as_str)?;
    if text.is_empty() && !(role == "user" && has_image) {
        return None;
    }
    match role {
        "user" => {
            let prompt = if text.is_empty() { "[image]".to_owned() } else { text };
            let kinds =
                payload.pointer("/internal_chat_message_metadata_passthrough/content_item_kinds");
            let typed = match kinds.and_then(Value::as_array) {
                Some(kinds) => is_typed(kinds),
                None => !CODEX_CONTEXT.iter().any(|prefix| prompt.starts_with(prefix)),
            };
            typed.then_some(Step::Prompt(prompt))
        }
        "assistant" => match payload.get("phase").and_then(Value::as_str) {
            None | Some("final_answer") => Some(Step::Answer(text)),
            Some(_) => None,
        },
        _ => None,
    }
}

/// Whether a Codex `user` message's item kinds are the person's own: text and/or images
/// (`user.text`, `user.image`), never injected context (`agents_md.instructions`, ...).
fn is_typed(kinds: &[Value]) -> bool {
    kinds.iter().any(|kind| matches!(kind.as_str(), Some("user.text" | "user.image")))
        && kinds.iter().all(|kind| kind.as_str().is_some_and(|kind| kind.starts_with("user.")))
}

/// Whether `record` is a Codex message item annotated with its item kinds (current Codex).
fn has_item_kinds(record: &Value) -> bool {
    record.get("type").and_then(Value::as_str) == Some("response_item")
        && record
            .pointer("/payload/internal_chat_message_metadata_passthrough/content_item_kinds")
            .is_some()
}

/// How Codex's injected `user` context begins, for rollouts without item kinds.
pub(crate) const CODEX_CONTEXT: [&str; 4] = [
    "<environment_context>",
    "<user_instructions>",
    "# AGENTS.md instructions",
    "<user_shell_command>",
];

/// The text of a message's content: a string, or the `text` of its text blocks.
pub(crate) fn text_of(content: &Value) -> Option<String> {
    let text = match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .filter(|text| !crate::prompt_context::is_context_text(text))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return None,
    };
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

/// An RFC 3339 time (`2026-10-02T09:00:00.000Z`) in ms since the epoch.
fn parse_ms(text: &str) -> Option<u64> {
    cmux_chat_index::time::parse_rfc3339_ms(text).and_then(|ms| u64::try_from(ms).ok())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "adopt_replay_line_origin_tests.rs"]
mod line_origin_tests;
