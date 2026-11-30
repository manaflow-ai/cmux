//! Session shapes: `_acpmux/sessions` and `_acpmux/session_changed`.

use std::collections::BTreeMap;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::require_all;

/// `acp.session.fork`: completed-turn, live, or before-prompt. Before-prompt needs
/// requestId, no throughSeq/live.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct ForkParams {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub through_seq: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub live: Option<bool>,
    /// Recorded prompt id, 1-512 bytes. Claude/Codex.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before_prompt_id: Option<String>,
    /// Retry id, 1-512 bytes, per source.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// Token (≤128 bytes) for `_acpmux/kill` `cancelFork` to stop or undo it (`hub/fork_cancel.rs`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancel_token: Option<String>,
    /// With `live`: the fork's harness (a model switch).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// Start model (≤256 bytes) of `harness` or the chat's; set before reply or fork removed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// With `live`: forks a subagent's own conversation (`hub/fork_subagent.rs`), by its
    /// `_meta.acpmux.subagents` id or `agentId`. Claude Code/Codex; a running one forks through
    /// its last settled step. Capability `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
    /// With `live`: start mode, from `modes.availableModes`. `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(rename = "_meta", skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}

/// A session in lists (`Hub::session_summary`). Peer sessions add `peer`, `unreachable`
/// while gone; older peers may omit fields.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub session_id: String,
    pub name: String,
    /// Spoken handle, apart from name/ids. Older peers omit.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// The name every human-visible surface shows for it (tab, sidebar row, lists, chat header,
    /// notices, a message's sender): its handle when one was given (`acpmux rename @ Mango
    /// --handle`), absent otherwise (a derived handle is no name a person chose; show `name`).
    /// Its former names and handles are `formerNames` ("Mango (fka claude-sr2-coord-old)").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub display_name: Option<String>,
    /// Set icon (`session_icon.rs`), like `iconSpec`; absent: harness mark.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub icon: Option<crate::session_icon::SessionIcon>,
    /// `name` was given, not the `HARNESS-N` default. Absent for older sessions/peers.
    // Always listed: rows share keys (`hub/mesh_book.rs` `ROW_KEYS`).
    #[serde(default)]
    #[schemars(default)]
    pub name_given: bool,
    /// Pre-rename names, oldest first; each still resolves unless taken. Absent if none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(default)]
    pub former_names: Vec<String>,
    pub harness: String,
    pub family: Option<String>,
    /// Lossy when the path is not UTF-8.
    pub cwd: String,
    /// `idle|ready|running|waiting|disconnected|closed`; peers also `unreachable`.
    pub status: String,
    /// `stopping` (Stop waiting), `stuck` (3 harness failures), else `status`.
    #[serde(default)]
    #[schemars(default)]
    pub state: String,
    #[serde(default)]
    #[schemars(default)]
    pub stuck_reason: Option<crate::session_liveness::StuckReason>,
    /// Unix ms of the third failure. Not for peers.
    #[serde(default)]
    #[schemars(default)]
    pub stuck_since: Option<u64>,
    /// Last classified error, redacted and bounded. Omitted for peers.
    #[serde(default)]
    #[schemars(default)]
    pub stuck_error: Option<String>,
    /// Live repeated-tool episode (`hub/loop_detector.rs`); optional.
    #[serde(default)]
    #[schemars(default)]
    pub loop_episode: Option<LoopEpisodeSummary>,
    /// Unix ms its harness sandbox first failed (`hub/harness_sandbox.rs`). Not for peers.
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_failed: Option<u64>,
    /// Sandbox failing now; ends on a command or new process (`hub/harness_sandbox.rs`).
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_failing: bool,
    /// The refused operation, redacted and bounded; cleared on recovery.
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_error: Option<String>,
    pub agent_session_id: Option<String>,
    /// Earlier native ids, oldest first (`SessionMeta::retired_agent_session_ids`): Codex
    /// roots old records name, so folds don't read them as subagents. Absent if none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(default)]
    pub retired_agent_session_ids: Vec<String>,
    pub created_at: u64,
    pub updated_at: u64,
    pub last_seq: u64,
    /// Newest transcript seq (`hub/paging.rs` `is_transcript`); unlike `updatedAt`/`lastSeq`,
    /// bookkeeping (`agent_start_waiting`, usage, git, procs) leaves it, so clients refetch only
    /// when it passes. Upper bound after hard stop; absent from older peers.
    #[serde(default)]
    #[schemars(default)]
    pub transcript_seq: u64,
    pub event_count: u64,
    pub turn_count: u64,
    pub parent_id: Option<String>,
    /// Where a fork branched off its parent.
    pub fork_seq: Option<u64>,
    /// Forks/edits through any turn (Claude Code, Codex, `config::turn_cut`), whatever the
    /// family. Absent if unknown or older peer: fall back to family, not false.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub forks_any_turn: Option<bool>,
    /// The starting session, only while listed and a root (one level).
    /// Else `parent`, or an older client's `spawnedBy`.
    pub spawned_by: Option<String>,
    /// The proven caller session that started it (`acpmux new`, `start_session`); null if a
    /// person/app did. Not `parentId`. Absent from older peers.
    #[serde(default)]
    #[schemars(default)]
    pub parent: Option<String>,
    /// Lineage root: first ancestor no agent started (self if root).
    #[serde(default)]
    #[schemars(default)]
    pub root: String,
    /// The parent's tool call that started it, when acpmux could tell.
    #[serde(default)]
    #[schemars(default)]
    pub spawn_tool_call_id: Option<String>,
    /// Creator (`hub/created_by.rs`) `{kind: "person"|"agent"|"script", workspace?, session?}`
    /// from the connection, never request. Null for forks, moved-in, older.
    #[serde(default)]
    #[schemars(default)]
    pub created_by: Option<crate::store::CreatedBy>,
    /// `gh pr create` URLs, oldest first.
    #[serde(default)]
    #[schemars(default)]
    pub pull_requests: Vec<String>,
    /// Sorted taint letters (RFD 0179 idea 11, `hub/taint.rs`): `A` `gh pr merge --admin`,
    /// `O` `GUARD_OVERRIDE=`/`LAND_JUDGE_OVERRIDE=`, `R` `gh run rerun --force`. Lifelong.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    #[schemars(default)]
    pub taint: String,
    /// Parent that ran `start_session` (`hub/subsessions.rs`), else null;
    /// kept after it goes, so the tree draws.
    pub started_by: Option<String>,
    /// Its name among its parent's sub-sessions; null for a root.
    pub short_name: Option<String>,
    /// Lineage depth: 0 root, 1 its sub-sessions, ...
    pub depth: u32,
    /// Its sub-sessions that are not closed.
    pub children: u32,
    pub title: Option<String>,
    /// `title`'s source: `prompt` (fallback) or real `harness`/`generated`/`adopted`.
    #[serde(default)]
    #[schemars(default)]
    pub title_source: Option<String>,
    pub last_prompt: Option<String>,
    pub preview: Option<String>,
    /// One sidebar line; null before the first prompt.
    pub last_message: Option<LastMessage>,
    /// Last plan the person approved (`hub/plan_build.rs`), shown while the agent builds it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub approved_plan: Option<crate::store::ApprovedPlan>,
    pub queued: u64,
    /// Composer has unsent text (`composerDraft`); `updates.installWhenIdle` waits for it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub has_draft: bool,
    /// Pinned (`_acpmux/pin`) on any replica (`hub/synced.rs`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub pinned: bool,
    /// Work runs with no turn open (background subagent/process, busy sub-session);
    /// `hub/idle.rs` and idle updates wait on it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub working_below: bool,
    /// Cost (`v`): `resident`, `busy`, `hibernatedAt`, `policy` (`hub/residency.rs`,
    /// `acpmux_list_types::residency`). Absent: unknown, not idle.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub residency: Option<Value>,
    /// A turn failed: the prompts behind it wait for a client to resume them.
    pub queue_paused: bool,
    /// Daemon start held the queue for a person (`hub/protected_hold.rs`,
    /// guarded folder); `session resume` and NOW show it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub person_hold: Option<PersonHold>,
    /// Rate-limited until this Unix ms; queued prompts go as one turn then
    /// (`hub/rate_hold.rs`; `acpmux ls` "rate-limited until HH:MMZ").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub rate_limited_until: Option<u64>,
    /// Rate-limit parked since (Unix ms): six turns failed on it, or Stop under it;
    /// waits for `acpmux retry` or a prompt (`hub/rate_hold.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub rate_limit_parked: Option<u64>,
    /// Queued sub-session waiting for a parent run slot (`maxRunning`,
    /// `hub/subsession_runs.rs`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub waits_for_slot: bool,
    /// Spawn lease held (start, wake, mode change; `stop --if-idle`): a restart ends it,
    /// so updates wait. Missing means older acpmux; use row age.
    #[serde(default)]
    #[schemars(default)]
    pub starting: bool,
    /// Holds its owner's launch credential (`agent_credentials.rs`) only in daemon memory
    /// while hibernated: a restart loses it. `acpmux session wake` puts it in the agent's
    /// env; machine updates wake first. Says only that one is held.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub credential_only_here: bool,
    /// Being moved to another daemon; it takes no prompt meanwhile.
    pub moving: bool,
    /// Moved to (`acpmux session move`): `{host?, sessionId, cwd?, branch?, commit?}`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub moved_to: Option<Value>,
    /// Watched other app's conversation family.
    pub watching: Option<String>,
    /// The agent takes a prompt mid-turn.
    pub steering: bool,
    /// Ctrl-B (`_acpmux/process/background`) works (claude-stdio);
    /// gate on this, not `harness`.
    pub backgrounds_work: bool,
    pub turn: Option<TurnSummary>,
    pub queue: Vec<QueuedPromptSummary>,
    pub pending_permissions: u64,
    /// What it waits on the person for: `question`, `permission`, `secret`, `elevation`
    /// (root password) or `mcp_connect`; null otherwise, always set when `waiting`.
    /// Only the person answers.
    pub waiting_on: Option<String>,
    /// The first prompt of the question it waits on, cut to 120 characters.
    pub waiting_prompt: Option<String>,
    /// Since when it waits on the person (`lane`); null while it does not.
    pub input_since: Option<u64>,
    #[schemars(with = "Option<String>")]
    pub current_mode_id: Value,
    pub model: Option<String>,
    /// Harness's reasoning effort, if reported. Additive.
    pub effort: Option<String>,
    /// The resolved effort this new chat will start on, until the harness reports its options.
    /// Unlike a viewer's remembered chip, this is the owning daemon's answer (also for peers).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_effort: Option<String>,
    pub policy: Option<String>,
    #[schemars(with = "Enforcement")]
    pub enforcement: Value,
    /// The session has its own permission rules.
    pub rules: bool,
    /// Tags that have not expired.
    #[schemars(with = "BTreeMap<String, String>")]
    pub tags: Value,
    pub state_seq: u64,
    pub unread: bool,
    /// Turns ended unseen since last shown (`hub/seen.rs`): the sidebar count.
    #[serde(default)]
    pub unread_turns: u64,
    /// Seq seen at last leave: "New since you looked" follows it if `unreadTurns` > 0.
    pub seen_seq: Option<u64>,
    /// This visit (`hub/seen.rs`): `since`, unseen `turns`; marks "New since you
    /// looked" even if attach beats the list.
    pub last_return: Option<crate::store::LastReturn>,
    #[schemars(with = "Option<LastTurn>")]
    pub last_turn: Option<Value>,
    /// Pending auto-retry (`hub/auto_resume.rs`).
    pub retry: Option<RetrySummary>,
    /// Last turn failed retryably and the retry is unsettled (`retry` pending, or
    /// starting/running; `hub/auto_resume.rs`). `_acpmux/wait` answers once settled.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub retry_deciding: bool,
    /// Capacity wait; resumes itself (`hub/capacity_wait.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub capacity_wait: Option<CapacityWait>,
    /// Attached clients.
    pub attached: u64,
    /// Some attached client shows the chat.
    pub shown: bool,
    /// `hub/tools.rs`; per-session reads only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tools: Option<Vec<ToolSummary>>,
    /// `_acpmux/set_tools` can change them; omitted from census rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tools_mutable: Option<bool>,
    /// MCP servers from Claude Code's system/init; null otherwise (ACP).
    pub mcp_servers: Option<Vec<McpServerSummary>>,
    /// The status dot every client draws (`status_indicator`); null for none.
    pub indicator: Option<Indicator>,
    /// What it is doing and since when (`views::lane`); null for a closed session.
    pub lane: Option<Lane>,
    /// Controller/daemon lifecycle receipt, only once validated; never infer it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lifecycle_receipt: Option<LifecycleReceipt>,
    /// The peer daemon a remote session runs on; absent for this daemon's own.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// Harness spend (`usage_stats.rs`); only for Claude Code or Codex once records are found.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_stats: Option<UsageStats>,
    /// Time/token split, after a detail or attach read (`hub/time_breakdown.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub time_breakdown: Option<crate::time_breakdown::TimeBreakdown>,
    /// Footer dot and metadata from this row (`protocol/composer_status.rs`); also set on
    /// peer rows. Whole when tools are read; census rows only with an item or live fact,
    /// minus repeats (`composer_status::census`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub composer_status: Option<super::composer_status::ComposerStatus>,
}

/// Loop diagnosis beside a chat; events on start and clear, and this summary lets a
/// new client render it without replay.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct LoopEpisodeSummary {
    pub episode_id: u64,
    pub since: u64,
    pub count: u32,
    pub diagnosis: String,
    pub hint: String,
}

/// Spend and context from harness records (`usage_stats.rs`): Claude Code's transcript
/// with subagents', or Codex's rollout. Read incrementally by `usage: true` lists or info
/// (5 s min) and each turn end (mux `usage_stats`). Unread is null, never 0, incl. a
/// day not fully read.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct UsageStats {
    /// The executable its harness runs, by file name (`claude`, `claude-sr2`,
    /// `codex-acp`); `harness` is the profile. Null when this daemon did not
    /// start it (an adopted, watched or revived chat).
    pub launcher: Option<String>,
    /// Whether something caps the context at which the harness compacts.
    pub autocompact: Autocompact,
    /// Known `capped` value (`--autocompact`, `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, ...;
    /// Codex `model_auto_compact_token_limit`).
    pub autocompact_cap: Option<u64>,
    /// The last call's context: its input, cache read and cache write tokens.
    pub context_tokens: Option<u64>,
    /// The model's context window, as the harness reported it, else the catalog's.
    pub context_window: Option<u64>,
    /// Compactions in the last 24 hours.
    pub compactions24h: Option<u64>,
    /// Subagents that run now.
    pub subagents_live: Option<u64>,
    /// Subagents started in the last hour.
    #[serde(rename = "subagents1h")]
    pub subagents1h: Option<u64>,
    /// Subagents started in the last 24 hours.
    #[serde(rename = "subagents24h")]
    pub subagents24h: Option<u64>,
    /// 24 h tokens incl. subagents, all kinds.
    #[serde(rename = "tokens24h")]
    pub tokens24h: Option<u64>,
    #[serde(rename = "tokensByModel1h")]
    pub tokens_by_model1h: Option<BTreeMap<String, u64>>,
    /// Cache-read prompt tokens by call model in the rolling last hour.
    #[serde(rename = "cacheReadByModel1h")]
    pub cache_read_by_model1h: Option<BTreeMap<String, u64>>,
    /// Per-model tokens, prior full UTC hour.
    pub tokens_by_model_previous_utc_hour: Option<BTreeMap<String, u64>>,
    /// Per-model cache reads, prior UTC hour.
    #[serde(rename = "cacheReadByModelPreviousUtcHour")]
    pub cache_read_by_model_previous_utc_hour: Option<BTreeMap<String, u64>>,
    /// List-price USD; null if unpriced or `tokens24h` null.
    #[serde(rename = "costUsd24h")]
    pub cost_usd24h: Option<f64>,
    /// Model calls of the last 24 hours, subagents' included.
    #[serde(rename = "calls24h")]
    pub calls24h: Option<u64>,
    /// Prompt-token share cache served (0-1); null with no calls or a partial day.
    #[serde(rename = "cacheReadShare24h")]
    pub cache_read_share24h: Option<f64>,
    /// `costUsd24h` over the priced calls: what one call costs at list prices, USD.
    #[serde(rename = "costPerCallUsd24h")]
    pub cost_per_call_usd24h: Option<f64>,
    /// Unix ms of the read these come from.
    pub updated_at: u64,
}

/// Whether a harness's autocompact is capped (`UsageStats.autocompact`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum Autocompact {
    /// A flag, env or setting caps it.
    Capped,
    /// Nothing caps it: the harness's own default applies.
    #[serde(rename = "none")]
    Uncapped,
    /// Foreign argv, or an unreadable input.
    Unknown,
}

/// Durable lifecycle fact from an explicit producer; opaque to the sidebar for now.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct LifecycleReceipt {
    pub id: String,
    #[schemars(range(min = 1))]
    pub sequence: u64,
    pub state: String,
    pub source: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum Indicator {
    Input,
    Working,
    Failed,
    Lost,
    Done,
}

/// One row of a chat's tool list (`store::ToolRow`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct ToolSummary {
    /// `mcp:<server>`, `skill:<name>` or `plugin:<name>`, unique in the chat.
    pub id: String,
    pub name: String,
    /// `mcp`, `skill`, `plugin`, or `cmux` for cmux's own tools.
    pub kind: String,
    /// What gives it: `cmux`, or the harness that reported it (`claude`).
    pub source: String,
    pub enabled: bool,
    /// `_acpmux/set_tools` can turn it on or off in this chat.
    pub can_toggle: bool,
}

impl From<&crate::store::ToolRow> for ToolSummary {
    fn from(row: &crate::store::ToolRow) -> Self {
        Self {
            id: row.id.clone(),
            name: row.name.clone(),
            kind: row.kind.clone(),
            source: row.source.clone(),
            enabled: row.enabled,
            can_toggle: row.can_toggle,
        }
    }
}

/// One MCP server a harness loaded (`SessionSummary::mcp_servers`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[schemars(transform = require_all)]
pub struct McpServerSummary {
    pub name: String,
    pub status: McpServerStatus,
}

/// `failed` also for one that waits on a sign-in (Claude Code `needs-auth`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpServerStatus {
    Connected,
    Failed,
    Pending,
}

impl McpServerSummary {
    /// Harness-loaded servers among tool rows, minus `disabled`; None if none reported.
    pub fn loaded(rows: &[crate::store::ToolRow]) -> Option<Vec<Self>> {
        let servers: Vec<Self> = rows
            .iter()
            .filter_map(|row| {
                let name = row.id.strip_prefix("mcp:")?.to_owned();
                let status = match row.status.as_deref()? {
                    "disabled" => return None,
                    "connected" => McpServerStatus::Connected,
                    "pending" => McpServerStatus::Pending,
                    _ => McpServerStatus::Failed,
                };
                Some(Self { name, status })
            })
            .collect();
        (!servers.is_empty()).then_some(servers)
    }
}

/// The session's lane (cx-v9k2f), decided once by the daemon (`views::lane`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[schemars(transform = require_all)]
pub struct Lane {
    pub state: LaneState,
    /// Unix ms the state began; null when the daemon does not know.
    pub since: Option<u64>,
    /// The failed or lost turn's error text, secrets masked (`secret_scan`).
    pub error: Option<String>,
    /// Running prompt, else last reply line; masked (`secret_scan`).
    pub step: Option<String>,
    /// Title, else latest prompt; masked.
    pub title: Option<String>,
    /// Stall start (`turn.stalledSince`) of a `working` lane, which stays `working`.
    #[serde(default, rename = "stalledSince")]
    pub stalled_since: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum LaneState {
    Working,
    Input,
    Failed,
    Lost,
    Idle,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum MessageRole {
    Agent,
    User,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct LastMessage {
    pub role: MessageRole,
    pub text: String,
}

/// A `person_hold`: the folder and why no agent starts there.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct PersonHold {
    pub folder: String,
    pub reason: String,
}

/// The running turn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct TurnSummary {
    pub started_at: u64,
    pub client: String,
    pub prompt: String,
    pub turn_id: String,
    pub prompt_id: String,
    pub turn_seq: u64,
    /// Latest tool call's masked title (`hub/activity.rs`), else null.
    pub activity: Option<String>,
    /// Stall start: no call or model sign for `stalledTurnMs`, or a call 2 min past
    /// its bound (`hub/activity.rs`).
    pub stalled_since: Option<u64>,
    /// Oldest in-flight call (RFD 0179 idea 12).
    #[serde(default)]
    #[schemars(default)]
    pub wchan: Option<Wchan>,
}

/// `TurnSummary::wchan` (`hub/activity.rs`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct Wchan {
    pub tool_call_id: String,
    /// Its title, masked (`secret_scan`) and cut; null while untitled.
    pub title: Option<String>,
    /// When acpmux first saw it, ms since the epoch.
    pub started_at: u64,
    /// Declared `rawInput.timeout` (ms), if any.
    pub bound_ms: Option<u64>,
}

/// A prompt waiting for the running turn to end.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct QueuedPromptSummary {
    pub prompt_id: String,
    pub turn_id: String,
    pub client: String,
    pub prompt: String,
    pub queued_at: u64,
    /// Waits behind a failed turn until the queue is resumed.
    pub held: bool,
    /// Needs owner OK (`author.approval: "owner"`); skipped until `_acpmux/queue_approve`
    /// (`turnId`, `revision`) or `_acpmux/queue_decline`.
    #[serde(default)]
    pub awaiting_owner: bool,
    /// Approval version: 0, +1 per author edit.
    #[serde(default)]
    pub revision: u64,
    /// Agent message held by Stop (`hub/cancel.rs`) until the next person turn or resume.
    #[serde(default)]
    #[schemars(default)]
    pub held_by_stop: bool,
    /// `_acpmux/attachment` reads each by id.
    #[serde(default)]
    pub images: Vec<QueuedImage>,
    /// Sending agent (null: person); drawn as a received message, not a composer row.
    pub from_agent: Option<String>,
    /// Daemon-bound sender session, else null (`prompt_provenance.rs`
    /// `FROM_SESSION_ID`). Display only, never authority.
    pub from_session_id: Option<String>,
    /// Sender's harness family, for its icon; null if unknown (mesh relay).
    pub from_harness: Option<String>,
    /// Agent message's ask (`_meta.acpmux.class`, `prompt_class.rs`), default `result`.
    #[serde(default)]
    #[schemars(default)]
    pub class: Option<crate::prompt_class::PromptClass>,
    /// Shared-chat teammate who queued it (`person_message`, `author.rs`); only they
    /// act on it (`queue.not_author`). Kept across restart and edits.
    pub author: Option<QueuedAuthor>,
    /// acpmux's ask to resume a transiently failed subagent (`subagent_retry`,
    /// `hub/subagent_retry.rs`), drawn as such; an edit drops it.
    #[serde(default)]
    #[schemars(default)]
    pub subagent_retry: Option<QueuedSubagentRetry>,
    /// Inert sender provenance: a person-edited agent message (`editedBy`) or
    /// `unverified`; drawn when `fromAgent` is null. Display only, never authority.
    #[serde(default)]
    #[schemars(default)]
    pub provenance: Option<serde_json::Value>,
    /// acpmux's inbox notice (`inbox_notice`, `hub/inbox.rs`): `{kind, noticeId, threads}`, so
    /// an app draws its messages, not a person's prompt, even without its `queued` record.
    /// An edit drops it.
    #[serde(default)]
    #[schemars(default)]
    pub inbox_notice: Option<Value>,
    /// Queuer by provenance (`hub/queue_origin.rs`): `person`, `agent` (agent message or
    /// its notice) or `acpmux` (digest, subagent resume, continuation), drawn apart with
    /// no person actions.
    #[serde(default)]
    #[schemars(default)]
    pub origin: Option<crate::hub::queue_origin::QueueOrigin>,
}

/// Target of a queued subagent resume.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct QueuedSubagentRetry {
    /// The Agent tool's id for it, which the agent resumes it by.
    pub agent_id: String,
    /// Its task or name, when acpmux knew one.
    pub name: Option<String>,
    /// The transient error it failed on.
    pub error: Option<String>,
}

/// The person who queued a prompt in a shared chat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all_but_avatar)]
pub struct QueuedAuthor {
    /// `tailnet:<login>`, `user_…` or `guest:<share>.<guest>`.
    pub id: String,
    pub name: String,
    /// Profile picture (`fromAvatar`, `https://`), if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar: Option<String>,
}

/// [`require_all`], but a [`QueuedAuthor`]'s `avatar` may be left out.
fn require_all_but_avatar(schema: &mut schemars::Schema) {
    require_all(schema);
    if let Some(Value::Array(required)) =
        schema.as_object_mut().and_then(|object| object.get_mut("required"))
    {
        required.retain(|name| name != "avatar");
    }
}

/// An image a queued prompt sends.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all_but_source)]
pub struct QueuedImage {
    /// SHA-256 hex; `_acpmux/attachment` and `_acpmux/queue_edit` use it.
    pub id: String,
    pub mime_type: String,
    /// Its file name, when the client gave one.
    pub name: Option<String>,
    /// Source app `{name, bundleId?, site?}`, if named.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub source: Option<Value>,
}

/// ``require_all`` minus `source`, off the wire when unnamed.
fn require_all_but_source(schema: &mut schemars::Schema) {
    require_all(schema);
    if let Some(Value::Array(required)) =
        schema.as_object_mut().and_then(|object| object.get_mut("required"))
    {
        required.retain(|name| name != "source");
    }
}

/// What limits the session's agent as far as acpmux can tell.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[schemars(transform = require_all)]
pub struct Enforcement {
    /// Session or daemon policy, or `unknown`.
    pub policy: String,
    /// Always `native_policy`.
    pub label: String,
    pub isolation: super::permission::Isolation,
    pub detail: String,
}

/// Last turn outcome; missing keys absent.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct LastTurn {
    pub turn_id: Option<String>,
    pub prompt_id: Option<String>,
    /// `completed`, `failed`, `cancelled`, or `capacity` (`hub/auto_resume.rs` continues).
    pub status: Option<String>,
    /// When a `capacity` turn's continuation runs, while it waits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held_until: Option<u64>,
    pub stop_reason: Option<String>,
    pub error_text: Option<String>,
    pub error_source: Option<String>,
    /// Why a turn ended without an answer, e.g. `outcome_unknown`.
    pub detail: Option<String>,
    /// `recovery.rs` kind: disk.full, disk.low, peer.unreachable, daemon.restarting,
    /// spawn.failed, agent.exited, auth.signed_out, auth.expired; unknown: plain error.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_kind: Option<String>,
    /// One sentence saying what to do about the failure.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<ErrorDetails>,
    pub ended_at: u64,
}

/// `errorKind` facts, applicable keys only.
#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ErrorDetails {
    /// The folder whose disk is full or low.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub free_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_bytes: Option<u64>,
    /// The peer, by its name in `acpmux host ls`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// When the peer last answered (RFC 3339).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen_at: Option<String>,
    /// The program that could not start.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signal: Option<String>,
    /// In the durable outbox until peer returns.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queued: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
}

/// Capacity wait (`hub/capacity_wait.rs`: overload, empty pool, rate limit) that
/// acpmux resumes. Draw it calmly ("Waiting for capacity"), not as
/// failure; `error` goes in details.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct CapacityWait {
    /// `capacity` or `rate_limit`.
    pub reason: RetryReason,
    /// Resume time (ms); absent while undecided.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub resumes_at: Option<u64>,
    /// The cut turn the wait continues, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub turn_id: Option<String>,
    /// Since when it waits (epoch ms): the cut turn's end.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub since: Option<u64>,
    /// Raw error, ≤600 chars; details only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub error: Option<String>,
}

/// Auto-retry (`hub/auto_resume.rs`): `attempt`/`of` at `nextAt`,
/// `promptId~resume-<attempt>` for `turnId`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct RetrySummary {
    pub attempt: u64,
    pub of: u64,
    pub reason: RetryReason,
    pub next_at: u64,
    pub prompt_id: String,
    pub turn_id: String,
}

/// Why a turn is retried (`hub::turn_errors::resume_cause`): no capacity (HTTP 503/529,
/// no free account), `rate_limit` (429; holds until reset, `hub/rate_hold.rs`), dropped
/// connection, agent died, `context` (compact, continue), `disk` full (waits).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum RetryReason {
    Capacity,
    RateLimit,
    Transport,
    AgentExited,
    Context,
    Disk,
}

impl RetryReason {
    /// The reason `resume_cause` names, if it is one.
    pub fn from_cause(cause: &str) -> Option<Self> {
        match cause {
            "capacity" => Some(Self::Capacity),
            "rate_limit" => Some(Self::RateLimit),
            "transport" => Some(Self::Transport),
            "agent_exited" => Some(Self::AgentExited),
            "context" => Some(Self::Context),
            "disk" => Some(Self::Disk),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Capacity => "capacity",
            Self::RateLimit => "rate_limit",
            Self::Transport => "transport",
            Self::AgentExited => "agent_exited",
            Self::Context => "context",
            Self::Disk => "disk",
        }
    }
}

/// `acpmux retry`: rerun failed turn (`hub/auto_resume/retry_turn.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct RetryParams {
    /// The chat's id, name or unique prefix.
    pub session_id: String,
    /// Subagent (id or agent id) to resume (`hub/subagent_retry_manual.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
}

/// Retry reply: `promptId` (`P~resume-n`, or `subagent-retry-<tool>-<attempt>-<ms>`)
/// and its turn.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct RetryResult {
    pub prompt_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub kind: RetryKind,
}

/// What `_acpmux/retry` retried: the chat's own turn, or one of its subagents.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum RetryKind {
    Turn,
    Subagent,
}

/// Also the page fields of `_acpmux/watch` (`hub::session_pages`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct SessionsParams {
    /// Include tool inventories explicitly; default census rows omit them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_tools: Option<bool>,
    /// `_acpmux/sessions` only: refresh `usageStats` first (1 read/5 s, waits ≤750 ms); else
    /// last read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<bool>,
    /// Page size, at least 1. Without it the reply is the whole list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub limit: Option<u64>,
    /// A previous reply's `nextCursor`: the page starts after that session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    /// No watch: this peer's sessions (e.g. `huge-blue`); empty: all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// No watch: `running`, `ready`, `idle`, `waiting` or `closed`; empty: all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    /// `_acpmux/sessions` only: exclude peer sessions before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_only: Option<bool>,
    /// No watch: first drop side (`side`) and agent-started (`spawnedBy`,
    /// `startedBy`) chats; `session-list-top-level-v1`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_level_only: Option<bool>,
    /// `sessionId`: stable full-scan order.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_by: Option<String>,
    /// `_acpmux/sessions` only: exclude these statuses before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclude_status: Option<Vec<String>>,
    /// No watch: local and peer sessions pending a permission or question; unpaced,
    /// unpaged, sole filter; `session-list-pending-v1`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_only: Option<bool>,
}

/// Session Info Usage; `session-usage-v1`
#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct UsageParams {
    /// Held `digest`: unchanged stats reply `{digest, unchanged: true}`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known: Option<String>,
}

#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct UsageResult {
    /// Equal digest, equal `usage` per run.
    pub digest: String,
    /// `usageStats` by row `sessionId`, local and peer chats; absent with `unchanged`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<std::collections::BTreeMap<String, UsageStats>>,
    /// `known` is `digest`: the client's stats stand.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unchanged: Option<bool>,
}

#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionsResult {
    /// Local and peer sessions, newest first, then by `sessionId`.
    pub sessions: Vec<SessionSummary>,
    /// With `limit`: next cursor, null at end.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<Option<String>>,
    /// Watch position (`hub/row_log.rs`); later `session_changed` raise `listSeq`; replace
    /// a row only if not lower.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_seq: Option<u64>,
    /// With `listSeq`: this daemon run's id for list positions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_epoch: Option<String>,
    /// `afterSeq` delta: changed `sessions`, removed `gone`; rest stand.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follow: Option<bool>,
    /// With `follow`: page full; follow again from `listSeq`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub more: Option<bool>,
    /// With `follow`: the rows that went since `afterSeq`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gone: Option<Vec<GoneRow>>,
    /// `afterSeq` unfollowable (other daemon run or too old): first page; drop held rows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset: Option<bool>,
}

/// A row that left the list since a follow's cursor.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct GoneRow {
    pub session_id: String,
    /// The peer a remote session ran on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
}

/// A purged session: only its id is left.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PurgedSession {
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(untagged)]
pub enum ChangedSession {
    Summary(Box<SessionSummary>),
    Purged(PurgedSession),
}

/// To watchers: new summary (id if purged), `kind`, log record.
#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionChanged {
    pub session_id: String,
    pub session: ChangedSession,
    /// The record kind, or `queue`, `permission_resolved` or `purged`.
    pub kind: String,
    pub record_kind: String,
    pub seq: u64,
    /// The peer a remote session runs on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// Position (`hub/row_log.rs`); `afterSeq` is the highest applied.
    pub list_seq: u64,
    /// Patch connections (`_meta.acpmux.sessionChangedDelta`): the chat's row number,
    /// base of its next `_acpmux/session_patch`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub row_seq: Option<u64>,
}

/// Replaces `session_changed` for `sessionChangedDelta` holders of the row
/// (`server/session_patch.rs`): RFC 7386 patch, `baseRowSeq` to `rowSeq`;
/// `{"$splice": [from, keep, items]}` is `held[from..from + keep]` then `items`.
#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionPatch {
    pub session_id: String,
    /// A peer's chat: the id its row has here.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub qualified_session_id: Option<String>,
    pub patch: Value,
    pub row_seq: u64,
    pub base_row_seq: u64,
    /// As `session_changed`'s.
    pub kind: String,
    pub record_kind: String,
    pub seq: u64,
    /// The peer a remote session runs on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    pub list_seq: u64,
}

/// Batch for `peerRowBatches` watchers: `count` of `peer`'s rows changed/left,
/// consecutive in (`afterSeq`, `listSeq`]. Read via `_acpmux/watch {afterSeq,
/// listEpoch}`; keep cursor ≤ `afterSeq` till list or follow hits `listSeq`.
#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PeerRowsChanged {
    pub peer: String,
    pub count: u64,
    pub after_seq: u64,
    pub list_seq: u64,
}
