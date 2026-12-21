//! Folds one turn session's acpmux events into OptChat log entries (section 7:
//! "everything the agent does is logged as it happens"): each finished reply
//! is `talk`, each tool call `tool` (its name and JSON input), each tool
//! result `echo`. Thoughts are never logged (section 2). Pure; the runner
//! feeds it events in seq order and appends what it returns.

use std::collections::HashMap;

use chief_turn::stream::{self as claude_stream, StreamEvent};
use cmux_chief::acp::AcpmuxEvent;
use optchat_core::Kind;
use serde_json::Value;

pub(crate) mod admitted;
mod pi;
pub(crate) use admitted::{AgentTasks, PromptScope};
mod terminal;

/// A Claude Bash task started by the model has the same reporting
/// contract as a task moved by the person. A workflow child's command
/// belongs to its own session. Other harnesses have no Claude result.
pub(crate) fn follows_process(p: &serde_json::Value) -> bool {
    p["origin"] == "user_backgrounded"
        || (matches!(
            p["origin"].as_str(),
            Some("background" | "auto_backgrounded")
        ) && p["harness"] == "claude"
            && p["subagentSessionId"].is_null()
            && p["toolCallId"].as_str().is_some_and(|id| !id.is_empty()))
}

use terminal::TerminalOutput;

/// One log entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub kind: Kind,
    pub text: String,
}

/// How the turn ended, once it did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ended {
    pub error: Option<String>,
}

#[derive(Debug, Default)]
struct Tool {
    name: String,
    /// A background move names a specific tool. Its status no longer
    /// proves that another (foreground) command is running.
    moved: bool,
    first_seq: u64,
    input: Value,
    terminal: TerminalOutput,
    /// An exit-only completion has already consumed this call's stream.
    used_terminal: bool,
    /// When acpmux recorded the call (ms), for the trace's duration.
    started: Option<u64>,
    /// The `tool` entry is in the log.
    logged: bool,
    /// The `echo` entry is in the log.
    done: bool,
    failed: bool,
}

/// Token counts of one Messages API response (or a turn's sum): the type
/// the Cloud Chief's turn runner counts with too (`chief_turn`).
pub use chief_turn::Usage;

/// The token use a prompt's answer reports, and what it covers: Claude
/// Code's `_meta.claude.usage` (the whole turn, "turn total"), else the ACP
/// `usage` field codex-acp fills from the turn's last model request ("last
/// request").
pub fn answer_usage(answer: &Value) -> Option<(Usage, &'static str)> {
    if let Some(u) = answer.pointer("/_meta/claude/usage").and_then(Usage::parse) {
        return Some((u, "turn total"));
    }
    let usage = answer.get("usage")?;
    let n = |k: &str| usage.get(k).and_then(Value::as_u64);
    Some((
        Usage {
            input: n("inputTokens")?,
            cache_read: n("cachedReadTokens").unwrap_or(0),
            cache_write: n("cachedWriteTokens").unwrap_or(0),
            output: n("outputTokens").unwrap_or(0),
        },
        "last request",
    ))
}

/// One finished tool call, for the trace: its name, input, result size,
/// outcome and duration (from acpmux's event times).
#[derive(Clone, Debug, PartialEq)]
pub struct ToolTrace {
    pub id: String,
    pub name: String,
    pub input: Value,
    pub result_bytes: usize,
    pub ok: bool,
    /// The failed call's result text.
    pub error: Option<String>,
    pub ms: Option<u64>,
}

/// One model request of the turn (Claude Code's raw assistant lines of one
/// message id), with the token use it reported.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Request {
    pub id: String,
    pub model: Option<String>,
    pub usage: Usage,
    /// From what started the request (the prompt, or the tool result Claude
    /// Code answers) to the model's `message_start`, in ms of acpmux's event
    /// times. None: the start or the stream was not seen.
    pub headers_ms: Option<u64>,
    /// From the same start to the request's first content delta: its time
    /// to first token.
    pub ttft_ms: Option<u64>,
    /// Claude Code's session id (`session_id` of its stream-json line):
    /// the key the subrouter pins an account to (it reads Claude Code's
    /// `X-Claude-Code-Session-Id`). The subrouter answers no account in its
    /// responses, so this id (with `id`, the upstream message id) is what
    /// joins a request to the subrouter's session assignment and proxy log.
    pub session: Option<String>,
}

/// The model stream of the request in flight (Claude Code's
/// `stream_event` lines, `--include-partial-messages`).
#[derive(Debug, Default)]
struct Stream {
    id: String,
    headers_ms: Option<u64>,
    ttft_ms: Option<u64>,
    /// When the request started (event time, ms).
    start: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum QueuedStop {
    Waiting,
    Running,
}
#[derive(Debug, Default)]
pub struct TurnFold {
    /// A different caller can still be answering while a kept prompt
    /// queues. Keep its buffers separate, but carry them with this read
    /// whenever the recovery RPC yields to the brain.
    pub(crate) between: Option<Box<TurnFold>>,
    /// Latest opening in a paged legacy handoff lookup.
    pub(crate) origin_prompt: (usize, Option<String>),
    /// Matching journal start, even if the prompt has since completed.
    pub(crate) admitted_at: Option<u64>,
    pub(crate) earlier_tools: std::collections::BTreeSet<String>,
    earlier_scope: PromptScope,
    earlier_start: Option<u64>,
    pub(crate) earlier_through: u64,
    /// Most recent foreground start observed by the passive recovery probe.
    pub(crate) probed_prompt: Option<(u64, String)>,
    pub(crate) scope: PromptScope,
    pub(crate) agents: AgentTasks,
    /// Current queue state while recovering an unacknowledged prompt.
    pub(crate) queued_stop: Option<QueuedStop>,
    /// An observed withdrawal ends predecessor discovery even if a
    /// later page starts another prompt before recovery finishes.
    queued_withdrawn: bool,
    last_seq: u64,
    pi: Option<pi::Retry>,
    routes: pi::Routes,
    /// Every model request seen, in order (Claude harnesses only).
    requests: Vec<Request>,
    /// Finished tool calls not yet taken by the trace.
    traces: Vec<ToolTrace>,
    /// Finished tool calls, and how many of them failed.
    tools_done: usize,
    tools_failed: usize,
    /// Usage of the turn's first model request: the only one that can read a
    /// cache entry another turn wrote, so it shows whether the view is cached.
    first_usage: Option<Usage>,
    /// Reply text since the last tool call or acknowledged correction.
    talk: String,
    /// The provider's message identity survives a daemon restart.
    /// A correction can be read before the final token of the old
    /// message. Keep those tokens with their original draft.
    talk_message: Option<String>,
    /// First appearance of each provider item in this open reply, even
    /// an empty Codex phase. A second steer can overtake its first delta.
    items: HashMap<String, usize>,
    /// Antigravity sends no message ID. The hub stamps its segments.
    talk_segment: Option<String>,
    /// Item count at the latest acknowledged correction. A phase
    /// arriving later cannot move this boundary without a new receipt.
    steer_read: Option<usize>,
    /// Replay floor for an open reply. It has no log entry until the
    /// segment closes, even if a page boundary commits its sequence.
    talk_after: Option<u64>,
    tools: HashMap<String, Tool>,
    /// One cursor per active terminal. Distinct first output events have
    /// distinct sequence numbers. Completed calls are never scanned.
    terminal_cursors: std::collections::BTreeSet<u64>,
    /// Open calls, including a command with no terminal or output yet.
    /// Each live call began at a distinct sequence in the journal.
    active_calls: std::collections::BTreeSet<u64>,
    /// Earliest output needed on crash recovery to recognize a repeat
    /// exit at a new sequence. Store one offset, never an ID list.
    pub(crate) completed_after: Option<u64>,
    /// Permission requests of the turn's session that wait for an answer
    /// (acpmux `permission_request` with no `permission_decision` yet).
    asking: std::collections::BTreeMap<String, (u64, Value)>,
    /// Each asked permission's tool call and its reject options: a deny (or
    /// a cancel) ends that call, which the harness may never end itself.
    asked_calls: HashMap<String, (String, Vec<String>)>,
    /// A refused call, until the model speaks or starts other work.
    denied_call: Option<String>,
    /// The last finished reply: what the turn posts.
    last_talk: Option<String>,
    /// Answers Claude Code finished (`result`) before a steered message
    /// made it go on in the same prompt: the post holds them first.
    answered: Vec<String>,
    ended: Option<Ended>,
    /// Turns Claude Code ran on into after this one ended, to read messages
    /// steered into it too late (acpmux `carried_turn.rs`): each is folded
    /// as more of this turn.
    carries: usize,
    /// The ended turn's `turn_result` named the turn Claude Code runs on
    /// into (`carriedTo`), or the prompt's answer said so: its
    /// `turn_started` follows, and the turn is not over until it does.
    expect_carry: bool,
    /// The `turn_result` that follows the last `turn_end` was read: it says
    /// whether another carried turn follows.
    result_after_end: bool,
    /// Inside a turn Claude Code ran on its own (acpmux `background_turn`
    /// started .. ended: a task notification, a scheduled wakeup, a hook)
    /// between two Chief turns of a kept session: its lines are not this
    /// turn's, and its words never join this turn's reply.
    in_background_turn: Option<u64>,
    /// A report can start after the foreground result but before
    /// the prompt waiter gives the session back to the brain.
    pub(crate) background_after: Option<u64>,
    /// Only a process record proves a move. A generic scheduled turn
    /// can also set background_after.
    pub(crate) moved_after: Option<u64>,
    /// The fold reads the turns Claude Code runs on its own (`following`):
    /// only the lines inside a `background_turn` bracket count.
    follow_background: bool,
    /// The last raw Claude Code line came from one of its own subagents
    /// (Task/Agent): it is not timed, and its result and usage are not the turn's.
    in_subagent: bool,
    /// The event time of what started the next model request: the last
    /// line sent to the harness, or the last tool result Claude Code read.
    request_start: Option<u64>,
    /// The request streaming now.
    stream: Option<Stream>,
    /// The reply segment the talk buffer belongs to (drafts, `draft.rs`).
    segment: u64,
    /// Segments finished since the drafts last took them: (segment, text).
    closed: Vec<(u64, String)>,
    /// The turn's run record (`run.rs`): the same events, in full shape.
    run: crate::run::RunSteps,
}

impl TurnFold {
    pub fn new() -> TurnFold {
        TurnFold::default()
    }

    /// A fold of the turns Claude Code runs on its own after event `seq`
    /// (acpmux `background_turn` brackets) in a kept turn session: a
    /// background task the turn moved there ended, and Claude Code answered
    /// it (`brain/background.rs`).
    pub fn following(seq: u64) -> TurnFold {
        TurnFold {
            follow_background: true,
            ..TurnFold::after(seq)
        }
    }

    /// Only a successful post can stand in for the final report.
    /// A refused post explicitly asks the model to return final text.
    pub fn posted_itself(&self) -> bool {
        self.tools.values().any(|t| {
            let name = t.name.rsplit("__").next().unwrap_or(&t.name);
            t.done && !t.failed && matches!(name, "send" | "reply")
        })
    }

    /// A fold that resumes after event `seq` (an orphaned turn's rest: what
    /// it did before is already in the log).
    pub fn after(seq: u64) -> TurnFold {
        TurnFold {
            last_seq: seq,
            ..TurnFold::default()
        }
    }

    pub(crate) fn terminal_after(&self) -> Option<u64> {
        self.terminal_cursors.first().copied()
    }

    pub(crate) fn active_after(&self) -> Option<u64> {
        self.active_calls.first().and_then(|n| n.checked_sub(1))
    }

    pub(crate) fn reply_after(&self) -> Option<u64> {
        self.talk_after
            .into_iter()
            // An interrupt or a crash inside a startup banner must
            // restore the open bracket before reading any more text.
            .chain(self.in_background_turn)
            .chain(self.pi.as_ref().and_then(|s| s.after))
            .chain(
                self.pi
                    .as_ref()
                    .filter(|s| !s.sealed)
                    .and_then(|s| s.tool_after),
            )
            .min()
    }

    /// A disconnect also finishes our local fold. Only the agent's
    /// terminal journal record proves it finished. An ordinary first
    /// answer needs the same crash protection as a retried answer.
    pub(crate) fn sealed_pi_result(&self) -> bool {
        self.ended.is_some() && self.pi.as_ref().is_some_and(|pi| pi.sealed)
    }

    /// A pre-tool line is progress until the adapter seals its answer.
    pub(crate) fn unsealed_pi_tool(&self) -> bool {
        self.pi
            .as_ref()
            .is_some_and(|pi| pi.tool_after.is_some() && !pi.sealed)
    }

    pub(crate) fn pi_failure(&self) -> Option<String> {
        self.pi.as_ref().and_then(pi::Retry::failure)
    }

    /// Restore open buffers and remember terminal results we already
    /// logged, so a repeated exit cannot publish a second result.
    /// The prefix's completed entries
    /// already belong to the previous host. A lost link can have flushed
    /// the reply even when a terminal still needs its earlier output.
    pub(crate) fn restore_pending(
        &mut self,
        prior: Self,
        reply: bool,
        terminal: bool,
        active: bool,
    ) {
        self.between = prior.between;
        self.pi = prior.pi;
        self.routes = prior.routes;
        self.scope = prior.scope;
        self.agents = prior.agents;
        if reply {
            self.talk = prior.talk;
            self.talk_message = prior.talk_message;
            self.items = prior.items;
            self.talk_segment = prior.talk_segment;
            self.steer_read = prior.steer_read;
            self.talk_after = prior.talk_after;
        }
        self.in_background_turn = prior.in_background_turn;
        self.completed_after = prior.completed_after;
        self.tools = prior
            .tools
            .into_iter()
            .filter(|(_, tool)| {
                tool.used_terminal
                    || (!tool.done && (active || (terminal && tool.terminal.after.is_some())))
            })
            .collect();
        if active {
            self.active_calls = prior.active_calls;
        }
        self.terminal_cursors = self
            .tools
            .values()
            .filter_map(|t| t.terminal.after)
            .collect();
    }

    /// An earlier page can contain the foreground end. Remember a
    /// candidate across checkpoints, then verify its order from the
    /// complete journal before starting the background reader.
    pub(crate) fn observe_background_candidate(&mut self, event: &AcpmuxEvent) {
        if event.valid
            && event.dir == "mux"
            && event.kind == "background_turn"
            && event.msg.get("state").and_then(Value::as_str) == Some("started")
        {
            self.background_after
                .get_or_insert(event.seq.saturating_sub(1));
        }
    }

    /// Orphan recovery consumes log entries, never the old host's run,
    /// images, draft segments or telemetry. Release those as we advance
    /// rather than accumulating copies from every preceding page.
    pub(crate) fn apply_history(&mut self, event: &AcpmuxEvent) -> Vec<Entry> {
        let entries = self.apply(event);
        self.run = Default::default();
        self.closed.clear();
        self.answered.clear();
        self.requests.clear();
        for trace in self.traces.drain(..) {
            if let Some(tool) = self.tools.get_mut(&trace.id) {
                tool.input = Value::Null;
            }
        }
        entries
    }

    /// A slow page can outlive the link. Store a bounded preview
    /// without consuming the incremental fold that still awaits an exit.
    pub(crate) fn pending_terminals(&self) -> Vec<String> {
        let mut pending: Vec<_> = self
            .tools
            .values()
            .filter(|tool| !tool.done && tool.terminal.has_output())
            .map(|tool| &tool.terminal)
            .collect();
        pending.sort_by_key(|t| t.after);
        pending
            .into_iter()
            .cloned()
            .map(TerminalOutput::incomplete)
            .collect()
    }

    /// An orphan must sometimes end before the adapter reports an exit.
    /// Preserve receipts already printed without claiming the call succeeded.
    pub(crate) fn take_incomplete_terminals(&mut self) -> Vec<String> {
        self.terminal_cursors.clear();
        let mut pending: Vec<_> = self
            .tools
            .values_mut()
            .filter(|tool| !tool.done && tool.terminal.has_output())
            .map(|tool| std::mem::take(&mut tool.terminal))
            .collect();
        pending.sort_by_key(|t| t.after);
        pending
            .into_iter()
            .map(TerminalOutput::incomplete)
            .collect()
    }

    pub fn first_usage(&self) -> Option<Usage> {
        self.first_usage
    }

    /// The turn's model requests so far (Claude Code's assistant messages).
    pub fn requests(&self) -> &[Request] {
        &self.requests
    }

    pub(crate) fn saw_tool(&self) -> bool {
        !self.tools.is_empty()
    }

    /// Tool calls finished in this fold, and how many failed.
    pub fn tool_counts(&self) -> (usize, usize) {
        (self.tools_done, self.tools_failed)
    }

    /// The tool calls finished since the last call, for the trace.
    pub fn take_tool_traces(&mut self) -> Vec<ToolTrace> {
        std::mem::take(&mut self.traces)
    }

    /// Highest seq folded; the next fetch asks for the events after it.
    pub fn seq(&self) -> u64 {
        self.last_seq
    }

    pub(crate) fn background_after(&self) -> Option<u64> {
        self.background_after
    }

    pub(crate) fn ended_on_denial(&self) -> bool {
        self.denied_call.is_some() && is_cancelled(self.ended().and_then(|e| e.error.as_deref()))
    }

    pub fn ended(&self) -> Option<&Ended> {
        self.ended.as_ref()
    }

    /// A tool call started and has no result yet. Claude Code's interrupt
    /// (what `session/cancel` sends) aborts a running tool, so a stop for a
    /// newer message waits for this to clear.
    pub fn tool_running(&self) -> bool {
        self.ended.is_none() && self.tools.values().any(|t| !t.done)
    }

    /// A moved shell may never receive a foreground exit. On an old
    /// daemon with only the move RPC receipt, attribute it only to a
    /// single Bash call already seen at that receipt. A later command
    /// still needs its own result, even when the summary says Ready.
    pub(crate) fn only_moved_tools(&self, after: u64, rpc_only: bool) -> bool {
        !self.expects_carry()
            && self.asking.is_empty()
            && self.terminal_after().is_none()
            && self.tools.values().all(|tool| {
                tool.done
                    || tool.moved
                    || (rpc_only
                        && self.moved_after.is_none()
                        && self.tools.len() == 1
                        && tool.name == "Bash"
                        && tool.first_seq != 0
                        && tool.first_seq <= after)
            })
    }

    /// Permission IDs belong to the session. A request can outlive
    /// its foreground turn, even while another prompt is starting.
    pub(crate) fn next_history_turn(&mut self, after: u64) {
        *self = Self {
            asking: std::mem::take(&mut self.asking),
            ..Self::after(after)
        };
    }

    /// A pre-admission report still needs the ordinary report reader.
    /// Advance the session cursor without giving another agent's tools,
    /// text or terminal state to the foreground answer.
    pub(crate) fn earlier_caller_changed(&self) -> bool {
        self.earlier_scope.root != self.earlier_start
    }

    /// The admission worker and crash recovery must use the same
    /// boundary. A caller after withdrawal cannot be the predecessor,
    /// even if the prompt waiter still has not received its answer.
    pub(crate) fn after_withdrawal(&mut self, event: &AcpmuxEvent, prompt: &str) -> bool {
        if event.dir == "mux"
            && matches!(
                event.kind.as_str(),
                "queue_removed" | "prompt_refused" | "queue_declined" | "turn_result"
            )
            && event.msg.get("promptId").and_then(Value::as_str) == Some(prompt)
        {
            self.queued_withdrawn = true;
        }
        self.queued_withdrawn
    }

    pub(crate) fn observe_earlier_process(&mut self, event: &AcpmuxEvent) {
        // A prompt can wait through more than one other caller.
        // Only its original predecessor keeps the old recipient.
        self.earlier_scope.observe(event);
        if self.earlier_start.is_none() {
            self.earlier_start = self.earlier_scope.root;
        }
        if self.earlier_caller_changed() {
            return;
        }
        self.earlier_through = event.seq;
        if let Some(id) = Self::predecessor_tool(event) {
            self.earlier_tools.insert(id.to_owned());
        }
    }

    pub(crate) fn predecessor_tool(event: &AcpmuxEvent) -> Option<&str> {
        let tool = match (event.dir.as_str(), event.kind.as_str()) {
            ("mux", "process_update") => event
                .msg
                .get("process")
                .filter(|p| follows_process(p))
                .and_then(|p| p.get("toolCallId")),
            // Claude agents have task records instead of the shell's
            // process_update. They can also move after their first start.
            ("in", "claude.system.task_started" | "claude.system.task_updated")
                if AgentTasks::may_be_agent(event) =>
            {
                event.msg.get("tool_use_id")
            }
            _ => None,
        };
        tool.and_then(Value::as_str).filter(|s| !s.is_empty())
    }

    pub(crate) fn observe_before_start(&mut self, event: &AcpmuxEvent) {
        self.observe_earlier_process(event);
        self.observe_agent(event);
        if event.dir == "mux" && event.kind == "process_update" {
            self.apply(event);
            return;
        }
        self.observe_ask(event);
        self.last_seq = event.seq;
    }

    fn observe_agent(&mut self, event: &AcpmuxEvent) {
        if let Some((_, start)) = self.agents.moved(event) {
            // Replay the binding too. Claude can move the task by id
            // alone and omit the originating tool on its completion.
            let after = start.saturating_sub(1);
            self.background_after = Some(self.background_after.map_or(after, |v| v.min(after)));
            self.moved_after = Some(self.moved_after.map_or(after, |v| v.min(after)));
        }
    }

    /// Record session-level permission state without replaying tool effects.
    /// The caller supplies valid journal records in sequence.
    /// A report can start while a foreground reader still has the
    /// previous prompt's identity. Its own reader decides these cards.
    pub(crate) fn outside_foreground(&self, event: &AcpmuxEvent) -> bool {
        (self.scope.closed || self.in_background_turn.is_some())
            && event.dir == "mux"
            && matches!(
                event.kind.as_str(),
                "permission_request" | "permission_reissued"
            )
    }

    pub(crate) fn observe_ask(&mut self, event: &AcpmuxEvent) {
        // Track open permission IDs before filtering the transcript.
        // A Claude background turn can ask after the foreground ended.
        if event.dir == "mux"
            && let Some(id) = event.msg.get("permissionId").and_then(Value::as_str)
        {
            match event.kind.as_str() {
                "permission_request" | "permission_reissued" => {
                    let request = event.msg.get("request").cloned().unwrap_or(Value::Null);
                    self.asking.insert(id.to_owned(), (event.seq, request));
                }
                "permission_decision" | "permission_auto" => {
                    self.asking.remove(id);
                }
                _ => {}
            }
        }
    }

    /// A different prompt owns this card. Advance without recording an
    /// open request or rewinding a previously published report.
    pub(crate) fn skip_foreign_ask(&mut self, seq: u64) {
        self.last_seq = self.last_seq.max(seq);
    }

    pub(crate) fn latest_ask(&self) -> Option<u64> {
        self.asking.values().map(|(seq, _)| *seq).max()
    }

    pub(crate) fn asks_after(&self) -> Option<u64> {
        self.asking
            .values()
            .map(|(seq, _)| seq.saturating_sub(1))
            .min()
    }

    pub(crate) fn next_background_turn(&mut self, after: u64) {
        let routes = std::mem::take(&mut self.routes);
        self.next_history_turn(after);
        self.restore_routes(routes);
        self.follow_background = true;
    }

    /// Only a complete read can establish which asks remain open.
    /// The event sequence distinguishes a daemon reissuing the same ID.
    pub(crate) fn open_asks(&self) -> Vec<(String, u64, Value)> {
        self.asking
            .iter()
            .map(|(id, (seq, request))| (id.clone(), *seq, request.clone()))
            .collect()
    }

    /// The turn waits on a permission request nobody answered yet: its
    /// running tool is not at work, so the idle watchdog counts this time.
    pub fn awaits_permission(&self) -> bool {
        // A second tool can request permission while a running
        // command is still producing effects. Only blocked calls
        // should be exempt from the running-tool idle guard.
        self.ended.is_none()
            && !self.asking.is_empty()
            && self.terminal_after().is_none()
            && self
                .tools
                .iter()
                .filter(|(_, tool)| !tool.done)
                .all(|(id, _)| {
                    self.asked_calls.values().any(|(call, _)| call == id)
                        || (self.asked_calls.is_empty() && self.tools.len() == 1)
                })
    }

    /// The turn's final assistant text: its last finished reply.
    pub fn final_text(&self) -> Option<String> {
        if self.pi_failure().is_some() {
            return None;
        }
        let parts: Vec<&str> = self
            .answered
            .iter()
            .map(String::as_str)
            .chain(self.last_talk.as_deref())
            .collect();
        (!parts.is_empty()).then(|| parts.join("\n\n"))
    }

    /// Folds one event; events at or below the last seq are replays.
    pub fn apply(&mut self, event: &AcpmuxEvent) -> Vec<Entry> {
        if !event.valid {
            return Vec::new();
        }
        if event.seq > 0 {
            if event.seq <= self.last_seq {
                return Vec::new();
            }
            self.last_seq = event.seq;
        }
        self.observe_ask(event);
        let mut out = Vec::new();
        if !self.follow_background {
            self.observe_agent(event);
        }
        if !self.follow_background
            && event.dir == "mux"
            && event.kind == "process_update"
            && event.msg.get("process").is_some_and(follows_process)
        {
            // The move can cover more than one shell. Start following
            // before the first such process so we know whose reports
            // are still outstanding when the foreground reader leaves.
            self.background_after
                .get_or_insert(event.seq.saturating_sub(1));
            // A startup bracket is not proof of an earlier move.
            self.moved_after.get_or_insert(event.seq.saturating_sub(1));
            if let Some(id) = event
                .msg
                .get("process")
                .and_then(|p| p.get("toolCallId"))
                .and_then(Value::as_str)
                && let Some(tool) = self.tools.get_mut(id)
            {
                tool.moved = true;
            }
        }
        if event.dir == "mux" && event.kind == "background_turn" {
            let started = event.msg.get("state").and_then(Value::as_str) == Some("started");
            if self.follow_background && self.in_background_turn.is_some() && !started {
                // A followed turn ended: its words are the reply, and the
                // fold stops here (a later bracket is the next follow's).
                self.finish_talk(&mut out);
                if let Some(text) = self.last_talk.take() {
                    self.answered.push(text);
                }
                self.ended = Some(Ended { error: None });
                self.in_background_turn = None;
                return out;
            }
            if started && !self.follow_background && self.ended.is_some() {
                self.background_after
                    .get_or_insert(event.seq.saturating_sub(1));
            }
            self.in_background_turn = started.then(|| event.seq.saturating_sub(1));
            return out;
        }
        // A Chief turn skips a turn Claude Code ran on its own; a followed
        // one reads only those.
        if self.in_background_turn.is_some() != self.follow_background {
            return out;
        }
        // After a `turn_end`: its `turn_result` says whether Claude Code runs
        // on into a turn of its own with a message steered in after its last
        // answer (`carriedTo`), and that turn's `turn_started` (`carried`,
        // which acpmux always writes for it) resumes this fold, in event
        // order, so its output is more of this turn.
        if self.ended.is_some() && event.dir == "mux" {
            match event.kind.as_str() {
                "turn_result" => {
                    self.result_after_end = true;
                    if event.msg.get("carriedTo").is_some_and(|c| !c.is_null()) {
                        self.expect_carry = true;
                    }
                }
                "turn_started" if event.msg.get("carried").is_some_and(|c| !c.is_null()) => {
                    self.resume_carried();
                }
                _ => {}
            }
            return out;
        }
        if self.ended.is_some() {
            return out;
        }
        let update = event.msg.get("params").and_then(|p| p.get("update"));
        // Anything sent to the harness (the prompt, a permission answer)
        // starts its next request.
        if event.dir == "out" && event.at.is_some() {
            self.request_start = event.at;
        }
        if event.kind.starts_with("claude.") {
            // Claude Code's raw stream-json line; one with `parent_tool_use_id`
            // is a subagent's, whose results and usage are not the turn's.
            self.in_subagent = claude_stream::is_subagent_of(&event.msg);
            if !self.in_subagent && event.dir != "out" {
                self.time_request(event);
            }
            // Claude Code finished an answer; with a steered message it goes
            // on in this prompt, and the next answer is posted after it.
            if !self.in_subagent && event.kind.starts_with("claude.result") {
                let mut out = Vec::new();
                self.finish_talk(&mut out);
                if let Some(text) = self.last_talk.take() {
                    self.answered.push(text);
                }
                return out;
            }
            if event.kind == "claude.assistant" && !self.in_subagent {
                let message = event.msg.get("message");
                let usage = message.and_then(|m| m.get("usage")).and_then(Usage::parse);
                if self.first_usage.is_none() {
                    self.first_usage = usage;
                }
                if let Some(usage) = usage {
                    let id = message
                        .and_then(|m| m.get("id"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned();
                    let model = message
                        .and_then(|m| m.get("model"))
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    // Claude Code writes one line per content block of a
                    // message, each with the message's usage so far.
                    match self.requests.last_mut() {
                        Some(last) if !id.is_empty() && last.id == id => last.usage = usage,
                        _ => {
                            let stream = self.stream.take_if(|s| s.id == id).unwrap_or_default();
                            self.requests.push(Request {
                                id,
                                model,
                                usage,
                                headers_ms: stream.headers_ms,
                                ttft_ms: stream.ttft_ms,
                                session: event
                                    .msg
                                    .get("session_id")
                                    .and_then(Value::as_str)
                                    .map(str::to_owned),
                            });
                        }
                    }
                }
            }
            return out;
        }
        // Claude uses a slash-delimited child session. Codex can
        // instead use a bare thread ID tagged by the acpmux hub.
        // Ignore either before a child consumes a parent correction.
        let subagent_update = event.msg.get("params").is_some_and(|p| {
            p.pointer("/_meta/acpmux/subagent").is_some()
                || p.get("sessionId")
                    .and_then(Value::as_str)
                    .is_some_and(|id| id.contains('/'))
        });
        if subagent_update
            && matches!(
                event.kind.as_str(),
                "agent_message_chunk" | "agent_thought_chunk" | "tool_call" | "tool_call_update"
            )
        {
            return out;
        }
        match (event.dir.as_str(), event.kind.as_str()) {
            ("mux", "failover") => {
                if let Some(to) = event.msg["to"].as_str() {
                    self.failover(to);
                }
            }
            ("mux", "steer_read")
                if event
                    .msg
                    .get("promptId")
                    .and_then(Value::as_str)
                    .is_some_and(|id| id.starts_with("optchat-steer:")) =>
            {
                self.steer_read = self.talk_after.map(|_| self.items.len());
            }
            (_, "agent_message_chunk") => {
                if let Some(content) = update.and_then(|u| u.get("content"))
                    && content.get("type").and_then(Value::as_str) == Some("text")
                    && let Some(text) = content.get("text").and_then(Value::as_str)
                {
                    if let Some(pi) = &mut self.pi
                        && pi.notice(update, text, event.seq)
                    {
                        return out;
                    }
                    if !text.trim().is_empty() {
                        self.denied_call = None;
                    }
                    let message = update
                        .and_then(|u| u.get("messageId"))
                        .and_then(Value::as_str)
                        .filter(|id| !id.is_empty());
                    if text.is_empty() {
                        if let Some(id) = message
                            && update.is_some_and(|u| u.pointer("/_meta/codex/phase").is_some())
                        {
                            let position = self.items.len();
                            self.items.entry(id.to_owned()).or_insert(position);
                            // Recovery must replay the announcement and
                            // receipt even before we have any text.
                            self.talk_after.get_or_insert(event.seq.saturating_sub(1));
                        }
                    } else {
                        if let Some(id) = message {
                            if self.talk_message.as_deref() != Some(id) {
                                // A provider may finish a quiet inbox message
                                // and start the owner's answer after reading
                                // the correction but before its first token.
                                // Only split the exact marker across distinct
                                // message ids. Never strip text from an item.
                                let quiet_item = self.talk_message.is_some()
                                    && crate::membership::is_no_reply(&self.talk);
                                if quiet_item
                                    || self.steer_read.is_some_and(|count| {
                                        count > 0
                                            && self
                                                .items
                                                .get(id)
                                                .is_none_or(|index| *index >= count)
                                    })
                                {
                                    self.finish_talk(&mut out);
                                }
                                let position = self.items.len();
                                self.items.entry(id.to_owned()).or_insert(position);
                                self.talk_message = Some(id.to_owned());
                            }
                        } else if let Some(segment) = event
                            .msg
                            .get("params")
                            .and_then(|p| p.pointer("/_meta/acpmux/segment"))
                            .and_then(Value::as_str)
                            .filter(|id| !id.is_empty())
                            && self.talk_segment.as_deref() != Some(segment)
                        {
                            // Only compare like identities. A provider
                            // ID wins when both are available.
                            if self.steer_read.is_some()
                                && self.talk_message.is_none()
                                && self.talk_segment.is_some()
                            {
                                self.finish_talk(&mut out);
                            }
                            self.talk_segment = Some(segment.to_owned());
                        }
                        self.talk_after.get_or_insert(event.seq.saturating_sub(1));
                    }
                    self.talk.push_str(text);
                    self.run.close_thought();
                    self.run.talk(self.segment, &self.talk, true);
                }
            }
            (_, "agent_thought_chunk") => {
                if let Some(text) = update
                    .and_then(|u| u.get("content"))
                    .filter(|c| c.get("type").and_then(Value::as_str) == Some("text"))
                    .and_then(|c| c.get("text"))
                    .and_then(Value::as_str)
                {
                    self.run.thought(text);
                }
            }
            (_, "tool_call") => {
                self.denied_call = None;
                self.finish_talk(&mut out);
                if let Some(update) = update {
                    self.tool_call(update, event.at, &mut out);
                }
            }
            (_, "tool_call_update") => {
                if let Some(update) = update {
                    self.tool_update(update, event.at, &mut out);
                }
            }
            ("mux", "permission_request" | "permission_reissued") => {
                self.denied_call = None;
                if let Some(id) = event.msg.get("permissionId").and_then(Value::as_str) {
                    let request = event.msg.get("request");
                    if let Some(call) = request.and_then(|r| r.get("toolCall")).and_then(tool_id) {
                        let rejects = request
                            .and_then(|r| r.get("options"))
                            .and_then(Value::as_array)
                            .into_iter()
                            .flatten()
                            .filter(|o| {
                                o.get("kind")
                                    .and_then(Value::as_str)
                                    .is_some_and(|k| k.starts_with("reject"))
                            })
                            .filter_map(|o| o.get("optionId").and_then(Value::as_str))
                            .map(str::to_owned)
                            .collect();
                        self.asked_calls.insert(id.to_owned(), (call, rejects));
                    }
                }
            }
            ("mux", "permission_decision" | "permission_auto") => {
                if let Some(id) = event.msg.get("permissionId").and_then(Value::as_str) {
                    if let Some((call, rejects)) = self.asked_calls.remove(id) {
                        let outcome = event.msg.get("outcome");
                        let kind = outcome
                            .and_then(|o| o.get("outcome"))
                            .and_then(Value::as_str);
                        let option = outcome
                            .and_then(|o| o.get("optionId"))
                            .and_then(Value::as_str);
                        let denied = kind == Some("cancelled")
                            || option.is_some_and(|o| rejects.iter().any(|r| r == o));
                        if denied && !self.tools.get(&call).is_some_and(|t| t.done) {
                            // The call will not run: its row and the line must not
                            // keep naming it ("Telling a31" after the tell was denied).
                            self.run.call_failed(&call);
                            self.denied_call = Some(call);
                        }
                    }
                }
            }
            ("mux", kind @ ("turn_end" | "turn_error")) => {
                if let Some(pi) = &mut self.pi {
                    pi.sealed = pi.after.take().is_some()
                        || (pi.tool_after.is_some()
                            && (kind == "turn_error"
                                || matches!(
                                    event.msg.get("stopReason").and_then(Value::as_str),
                                    Some("max_tokens" | "max_turn_requests" | "refusal")
                                )))
                        || (kind == "turn_end"
                            && event.msg.get("stopReason").and_then(Value::as_str)
                                == Some("end_turn"));
                }
                self.finish_talk(&mut out);
                // The shared rule (cmux_chief::acp::turn_error_text): the same
                // text the TypeScript brain posts; an empty error is none.
                let error = if kind == "turn_error" {
                    cmux_chief::acp::turn_error_text(&event.msg)
                } else {
                    event
                        .msg
                        .get("stopReason")
                        .and_then(Value::as_str)
                        .and_then(stop_error)
                };
                self.active_calls.clear();
                self.ended = Some(Ended { error });
                self.result_after_end = false;
            }
            _ => {}
        }
        out
    }

    /// The time to first token of the turn's main requests, from Claude
    /// Code's raw lines: a tool result it reads (`user`) starts the next
    /// request, `message_start` is the answer, the first content delta its
    /// first token.
    fn time_request(&mut self, event: &AcpmuxEvent) {
        let Some(at) = event.at else { return };
        match event.kind.as_str() {
            // A tool result Claude Code read; its echo of a user line it
            // read (`isReplay`) is not a start: the line went out earlier.
            "claude.user" if event.msg.get("isReplay") != Some(&Value::Bool(true)) => {
                self.request_start = Some(at)
            }
            "claude.stream_event" => match StreamEvent::parse(event.msg.get("event")) {
                StreamEvent::MessageStart { id } => {
                    let start = self.request_start;
                    self.stream = Some(Stream {
                        id,
                        headers_ms: start.map(|s| at.saturating_sub(s)),
                        ttft_ms: None,
                        start,
                    });
                }
                StreamEvent::BlockDelta { .. } => {
                    if let Some(stream) = self.stream.as_mut()
                        && stream.ttft_ms.is_none()
                    {
                        stream.ttft_ms = stream.start.map(|s| at.saturating_sub(s));
                    }
                }
                _ => {}
            },
            _ => {}
        }
    }

    /// The carried turn started: fold it as more of this one. The answer so
    /// far is kept and posted first. A turn that ended in error goes on too
    /// (the carried turn answers the message); its error is dropped.
    fn resume_carried(&mut self) {
        self.denied_call = None;
        if let Some(text) = self.last_talk.take() {
            self.answered.push(text);
        }
        self.ended = None;
        self.carries += 1;
        self.expect_carry = false;
        self.result_after_end = false;
    }

    /// The prompt's answer says Claude Code runs on into a carried turn
    /// (`_meta.claude.carried`): wait for its `turn_started`, unless it came.
    pub fn expect_carry(&mut self) {
        // The answer can arrive before the first history page.
        if self.carries == 0 {
            self.expect_carry = true;
        }
    }

    /// Whether the turn is over: it ended, no carried turn is to start, and
    /// after a carried turn its own `turn_result` was read (it may carry
    /// again). `answered`: the prompt's answer came (it ends the first turn).
    pub fn settled(&self, answered: bool) -> bool {
        self.ended.is_some()
            && answered
            && !self.expect_carry
            && (self.carries == 0 || self.result_after_end)
    }

    /// A final turn_result proves this turn is over even while
    /// another background request keeps the session Waiting.
    pub(crate) fn final_result(&self) -> bool {
        self.result_after_end && self.settled(true)
    }

    /// Whether a carried turn was announced and has not started (the turn
    /// may still run in the session).
    pub fn expects_carry(&self) -> bool {
        self.expect_carry
    }

    /// A live receipt announced a continuation before the journal
    /// delivered the end that would normally arm the result timer.
    pub(crate) fn carry_before_end(&self) -> bool {
        self.expect_carry && self.ended.is_none()
    }

    /// The announced successor belongs to a different prompt. Its
    /// completion cannot settle this one or reopen its journal.
    pub(crate) fn end_carry_wait(&mut self) {
        self.expect_carry = false;
    }

    /// How many carried turns this fold went on into.
    pub fn carries(&self) -> usize {
        self.carries
    }

    /// A later page can contain a correction, more of the previous
    /// draft, or the rest of the corrected item. Only a real boundary
    /// seals the buffered text. Keep empty announcements replayable too.
    pub(crate) fn open_draft(&self) -> Option<&str> {
        self.talk_after.map(|_| self.talk.trim())
    }

    /// Seal only the local error. The interrupted reply must still be
    /// replayed by its next owner, beginning before the open item.
    pub(crate) fn defer_reply(&mut self, error: Option<String>) {
        self.ended.get_or_insert(Ended { error });
    }

    /// The turn is over without a `turn_end` (the prompt failed or the
    /// connection was lost): what is pending becomes final.
    pub fn finish(&mut self, error: Option<String>) -> Vec<Entry> {
        let mut out = Vec::new();
        if self.ended.is_none() {
            self.finish_talk(&mut out);
            self.ended = Some(Ended { error });
        }
        out
    }

    /// The run steps that changed since the last call (`run.rs`); an open
    /// reply segment waits up to a second, unless `all`.
    pub fn take_run_steps(&mut self, now: std::time::Instant, all: bool) -> Vec<Value> {
        self.run.take(now, all)
    }

    /// The turn is over: the run's open talk and thought steps close (their
    /// last live frames go next, before the run's end and the reply).
    pub fn close_run_steps(&mut self) {
        self.run.close_all();
    }

    /// The run's live frames since the last call (`run.rs` `take_live`).
    pub fn take_run_live(&mut self) -> Vec<Value> {
        self.run.take_live()
    }

    /// The pictures the turn's tool calls returned since the last call.
    pub fn take_run_images(&mut self) -> Vec<crate::run::RunImage> {
        self.run.take_images()
    }

    /// The reply segments finished since the last call, then the open one
    /// (its index and its text so far), for the drafts.
    pub fn take_segments(&mut self) -> (Vec<(u64, String)>, (u64, &str)) {
        (
            std::mem::take(&mut self.closed),
            (self.segment, self.talk.as_str()),
        )
    }

    fn finish_talk(&mut self, out: &mut Vec<Entry>) {
        self.talk_message = None;
        self.items.clear();
        self.talk_segment = None;
        self.steer_read = None;
        self.talk_after = None;
        let raw = std::mem::take(&mut self.talk);
        let text = raw.trim();
        if !text.is_empty() {
            self.run.talk(self.segment, text, false);
            self.closed.push((self.segment, raw.clone()));
            self.segment += 1;
            out.push(Entry {
                kind: Kind::Talk,
                text: text.to_owned(),
            });
            self.last_talk = Some(text.to_owned());
        }
    }

    fn tool_call(&mut self, update: &Value, at: Option<u64>, out: &mut Vec<Entry>) {
        let Some(id) = tool_id(update) else { return };
        self.run.close_thought();
        let tool = self.tools.entry(id.clone()).or_default();
        if tool.first_seq == 0 {
            if let Some(pi) = &mut self.pi {
                pi.tool_after = Some(self.last_seq.saturating_sub(1));
                pi.spoke_after_tool = false;
            }
            tool.first_seq = self.last_seq;
            if self.last_seq != 0 {
                self.active_calls.insert(self.last_seq);
            }
        }
        tool.started = tool.started.or(at);
        if !tool.done {
            tool.terminal
                .observe(&id, update, self.last_seq, &mut self.terminal_cursors);
        }
        tool.name = tool_name(update).unwrap_or_else(|| tool.name.clone());
        if let Some(input) = update.get("rawInput").filter(|v| has_input(v)) {
            tool.input = input.clone();
        }
        self.run.tool_call(&id, &tool.name, update, at);
        // Some adapters announce a call before its input streams in; it is
        // logged once the input is known, or at its result at the latest.
        if has_input(&tool.input) {
            log_tool(tool, out);
        }
    }

    fn tool_update(&mut self, update: &Value, at: Option<u64>, out: &mut Vec<Entry>) {
        let Some(id) = tool_id(update) else { return };
        let unknown = !self.tools.contains_key(&id);
        let tool = self.tools.entry(id.clone()).or_default();
        if tool.first_seq == 0 {
            tool.first_seq = self.last_seq;
            if self.last_seq != 0 {
                self.active_calls.insert(self.last_seq);
            }
        }
        if unknown && tool_name(update).is_none() && !update.get("rawInput").is_some_and(has_input)
        {
            // A call folded before this fold began (an orphan's rest): its
            // `tool` entry is in the log already; only its result is new.
            tool.logged = true;
        }
        if tool.name.is_empty()
            && let Some(name) = tool_name(update)
        {
            tool.name = name;
        }
        if let Some(input) = update.get("rawInput").filter(|v| has_input(v)) {
            tool.input = input.clone();
        }
        if has_input(&tool.input) {
            log_tool(tool, out);
        }
        let status = update.get("status").and_then(Value::as_str).unwrap_or("");
        let completion = matches!(status, "completed" | "failed");
        if tool.used_terminal && completion && terminal::exit_only(update) {
            // A repeated exit at a new event sequence must not overwrite
            // the run's output with raw exit metadata.
            return;
        }
        let ended = !tool.done && completion;
        if !tool.done {
            tool.terminal
                .observe(&id, update, self.last_seq, &mut self.terminal_cursors);
        }
        if ended && let Some(cursor) = tool.terminal.after {
            self.terminal_cursors.remove(&cursor);
        }
        let failed = status == "failed";
        let first_output = tool.terminal.after;
        let preview = ended
            .then(|| std::mem::take(&mut tool.terminal))
            .filter(|stream| stream.has_output() && terminal::exit_only(update))
            .map(|stream| stream.finish(update, failed));
        let (mut text, suffix, truncated) = match preview {
            Some(preview) => {
                tool.used_terminal = true;
                self.completed_after = self.completed_after.into_iter().chain(first_output).min();
                (preview.text, preview.status, preview.truncated)
            }
            None => (result_text(update), String::new(), false),
        };
        self.run.tool_update(&id, &tool.name, update, &text, at);
        if truncated {
            self.run.mark_output_truncated(&id);
        }
        if ended {
            text.push_str(&suffix);
            if !failed || self.denied_call.as_ref() != Some(&id) {
                self.denied_call = None;
            }
            // A stop that worked logs nothing (`unlogged`); a failed one does.
            let quiet = !failed && unlogged(&tool.name);
            if failed {
                log_tool_always(tool, out);
            } else {
                log_tool(tool, out);
            }
            self.active_calls.remove(&tool.first_seq);
            tool.done = true;
            tool.failed = failed;
            self.tools_done += 1;
            self.tools_failed += usize::from(failed);
            self.traces.push(ToolTrace {
                id,
                name: if tool.name.is_empty() {
                    "tool".to_owned()
                } else {
                    tool.name.clone()
                },
                input: tool.input.clone(),
                result_bytes: text.len(),
                ok: !failed,
                error: failed.then(|| text.clone()),
                ms: match (tool.started, at) {
                    (Some(a), Some(b)) => Some(b.saturating_sub(a)),
                    _ => None,
                },
            });
            let text = if failed {
                format!("error: {text}")
            } else {
                text
            };
            if !quiet {
                out.push(Entry {
                    kind: Kind::Echo,
                    text,
                });
            }
        }
    }
}

/// Why a turn that ended with `reason` stopped early; None for a normal end.
/// A turn that stops for a refusal or `max_tokens` before it says anything
/// would otherwise post nothing at all.
pub fn stop_error(reason: &str) -> Option<String> {
    match reason {
        "end_turn" | "" => None,
        other => Some(format!("the turn stopped early ({other})")),
    }
}

/// The turn was cancelled (the Chief stopped it for a newer message).
pub fn is_cancelled(error: Option<&str>) -> bool {
    error == stop_error("cancelled").as_deref()
}

/// Tools whose call and echo the log leaves out when they work: `stop` only
/// ends the turn, so its two entries told the memory nothing (710 of the
/// Chief's 11,530 logged messages by 2026-10-23).
fn unlogged(name: &str) -> bool {
    matches!(name, "mcp__optchat__stop" | "stop")
}

fn log_tool(tool: &mut Tool, out: &mut Vec<Entry>) {
    if unlogged(&tool.name) {
        return;
    }
    log_tool_always(tool, out);
}

fn log_tool_always(tool: &mut Tool, out: &mut Vec<Entry>) {
    if tool.logged {
        return;
    }
    tool.logged = true;
    let name = if tool.name.is_empty() {
        "tool"
    } else {
        tool.name.as_str()
    };
    out.push(Entry {
        kind: Kind::Tool,
        text: format!("{name} {}", tool.input),
    });
}

fn tool_id(update: &Value) -> Option<String> {
    match update.get("toolCallId")? {
        Value::String(id) => Some(id.clone()),
        Value::Null => None,
        other => Some(other.to_string()),
    }
}

/// The harness's own tool name (Claude Code's in `_meta.claude.tool`), else the title.
fn tool_name(update: &Value) -> Option<String> {
    update
        .pointer("/_meta/claude/tool")
        .or_else(|| update.pointer("/_meta/claudeCode/toolName"))
        .or_else(|| update.get("title"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn has_input(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Object(map) => !map.is_empty(),
        _ => true,
    }
}

/// A tool result's text: its text content blocks, else its raw output.
fn result_text(update: &Value) -> String {
    let mut parts: Vec<String> = Vec::new();
    for item in update
        .get("content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let content = item.get("content").unwrap_or(item);
        if let Some(text) = content.get("text").and_then(Value::as_str) {
            parts.push(text.to_owned());
        } else if item.get("type").and_then(Value::as_str) == Some("diff") {
            let path = item.get("path").and_then(Value::as_str).unwrap_or("?");
            parts.push(format!("(diff of {path})"));
        }
    }
    if parts.is_empty() {
        match update.get("rawOutput") {
            Some(Value::String(text)) => return text.clone(),
            Some(Value::Null) | None => return String::new(),
            Some(other) => return other.to_string(),
        }
    }
    parts.join("\n")
}

#[cfg(test)]
mod recovery_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_phase_before_a_steer_survives_every_history_cursor() {
        let token = |seq, id, text| -> AcpmuxEvent {
            serde_json::from_value(json!({
                "seq":seq,"dir":"in","kind":"agent_message_chunk",
                "msg":{"method":"session/update","params":{"sessionId":"s","update":{
                    "sessionUpdate":"agent_message_chunk","messageId":id,
                    "_meta":{"codex":{"phase":"final_answer"}},
                    "content":{"type":"text","text":text}
                }}}
            }))
            .unwrap()
        };
        let events = [
            token(1, "old", ""),
            serde_json::from_value(json!({"seq":2,"dir":"mux","kind":"steer_read",
                "msg":{"promptId":"optchat-steer:turn:x:2"}}))
            .unwrap(),
            token(3, "old", "tail"),
            token(4, "old", ""),
            token(5, "new", ""),
            token(6, "new", "answer"),
            serde_json::from_value(json!({"seq":7,"dir":"mux","kind":"turn_end",
                "msg":{"stopReason":"end_turn"}}))
            .unwrap(),
        ];
        let expected = ["tail", "answer"];
        for cut in 1..events.len() {
            let mut saved = TurnFold::new();
            let mut written: Vec<_> = events[..cut]
                .iter()
                .flat_map(|e| saved.apply_history(e))
                .collect();
            let mut restored = TurnFold::after(saved.seq());
            if let Some(after) = saved.reply_after() {
                let mut pending = TurnFold::after(after);
                for event in &events[..cut] {
                    if event.seq > after {
                        pending.apply_history(event);
                    }
                }
                restored.restore_pending(pending, true, false, false);
            }
            for event in &events[cut..] {
                written.extend(restored.apply_history(event));
            }
            let texts: Vec<_> = written.iter().map(|e| e.text.as_str()).collect();
            assert_eq!(texts, expected, "cut after {cut}");
        }
    }

    #[test]
    fn only_history_discards_published_media_and_tool_inputs() {
        let mut live = TurnFold::new();
        let mut replay = TurnFold::new();
        for i in 0..32 {
            for (offset, kind, fields) in [
                (
                    1,
                    "tool_call",
                    json!({"status":"in_progress","title":"diagram","rawInput":{"text":"a".repeat(4096)}}),
                ),
                (
                    2,
                    "tool_call_update",
                    json!({"status":"completed","content":[{"type":"image","mimeType":"image/png","data":"b".repeat(16384)}]}),
                ),
            ] {
                let mut update = fields;
                update["sessionUpdate"] = json!(kind);
                update["toolCallId"] = json!(i.to_string());
                let event = serde_json::from_value(json!({"seq":2*i+offset,"dir":"in","kind":kind,
                    "msg":{"method":"session/update","params":{"update":update}}}))
                .unwrap();
                let live_entries = live.apply(&event);
                let recovered = replay.apply_history(&event);
                assert_eq!(
                    live_entries
                        .iter()
                        .map(|e| (&e.kind, &e.text))
                        .collect::<Vec<_>>(),
                    recovered
                        .iter()
                        .map(|e| (&e.kind, &e.text))
                        .collect::<Vec<_>>()
                );
            }
        }
        assert_eq!(live.take_run_images().len(), 32);
        assert!(replay.take_run_images().is_empty());
        assert!(replay.take_tool_traces().is_empty());
        assert_eq!(replay.tools.len(), 32);
        assert!(replay.tools.values().all(|t| t.done && t.input.is_null()));
    }
}
