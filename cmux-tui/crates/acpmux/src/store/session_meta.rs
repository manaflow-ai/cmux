//! `sessions/<id>/session.json` chat metadata.

use super::*;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SessionMeta {
    pub schema: String,
    pub id: String,
    pub name: String,
    /// Spoken handle; else derived from the id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// Icon drawn instead of the harness mark (`session_icon.rs`); None: the mark.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<crate::session_icon::SessionIcon>,
    /// Given `name`, not the `HARNESS-N` default (`hub/new_request.rs` `unique_name_among`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub name_given: bool,
    /// Old names, oldest first (`hub/former_names.rs`), still routing unless taken;
    /// ≤ `former_names::KEPT`, unique.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub former_names: Vec<String>,
    /// `acpmux succeed` predecessors (`HOST/NAME`) and their names, in heartbeat `formerNames`
    /// (plans/cmux-next/message-delivery-successors.md).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub succeeds: Vec<String>,
    /// Claimed role addresses (`acpmux role claim`): sends to them reach it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub roles: Vec<crate::mesh::RoleClaim>,
    /// `agent` in a chat stored before the agent-to-harness rename (e857185a58).
    #[serde(alias = "agent")]
    pub harness: String,
    /// `agentArgv` (or `agent_argv`) in a chat stored before that rename.
    #[serde(default, alias = "agentArgv", alias = "agent_argv")]
    pub harness_argv: Vec<String>,
    /// Argv of its last start (`harness_argv` is creation's); None before one (#23322).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_argv: Option<Vec<String>>,
    /// Cloud connection ID (key in memory).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential_connection: Option<String>,
    /// Withdrawn: no new turn uses it until redelivery, even on an adopted host.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) credential_withdrawn: bool,
    /// Model selected at launch with the delivered connection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) claude_token_recovery: Option<ClaudeTokenRecovery>,
    /// Host must restart on machine login; None in old records keeps it pending.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) claude_login_restart_pending: Option<bool>,
    /// Last start's `HarnessProfile::launch_digest`; a change respawns at turn end
    /// (`hub/profile_respawn.rs`). On disk so adopted hosts are judged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launch_digest: Option<String>,
    /// Model family of the profile at creation (`claude`, `codex`, ...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// `-p` preset; env reapplied each respawn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    /// `${model}` value: at spawn, not set_model.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_request: Option<String>,
    /// Start effort via `--effort` (`hub/lifecycle.rs`), until the harness reports
    /// options (`model_options::spawn_effort`); then its own wins.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort_request: Option<String>,
    /// Saved overload fallback (`hub/auto_resume/capacity_failover.rs`): `from`
    /// returns after a good `to` turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capacity_fallback: Option<CapacityFallback>,
    pub cwd: PathBuf,
    /// ACP `additionalDirectories` (`hub/additional_dirs.rs`): absolute, canonical,
    /// unique, never `cwd`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub additional_directories: Vec<PathBuf>,
    /// Stop condition (`_meta.acpmux.stopCondition`, `hub/stop_condition.rs`): a Claude Code
    /// prompt Stop hook on every start; a Codex goal once. None otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stop_condition: Option<String>,
    /// Codex goal set (`stop_condition.rs`); Codex keeps it in-thread.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stop_condition_sent: bool,
    /// Untrusted folder (`_meta.acpmux.restricted`, `hub/restricted.rs`): no
    /// settings or MCP; review policy.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub restricted: bool,
    #[serde(default)]
    pub agent_session_id: Option<String>,
    /// Claude ids replaced by forks, so transcript reads follow history without scanning
    /// others. Daemon-owned, never inferred.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub previous_agent_session_ids: Vec<String>,
    /// Prior native ids, oldest first (`RETIRED_AGENT_SESSION_IDS`), not transcript authority:
    /// a client or `SubagentTree` never takes an old Codex root for a subagent.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub retired_agent_session_ids: Vec<String>,
    /// Proven native id family; unknown (old) can't authorize retired Claude reads.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_family: Option<String>,
    pub status: SessionStatus,
    pub created_at: u64,
    pub updated_at: u64,
    #[serde(default)]
    pub last_seq: u64,
    /// Newest `hub/paging.rs` `is_transcript` seq (`transcriptSeq`); 0 from older daemons;
    /// clients need only a bump.
    #[serde(default)]
    pub transcript_seq: u64,
    /// Seq before trailing local recovery records (`hub/restore_writer.rs` `is_recovery`);
    /// a later record or restore clears it. As `recoveredAfter`, the owner restores a copy
    /// ending at or before `last_seq` (review of #37284 at 8b5f3063, F2). Persisted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovered_after: Option<u64>,
    #[serde(default)]
    pub parent_id: Option<String>,
    #[serde(default)]
    pub fork_seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_before: Option<ForkBefore>,
    /// Fork history source (`store/fork_view.rs`) until copied in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_from: Option<HistoryRef>,
    /// Log keeps source seqs (with gaps) through here (`store/fork_view.rs` `materialize`,
    /// `transfer.rs` `export`); `hub/fork_before.rs` allows gaps.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_kept_through: Option<u64>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub fork_requests: std::collections::BTreeMap<String, ForkRequest>,
    /// Pending fork start ([`ForkStart`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_start: Option<ForkStart>,
    /// Daemon verified the local parent link at fork; imports are unverified.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_parent_verified: Option<bool>,
    #[serde(default)]
    pub agent_info: Option<Value>,
    #[serde(default)]
    pub agent_capabilities: Option<Value>,
    /// Agent supported mid-turn prompts (`_meta.steering.supported`); kept so an adopted
    /// session (`hub/hosts.rs`) still steers.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub steering: bool,
    /// Launched with HTML previews (`hub/questions.rs` `PreviewFormat`); kept on adopt.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub html_previews: bool,
    #[serde(default)]
    pub modes: Option<Value>,
    /// Mode cmux last asked for, never one the harness reported: only this lends full-access
    /// folder trust (`hub/trust_wait.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode_set_by_cmux: Option<String>,
    #[serde(default)]
    pub config_options: Option<SharedValue>,
    #[serde(default)]
    pub models: Option<Value>,
    #[serde(default)]
    pub permission_policy: Option<String>,
    /// `hub/policy_source.rs`; None if old.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy_source: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    /// `title` source (`hub/titles.rs`): `prompt`, `harness`, `asked` (pending/empty, retried),
    /// `generated`, `adopted`, `named` (no generation) or `launched` (unprompted). None: legacy.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title_source: Option<String>,
    /// The first prompt a `prompt` title came from, until a title is asked for.
    #[serde(skip)]
    pub title_prompt: Option<String>,
    /// A title request is running (`hub/titles.rs`); this daemon run only.
    #[serde(skip)]
    pub title_asking: bool,
    /// Empty titles, this run (`titles.rs`).
    #[serde(skip)]
    pub title_failures: u8,
    /// Thin first prompt: one title refresh after its turn. Not stored.
    #[serde(skip)]
    pub title_thin: bool,
    /// `session/new` agent source: `warm` (pooled), `cold` (pool empty) or `unshaped`
    /// (never pooled). Sent as `startPool` for goal `cloud-instant-start`. Never stored.
    #[serde(skip)]
    pub start_pool: Option<&'static str>,
    /// For an `unshaped` start, the pool rules it failed, comma-joined (`lifecycle.rs` `failed`):
    /// `not_person`, `session_env`, `route`, ...; for a `cold` one, which way its claim missed
    /// (`pool_claim` `missed`: `no_entry`, `key_changed,machine`, `secrets_changed`, ...).
    /// The answer carries it (`startPoolWhy`). Never stored.
    #[serde(skip)]
    pub start_pool_why: Option<String>,
    #[serde(default)]
    pub last_prompt: Option<String>,
    #[serde(default)]
    pub preview: Option<String>,
    #[serde(default)]
    pub event_count: u64,
    #[serde(default)]
    pub turn_count: u64,
    #[serde(default)]
    pub usage: Option<Value>,
    /// Open cold inbox batch deadline, kept across restarts: compaction warms `usage`
    /// so no new window opens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cold_batch_due: Option<u64>,
    /// Latest Claude /context (`claude_stdio::context_breakdown`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_breakdown: Option<SharedValue>,
    /// Cmux-owned additions captured when this chat was created. Older chats have none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cmux_context: Option<Vec<crate::context_inventory::ContextPart>>,
    /// Preset override fixed at creation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cmux_preset_prompt: Option<String>,
    /// True only after a harness writer accepts the captured first-turn context.
    #[serde(default)]
    pub cmux_context_delivered: bool,
    /// cmux rules sent via transcript (`context_inventory::append_owed_rules`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub cmux_rules_in_transcript: bool,
    /// Seq of the turn carrying them; earlier fork cuts drop them (`context_inventory::fork_keeps_rules`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cmux_rules_seq: Option<u64>,
    /// Latest `rate_limit_event` per window (`claude_stdio::usage_limits`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_limits: Option<Value>,
    /// Newest `available_commands_update`, so opening skips a log read (perf100); in
    /// `session.parts.json` (`store/meta_parts.rs`), not each save.
    #[serde(default, skip_serializing_if = "meta_parts::skip_commands")]
    pub available_commands: Option<SharedValue>,
    /// Last harness goal; Codex owns it.
    #[serde(
        default,
        deserialize_with = "crate::goal::deserialize_option",
        skip_serializing_if = "Option::is_none"
    )]
    pub goal: Option<GoalState>,
    /// Per-session permission rules layered above the policy (see hub/rules.rs).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_rules: Option<Value>,
    /// Orchestrator labels: key -> (value, expiry unix ms).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub tags: BTreeMap<String, Tag>,
    /// A turn ended while no client was attached.
    #[serde(default)]
    pub unread: bool,
    /// Seq seen at last hide (`hub/seen.rs`): where "New since you looked" goes. Set per
    /// hide; None before one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen_seq: Option<u64>,
    /// Unseen ended turns (sidebar count).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub unread_turns: u64,
    /// Return after unseen turns: "New since you looked" at `since`, race-free; cleared
    /// when no client shows it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_return: Option<LastReturn>,
    /// "While you were away" recap (`hub/away_recap.rs`): newest only, never empty;
    /// dismissal persists.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub away_recap: Option<AwayRecap>,
    /// See `hub/plan_build.rs` `approved_plan`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approved_plan: Option<ApprovedPlan>,
    /// Seen cursor (`hub/seen.rs` `read_through`) per author id or
    /// [`crate::hub::seen::OWNER_READER`]. Only `_acpmux/seen` advances it (not restart,
    /// attach, `_acpmux/view`); others' later rows are unseen (Jump up).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub read_through: BTreeMap<String, u64>,
    /// Fresh-id Claude conversation with no finished turn, maybe unstored: a respawn starts
    /// fresh, as `--resume` fails "No conversation found with session ID".
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub claude_unstored: bool,
    /// Unstored chat worked in a non-Ok turn (`Hub::unstored_turn_worked`): only then is
    /// it kept awake (`idle.rs`) and refused by `stop --if-idle`. Error-only turns
    /// wake fresh, transcript kept (cmux#48917).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub claude_unstored_work: bool,
    /// Every agent start waits on the harness, not a clock (`_meta.acpmux.waitStart`,
    /// `Session::wait_start`; the Chief's). Persisted: on 2026-11-04 a restarted Chief died at 90 s.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub wait_start: bool,
    /// Purged after use (`_meta.acpmux.throwaway`, Chief compactor): no long `user_message` body
    /// (`hub/ephemeral.rs`); never rerun.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub throwaway: bool,
    /// Its `session/new`'s `_meta.acpmux.createKey` (`hub/create_key.rs`): a create resent
    /// with it after a restart lost the reply gets this session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub create_key: Option<String>,
    /// `autoCloud` ([`crate::autocloud_enroll::PLACED_BY_AUTOCLOUD`], `_meta.acpmux.placedBy`):
    /// for another machine's person; yields to its owner (`hub/owner_return.rs`).
    /// Not copied to forks or move-ins.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placed_by: Option<String>,
    /// Seq the agent's own session ends at, when restored records (`hub/journal_restore.rs`)
    /// took the journal past it: its next prompt carries the later turns
    /// (`hub/transcript.rs` `missed_turns`), then this clears.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_behind_seq: Option<u64>,
    /// Unix ms `hub/idle.rs` hibernated it, 0 once woken: a post-restart wake draws no
    /// row and logs the sleep.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub hibernated_ms: u64,
    /// Inter-turn gaps (ms) kept for `adaptive-v1` (`hub/residency.rs` `Rhythm`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub idle_gaps_ms: Vec<u64>,
    /// Last close's who, why, work done (`close_why.rs`); survives log compaction.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub close: Option<crate::close_why::CloseRecord>,
    /// MCP servers of its host, for the next adopter (`hub/idle_census.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_launch: Option<crate::sidecar_census::StoredLaunch>,
    /// `agent_host::HOST_LEVEL` the daemon (not the host binary) started the live host at, per
    /// incarnation (`hub/host_level.rs` `note_start_level`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_level: Option<StartLevel>,
    /// Where the chat moved (`hub/transfer_out.rs` commit): it takes no prompt or agent
    /// start here again (one writer); `resolve` follows it (`hub/locate.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub moved_to: Option<Value>,
    /// Profile whose CLAUDE_CONFIG_DIR holds the conversation; a failover profile resumes
    /// only if its store has it (E1).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claude_profile: Option<String>,
    /// Last turn: {turnId, promptId, status, ...}.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_turn: Option<Value>,
    /// A login after this turn; kept off history so replays don't revive its auth refusal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_change: Option<AuthChange>,
    /// Harness attempts, from turn results.
    #[serde(default)]
    pub harness_failures: crate::session_liveness::HarnessFailures,
    /// First and current sandbox refusal (`hub/harness_sandbox.rs`).
    #[serde(default, skip_serializing_if = "crate::session_liveness::HarnessSandbox::is_none")]
    pub harness_sandbox: crate::session_liveness::HarnessSandbox,
    /// Via WebSocket: spawns with no preset args or system prompt.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub remote_origin: bool,
    /// Owner's Mac gave a credential (`agent_credentials.rs`, memory only); set but none held:
    /// a restart lost it (cmux#57418).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub owner_credential: bool,
    /// Remote VM boundary (`hub/vm_boundary.rs`): Claude Code runs unsandboxed; forks keep it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub vm_boundary: bool,
    /// Unix-socket allowlisted env (`session_env.rs`) over preset env; no fork/handoff copy.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub session_env: BTreeMap<String, String>,
    /// `_meta.acpmux.workspaceId` (lowercase UUID; forks inherit): picks the display in
    /// per-workspace mode (`agent_displays.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    /// The harness store of an adopted chat that no profile's store holds
    /// (a subrouter account home, a root the person added; cx-vx54). acpmux
    /// found it in its own chat index, never in a request; every spawn runs
    /// the harness on it (``SessionMeta::apply_chat_store``).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_store: Option<PathBuf>,
    /// Original cwd of an adopted chat run remapped (`hub/adoption.rs` `remapped_cwd`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopted_cwd: Option<PathBuf>,
    /// Last spawn's store roots, existing (ALL-CHATS-ON-DEVICE C3).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub harness_roots: Vec<HarnessRoot>,
    /// Watched-only chat (`hub/watch.rs`); takeover clears it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub watching: Option<Watching>,
    /// Unsent composer text owned by this acpmux session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub composer_draft: Option<String>,
    /// `_acpmux/pin`, synced as `pin/<id>` (`hub/synced.rs`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pinned: bool,
    /// Preset digest its mode is bound to (`hub/person.rs` (b), `hub/start_gate/preset_bind.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset_mode_approval: Option<String>,
    /// Bookmarked `user_message` seqs (`hub/bookmarks.rs`); forks renumber, moves keep.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub bookmarks: BTreeSet<u64>,
    /// Tools (`hub/tools.rs`); rows in `session.parts.json`.
    #[serde(
        default,
        skip_serializing_if = "meta_parts::skip_tools",
        serialize_with = "meta_parts::tools_without_rows"
    )]
    pub tools: ToolInventory,
    /// Initial branch (git_state.rs), never updated; ties it to its PR (hq#1920).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    /// Initial git commit and linked-worktree recovery record.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<crate::git_state::WorktreeOrigin>,
    /// Summed turn usage (`hub/turn_usage.rs`); forks start fresh.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub totals: Option<TurnUsage>,
    /// Harness's `total_cost_usd` so far; next turn's cost base.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness_cost_usd: Option<f64>,
    /// Last priced turn's `sessionCostUsd` (`hub/turn_cost.rs`); forks reset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_cost_usd: Option<f64>,
    /// Cache rebuild state (`hub/cache_rebuild.rs`); forks reset.
    #[serde(
        default,
        skip_serializing_if = "crate::hub::cache_rebuild::CacheRebuildState::is_empty"
    )]
    pub cache_rebuild: crate::hub::cache_rebuild::CacheRebuildState,
    /// PRs its `gh pr create` printed, unique, oldest first; forks reset.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pull_requests: Vec<String>,
    /// Open time (Unix ms) by URL, starting `hub/review_queue.rs`'s window, else creation
    /// time. Forks reset.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub pull_request_times: BTreeMap<String, u64>,
    /// PRs its `gh pr merge`/`gh pr close` ended (anyone's): off the review queue.
    /// Max `pull_requests::MAX_PULL_REQUESTS`, oldest dropped; forks reset.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub closed_pull_requests: Vec<String>,
    /// Touched files by repo path, LRU-capped at `touched_files::MAX_FILES`
    /// (`hub/touched.rs`); forks reset.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub touched_files: Vec<crate::touched_files::TouchedFile>,
    /// Taint letters (RFD 0179 idea 11, `hub/taint.rs`): unusual acts (guard override, admin
    /// merge) to first-seen ms, for life; forks reset.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub taint: BTreeMap<String, u64>,
    /// `start_session` parent, short name, depth (`hub/subsessions.rs`); not forked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subsession: Option<SubsessionLink>,
    /// Set by the person or an ancestor in budget; unset inherits.
    #[serde(default, skip_serializing_if = "SubsessionLimits::is_empty")]
    pub subsession_limits: SubsessionLimits,
    /// Its model races; Arc keeps copies O(1).
    #[serde(default)]
    pub races: std::sync::Arc<Vec<crate::race_records::Race>>,
    /// Its plan approvals' builds (`hub/plan_build.rs`); acpmux-set only.
    #[serde(default, skip_serializing_if = "crate::plan_build_records::no_records")]
    pub plan_builds: std::sync::Arc<Vec<crate::plan_build_records::PlanBuildRecord>>,
    /// Creating agent's session, from the proven caller (`hub/lineage.rs`): its
    /// shell's `acpmux new` or `start_session`. None: a root. Not forked or moved in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lineage: Option<Lineage>,
    /// Creator per the connection, never a request (`hub/created_by.rs`). None: fork, move-in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_by: Option<CreatedBy>,
    /// Open subagent retry in the log (`hub/subagent_retry.rs`): load clears it. Not forked.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub subagent_retry_open: bool,
    /// Turn cap ms (`hub/turn_cap.rs`); past it, agents' messages wait. 0 off, None
    /// `turn_cap::default_turn_cap_ms`. Person-set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_cap_ms: Option<u64>,
    /// Turn holding the cap notice: an adopted turn gets no second.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_cap_noticed: Option<String>,
    /// First sender before its first turn (`hub/inbox.rs`); wakes it like a parent. Not forked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delegator: Option<String>,
    /// Preview while archived (`hub/cold_archive.rs`); cleared on restore.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cold: Option<ColdPreview>,
    /// Auto mode: on, last holder, set-aside changes. Not forked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_session: Option<crate::auto_session::record::AutoRecord>,
    /// Forked subagent of `parent_id` (`hub/fork_subagent.rs`): `forkOf`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_of_subagent: Option<SubagentForkOf>,
    /// Place-menu pin (`place_mode.rs`); moves with the chat. None: Auto, after the
    /// one-time migration (`place_pin.rs`, `hub/place_migrate.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub place_mode: Option<crate::place_mode::PlaceMode>,
    /// First-start view (`session_manifest.rs`, RFD 0181 B7), carried by moves, forks.
    /// None if `ACPMUX_SESSION_MANIFEST` off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifest: Option<crate::session_manifest::SessionManifest>,
}

/// A forked subagent: its chat and `_meta.acpmux.subagents` name.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SubagentForkOf {
    pub session_id: String,
    pub subagent_id: String,
    /// Claude's agent id (its sidechain's), or the Codex child's thread id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// `SessionMeta::cold`'s preview.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ColdPreview {
    /// Unix milliseconds.
    pub archived_at: u64,
    /// The prompts and replies its log held.
    pub messages: u64,
    /// The log's bytes on the disk before, and the archive's.
    pub bytes_before: u64,
    pub bytes_after: u64,
    /// Its last few messages, oldest first, each cut short.
    #[serde(default)]
    pub last: Vec<PreviewMessage>,
}

/// One message of a [`ColdPreview`].
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PreviewMessage {
    /// `user`, `assistant` or `tool`.
    pub role: String,
    pub text: String,
    /// Unix milliseconds.
    pub at: u64,
}

/// Turn a credential swap made stale; proves change, not that it works.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AuthChange {
    pub at: u64,
    pub turn_id: Option<String>,
    pub ended_at: Option<u64>,
}

/// Spawn-tree place (`hub/lineage.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Lineage {
    /// The session whose agent started it.
    pub parent: String,
    /// The root of its tree: the first ancestor no agent started.
    pub root: String,
    /// 1 for a child of a root, 2 for a grandchild, and so on.
    pub depth: u32,
    /// The parent's tool call that started it, when acpmux could tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
}

/// Host `incarnation`'s start level.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct StartLevel {
    pub incarnation: String,
    pub level: u32,
}

/// As cmux-tui's `workspace.create {created_by}`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, schemars::JsonSchema)]
pub struct CreatedBy {
    pub kind: CreatorKind,
    /// Origin workspace UUID (lowercase): agent's, else the create's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    /// The acpmux session whose agent created it; only for `agent`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CreatorKind {
    /// This host's app, or a connection that proved it is the person.
    Person,
    /// Its shell's `acpmux new` or `start_session`.
    Agent,
    /// Any other client: a script or the CLI outside a chat.
    Script,
}

/// A sub-session's place in its family (`hub/subsessions.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SubsessionLink {
    /// The parent session's id.
    pub started_by: String,
    /// Its name among its parent's children (unique there), e.g. `tests`.
    pub short_name: String,
    /// 1 for a child of a root session, 2 for a grandchild, and so on.
    pub depth: u32,
    /// Person-started from a parent offer (`hub/offers.rs`); the parent only reads it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub offered: bool,
}

/// Overrides; `None` inherits parent, settings, defaults.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SubsessionLimits {
    /// Most children this session may have open at once (not closed).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_children: Option<u32>,
    /// The deepest level a session under this one may be started at.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_depth: Option<u32>,
    /// Max child turns at once; extras wait.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_running: Option<u32>,
}

impl SubsessionLimits {
    pub fn is_empty(&self) -> bool {
        self.max_children.is_none() && self.max_depth.is_none() && self.max_running.is_none()
    }
}

/// Turn or session usage; unreported fields stay absent, not 0.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TurnUsage {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_tokens: Option<u64>,
    /// Hour-long `cache_write_tokens` (`cache_creation.ephemeral_1h_input_tokens`): 2x input
    /// vs 1.25x for 5-minute. Absent: 5-minute rate.
    #[serde(default, rename = "cacheWrite1hTokens", skip_serializing_if = "Option::is_none")]
    pub cache_write_1h_tokens: Option<u64>,
}

impl TurnUsage {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// Adds `turn` in, field by field; a field neither reported stays absent.
    pub fn add(&mut self, turn: &TurnUsage) {
        fn sum(a: Option<u64>, b: Option<u64>) -> Option<u64> {
            a.zip(b).map(|(a, b)| a.saturating_add(b)).or(a).or(b)
        }
        self.cost_usd = self
            .cost_usd
            .zip(turn.cost_usd)
            .map(|(a, b)| a + b)
            .or(self.cost_usd)
            .or(turn.cost_usd);
        self.input_tokens = sum(self.input_tokens, turn.input_tokens);
        self.output_tokens = sum(self.output_tokens, turn.output_tokens);
        self.cache_read_tokens = sum(self.cache_read_tokens, turn.cache_read_tokens);
        self.cache_write_tokens = sum(self.cache_write_tokens, turn.cache_write_tokens);
        self.cache_write_1h_tokens = sum(self.cache_write_1h_tokens, turn.cache_write_1h_tokens);
    }
}

/// cmux's tools per spawn, then Claude's system/init.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ToolInventory {
    #[serde(default)]
    pub rows: SharedRows,
    /// MCP servers toggle (Claude `--disallowedTools`); ACP fixes tools at start.
    #[serde(default)]
    pub mutable: bool,
    /// Off `mcp:<server>` rows, disallowed each start; forked.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub off: Vec<String>,
}

impl ToolInventory {
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty() && !self.mutable && self.off.is_empty()
    }
}

/// One row of a chat's tool list (the summary's `tools`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub struct ToolRow {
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
    /// Last-reported status (Claude: `connected`, `failed`, `needs-auth`, …); none if unreported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
}

/// Cap on retired native ids.
pub const RETIRED_AGENT_SESSION_IDS: usize = 32;

impl SessionMeta {
    pub(crate) fn spoken_handle(&self) -> std::borrow::Cow<'_, str> {
        crate::session_handle::display(self.handle.as_deref(), &self.id)
    }

    /// Whether its harness counts a turn's input apart from the prompt cache, as Anthropic's
    /// usage does, told from what this record knows of how the chat ran (a daemon that has its
    /// config asks the profile's kind first, `Hub::input_excludes_cache`):
    /// - Claude Code over its stream (claude-stdio, whatever its profile is named: the `cmux`
    ///   model router's too), which starts a Claude conversation (`claude_profile`, a Claude
    ///   `agent_session_family`);
    /// - the Claude ACP adapter (`@agentclientprotocol/claude-agent-acp`, formerly
    ///   `claude-code-acp`), which sums `usage.input_tokens` into its ACP `inputTokens`, the
    ///   cache's reads and writes apart, `totalTokens` all four.
    ///
    /// Another ACP harness's input (Codex's, Gemini's) counts the cache's reads in it. A record
    /// that never started its agent says nothing of either, and is read by its names: a harness
    /// named `claude…`, a Claude leaf family (`claude-sr2`), or the `cmux` router's profile
    /// (family `claude`). Plain family `claude` alone is not one, as opencode on a Claude model
    /// is filed under it with its own usage.
    pub fn input_excludes_cache(&self) -> bool {
        if self.claude_profile.is_some()
            || self.agent_session_family.as_deref().is_some_and(|f| f.starts_with("claude"))
        {
            return true;
        }
        let argv = self.spawn_argv.as_ref().unwrap_or(&self.harness_argv);
        if argv
            .iter()
            .any(|arg| arg.contains("claude-agent-acp") || arg.contains("claude-code-acp"))
        {
            return true;
        }
        let harness = self.harness.trim().to_ascii_lowercase();
        let family = self.family.as_deref().unwrap_or("").trim().to_ascii_lowercase();
        harness.starts_with("claude")
            || family.starts_with("claude-")
            || (harness == "cmux" && family == "claude")
    }

    /// Set the native id; only prior Claude ids join history, by explicit `family`.
    pub fn set_agent_session_id(&mut self, next: Option<String>, family: &str) {
        if let Some(next) = next.as_ref() {
            self.retired_agent_session_ids.retain(|id| id != next);
        }
        if let Some(previous) = self.agent_session_id.clone()
            && next.as_ref() != Some(&previous)
        {
            self.retire_root(previous);
        }
        if let Some(next) = next.as_ref().filter(|_| family == "claude") {
            self.previous_agent_session_ids.retain(|id| id != next);
        }
        let previous_family = self.agent_session_family.as_deref();
        if let Some(previous) = self.agent_session_id.take()
            && previous_family == Some("claude")
            && !(family == "claude" && Some(&previous) == next.as_ref())
            && !self.previous_agent_session_ids.contains(&previous)
        {
            self.previous_agent_session_ids.push(previous);
        }
        self.agent_session_id = next;
        self.agent_session_family = self.agent_session_id.as_ref().map(|_| family.to_owned());
    }

    /// For a fresh agent start (`transfer_guard.rs` move, no agent file): retire the root to
    /// `retired_agent_session_ids`, not `previous_agent_session_ids` (no transcript authority).
    pub fn retire_agent_session_id(&mut self) {
        if let Some(previous) = self.agent_session_id.take() {
            self.retire_root(previous);
        }
        self.agent_session_family = None;
    }

    /// Add once, newest last, bounded.
    fn retire_root(&mut self, previous: String) {
        if self.retired_agent_session_ids.contains(&previous) {
            return;
        }
        if self.retired_agent_session_ids.len() >= RETIRED_AGENT_SESSION_IDS {
            self.retired_agent_session_ids.remove(0);
        }
        self.retired_agent_session_ids.push(previous);
    }

    /// Claude ids, current then newest to oldest; caller authorizes each ancestor.
    pub fn claude_session_ids(&self) -> impl Iterator<Item = &str> {
        self.agent_session_id
            .iter()
            .filter(|_| self.agent_session_family.as_deref().is_none_or(|f| f == "claude"))
            .chain(self.previous_agent_session_ids.iter().rev())
            .map(String::as_str)
    }

    /// `chat_store` into `env` as `CLAUDE_CONFIG_DIR`/`CODEX_HOME`; a default home unsets it
    /// (`CLAUDE_CONFIG_DIR=~/.claude` moves the login). OpenCode: `XDG_DATA_HOME=<data>`.
    pub fn apply_chat_store(&self, env: &mut BTreeMap<String, String>) {
        let Some(dir) = &self.chat_store else { return };
        let (var, default, dir) = match self.family.as_deref() {
            Some("claude") => ("CLAUDE_CONFIG_DIR", ".claude", dir.as_path()),
            Some("codex") => ("CODEX_HOME", ".codex", dir.as_path()),
            Some("opencode") => match dir.parent() {
                Some(data) if dir.file_name().is_some_and(|name| name == "opencode") => {
                    ("XDG_DATA_HOME", ".local/share", data)
                }
                _ => return,
            },
            _ => return,
        };
        let real = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let default = dirs::home_dir().map(|home| real(&home.join(default)));
        if default.is_some_and(|default| default == real(dir)) {
            env.remove(var);
        } else {
            env.insert(var.to_owned(), dir.to_string_lossy().into_owned());
        }
    }

    /// Unstored chat (`claude_unstored`) with work in it (`claude_unstored_work`):
    /// `idle.rs` keeps it awake, `stop --if-idle` refuses (`unstored`): sleep loses context.
    pub fn keeps_unstored_awake(&self) -> bool {
        self.claude_unstored && self.claude_unstored_work && self.turn_count > 0
    }

    pub fn claude_store(&self, env: &BTreeMap<String, String>) -> PathBuf {
        let mut env = env.clone();
        self.apply_chat_store(&mut env);
        crate::adopt::HarnessHomes::from_env().with_env(&[&env]).claude
    }
}
