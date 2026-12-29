//! Claude Code over its own stdio protocol, presented to the hub as an ACP
//! agent.
//!
//! `claude -p --input-format stream-json --output-format stream-json` keeps
//! one process alive for many turns. This module owns that process and
//! translates in both directions:
//!
//!   hub -> claude   ACP requests become user messages and control_requests
//!   claude -> hub   stream-json becomes session/update notifications,
//!                   session/request_permission requests, and responses to
//!                   the pending ACP request (session/prompt, initialize, ...)
//!
//! Nothing outside this file knows the Claude wire format.

#![allow(
    unused_qualifications,
    clippy::too_many_arguments,
    clippy::type_complexity,
    clippy::result_large_err,
    clippy::uninlined_format_args,
    clippy::semicolon_if_nothing_returned,
    clippy::redundant_clone
)]
#![recursion_limit = "256"]
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]

use acpmux_rpc::rpc::{Id, Message, RpcError, method};
use cmux_json::JsonSet as JsonExt;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use tokio::sync::Mutex;

pub mod cache_rebuild;
mod inbound_result;
mod model_ids;
#[cfg(test)]
pub(crate) use model_ids::init_model;
pub use model_ids::model_id;
pub mod runtime;
mod spawn;
pub use spawn::{
    AGENT_NAME, ALLOW_BYPASS_FLAG, EXCLUDE_DYNAMIC_FLAG, HOOK_EVENTS_FLAG, MODES, OWN_MODE,
    SpawnPlan, ULTRACODE_OPTION, bypass_allowed, has_tool_gate, logged_line, logged_line_owned,
    models, spawn_mode, spawn_plan, steers_by_info, takes_effort_at_spawn,
};
use spawn::{EFFORTS, ULTRACODE, effort_settings, effort_value, shown_level, startup_settings};
mod tool_fields;
use tool_fields::{context_breakdown, session_rules, tool_kind, tool_title, with_edit};
pub use tool_fields::{is_context_answer, settle_write, tool_call_fields};

/// Test helpers exposed for `acpmux` integration tests (`hook_callback_tests`, `dedupe_prefetch_tests`).
#[cfg(feature = "test-support")]
#[doc(hidden)]
pub mod test_support {
    pub use crate::tool_fields::context_breakdown;
    pub mod dedupe {
        pub use crate::dedupe::{
            DEDUPE_CALLBACK, DEDUPE_MATCHER, Dedupe, ON_FOR_TEST, attached, attached_fingerprint,
            enabled, prefetch_stub, run_call,
        };
    }
    pub mod hook_callback {
        pub use crate::hook_callback::{
            DEADLINE, STOP_CALLBACK, STOP_TIMEOUT_S, TOOL_CALLBACK, TOOL_TIMEOUT_S, deadline,
            within,
        };
        #[cfg(unix)]
        pub use crate::hook_callback::{
            SYNC_BUDGET, SYNC_CALLBACK, SYNC_HARD_BOUND, SYNC_TIMEOUT_S, bounded_sync_answer,
            partial_note, with_context,
        };
    }
    pub mod outbound {
        pub use crate::outbound::initialize_request;
    }
    pub mod policy_gate {
        pub use crate::policy_gate::GATE_CALLBACK;
    }
}

pub mod agent_transcript;
#[cfg(test)]
mod agent_transcript_tests;
#[cfg(test)]
mod background_output_tests;
// A turn ends when Claude Code ends it; a steer it reads after is the next turn's (`carry.rs`).
mod carry;
pub use carry::HOLD_MAX as CARRY_HOLD_MAX;
#[cfg(test)]
mod carry_tests;
mod early_calls;
#[cfg(test)]
mod early_calls_tests;
#[cfg(test)]
mod edit_diff_tests;
mod elicitation;
#[cfg(test)]
mod elicitation_tests;
#[cfg(test)]
mod subagent_title_tests;
// The chat's own tool calls running in the foreground, and for how long (`FOREGROUND_WORK`).
mod dedupe;
mod dedupe_search;
/// Whether dedupe is on now, for the harness-magic stamp (`hub/harness_magic.rs`).
pub use dedupe::enabled as dedupe_enabled;
pub use dedupe::enabled_with as dedupe_enabled_with;
pub use dedupe::{CodexShell as DedupeCodexShell, enabled_now as dedupe_enabled_now};
mod dedupe_shell;
mod dir_rules;
mod hook_bytes;
#[cfg(test)]
mod hook_bytes_tests;
mod hook_runs;
#[cfg(test)]
mod hook_runs_tests;
/// Whether path rules are on now, for the harness-magic stamp (`hub/harness_magic.rs`).
pub use dir_rules::enabled as dir_rules_enabled;
pub use hook_bytes::unlogged as hook_line_unlogged;
#[cfg(test)]
mod dedupe_tests;
// Harness magic `pathRules`: a repo's rule loads when a session touches its paths.
#[cfg(test)]
mod dir_rules_tests;
mod foreground_work;
#[cfg(test)]
mod foreground_work_tests;
mod hook_callback;
mod inbound;
#[cfg(test)]
mod initialize_tests;
mod path_rules;
/// The feature name and its gate, for the harness-magic stamp (`hub/harness_magic.rs`).
pub use path_rules::{FEATURE as PATH_RULES_FEATURE, enabled as path_rules_enabled};
#[cfg(test)]
mod path_rules_tests;
// What the log keeps of Claude's raw assistant and user lines (`logged_bodies.rs`).
mod logged_bodies;
pub use logged_bodies::{PROMPT_BODY_KEPT_UNDER, leave_out_bodies, leave_out_prompt_bodies};
// What the log keeps of Claude's raw system/init lines (`logged_init.rs`).
mod logged_init;
pub use logged_init::{InitSections, LoggedInit};
pub mod cache_faults;
mod live_name;
#[cfg(test)]
mod live_name_tests;
mod loops;
#[cfg(test)]
mod loops_tests;
// When each model call went out and came back, for the turn's Timeline (`model_calls.rs`).
mod model_calls;
#[cfg(test)]
mod model_calls_tests;
pub mod native_messaging;
mod outbound;
mod policy_gate;
#[cfg(test)]
mod policy_gate_tests;
pub mod prompt_cache;
pub mod prompt_suggestions;
#[cfg(test)]
mod prompt_suggestions_tests;
// A tool result's images as ACP image blocks (`result_images.rs`).
mod result_images;
pub use result_images::result_images;
#[cfg(test)]
mod result_images_tests;
// A prompt Claude Code queued behind a turn of its own (`queued_prompt_tests.rs`).
#[cfg(test)]
mod queued_prompt_tests;
pub mod resume_cut;
#[cfg(test)]
mod resume_cut_tests;
#[cfg(test)]
mod steer_now_tests;
// A "success" result after Claude Code's own API error line is the turn's failure.
pub mod api_error;
#[cfg(test)]
mod api_error_tests;
// Claude's background shells, a workflow agent's under its agent (`background_shells.rs`).
mod background_shells;
// Other sessions' messages steered into one step go in as one line (`steer_batch.rs`).
mod steer_batch;
#[cfg(test)]
mod steer_batch_tests;
mod steer_withdraw;
#[cfg(test)]
mod steer_withdraw_tests;
#[cfg(test)]
mod stop_spares_background_tests;
mod subagent_route;
#[cfg(test)]
mod subagent_tests;
mod unchosen;
pub use unchosen::{unchosen_mode, unchosen_mode_given};
#[cfg(test)]
mod tests;
mod usage_limits;
#[cfg(test)]
mod usage_limits_tests;
#[cfg(test)]
mod workflow_shell_tests;
#[cfg(test)]
mod workflow_tests;
mod workflows;
use background_shells::{BackgroundShell, background_task_update, origin, shell_update};
pub use usage_limits::{merge_usage_limits, usage_limit_reached};

/// Longest failure text a failed subagent's end carries, in characters.
const MAX_FAILURE_CHARS: usize = 600;

/// Most ended subagents remembered for a resume (`ended_agents`), and most resumes of agents this
/// harness never started remembered until their first line (`unplaced_resumes`); the oldest goes
/// first. A resume of one forgotten still streams under its own session (`subagent_route.rs`);
/// only its `running` again is not said.
const MAX_ENDED_AGENTS: usize = 64;

/// The internal ACP request that stops one of Claude Code's background
/// tasks (`hub/processes.rs`), `{sessionId, taskId}`: Claude Code's
/// `stop_task` control request. The answer is `{}` once Claude Code took it;
/// the task's end arrives as its own event.
pub const STOP_TASK: &str = "_acpmux/claude/stop_task";

/// The hub's `_meta` key on a steer sent now (`_meta.steerNow`) that is the person's own words
/// (`hub/steer_end.rs`): its line says nothing after them (`steer_batch.rs` `STEP_STOPPED_NOTE`
/// tells an agent no one asked for the stop, which only an agent's or acpmux's message may say).
pub const PERSON_STEER_NOW: &str = "personSteerNow";

/// The internal ACP request that moves Claude Code's running work to the
/// background (Ctrl-B, `hub/processes.rs`), `{sessionId, toolCallId?}`:
/// Claude Code's `background_tasks` control request, for the task the tool
/// call started or, without one, every foreground task. Answers
/// `{backgrounded}`; the shells it moved arrive as their own events, with
/// origin `user_backgrounded`.
pub const BACKGROUND_TASKS: &str = "_acpmux/claude/background_tasks";

/// The internal ACP request that lists the chat's own tool calls running in the foreground and
/// how long each has run (`foreground_work.rs`), so the hub moves the long ones when the
/// person's message waits behind them (`hub/auto_background.rs`). Answers `{work: [{toolCallId,
/// runningMs}]}`.
pub const FOREGROUND_WORK: &str = "_acpmux/claude/foreground_work";

/// `MUX_STEP_NOW`'s `by` when acpmux's watchdog for an unread blocker asks, not a person's Send
/// now (the urgent-steer watcher, removed by #75529). Such a stop never lands on a running tool call, and its turn ends
/// `end_turn` with `_meta.acpmux.stoppedBy` naming acpmux, never `cancelled` (Leo, 2026-12-01,
/// on "You stopped after 4m 39s" over a turn the watchdog stopped: "what stop? i never told you
/// to stop.").
pub const STEP_BY_WATCHDOG: &str = "steer_watchdog";

/// What a turn the watchdog's step stop ended says of it, in `_meta.acpmux.stoppedBy.text`.
pub const STEP_BY_WATCHDOG_TEXT: &str = "acpmux stopped a stalled step so the agent reads a blocker message; the person did not stop it";

/// The internal ACP request that reconnects one of the chat's MCP servers
/// (`hub/tools.rs`), `{sessionId, server}`: Claude Code's `mcp_reconnect`
/// control request. The answer is `{}` once Claude Code connected it again,
/// or Claude Code's error.
pub const MCP_RECONNECT: &str = "_acpmux/claude/mcp_reconnect";

/// The internal ACP request for Claude Code's `mcp_status` (`hub/mcp_swap.rs`), `{sessionId}`:
/// its answer, `{mcpServers: [{name, status, config, scope, transport, ...}]}`, as Claude Code
/// gave it, or Claude Code's error. A host before this build answers it `method_not_found`.
pub const MCP_STATUS: &str = "_acpmux/claude/mcp_status";

/// The internal ACP request for Claude Code's `mcp_set_servers` (`hub/mcp_swap.rs`),
/// `{sessionId, servers: {NAME: config}}`: the servers set this way, which replace every server
/// an earlier `mcp_set_servers` set (a name left out is removed), never one of the `--mcp-config`
/// files. A user-scope server of the same name is shadowed, its process left running. The answer
/// is Claude Code's `{added, removed, errors}`. Refused during a turn ([`MCP_SWAP_BUSY`]): a tool
/// call running on the server it replaces would lose its answer.
pub const MCP_SET_SERVERS: &str = "_acpmux/claude/mcp_set_servers";

/// `data.reason` of an [`MCP_SET_SERVERS`] refused because a turn runs: the next pass tries again.
pub const MCP_SWAP_BUSY: &str = "mcp.swap.busy";

/// The internal ACP request for Claude Code's native, transcript-free `/btw`
/// control request. The translator turns this into a `side_question`
/// `control_request` on Claude's running stream-json process.
pub const SIDE_QUESTION: &str = "_acpmux/claude/side_question";

/// The internal ACP request for a session recap (`hub/away_recap.rs`): Claude Code's own recap
/// prompt asked as a `side_question` on the idle process, so it reads the conversation from its
/// warm prompt cache, adds nothing to the transcript and may use no tool. Claude Code 2.1.310
/// makes its own recap (`away_summary`) only in its terminal UI, from the terminal's focus;
/// under `-p` it never does.
pub const RECAP: &str = "_acpmux/claude/recap";

/// The internal ACP request that warms a pooled Claude Code before a chat takes it
/// (`hub/pool/start.rs`): one tiny `side_question` on the idle process, so its first API
/// connection and first-call setup happen while it waits, not on the person's first prompt. A
/// side question adds nothing to the transcript, so the chat that takes it starts empty. On a
/// lane VM (Claude Code 2.1.332, haiku, n=10) the taken chat's first reply was 2081 ms at p50
/// against 2495 ms unwarmed (hq#35604).
pub const WARM: &str = "_acpmux/claude/warm";

/// What [`WARM`] asks: the shortest question with a one-word answer.
pub const WARM_QUESTION: &str = "Reply with the single word ok.";

/// The internal ACP request that gives the running Claude Code the session's new name
/// (`hub/live_name.rs`), `{sessionId, name}`: its `/rename` line between turns (`live_name.rs`).
/// The answer is `{renamed: true}`, or `RENAME_BUSY` while a turn runs.
pub const RENAME: &str = "_acpmux/claude/rename";

/// This backend -> hub: whether the PreToolUse gate lets one tool call run (`policy_gate.rs`,
/// `hub/policy_gate.rs`). Params as `session/request_permission`'s; the answer is
/// `{"decision": "none"|"allow"|"ask"|"deny", "reason"?}`. A backend that has the gate says so in
/// its `agentInfo` (`_meta.acpmux.toolGate`, [`has_tool_gate`]).
pub const TOOL_GATE: &str = "_acpmux/claude/tool_gate";
pub use live_name::{RENAME_BUSY, RENAME_IN_FLIGHT, RENAME_UNSUPPORTED};

/// The chat's own session recap switch (`hub/away_recap.rs`): `default` follows the app's
/// `agents.chats.sessionRecap`, `on` and `off` override it for this chat. acpmux keeps it; Claude
/// Code is never asked.
pub const RECAP_OPTION: &str = "session-recap";
/// What a recap costs, as its choices say (measured on Opus 5.5 with a 57k-token chat).
const RECAP_COST: &str = "One extra model call per recap, about $0.016 with a warm cache";

/// Claude Code's own recap prompt (2.1.310, its `/recap` and `away_summary`), word for word.
pub const RECAP_PROMPT: &str = "The user stepped away and is coming back. Recap in under 40 words, 1-2 plain sentences, no markdown. Lead with the overall goal and current task, then the one next action. Skip root-cause narrative, fix internals, secondary to-dos, and em-dash tangents.";

/// The refusal of a steered prompt when no turn is running (the turn ended
/// between the hub's check and the adapter).
pub const STEER_NO_TURN: &str = "steer: no turn is running";

/// The answer of a steered prompt taken back before Claude Code read it
/// (`MUX_STEER_WITHDRAW`, `steer_withdraw.rs`).
pub const STEER_WITHDRAWN: &str = "steer: withdrawn before the agent read it";

/// What the hub's request becomes: lines for claude's stdin, an immediate ACP
/// reply when claude need not be asked, or both: lines written, then answered
/// at once without waiting on Claude Code's answer (`initialize`).
pub enum Outbound {
    Lines(Vec<Value>),
    Reply(Message),
    LinesThenReply(Vec<Value>, Message),
}

/// Per-process translation state.
pub struct Translator {
    /// ACP request id -> what we are waiting on from claude.
    pending: Mutex<HashMap<String, Pending>>,
    /// claude control request_id -> ACP request id we issued to the hub.
    control_out: Mutex<HashMap<String, Id>>,
    /// claude control request_id -> the session rules made from what Claude
    /// suggested with its permission ask (`session_rules`), held until the
    /// answer: an "Allow for this session" hands them back.
    suggestions: Mutex<HashMap<String, Value>>,
    /// claude control request_id -> the tool input of its `can_use_tool`
    /// ask, held until the answer: Claude Code takes an allow only with
    /// `updatedInput` (its permission reply schema), so an allow the hub
    /// did not rewrite hands the input back as it came.
    inputs: Mutex<HashMap<String, Value>>,
    /// claude control request_id -> the MCP elicitation form it asked
    /// (`elicitation.rs`), held until the answer.
    elicitations: Mutex<HashMap<String, elicitation::Form>>,
    /// The PreToolUse gate that holds the chat's permission policy (`policy_gate.rs`).
    gate: policy_gate::PolicyGate,
    /// Harness magic `dedupe` (dedupe.rs).
    dedupe: Arc<dedupe::Dedupe>,
    /// Harness magic `continue` (`hub/stop_condition.rs`): this turn's stops.
    stop_continue: Mutex<Box<dyn crate::runtime::StopContinuation>>,
    /// Harness magic `pathRules` (path_rules.rs).
    path_rules: Arc<path_rules::PathRules>,
    /// Harness magic `dirRules` (dir_rules.rs).
    dir_rules: Arc<dir_rules::DirRules>,
    /// RFD 0179 build 10: the bytes hooks added to this turn's context (hook_bytes.rs).
    hook_bytes: hook_bytes::HookBytes,
    /// The partial folders (RFD 0206) this session was told of, once each (`hook_callback.rs`).
    #[cfg(unix)]
    partial_said: Arc<std::sync::Mutex<std::collections::HashSet<std::path::PathBuf>>>,
    next_control: AtomicI64,
    pub session_id: Mutex<Option<String>>,
    pub acp_session_id: String,
    pub stop_condition: AtomicBool,
    /// Present only when this launch included cmux's local session plugin.
    pub plugin_hook_home: std::sync::OnceLock<std::path::PathBuf>,
    /// The person's hook providers this chat registered at `initialize` (`hook_providers.rs`).
    pub(crate) hook_providers: std::sync::OnceLock<Arc<dyn crate::runtime::HookProviderSet>>,
    /// The env the harness was started with, over the daemon's: what Claude Code would expand a
    /// provider's `${VAR}` header from.
    pub hook_env: std::sync::OnceLock<Vec<(String, String)>>,
    mode: Mutex<String>,
    model: Mutex<String>,
    effort: Mutex<String>,
    /// Claude Code's fast mode (`fastMode`), on or off.
    pub fast: Mutex<bool>,
    /// The chat's `prompt-suggestions` option (`prompt_suggestions.rs`), on unless set off.
    pub prompt_suggestions: AtomicBool,
    /// Whether this process asked Claude Code for prompt suggestions at `initialize`.
    suggestions_offered: AtomicBool,
    /// Whether Claude Code's suggestions are paused now, as acpmux last told it
    /// (`set_prompt_suggestions_paused`): the chat's pick, or a turn no person started.
    suggestions_paused: AtomicBool,
    /// This chat's `RECAP_OPTION`: `default`, `on` or `off`.
    recap: Mutex<&'static str>,
    in_turn: AtomicBool,
    /// Claude Code wrote something for the prompt (an assistant line, a
    /// conversation reset): its result ends the turn, never startup noise.
    turn_output: AtomicBool,
    /// The text of the turn's last assistant line when that line is Claude Code's own API
    /// error (`is_api_error_message`, or a `<synthetic>` line saying "API Error: ..."), else
    /// None. A result that follows it is the turn's failure even when Claude Code calls it a
    /// success (`api_error.rs`): "API Error: Repeated 529 Overloaded errors" left chats idle
    /// with no retry (Leo, 2026-11-24: "do they get stranded!?").
    api_error: Mutex<Option<String>>,
    /// The `uuid` of the turn's prompt line until Claude Code echoes it
    /// (`isReplay` carries the line's `uuid`).
    prompt_echo: Mutex<Option<String>>,
    /// Claude Code queued the turn's prompt line behind a turn of its own (`command_lifecycle`
    /// `queued` for the line's uuid) and has not started it yet: a model turn's result meanwhile
    /// is that other turn's, never the prompt's (`queued_prompt_tests.rs`).
    prompt_queued: AtomicBool,
    /// The `/rename` lines written and not yet answered, oldest first (`live_name.rs`).
    renaming: Mutex<std::collections::VecDeque<live_name::Rename>>,
    /// Fast path: avoids locking `renaming` on every inbound line when no `/rename` is in flight.
    has_renaming: AtomicBool,
    /// Fast path: avoids locking `pending` + `background_shells` on every inbound line when no Ctrl-B ask is active.
    has_background_asks: AtomicBool,
    /// Prompts still unanswered when the next one went out: acpmux ended
    /// their turn itself (a Stop Claude Code answered late, `hub/cancel.rs`).
    /// Claude Code's result for them comes before it reads the next prompt,
    /// or after its echo but before any of its output.
    abandoned: Mutex<Vec<String>>,
    /// Steered prompts (user lines written during a turn) Claude Code has
    /// not echoed yet, oldest first, as (line uuid, ACP request id): each is
    /// answered at its echo.
    steers: Mutex<std::collections::VecDeque<(String, String)>>,
    /// Each steer's line uuid by the hub's promptId (`_meta.promptId`), so a
    /// withdraw names the line to drop (`steer_withdraw.rs`).
    steer_lines: Mutex<HashMap<String, String>>,
    /// The waiting lines of other sessions' messages, and those being written again with more
    /// (`steer_batch.rs`). Taken before `steers`.
    batches: Mutex<steer_batch::Batches>,
    /// Turns Claude Code runs on steers it read after its turn ended (`carry.rs`). Taken before
    /// `pending`, and after `batches`, `steers` and `steer_lines`.
    carry: Mutex<carry::Carry>,
    /// Carried turns whose prompt has not come yet, and the newest carry's number (`carry.rs`
    /// `holding`).
    carry_owed: tokio::sync::watch::Sender<(usize, u64)>,
    /// Text streamed so far in the current turn, to build the prompt result.
    pub cancelled: AtomicBool,
    /// A Send now stopped the current step (`step_interrupt`): its result ends the turn and
    /// carries the steer Claude Code has not read (`carry.rs`). Cleared at each result.
    step_stopped: AtomicBool,
    /// Who stopped the step `step_stopped` names, when no person did: acpmux's watchdog for an
    /// unread blocker (`STEP_BY_WATCHDOG`, the urgent-steer watcher, removed by #75529). Its turn ends `end_turn`
    /// with `_meta.acpmux.stoppedBy`, never `cancelled`, which every client draws as the
    /// person's Stop ("You stopped after 4m 39s"). Cleared with `step_stopped`.
    step_by: std::sync::Mutex<Option<&'static str>>,
    pub slash_commands: Mutex<Vec<Value>>,
    /// The skills Claude Code names in its system/init (`skills`, names
    /// without "/"): their slash commands are tagged as skills. None until
    /// the first system/init, which comes only with the first turn.
    skills: Mutex<Option<Vec<String>>>,
    /// The `availableCommands` list last sent, so a turn's system/init that
    /// changes nothing sends no new one.
    sent_commands: Mutex<Option<Vec<Value>>>,
    /// Lines for claude's stdin produced while reading its stdout (answers
    /// to control requests acpmux declines). The reader drains them after each line, and
    /// again whenever [`Translator::replies_ready`] fires: an answer worked out off the
    /// reader (`hook_callback.rs`) lands here later.
    stdin_replies: Arc<Mutex<Vec<Value>>>,
    /// Notified when a line lands in `stdin_replies` off the stdout reader.
    replies_ready: Arc<tokio::sync::Notify>,
    /// Owns the tasks that work out answers off the stdout reader, and the ones that write
    /// them (`hook_callback.rs`, [`Translator::scope`]): they end with the translator.
    scope: cmux_scope::Scope,
    /// Running Agent (Task) tool calls: tool_use id -> the subagent session
    /// id their lines stream under.
    subagents: Mutex<HashMap<String, String>>,
    /// Agent tool calls whose subagent runs in the background: their tool
    /// result is only the launch, and their `task_notification` ends them.
    background_subagents: Mutex<HashSet<String>>,
    /// Claude's task ids of running subagents -> their Agent tool call
    /// (`task_updated` names only the task).
    subagent_tasks: Mutex<HashMap<String, String>>,
    /// Plain agents that ended (completed, failed or stopped), oldest first: the agent id
    /// SendMessage resumes each by, its Agent call and its session, so a resume reports that
    /// subagent running again. Not only failed ones: a coordinator continues a helper that
    /// finished ("Good work. Next, ...") as often as one that failed, and a continued helper
    /// nobody counted read as no work below the chat, so the idle pass hibernated the harness
    /// 15 s after its turn ended and killed the helper (a coordinator's helper, 2026-12-09:
    /// 7 restarts in 8 h, each right after a SendMessage continue, `hub/idle.rs`).
    ended_agents: Mutex<std::collections::VecDeque<(String, String, String)>>,
    /// SendMessage resumes of agents this harness never started (one a harness before it ran,
    /// continued after a restart): agent id -> the SendMessage call. Its `task_started` names only
    /// that call; its first line names its Agent call (`parent_tool_use_id`), and then it is
    /// tracked and reported running as a background subagent under that call's session.
    unplaced_resumes: Mutex<std::collections::VecDeque<String>>,
    /// Running Workflow tool calls (`workflows.rs`): each run's transcript
    /// dir once its launch named it, and what was last sent of its agents.
    workflows: Mutex<HashMap<String, workflows::WorkflowRun>>,
    /// The chat model's context window as Claude Code last reported it (a
    /// result's `modelUsage`), 0 until then: `usage_update`'s `size`.
    context_window: AtomicU64,
    /// The tokens the chat's context last held (its last `message_delta`; a
    /// compaction resets it).
    context_used: AtomicU64,
    /// The context at the end of the main loop's last call: what it read plus
    /// what it wrote (a compaction sets it to what the compaction kept). The
    /// turn's result names it (`_meta.claude.contextTokens`), since Claude
    /// Code's own `usage` adds every call's reads up (hub/turn_usage.rs).
    context_end: AtomicU64,
    /// The main loop's model calls since the last result
    /// (`_meta.claude.modelCalls`); its subagents' calls are not counted, as
    /// the result's `usage` leaves them out.
    turn_calls: AtomicU64,
    /// The cached context count came from an untagged compaction boundary rather
    /// than a model message. The controller can fence its later result resend.
    context_from_compaction: AtomicBool,
    /// When the chat's prompt cache expires (`prompt_cache.rs`).
    cache: prompt_cache::CacheClock,
    /// When the main loop's model call went out and came back (`model_calls.rs`).
    model_clock: model_calls::ModelClock,
    /// A compaction just ended: the synthetic user line Claude writes next
    /// is its summary (`compaction_summary`).
    awaiting_summary: AtomicBool,
    /// Claude Code is compacting the active turn. Compaction can ignore the
    /// interrupt control request, so the hub ends that turn without waiting
    /// for the normal cancel grace period.
    compacting: AtomicBool,
    /// The cancelled compaction still owes its result. Its boundary/summary
    /// can follow the next prompt's echo, so that output cannot identify the
    /// result as belonging to the new prompt (`abandoned` holds the old IDs).
    cancelled_compaction: AtomicBool,
    /// A cancelled compaction produced its terminal output (boundary or failure status)
    /// after a later prompt began; its following result belongs to the abandoned compaction.
    cancelled_compaction_boundary: AtomicBool,
    /// Untagged compaction boundaries/summaries cannot be attributed after a cancelled
    /// compaction overlaps later work. Fence them until this translator is replaced;
    /// clearing on a new status or result would guess which compaction produced them.
    compaction_metadata_fenced: AtomicBool,
    /// The model id the chat's main loop last ran (its `message_start`): the
    /// `modelUsage` key for its window, which a picker alias is not.
    loop_model: Mutex<String>,
    /// The API message each stream writes now (its `message_start`), by the
    /// Agent tool call of a subagent's stream ("" for the chat's): its text
    /// chunks' `messageId`, so a steer's answer starts its own row (cx-f51kv).
    message_ids: Mutex<HashMap<String, String>>,
    /// The subagents (by Agent tool call) whose text or thinking came as
    /// stream events. Claude Code sends a subagent's output as whole
    /// `assistant` lines only, so for every other subagent those lines carry
    /// its text and thinking; one that streams is not sent them twice.
    streamed_subagents: Mutex<HashSet<String>>,
    /// Running file edits: tool_use id -> their ACP diff content, which their
    /// completion carries again so the diff outlives the tool's text result.
    edits: Mutex<HashMap<String, Value>>,
    /// Tool calls named as their block started (`early_calls.rs`), before
    /// their input streamed: tool_use id -> the session they run in.
    announced: Mutex<HashMap<String, (String, Option<String>)>>,
    /// Running shells by tool_use id (cx-ncc.84): each Bash call until its
    /// result (or, once a `local_bash` task names it, its `task_notification`),
    /// and those in the background (`run_in_background`, or moved there) until
    /// their `task_notification` or Claude's exit ends them.
    background_shells: Mutex<HashMap<String, BackgroundShell>>,
    /// When each of the chat's own foreground Bash and Agent calls came, by tool_use id, until
    /// its result or the turn's end (`foreground_work.rs`).
    foreground_since: Mutex<HashMap<String, std::time::Instant>>,
    /// The chat's own tool calls, of any tool, whose result has not come, by tool_use id
    /// (`foreground_work.rs` `open_call`).
    open_calls: Mutex<HashSet<String>>,
    /// The plan usage limit windows Claude Code reported, newest each, by id
    /// (`usage_limits.rs`).
    usage_limits: Mutex<std::collections::BTreeMap<&'static str, Value>>,
    /// Claude Code's /loop: its tools' calls and the loops armed, the chat's goal (`loops.rs`).
    loops: Mutex<loops::Loops>,
}

#[derive(Debug, Clone)]
enum Pending {
    NewOrLoad,
    Prompt,
    /// A setting change, applied to the cached value once claude accepts it.
    Control(Setting, String),
    /// A `stop_task` (`STOP_TASK`), answered when claude takes it.
    StopTask,
    /// Claude Code's native `side_question`, answered once its callback
    /// returns `{response, synthetic}` (or another response payload).
    SideQuestion,
    /// A `background_tasks` (`BACKGROUND_TASKS`), with the shells it marked
    /// `asked` and when the hub stops waiting for it (its `timeoutMs`):
    /// `end_background_asks` unmarks them when nothing moved, at that
    /// deadline, or when the turn ends.
    Background(Vec<String>, Option<std::time::Instant>),
    /// A steer's take-back (`MUX_STEER_WITHDRAW`) of this promptId, answered when claude takes it.
    Withdraw(String),
    /// A chat's prompt-suggestions pick (`prompt_suggestions.rs`), answered when claude answers.
    Suggestions,
}

#[derive(Debug, Clone, Copy)]
enum Setting {
    Mode,
    Model,
    Effort,
    Fast,
}

impl Translator {
    /// Starts this chat on its saved `RECAP_OPTION` choice (`default` for any other value).
    pub fn set_recap(&self, choice: Option<&str>) {
        let choice = match choice {
            Some("on") => "on",
            Some("off") => "off",
            _ => "default",
        };
        if let Ok(mut recap) = self.recap.try_lock() {
            *recap = choice;
        }
    }

    pub fn new(acp_session_id: String, mode: &str, model: &str, effort: &str) -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(HashMap::new()),
            control_out: Mutex::new(HashMap::new()),
            suggestions: Mutex::new(HashMap::new()),
            inputs: Mutex::new(HashMap::new()),
            elicitations: Mutex::new(HashMap::new()),
            gate: Default::default(),
            dedupe: Default::default(),
            stop_continue: Mutex::new(crate::runtime::runtime().new_stop_continuation()),
            path_rules: Default::default(),
            dir_rules: Default::default(),
            hook_bytes: Default::default(),
            #[cfg(unix)]
            partial_said: Default::default(),
            next_control: AtomicI64::new(1),
            session_id: Mutex::new(None),
            acp_session_id,
            plugin_hook_home: Default::default(),
            hook_providers: Default::default(),
            hook_env: Default::default(),
            stop_condition: AtomicBool::new(false),
            mode: Mutex::new(mode.to_owned()),
            model: Mutex::new(model_id(model)),
            effort: Mutex::new(effort_value(effort).to_owned()),
            fast: Mutex::new(false),
            prompt_suggestions: AtomicBool::new(true),
            suggestions_offered: AtomicBool::new(false),
            suggestions_paused: AtomicBool::new(false),
            recap: Mutex::new("default"),
            in_turn: AtomicBool::new(false),
            turn_output: AtomicBool::new(false),
            api_error: Mutex::new(None),
            prompt_echo: Mutex::new(None),
            prompt_queued: AtomicBool::new(false),
            renaming: Mutex::new(std::collections::VecDeque::new()),
            has_renaming: AtomicBool::new(false),
            has_background_asks: AtomicBool::new(false),
            abandoned: Mutex::new(Vec::new()),
            steers: Mutex::new(std::collections::VecDeque::new()),
            steer_lines: Mutex::new(HashMap::new()),
            batches: Mutex::new(Default::default()),
            carry: Mutex::new(carry::Carry::new()),
            carry_owed: tokio::sync::watch::channel((0, 0)).0,
            cancelled: AtomicBool::new(false),
            step_stopped: AtomicBool::new(false),
            step_by: std::sync::Mutex::new(None),
            slash_commands: Mutex::new(Vec::new()),
            skills: Mutex::new(None),
            sent_commands: Mutex::new(None),
            stdin_replies: Arc::new(Mutex::new(Vec::new())),
            replies_ready: Arc::new(tokio::sync::Notify::new()),
            scope: cmux_scope::Scope::new("claude-translator"),
            subagents: Mutex::new(HashMap::new()),
            background_subagents: Mutex::new(HashSet::new()),
            subagent_tasks: Mutex::new(HashMap::new()),
            ended_agents: Mutex::new(Default::default()),
            unplaced_resumes: Mutex::new(Default::default()),
            workflows: Mutex::new(HashMap::new()),
            background_shells: Mutex::new(HashMap::new()),
            context_window: AtomicU64::new(0),
            context_used: AtomicU64::new(0),
            context_end: AtomicU64::new(0),
            turn_calls: AtomicU64::new(0),
            context_from_compaction: AtomicBool::new(false),
            cache: Default::default(),
            model_clock: Default::default(),
            awaiting_summary: AtomicBool::new(false),
            compacting: AtomicBool::new(false),
            cancelled_compaction: AtomicBool::new(false),
            cancelled_compaction_boundary: AtomicBool::new(false),
            compaction_metadata_fenced: AtomicBool::new(false),
            loop_model: Mutex::new(String::new()),
            message_ids: Mutex::new(HashMap::new()),
            streamed_subagents: Mutex::new(HashSet::new()),
            edits: Mutex::new(HashMap::new()),
            announced: Mutex::new(HashMap::new()),
            usage_limits: Mutex::new(Default::default()),
            foreground_since: Mutex::new(HashMap::new()),
            open_calls: Mutex::new(HashSet::new()),
            loops: Mutex::new(Default::default()),
        })
    }

    /// Whether Claude Code has reported that it is currently compacting.
    pub fn is_compacting(&self) -> bool {
        self.compacting.load(Ordering::SeqCst)
    }

    /// Called when Stop is accepted, before waiting for the cancellation writer.
    /// Untagged compaction metadata remains fenced for this translator instance.
    pub fn fence_compaction_metadata(&self) {
        self.compaction_metadata_fenced.store(true, Ordering::SeqCst);
        self.awaiting_summary.store(false, Ordering::SeqCst);
    }

    /// Take the lines `inbound` queued for claude's stdin.
    /// Error answers for every ACP request still waiting on Claude, which
    /// are dropped: used when Claude's answer cannot be carried (a line over
    /// the agent host's frame limit), so no turn waits forever.
    pub async fn fail_pending(&self, message: &str) -> Vec<Message> {
        // Under `batches` and `steers`, the order every steer path takes them, and only then
        // `pending`: a withdraw registers its pending entry while it holds `steers`
        // (`steer_withdraw.rs`), so it is either drained here or finds no steer left to take
        // back. A withdrawal reply holds neither lock while it removes its entry.
        let mut batches = self.batches.lock().await;
        // Hold steers while clearing its prompt-id index: an outbound steer either keeps both
        // records or waits until the stale index has been cleared.
        let mut steers = self.steers.lock().await;
        let mut held = Self::end_batches(&mut batches, message);
        let mut ids: Vec<String> = {
            let mut pending = self.pending.lock().await;
            self.has_background_asks.store(false, Ordering::Release);
            pending.drain().map(|(id, _)| id).collect()
        };
        ids.extend(steers.drain(..).map(|(_, id)| id));
        self.steer_lines.lock().await.clear();
        drop(steers);
        drop(batches);
        self.foreground_since.lock().await.clear();
        self.open_calls.lock().await.clear();
        // A carried turn whose prompt has not come yet lost its answer too (`carry.rs`).
        self.carry.lock().await.fail_owed(message);
        held.extend(ids.into_iter().map(|id| {
            let id: Id = serde_json::from_str(&id).unwrap_or(Value::String(id));
            Message::err(id, RpcError::internal(message))
        }));
        held
    }

    /// The answers of the steered prompts Claude Code never echoed: the turn ended
    /// without reading them (acpmux always asks for echoes, `--replay-user-messages`,
    /// and Claude Code echoes each line it reads). Each answers `STEER_NO_TURN`, so the
    /// hub runs it as the next prompt (`hub/steer_end.rs`), never "Not sent" (Leo,
    /// 2026-11-05: "What is this").
    async fn fail_steers(&self) -> Vec<Message> {
        let mut batches = self.batches.lock().await;
        let mut steers = self.steers.lock().await;
        // Held for a line being written again, never written: they go in the next turn.
        let held = Self::end_batches(&mut batches, STEER_NO_TURN);
        let failed: Vec<_> = steers.drain(..).collect();
        self.steer_lines.lock().await.clear();
        // None of them is read after a carry now.
        self.carry.lock().await.steers.clear();
        drop(steers);
        drop(batches);
        let failed = failed.into_iter().map(|(_, id)| {
            let id: Id = serde_json::from_str(&id).unwrap_or(Value::String(id));
            Message::err(id, RpcError::invalid_params(STEER_NO_TURN))
        });
        held.into_iter().chain(failed).collect()
    }

    /// Ends the `background_tasks` requests `ended` picks by ACP id and
    /// deadline (Ctrl-B). When Claude Code `moved` their work, their shells
    /// stay the person's: no other request's end unmarks them. Otherwise
    /// each loses its `asked` mark, unless it is in the background already
    /// (it moved while asked) or a request still waiting names it.
    async fn end_background_asks(
        &self,
        moved: bool,
        ended: impl Fn(&str, Option<std::time::Instant>) -> bool,
    ) {
        if !self.has_background_asks.load(Ordering::Acquire) {
            return;
        }
        let mut pending = self.pending.lock().await;
        let mut shells = Vec::new();
        let mut any_left = false;
        pending.retain(|id, p| match p {
            Pending::Background(asked, deadline) if ended(id.as_str(), *deadline) => {
                shells.append(asked);
                false
            }
            Pending::Background(_, _) => {
                any_left = true;
                true
            }
            _ => true,
        });
        if !any_left {
            self.has_background_asks.store(false, Ordering::Release);
        }
        if shells.is_empty() {
            return;
        }
        let waiting = pending.values_mut().filter_map(|p| match p {
            Pending::Background(asked, _) => Some(asked),
            _ => None,
        });
        if moved {
            for asked in waiting {
                asked.retain(|tool| !shells.contains(tool));
            }
            return;
        }
        let waiting: HashSet<String> = waiting.flat_map(|asked| asked.iter().cloned()).collect();
        drop(pending);
        let mut all = self.background_shells.lock().await;
        for tool in shells.iter().filter(|tool| !waiting.contains(*tool)) {
            if let Some(shell) = all.get_mut(tool).filter(|s| !s.background) {
                shell.asked = false;
            }
        }
    }

    /// Whether Claude Code runs a subagent or a background shell: work an agent host whose
    /// daemon is gone keeps its harness for (`agent_host::OrphanExit`).
    pub async fn runs_background_work(&self) -> bool {
        !self.subagents.lock().await.is_empty()
            || self.background_shells.lock().await.values().any(|shell| shell.background)
    }

    pub async fn take_stdin_replies(&self) -> Vec<Value> {
        let replies = std::mem::take(&mut *self.stdin_replies.lock().await);
        // What acpmux's own callback hooks add to the context (hook_bytes.rs).
        for reply in &replies {
            if let Some(counted) = hook_bytes::reply_bytes(reply) {
                self.hook_bytes.add(counted);
            }
        }
        replies
    }

    /// Fires (keeping a permit when nobody waits) each time an answer worked out off the
    /// stdout reader lands in the stdin replies: whoever writes claude's stdin then takes
    /// them with [`Translator::take_stdin_replies`] without waiting for its next stdout line.
    pub fn replies_ready(&self) -> Arc<tokio::sync::Notify> {
        self.replies_ready.clone()
    }

    /// The owner of this translator's background tasks, which its drop cancels. A task
    /// spawned here holds no strong handle to the translator (that would keep it alive).
    pub fn scope(&self) -> &cmux_scope::Scope {
        &self.scope
    }

    /// The `available_commands_update` for Claude's slash commands, an entry
    /// per command with `_meta.kind: "skill"` on a skill's (the pane's picker
    /// labels it "Skill", and lists it mid-prompt too). Without `always`, a
    /// list that is unchanged, or empty before any was sent, sends nothing.
    ///
    /// Before the first system/init names the skills (a chat with no turn
    /// yet, such as the New Tab's deferred one), a command that Claude Code's
    /// `initialize` answer does not mark `builtin` is a skill: the person's,
    /// a project's or a plugin's, when the answer marks any command at all
    /// (an older Claude Code marks none, and gets no tags until its init).
    /// Its bundled skills are `builtin`, so they are tagged once the init
    /// names them.
    async fn commands_update(&self, always: bool) -> Option<Value> {
        let skills = self.skills.lock().await.clone();
        let commands = self.slash_commands.lock().await;
        // Only a Claude Code that marks its own commands `builtin` says which are skills before its
        // init: an older one marks none, and then nothing is tagged until the init names the skills.
        let marks_builtins = commands.iter().any(|c| c.get("builtin").is_some());
        let list: Vec<Value> = commands
            .iter()
            .map(|c| {
                let mut entry = json!({"name": c.get("name"), "description": c.get("description")});
                let name = c.get("name").and_then(Value::as_str).unwrap_or("");
                let name = name.strip_prefix('/').unwrap_or(name);
                let skill = match &skills {
                    Some(skills) => {
                        skills.iter().any(|s| s.strip_prefix('/').unwrap_or(s.as_str()) == name)
                    }
                    None => {
                        marks_builtins && c.get("builtin").and_then(Value::as_bool) != Some(true)
                    }
                };
                if !name.is_empty() && skill {
                    entry.set("_meta", json!({"kind": "skill"}));
                }
                entry
            })
            .collect();
        drop(commands);
        let mut sent = self.sent_commands.lock().await;
        let unchanged = match sent.as_ref() {
            Some(before) => *before == list,
            None => list.is_empty(),
        };
        if !always && unchanged {
            return None;
        }
        *sent = Some(list.clone());
        Some(json!({"sessionUpdate": "available_commands_update", "availableCommands": list}))
    }

    pub async fn modes_value(&self) -> Value {
        json!({
            "currentModeId": *self.mode.lock().await,
            "availableModes": MODES.iter().map(|(id, name, description)| json!({"id": id, "name": name, "description": description})).collect::<Vec<_>>(),
        })
    }

    pub async fn config_options_value(&self) -> Value {
        let effort = self.effort.lock().await.clone();
        let mut options = json!([
            {"id": "model", "name": "Model", "type": "select", "category": "model", "currentValue": *self.model.lock().await,
             "options": models().iter().map(|(v, n)| json!({"value": v, "name": n})).collect::<Vec<_>>()},
            {"id": "mode", "name": "Permission mode", "type": "select", "category": "mode", "currentValue": *self.mode.lock().await,
             "options": MODES.iter().map(|(v, n, d)| json!({"value": v, "name": n, "description": d})).collect::<Vec<_>>()},
            {"id": "effort", "name": "Reasoning", "type": "select", "category": "thought_level", "currentValue": shown_level(&effort),
             "options": EFFORTS.iter().map(|(v, n)| json!({"value": v, "name": n})).collect::<Vec<_>>()},
            {"id": ULTRACODE_OPTION, "name": "Ultracode", "type": "select", "category": "model_config",
             "currentValue": if effort_value(&effort) == ULTRACODE { "on" } else { "off" },
             "options": [
                 {"value": "off", "name": "Off"},
                 {"value": "on", "name": "On", "description": "Extra High effort plus multi-agent workflow orchestration"},
             ]},
            {"id": "fast-mode", "name": "Fast mode", "type": "select", "category": "model_config",
             "currentValue": if *self.fast.lock().await { "on" } else { "off" },
             "options": [
                 {"value": "off", "name": "Off", "description": "Default speed, normal usage"},
                 {"value": "on", "name": "On", "description": "Faster output, increased usage"},
             ]},
            {"id": RECAP_OPTION, "name": "Session recap", "type": "select", "category": "model_config",
             "currentValue": *self.recap.lock().await,
             "options": [
                 {"value": "default", "name": "Default", "description": format!("As in Settings > Chats. {RECAP_COST}")},
                 {"value": "on", "name": "On", "description": RECAP_COST},
                 {"value": "off", "name": "Off", "description": "No recap when you come back"},
             ]},
        ]);
        if let (Some(list), Some(option)) = (options.as_array_mut(), self.suggestion_option()) {
            list.push(option);
        }
        options
    }
}

#[cfg(feature = "test-support")]
impl Translator {
    #[doc(hidden)]
    pub fn dedupe_turn_ended_for_test(&self) -> dedupe::Counters {
        self.dedupe.turn_ended()
    }

    #[doc(hidden)]
    pub async fn stop_continue_turn_ended_for_test(&self) -> Value {
        self.stop_continue.lock().await.turn_ended()
    }

    #[doc(hidden)]
    pub async fn answer_hook_callback_for_test(&self, rid: &str, req: &Value) {
        self.answer_hook_callback(rid, req).await;
    }
}
