//! Session shapes: `_acpmux/sessions` and `_acpmux/session_changed`.

use std::collections::BTreeMap;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::require_all;

/// `acp.session.fork`: a completed-turn, live, or before-prompt fork.
/// Before-prompt requests require requestId and omit both throughSeq and live.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct ForkParams {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub through_seq: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub live: Option<bool>,
    /// Recorded prompt identity, nonempty and at most 512 UTF-8 bytes. Claude/Codex only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before_prompt_id: Option<String>,
    /// Persisted retry identity, nonempty and at most 512 UTF-8 bytes; scoped to the source.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// The caller's name for this fork while it is made, at most 128 bytes: `_acpmux/kill` with
    /// `cancelFork` and this token stops it, or takes it back once made (`hub/fork_cancel.rs`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancel_token: Option<String>,
    /// With `live`: the harness the fork runs on, carrying the conversation over (a model switch).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// The model the fork starts on, at most 256 bytes: with `harness` that harness's, else the
    /// chat's own harness's (set before the reply, or the fork is refused and removed).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// With `live`: fork one of the chat's subagents into a chat of its own, from the subagent's
    /// own conversation, not the chat's (`hub/fork_subagent.rs`). The id `_meta.acpmux.subagents`
    /// names it by, or its `agentId` (a Claude agent's id; a Codex child's thread id is its id).
    /// A Claude Code or Codex chat only; a running subagent forks through its last settled step.
    /// Capability `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
    /// With `live`: the permission mode the fork starts in, one of the modes the chat's harness
    /// lists (`modes.availableModes`); another is refused. Capability `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(rename = "_meta", skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}

/// One session as every list shows it (`Hub::session_summary`). A peer's
/// session arrives as the peer daemon's own summary plus `peer`, with
/// `status` `unreachable` while the peer is gone; a peer on an older
/// acpmux may lack newer fields, so nullable ones are optional here.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub session_id: String,
    pub name: String,
    /// The session's spoken handle, independent of its task name and ids. Older peers omit it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// The name every human-visible surface shows for it (tab, sidebar row, lists, chat header,
    /// notices, a message's sender): its handle when one was given (`acpmux rename @ Mango
    /// --handle`), absent otherwise (a derived handle is no name a person chose; show `name`).
    /// Its former names and handles are `formerNames` ("Mango (fka claude-sr2-coord-old)").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub display_name: Option<String>,
    /// The icon it set (`session_icon.rs`), drawn like a harness `iconSpec`; absent draws the
    /// harness mark.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub icon: Option<crate::session_icon::SessionIcon>,
    /// Someone gave `name` (at the start, a fork's or a rename), not the daemon's `HARNESS-N`
    /// default. Absent otherwise, from a session named before it was kept, and from a peer on an
    /// older acpmux.
    // Listed even when false, so every row lists the same keys (`hub/mesh_book.rs` `ROW_KEYS`).
    #[serde(default)]
    #[schemars(default)]
    pub name_given: bool,
    /// The names it had before its renames, oldest first: each still names it where no session
    /// has it as its current name. Absent when it was never renamed, and from an older acpmux.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(default)]
    pub former_names: Vec<String>,
    pub harness: String,
    pub family: Option<String>,
    /// Lossy when the path is not UTF-8.
    pub cwd: String,
    /// `idle`, `ready`, `running`, `waiting`, `disconnected` or `closed`;
    /// a peer's session also `unreachable`.
    pub status: String,
    /// Effective liveness: `stopping` while a Stop waits for its turn to end, `stuck` after three classified harness failures, else `status`.
    #[serde(default)]
    #[schemars(default)]
    pub state: String,
    #[serde(default)]
    #[schemars(default)]
    pub stuck_reason: Option<crate::session_liveness::StuckReason>,
    /// Unix milliseconds when the third failure established stuck. Omitted for peers.
    #[serde(default)]
    #[schemars(default)]
    pub stuck_since: Option<u64>,
    /// Last classified error, redacted and bounded. Omitted for peers.
    #[serde(default)]
    #[schemars(default)]
    pub stuck_error: Option<String>,
    /// A live repeated-tool episode (`hub/loop_detector.rs`), if this turn is looping.
    /// Additive so older clients and peers can omit it.
    #[serde(default)]
    #[schemars(default)]
    pub loop_episode: Option<LoopEpisodeSummary>,
    /// Unix milliseconds when its harness first refused a command because the harness's own
    /// sandbox did not start (`hub/harness_sandbox.rs`). Omitted for peers.
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_failed: Option<u64>,
    /// Whether its harness refuses commands now for that reason; a completed command or a new
    /// harness process ends it (`hub/harness_sandbox.rs`). Omitted for peers.
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_failing: bool,
    /// The refused operation, redacted and bounded; cleared on recovery.
    #[serde(default)]
    #[schemars(default)]
    pub harness_sandbox_error: Option<String>,
    pub agent_session_id: Option<String>,
    /// The chat's earlier native ids, oldest first (`SessionMeta::retired_agent_session_ids`):
    /// a Codex chat's earlier roots, which its older records still name, so a client folding
    /// them never reads one as a subagent. Absent when none, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(default)]
    pub retired_agent_session_ids: Vec<String>,
    pub created_at: u64,
    pub updated_at: u64,
    pub last_seq: u64,
    /// The seq of its newest transcript record (`hub/paging.rs` `is_transcript`): unlike
    /// `updatedAt` and `lastSeq`, bookkeeping (an agent start's `agent_start_waiting`, usage,
    /// git, process counts) never moves it, so a client that keeps a chat's newest page reads it
    /// again only when this passes the value it read at. An upper bound after a hard stop.
    /// Absent from a peer on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub transcript_seq: u64,
    pub event_count: u64,
    pub turn_count: u64,
    pub parent_id: Option<String>,
    /// Where a fork branched off its parent.
    pub fork_seq: Option<u64>,
    /// Whether the chat forks, and edits, through any completed turn, not only its latest: its
    /// harness cuts a conversation at a turn (Claude Code and Codex, `config::turn_cut`), whatever
    /// family name its profile carries. Absent when unknown (the configuration was being written
    /// as the summary was built) and from a peer on an older acpmux: a client then falls back to
    /// the family, never reads absence as false.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub forks_any_turn: Option<bool>,
    /// The session whose agent started this one, kept only while that parent
    /// is listed and is a root itself: one level, for lists that fold one level.
    /// `parent` without those rules, else an older client's `spawnedBy` tag.
    pub spawned_by: Option<String>,
    /// The session whose agent started this one (`acpmux new` in its shell, or its
    /// `start_session` tool), recorded at creation from the proven caller; null for a
    /// session a person or the app started. Not the fork parent (`parentId`). Absent
    /// from a peer on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub parent: Option<String>,
    /// The root of its lineage tree: the first ancestor no agent started; its own
    /// id for a root. Absent from a peer on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub root: String,
    /// The parent's tool call that started it, when acpmux could tell.
    #[serde(default)]
    #[schemars(default)]
    pub spawn_tool_call_id: Option<String>,
    /// Who created it (`hub/created_by.rs`): `{kind: "person"|"agent"|"script", workspace?,
    /// session?}`, decided by the daemon from the connection, never from a request value.
    /// Null for a fork, a moved-in session and one saved before it existed; absent from a
    /// peer on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub created_by: Option<crate::store::CreatedBy>,
    /// A one-shot session purged when the connection that made it closes (`acpmux run
    /// --ephemeral`, `acpmux exec`, a probe; `server/ephemeral.rs`). Background work: a client
    /// never draws it as a sidebar row of its own (`lane.requiresOpen`). Absent when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub ephemeral: bool,
    /// The pull request URLs its `gh pr create` calls printed, oldest first;
    /// absent from a peer on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub pull_requests: Vec<String>,
    /// Its taint letters, sorted (RFD 0179 idea 11, `hub/taint.rs`): `A` it ran an admin merge
    /// (`gh pr merge --admin`), `O` it overrode a guard (`GUARD_OVERRIDE=`, `LAND_JUDGE_OVERRIDE=`),
    /// `R` it forced a rerun (`gh run rerun --force`). Kept for the session's life, so a report
    /// about it says it ran something unusual; empty, and absent from a peer on an older acpmux,
    /// when it did none.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    #[schemars(default)]
    pub taint: String,
    /// The session whose agent started this one with its `start_session`
    /// tool (`hub/subsessions.rs`); null for a session a person or client
    /// started. Kept when the parent is closed or gone, so a client draws
    /// the tree from these links at any depth.
    pub started_by: Option<String>,
    /// Its name among its parent's sub-sessions; null for a root.
    pub short_name: Option<String>,
    /// Its lineage depth (`parent`): 0 for a root session, 1 for the sessions
    /// its agent started, and so on.
    pub depth: u32,
    /// Its sub-sessions that are not closed.
    pub children: u32,
    pub title: Option<String>,
    /// Who supplied `title`: `prompt` is the first-prompt fallback, while
    /// `harness`, `generated` and `adopted` are real chat titles. Older peers
    /// may omit this field.
    #[serde(default)]
    #[schemars(default)]
    pub title_source: Option<String>,
    pub last_prompt: Option<String>,
    pub preview: Option<String>,
    /// One sidebar line; null before the first prompt.
    pub last_message: Option<LastMessage>,
    /// The plan the person last approved in this chat (`hub/plan_build.rs`), which the pane keeps
    /// in sight while the agent builds it. Absent until one, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub approved_plan: Option<crate::store::ApprovedPlan>,
    pub queued: u64,
    /// Its composer holds typed text not sent yet (`composerDraft`, non-blank): an app update
    /// that installs when idle (`updates.installWhenIdle`) waits for it. Absent otherwise, and from
    /// a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub has_draft: bool,
    /// A person pinned it (`_acpmux/pin`), on any of their replicas (`hub/synced.rs`). Absent
    /// otherwise, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub pinned: bool,
    /// Work runs below it with no turn open: a background subagent, a harness background process,
    /// or a sub-session at work (what keeps the idle pass from ending it, `hub/idle.rs`). An app
    /// update that installs when idle waits for it. Absent otherwise, and from a peer on an older
    /// acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub working_below: bool,
    /// What the chat costs its machine now, versioned (`v`): `resident` (a harness runs),
    /// `busy` (a turn runs), `hibernatedAt`, and the idle `policy` with this chat's
    /// period (`hub/residency.rs`, `acpmux_list_types::residency`). A cap counts every resident
    /// chat. Absent from a peer on an older acpmux: unknown, not idle.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub residency: Option<Value>,
    /// A turn failed: the prompts behind it wait for a client to resume them.
    pub queue_paused: bool,
    /// A daemon start holds what this chat queued until a person opens it: its folder is guarded
    /// (`hub/protected_hold.rs`). `session resume` names it and NOW says why the queue does not
    /// drain. Absent otherwise, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub person_hold: Option<PersonHold>,
    /// The account's rate limit holds every turn of this chat until this time (Unix ms): what
    /// comes in queues and goes in as one turn at the reset (`hub/rate_hold.rs`). `acpmux ls` shows
    /// "rate-limited until HH:MMZ". Absent otherwise, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub rate_limited_until: Option<u64>,
    /// Since when (Unix ms) this chat is parked on the rate limit: six turns in a row failed on
    /// it, or Stop came while the limit had it, so it starts nothing by itself until `acpmux
    /// retry` or the person's own prompt (`hub/rate_hold.rs`). Absent otherwise, and from a peer
    /// on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub rate_limit_parked: Option<u64>,
    /// A sub-session whose queued prompt waits for a free run slot of its parent: the parent
    /// runs as many sub-sessions as its `maxRunning` allows (`hub/subsession_runs.rs`). Absent
    /// otherwise, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub waits_for_slot: bool,
    /// Its agent is being started (a start, a wake or a mode change holds the session's spawn
    /// lease, as `stop --if-idle` reads it): a daemon restart now ends that start, so an update
    /// waits on it as on a turn. Always sent, so a row without it is from an older acpmux,
    /// which an update reads by its row's age instead.
    #[serde(default)]
    #[schemars(default)]
    pub starting: bool,
    /// It holds its owner's launch credential (`agent_credentials.rs`) while its agent is
    /// hibernated, so the credential is in this daemon's memory and nowhere else: a daemon restart
    /// now loses it, and the chat's next start runs without it. `acpmux session wake` starts the
    /// agent, whose env then carries the credential across the restart; a machine update does that
    /// before it restarts this daemon. Says only that one is held, never its name or value. Absent
    /// otherwise, and from an older acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub credential_only_here: bool,
    /// Being moved to another daemon; it takes no prompt meanwhile.
    pub moving: bool,
    /// Moved to another daemon (`acpmux session move`): where it runs now,
    /// `{host?, sessionId, cwd?, branch?, commit?}`. It never runs here again. Absent otherwise,
    /// and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub moved_to: Option<Value>,
    /// The family of a conversation another app runs that this chat only shows; null otherwise.
    pub watching: Option<String>,
    /// The agent takes a prompt mid-turn.
    pub steering: bool,
    /// `_acpmux/process/background` (Ctrl-B) moves its foreground work: its
    /// harness is Claude Code (claude-stdio), whatever the harness's name.
    /// Clients offer Ctrl-B from this, not from `harness`.
    pub backgrounds_work: bool,
    pub turn: Option<TurnSummary>,
    pub queue: Vec<QueuedPromptSummary>,
    pub pending_permissions: u64,
    /// What it waits on the person for: `question` (an agent question), `permission`,
    /// `secret` (a private card asking a secret's value), `elevation` (a card asking the
    /// password to run one command as root) or `mcp_connect` (a card asking to connect an MCP
    /// server); null while it waits on nothing. A `waiting` status always has one. Only the
    /// person allows a permission or answers a card.
    pub waiting_on: Option<String>,
    /// The first prompt of the question it waits on, cut to 120 characters.
    pub waiting_prompt: Option<String>,
    /// Since when it waits on the person (`lane`); null while it does not.
    pub input_since: Option<u64>,
    #[schemars(with = "Option<String>")]
    pub current_mode_id: Value,
    pub model: Option<String>,
    /// The harness's current reasoning effort, when it reports one.
    /// Additive for older clients and peers.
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
    /// Turns that ended while no client showed the chat, since a person last showed it
    /// (`hub/seen.rs`): the sidebar's count. Absent from a peer on an older acpmux.
    #[serde(default)]
    pub unread_turns: u64,
    /// The log seq the person had seen when they last stopped showing the chat: a client
    /// opening it while `unreadTurns` is above 0 draws "New since you looked" after it.
    pub seen_seq: Option<u64>,
    /// The person's return to the chat while they stay on it (`hub/seen.rs`): `since` and the
    /// `turns` that ended unseen. A client opening the chat then draws "New since you looked" at
    /// `since`, also when its attach answers before its list read.
    pub last_return: Option<crate::store::LastReturn>,
    #[schemars(with = "Option<LastTurn>")]
    pub last_turn: Option<Value>,
    /// The automatic retry of its failed last turn that waits (`hub/auto_resume.rs`); null
    /// when none waits.
    pub retry: Option<RetrySummary>,
    /// Its last turn failed on an error an automatic retry answers, and whether, and when, it
    /// is retried is not settled yet: `retry` is about to be set or stay null, or the retry is
    /// starting or runs (`hub/auto_resume.rs`). `_acpmux/wait` answers for that turn once it is
    /// settled. Absent otherwise, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[schemars(default)]
    pub retry_deciding: bool,
    /// It waits for capacity and goes on by itself (`hub/capacity_wait.rs`). Absent otherwise,
    /// and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub capacity_wait: Option<CapacityWait>,
    /// Attached clients.
    pub attached: u64,
    /// Some attached client shows the chat.
    pub shown: bool,
    /// The chat's tools (`hub/tools.rs`), present on per-session reads and attachments.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tools: Option<Vec<ToolSummary>>,
    /// `_acpmux/set_tools` can change them; omitted from census rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tools_mutable: Option<bool>,
    /// The MCP servers the harness says it loaded, from its own report (Claude
    /// Code's system/init); null when it reports none (every ACP harness).
    pub mcp_servers: Option<Vec<McpServerSummary>>,
    /// The status dot every client draws (`status_indicator`); null for none.
    pub indicator: Option<Indicator>,
    /// What it is doing and since when (`views::lane`); null for a closed session.
    pub lane: Option<Lane>,
    /// An optional controller/daemon lifecycle receipt. It is absent until a
    /// producer supplies a validated receipt; clients must not infer one from
    /// status or placement fields.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lifecycle_receipt: Option<LifecycleReceipt>,
    /// The peer daemon a remote session runs on; absent for this daemon's own.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// What its harness spends and holds, from the harness's own records
    /// (`usage_stats.rs`); absent until a Claude Code or Codex chat's records
    /// are found, for any other harness, and from a peer on an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_stats: Option<UsageStats>,
    /// Incremental wall-time and token attribution for the chat. This is seeded by a detail or
    /// attach read and omitted from census rows until then (`hub/time_breakdown.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub time_breakdown: Option<crate::time_breakdown::TimeBreakdown>,
    /// The composer footer's status dot and quiet metadata, decided from this row's own fields
    /// (`protocol/composer_status.rs`); set on the row after it is built, and again by this
    /// daemon on a peer's row (with `peer`). Whole on a read with tools (attach, info, the
    /// attached chat's `session_changed`); a census row carries it only with an item or a live
    /// fact, and without the facts that repeat its own fields (`composer_status::census`).
    /// Absent from an older acpmux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub composer_status: Option<super::composer_status::ComposerStatus>,
}

/// The bounded diagnosis shown beside a looping chat. The daemon emits one event when this
/// becomes active and another when progress clears it; the summary lets a newly attached client
/// render the current state without replaying the transcript.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct LoopEpisodeSummary {
    pub episode_id: u64,
    pub since: u64,
    pub count: u32,
    pub diagnosis: String,
    pub hint: String,
}

/// A chat's spend and context as its harness recorded them (`usage_stats.rs`):
/// Claude Code's transcript and its subagents' (their spend is the chat's), or
/// Codex's rollout. Read from where the last read ended: by a session list
/// that asks (`usage: true`) or an info read, at most every 5 s, and by each
/// turn's end for its own chat, recorded then as a mux `usage_stats` record.
/// A value that could not be read is null, never 0: a count is null while
/// the reads have not covered the whole last day (a first read cut short
/// before it, a backlog not read yet, a file that could not be read).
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
    /// The cap, when `autocompact` is `capped` and its value is known (Claude
    /// Code's `--autocompact`, `CLAUDE_CODE_AUTO_COMPACT_WINDOW`,
    /// `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` of a known window, `autoCompactWindow`;
    /// Codex's `model_auto_compact_token_limit`); null otherwise.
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
    /// Tokens of the last 24 hours, subagents' included: input, output, cache
    /// read and cache write.
    #[serde(rename = "tokens24h")]
    pub tokens24h: Option<u64>,
    #[serde(rename = "tokensByModel1h")]
    pub tokens_by_model1h: Option<BTreeMap<String, u64>>,
    /// Cache-read prompt tokens by call model in the rolling last hour.
    #[serde(rename = "cacheReadByModel1h")]
    pub cache_read_by_model1h: Option<BTreeMap<String, u64>>,
    /// Tokens per call model in the completed UTC hour preceding the hour of updatedAt.
    pub tokens_by_model_previous_utc_hour: Option<BTreeMap<String, u64>>,
    /// Cache-read prompt tokens by call model in the completed UTC hour preceding updatedAt.
    #[serde(rename = "cacheReadByModelPreviousUtcHour")]
    pub cache_read_by_model_previous_utc_hour: Option<BTreeMap<String, u64>>,
    /// Those tokens at the model catalog's list prices, USD; null when no model
    /// they ran on has a price, or when `tokens24h` is null.
    #[serde(rename = "costUsd24h")]
    pub cost_usd24h: Option<f64>,
    /// Model calls of the last 24 hours, subagents' included.
    #[serde(rename = "calls24h")]
    pub calls24h: Option<u64>,
    /// Of those calls' prompt tokens (input, cache read and cache write), the share the prompt
    /// cache served (0 to 1); null with no calls or when the day is not read whole.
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
    /// Not known: its argv is not this daemon's, or a value or file it reads could not be read.
    Unknown,
}

/// A durable lifecycle fact supplied by an explicit producer. This contract
/// is intentionally optional and opaque to the session sidebar until a
/// producer wires it to a real controller receipt.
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
    /// The servers among a chat's tool rows that its harness reported
    /// loaded; one the user's own config turned off (`disabled`) was not.
    /// None when the harness reported no server.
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
    /// What the session is doing now, one line: the running turn's prompt,
    /// else the agent's last reply line, secrets masked (`secret_scan`).
    pub step: Option<String>,
    /// The session's title, else its latest prompt, one line, secrets masked
    /// (`secret_scan`).
    pub title: Option<String>,
    /// A `working` lane that has stalled: since when its turn has had no tool
    /// call in flight and no sign of its model (`turn.stalledSince`); null
    /// otherwise. The state stays `working`, so a client that reads only it
    /// is unchanged.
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

/// What a daemon start holds for a person (`SessionSummary::person_hold`): the chat's folder and
/// why an agent does not start there unasked.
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
    /// What the turn does right now: its latest tool call's title, masked
    /// (`secret_scan`); null until it calls one (`hub/activity.rs`).
    pub activity: Option<String>,
    /// Since when it has stalled: no tool call in flight and no sign of its
    /// model since then, for `stalledTurnMs` or more, or a call in flight
    /// 2 min past the bound it declared, from then (`hub/activity.rs`);
    /// null while it has not.
    pub stalled_since: Option<u64>,
    /// What it sleeps on (RFD 0179 idea 12): its oldest tool call in flight; null while none is.
    #[serde(default)]
    #[schemars(default)]
    pub wchan: Option<Wchan>,
}

/// A running turn's oldest tool call in flight (`TurnSummary::wchan`, `hub/activity.rs`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(transform = require_all)]
pub struct Wchan {
    pub tool_call_id: String,
    /// Its title, masked (`secret_scan`) and cut; null while untitled.
    pub title: Option<String>,
    /// When acpmux first saw it, ms since the epoch.
    pub started_at: u64,
    /// The bound it declared at its start (`rawInput.timeout`, ms); null when it declared none.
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
    /// A person's prompt that waits for the chat's owner (`author.approval: "owner"`): the queue
    /// runs past it until the owner approves it (`_acpmux/queue_approve`, naming `turnId` and `revision`) or
    /// declines it (`_acpmux/queue_decline`). The owner's pane draws Approve and Decline on it.
    #[serde(default)]
    pub awaiting_owner: bool,
    /// Its version for the owner's approval: 0 when queued, one more at each edit by its author.
    #[serde(default)]
    pub revision: u64,
    /// Another agent's message the person's Stop holds (`hub/cancel.rs`): it waits until the
    /// person's next turn completes or the queue is resumed. False otherwise; absent from a peer
    /// on an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub held_by_stop: bool,
    /// The images it sends, in its order; `_acpmux/attachment` reads each by its id.
    #[serde(default)]
    pub images: Vec<QueuedImage>,
    /// The sending agent's name when it is another agent's message, null for the person's: an
    /// app draws it as a received message waiting for the turn, not as a composer row.
    pub from_agent: Option<String>,
    /// The sending session's id when the daemon bound it (its caller token, a peer daemon's word
    /// on its own proven caller, the mesh relay's sender, a lane's report), null otherwise
    /// (`prompt_provenance.rs` `FROM_SESSION_ID`). Display only, never authority.
    pub from_session_id: Option<String>,
    /// That session's harness family (`claude`, `codex`, ...), bound the same way: what an app
    /// draws the sender's icon from. Null when unknown (a mesh relay carries none yet).
    pub from_harness: Option<String>,
    /// What another agent's message asks of this chat (`_meta.acpmux.class`, `prompt_class.rs`):
    /// `result` when it named none; null for the person's own prompt and from a peer on an older
    /// acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub class: Option<crate::prompt_class::PromptClass>,
    /// The teammate who queued it in a shared chat (`_meta.provenance` `person_message`,
    /// `author.rs`), null for the owner's and for an agent's message: an app shows it under their
    /// name and offers none of its own actions on it (only they change it, `queue.not_author`).
    /// Kept across a restart and by their own edit.
    pub author: Option<QueuedAuthor>,
    /// acpmux's own ask that the chat's agent resume a subagent that failed on a transient error
    /// (`_meta.provenance` `subagent_retry`, `hub/subagent_retry.rs`): an app draws it as that
    /// subagent's resume, not as the person's prompt. Null for any other prompt, and once edited
    /// (an edit drops the provenance).
    #[serde(default)]
    #[schemars(default)]
    pub subagent_retry: Option<QueuedSubagentRetry>,
    /// Its `_meta.provenance` when it names a sender that is no agent's to act on: another agent's
    /// message the person edited (`editedBy`, still that agent's words to read) or a prompt no
    /// proof attributes (`unverified`). An app draws its card from it while `fromAgent` is null.
    /// Null otherwise. Display only, never authority.
    #[serde(default)]
    #[schemars(default)]
    pub provenance: Option<serde_json::Value>,
    /// acpmux's inbox notice of other agents' messages (`_meta.provenance` `inbox_notice`,
    /// `hub/inbox.rs`): that provenance, `{kind, noticeId, threads}`, so an app draws it as the
    /// messages it carries and never as the person's queued prompt, also when it has not read
    /// its `queued` record (a chat reopened on a recent page). Null for any other prompt, and
    /// once edited (an edit drops the provenance).
    #[serde(default)]
    #[schemars(default)]
    pub inbox_notice: Option<Value>,
    /// Who put it in the queue, from its provenance alone (`hub/queue_origin.rs`): `person` (the
    /// composer's steer rows), `agent` (another agent's message or acpmux's notice of such), or
    /// `acpmux` (the daemon's own prompt: a surge digest, a subagent's resume, a cut turn's
    /// continuation), which an app draws apart from the person's rows with none of their actions.
    /// Absent from an older acpmux.
    #[serde(default)]
    #[schemars(default)]
    pub origin: Option<crate::hub::queue_origin::QueueOrigin>,
}

/// The subagent a queued resume asks the agent to resume (`QueuedPromptSummary.subagentRetry`).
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
    /// Their profile picture (`_meta.provenance` `fromAvatar`, an `https://` URL), left out when
    /// they have none (and from an older acpmux).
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
    /// The SHA-256 of its bytes (64 lowercase hex digits): `_acpmux/attachment {sessionId, id}`
    /// reads it, and `_acpmux/queue_edit` `update` `images` keeps it.
    pub id: String,
    pub mime_type: String,
    /// Its file name, when the client gave one.
    pub name: Option<String>,
    /// The app it came from (`{name, bundleId?, site?}`), as the prompt's display metadata named it. Absent otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub source: Option<Value>,
}

/// ``require_all`` for ``QueuedImage``, except `source`: it is left off the wire when the prompt
/// named none, as for every image queued before acpmux kept it.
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
    /// The acpmux permission policy (the session's own, else the daemon
    /// default), or `unknown`.
    pub policy: String,
    /// Always `native_policy`.
    pub label: String,
    pub isolation: super::permission::Isolation,
    pub detail: String,
}

/// The outcome of the session's last turn. Keys the turn result lacked
/// are absent.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct LastTurn {
    pub turn_id: Option<String>,
    pub prompt_id: Option<String>,
    /// `completed`, `failed` or `cancelled`; on a session row, `capacity` for a failed turn a
    /// capacity error cut whose continuation acpmux waits for or runs (`hub/auto_resume.rs`).
    pub status: Option<String>,
    /// When a `capacity` turn's continuation runs, while it waits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held_until: Option<u64>,
    pub stop_reason: Option<String>,
    pub error_text: Option<String>,
    pub error_source: Option<String>,
    /// Why a turn ended without an answer, e.g. `outcome_unknown`.
    pub detail: Option<String>,
    /// What kind of failure a failed turn was (`recovery.rs`): `disk.full`, `disk.low`,
    /// `peer.unreachable`, `daemon.restarting`, `spawn.failed`, `agent.exited`,
    /// `auth.signed_out` or `auth.expired`. A client treats a kind it does not know as a plain
    /// error. The same key is on a request's error `data` and on the `turn_error` and
    /// `turn_result` records.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_kind: Option<String>,
    /// One sentence saying what to do about the failure.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<ErrorDetails>,
    pub ended_at: u64,
}

/// The facts of a typed failure (`errorKind`); only the keys that apply are present.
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
    /// The message is held in the durable outbox and goes when the peer or daemon is back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queued: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
}

/// A chat waiting for capacity (`hub/capacity_wait.rs`): a turn cut by an overloaded model, an
/// exhausted account pool or the account's rate limit, which acpmux continues by itself. A
/// client draws it as one calm state ("Waiting for capacity, about 40 s"; in a list "paused for
/// capacity, resumes ~22:41"), never as a failed turn, and keeps `error` for a details
/// disclosure.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct CapacityWait {
    /// `capacity` or `rate_limit`.
    pub reason: RetryReason,
    /// When it goes on (epoch ms); absent while the continuation is still being decided.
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
    /// The harness's raw error, cut to 600 characters, for a details disclosure only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(default)]
    pub error: Option<String>,
}

/// An automatic retry of a failed turn that waits (`hub/auto_resume.rs`): attempt `attempt`
/// of `of`, at `nextAt` (epoch ms). It sends the prompt `promptId~resume-<attempt>` in the same
/// session, for the cut turn `turnId`.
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

/// Why a turn is retried (`hub::turn_errors::resume_cause`): the provider or the gateway had no
/// capacity (HTTP 503 or 529, overloaded, no account free), the account hit its usage or rate
/// limit (`rate_limit`, HTTP 429: the chat holds every turn until the reset, `hub/rate_hold.rs`),
/// the connection dropped, the agent process died mid-turn, the chat outgrew its model's
/// context window (`context`: it is compacted, then continued at once), or the machine's disk
/// was full (`disk`: it goes on once space is free again).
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

/// `_acpmux/retry` (the Retry button, `acpmux retry`): retry the chat's failed last turn now,
/// in the same session (`hub/auto_resume/retry_turn.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct RetryParams {
    /// The chat's id, name or unique prefix.
    pub session_id: String,
    /// One of the chat's failed subagents to resume instead, by its id or agent id
    /// (`hub/subagent_retry_manual.rs`), never taken as the chat's own turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
}

/// What `_acpmux/retry` sent: the prompt `promptId` (for the chat's turn `P~resume-n`, the next
/// attempt of the failed prompt; for a subagent `subagent-retry-<tool>-<attempt>-<ms>`) and the turn
/// it started.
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
    /// `_acpmux/sessions` only: read each chat's usage from its harness's records first
    /// (`usageStats`; at most one read every 5 s, waited for at most 750 ms). Without it the
    /// rows carry what the last read found.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<bool>,
    /// Page size, at least 1. Without it the reply is the whole list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub limit: Option<u64>,
    /// A previous reply's `nextCursor`: the page starts after that session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions this acpmux peer owns
    /// (its name, e.g. `huge-blue`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions in this status
    /// (`running`, `ready`, `idle`, `waiting`, `closed`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    /// `_acpmux/sessions` only: exclude peer sessions before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): exclude side chats (a `side` tag) and
    /// sessions another chat's agent started (`spawnedBy`, `startedBy`) before pagination: the
    /// chats a list shows on their own (capability `session-list-top-level-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_level_only: Option<bool>,
    /// `_acpmux/sessions` only: `sessionId` orders by immutable ID for complete scans.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_by: Option<String>,
    /// `_acpmux/sessions` only: exclude these statuses before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclude_status: Option<Vec<String>>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions with a pending permission
    /// or question, local and peer, summarized alone and answered without the list's pace.
    /// Takes no other filter; the reply is never paged (capability `session-list-pending-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): only the chats with every word of it (any
    /// case and order) in their title, last prompt, folder or harness, before pagination, in the
    /// list's order (capability `session-list-query-v1`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): `true` only the chats archived on this
    /// machine (an `archived` tag), `false` only the others, before pagination (capability
    /// `session-list-query-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it), with `limit` (at most 4096): the page's ids
    /// alone, in its order, as `sessionIds` with `more` and `nextCursor`, no row built or sent
    /// (capability `session-list-query-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ids_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): the rows of these chats alone (1 to 64 ids),
    /// newest first, with the ids it has no row for as `missing`; takes `localOnly` and no other
    /// filter, page or `withTools`, and has no cursor (capability `session-list-ids-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ids: Option<Vec<String>>,
}

/// `_acpmux/usage` (capability `session-usage-v1`): what Session Info's Usage reads.
#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct UsageParams {
    /// The `digest` of the last reply the client holds: while the stats read the same, the reply
    /// is `{digest, unchanged: true}` and carries none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known: Option<String>,
}

#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct UsageResult {
    /// Names what `usage` holds: equal digests, equal stats (within one daemon run).
    pub digest: String,
    /// Every listed chat that reports usage, its `usageStats` by the `sessionId` its row lists it
    /// under (this daemon's chats and the peers' rows). Absent with `unchanged`.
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
    /// With `limit`: the cursor for the next page, null when the list is
    /// done. Absent without `limit`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<Option<String>>,
    /// A watch's reply: the list position it is current to (`hub/row_log.rs`). Every change after
    /// it reaches the watcher as a `session_changed` with a higher `listSeq`; a row replaces the
    /// one held only when its position is not lower.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_seq: Option<u64>,
    /// With `listSeq`: this daemon run's id for list positions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_epoch: Option<String>,
    /// A watch that sent `afterSeq`: `sessions` holds only the rows changed since, and `gone` the
    /// rows that went; the client's other rows stand.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follow: Option<bool>,
    /// With `follow`: cut at the page's size; `listSeq` is the last position it holds, and the
    /// client follows again from there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub more: Option<bool>,
    /// With `idsOnly`: the page's ids, in its order (`sessions` is then empty); `more` says
    /// whether its `nextCursor` reads more.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_ids: Option<Vec<String>>,
    /// With `ids`: the ids asked that this daemon has no row for (a chat purged, or never
    /// listed here), in the order asked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub missing: Option<Vec<String>>,
    /// With `follow`: the rows that went since `afterSeq`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gone: Option<Vec<GoneRow>>,
    /// A watch whose `afterSeq` the log could not follow (another daemon run, or older than its
    /// oldest removal): this is the list's first page, and the client drops the rows it held.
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

/// To watchers when a session changed: its new summary (only its id when
/// purged), the coarse `kind` and the log record behind it.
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
    /// The list position this change took (`hub/row_log.rs`): the client's cursor for
    /// `_acpmux/watch {afterSeq}` is the highest it applied.
    pub list_seq: u64,
    /// To a connection that asked for patches (`initialize` `_meta.acpmux.sessionChangedDelta`):
    /// this row's number among the chat's rows it heard; the next `_acpmux/session_patch` of the
    /// chat applies to it (`server/session_patch.rs`). Absent for every other connection.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub row_seq: Option<u64>,
}

/// To a connection that asked for patches (`initialize` `_meta.acpmux.sessionChangedDelta`), in
/// place of a `_acpmux/session_changed` once it holds the chat's row: only what changed
/// (`server/session_patch.rs`). `patch` is a JSON merge patch (RFC 7386; `null` removes a key)
/// of the row it holds at `baseRowSeq`, in which `{"$splice": [from, keep, items]}` stands for
/// an array that is `held[from..from + keep]` then `items`; the result is the row at `rowSeq`.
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

/// To a watcher that asked for batches (`initialize` `_meta.acpmux.peerRowBatches`), in place of
/// one `_acpmux/session_changed` per row: `count` rows of `peer` changed or left at once (a peer's
/// list). Their list positions are consecutive, after `afterSeq` and up to `listSeq`; a client
/// reads them with `_acpmux/watch {afterSeq, listEpoch}` from a cursor no higher than `afterSeq`,
/// and keeps its cursor at most `afterSeq` until a list or follow current to `listSeq` is in.
#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PeerRowsChanged {
    pub peer: String,
    pub count: u64,
    pub after_seq: u64,
    pub list_seq: u64,
}
