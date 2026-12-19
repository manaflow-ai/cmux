//! The session pool: hidden pre-created sessions, so a harness switch in
//! the agent pane takes a session that is already up instead of waiting 1 to
//! 15 s for an adapter cold start (plans/cmux-next/acp-usability.md 2b).
//!
//! A pooled entry is a warm agent host (`__agent-host`) with the harness
//! spawned, `initialize` answered and the harness session created (ACP
//! `session/new`, or Claude's own session at spawn), because a warm process
//! alone still pays each session's MCP server start. It runs under a
//! reserved session id, and its host keeps its record, lock and socket in
//! `hosts/pool/` (`agent_host::POOL_DIR_NAME`), so nothing that reads the
//! hosts directory or the session list sees it: it never shows in
//! `_acpmux/sessions`, the status counts or the quit census, and it writes
//! nothing to the session store. Its wire log is held in memory.
//!
//! `session/new` claims an entry whose key matches exactly (origin, cwd,
//! harness, preset, final argv, system prompt sha256, env and credential
//! fingerprint, account) and creates the session under the reserved id;
//! `ensure_child` then takes it right after its host-adoption block: the
//! record moves into `hosts/` (the session is durable from then on), the
//! held log reaches the session log in order, and live traffic follows.
//!
//! Policy (`policy.rs`): at most two entries per cwd, the harness used
//! before the current one and the one the pane hints at
//! (`_acpmux/prewarm`, debounced: a harness pick, or typing in a new chat);
//! one hinted entry per harness across folders (`pool.hintedPerHarness`), and
//! a hint the pane takes back (`release`) ends its entry; one spare per harness the machine used
//! (`spare.rs`: the shape of its newest session, kept `pool.spareIdleMinutes`, remembered across
//! daemon starts, replaced when it dies); a 1 GB RSS cap for the whole pool, oldest
//! first; idle exit on the injected clock (`pool.idleMinutes`, default 10).
//! The default for idle CPU is that exit; `pool.park` (off) SIGSTOPs a ready
//! harness instead. Never for a remote-origin chain (REMOTE-FLOOR v3).
//! Shutdown ends every entry; a crashed daemon's entries are ended by the
//! next daemon before it adopts hosts (`sweep_pool_hosts`).
//!
//! Cancel: over a socket, a client's `$/cancel_request` drops the request's
//! task (`server/in_flight.rs`, `request_cancel.rs`), so a `session/new` it
//! gives up on is dropped like an in-process one: `ClaimGuard` puts its
//! claimed entry back, and an agent request it waited on is cancelled there.

use super::*;
use crate::agent::Attached;
use crate::agent_credentials::Family as CredentialFamily;
use crate::agent_host::{self, HostRecord, Liveness};
use cmux_json::JsonSet as _;
use std::hash::{Hash, Hasher};
use std::time::Duration;

mod auth;
mod breaker;
mod held;
pub(crate) mod policy;
mod reaper;
mod reserved;
mod spare;
mod spare_guard;
mod start;
pub(crate) use breaker::status_line as breaker_status_line;
use held::{TapSlot, holding_inbound, holding_tap};
use policy::{Origin, Pool, PoolKey, Role, Take};
pub(crate) use reaper::run_reaper;
#[cfg(unix)]
use reaper::signal_harness;
pub use reaper::tree_rss_bytes;
pub use reserved::parse_shapes as parse_home_shapes;
pub use spare::person_spare_shapes;
#[cfg(test)]
pub(super) use start::held_reports_full_access;
pub(super) use start::{end_pooled, end_pooled_host};

/// How often a pooled start reports that it is still waiting. This is a
/// progress signal, not a deadline for a live harness.
const START_PROGRESS: Duration = Duration::from_secs(10);
/// A real hazard bound for a harness that has received CPU but never answers.
/// A starved machine (no CPU available) therefore keeps waiting.
// timeout: a live harness that has received CPU but has not answered for this
// long is treated as wedged, so a prewarm cannot retain resources forever.
const START_HAZARD: Duration = Duration::from_secs(30 * 60);
/// A long fallback for platforms that cannot expose one process's CPU signal.
// timeout: without per-process accounting we still need a finite bound for a
// live-but-wedged host, while allowing scheduler starvation to recover first.
const START_UNREAD_HAZARD: Duration = Duration::from_secs(2 * 60 * 60);
/// How often the pool's RSS is measured again while it holds entries.
const RSS_TICK: Duration = Duration::from_secs(60);
/// Compatibility envelope for forwarded `session/new` requests. Local starts
/// are liveness based; this value is only the peer link's hazard bound for a
/// handler that never answers and never closes its connection.
// timeout: a remote handler that stays connected but never answers must not
// retain a forwarding request forever; the transport keepalive remains the
// earlier failure path for a dead peer. Nine minutes leaves substantial room
// beyond the old 90-second pooled-start cutoff.
pub(crate) const SESSION_NEW_BUDGET: Duration = Duration::from_secs(9 * 60);
/// How long an ended entry's host gets before it is ended by nonce proof.
// timeout: a grace for an entry already ended; past it the host is ended by nonce proof.
const END_GRACE: Duration = Duration::from_secs(2);

/// Measures a pooled host's process tree RSS in bytes.
pub type RssProbe = Arc<dyn Fn(u32) -> u64 + Send + Sync>;

/// The pool on the hub.
pub(crate) struct PoolState {
    pool: StdMutex<Pool<Pooled>>,
    /// Claimed by `session/new`, taken by `ensure_child`, by session id.
    claimed: StdMutex<HashMap<String, Pooled>>,
    wake: Arc<Notify>,
    reaper: AtomicBool,
    stopping: AtomicBool,
    /// Ends the reaper (`stop_pool`).
    stop: Notify,
    /// The newest `_acpmux/prewarm`; an older debounced hint is dropped.
    hint_gen: AtomicU64,
    /// Per-harness auth invalidation epoch (`pool_evict_harness`).
    harness_gen: StdMutex<HashMap<String, u64>>,
    auth: auth::AuthCache,
    /// Per cwd: the (harness, preset) of the newest new session there and
    /// of the one before it (the last-used role).
    recent: StdMutex<HashMap<PathBuf, (Spec, Option<Spec>)>>,
    rss: StdMutex<RssProbe>,
    /// Hosts started for entries not in the pool yet, by reserved id:
    /// `stop_pool` ends them too.
    starting: StdMutex<HashMap<String, HostRecord>>,
    /// Keys whose session alone is over the RSS cap: never started again.
    oversize: StdMutex<std::collections::HashSet<PoolKey>>,
    /// `session/new` claims waiting on a warming entry, by its key (`pool_claim`'s
    /// `Take::Warming`). A pooled Claude Code a person's start already waits on skips its warm
    /// call (`start.rs` `warm_claude`), and one under way stops being waited on when a claim
    /// arrives (`claim_arrived`): the start would otherwise pay the warm call's API round trip,
    /// up to `WARM_BOUND`, on top of the agent boot (run 46309451110: a warm `session_new` of
    /// 7532 ms against 1.7 to 3.7 s cold).
    claim_waits: StdMutex<HashMap<PoolKey, usize>>,
    claim_arrived: Notify,
    /// The harness shapes `pool-spares.json` holds, read once on first use (`spare.rs`).
    spares: StdMutex<Option<Vec<spare::Remembered>>>,
    /// Held across a write of `pool-spares.json`, so the newest list is the one written.
    spare_file: StdMutex<()>,
    /// Harnesses whose spare died, for the spare worker to start again (`spare.rs`).
    spare_restart: StdMutex<Vec<String>>,
    spare_wake: Notify,
    /// A person request's spare check is running (`spare_on_person_request`): one at a time.
    spare_presence_busy: AtomicBool,
    /// A spare a person request wanted was refused (pool off, over the RSS cap, no spec): the
    /// next person request tries again only after this.
    spare_presence_retry_at: StdMutex<Option<std::time::Instant>>,
    /// Holds spares the RSS cap ended, refuses spares that would not fit, and rate limits the
    /// spare starts the daemon makes on its own (`spare_guard.rs`).
    spare_guard: StdMutex<spare_guard::SpareGuard>,
    /// The one budget every background start spends (`breaker.rs`).
    breaker: StdMutex<breaker::StartBreaker>,
    reserved_claude_auth: StdMutex<std::collections::BTreeMap<String, String>>,
}

type Spec = (String, Option<String>);

impl PoolState {
    pub(super) fn new() -> Self {
        Self {
            pool: StdMutex::new(Pool::new(crate::config::PoolConfig::default().idle())),
            claimed: StdMutex::new(HashMap::new()),
            wake: Arc::new(Notify::new()),
            reaper: AtomicBool::new(false),
            stopping: AtomicBool::new(false),
            stop: Notify::new(),
            hint_gen: AtomicU64::new(0),
            harness_gen: StdMutex::new(HashMap::new()),
            auth: auth::AuthCache::default(),
            recent: StdMutex::new(HashMap::new()),
            rss: StdMutex::new(Arc::new(tree_rss_bytes)),
            starting: StdMutex::new(HashMap::new()),
            oversize: StdMutex::new(Default::default()),
            claim_waits: StdMutex::new(HashMap::new()),
            claim_arrived: Notify::new(),
            spares: StdMutex::new(None),
            spare_file: StdMutex::new(()),
            spare_restart: StdMutex::new(Vec::new()),
            spare_wake: Notify::new(),
            spare_presence_busy: AtomicBool::new(false),
            breaker: StdMutex::new(breaker::StartBreaker::default()),
            spare_presence_retry_at: StdMutex::new(None),
            spare_guard: StdMutex::new(Default::default()),
            reserved_claude_auth: StdMutex::new(Default::default()),
        }
    }
}

/// One hidden session, ready for a `session/new` to take.
pub(super) struct Pooled {
    session_id: String,
    /// The name the harness was started with (`ACPMUX_SESSION_NAME`); the
    /// taking session keeps it unless the request names another.
    name: String,
    /// The key it is served under.
    key: PoolKey,
    child: Arc<ChildAgent>,
    record: HostRecord,
    claude: bool,
    /// The harness's `initialize` answer.
    init: Value,
    /// The harness's `session/new` answer (ACP harnesses).
    new_result: Option<Value>,
    tap: Arc<StdMutex<TapSlot>>,
    target: Option<oneshot::Sender<mpsc::Sender<Inbound>>>,
    rss: u64,
    parked: bool,
    /// Whether it was started with OpenCode asked to ask (`opencode_ask.rs`).
    opencode_asks: bool,
    /// The question preview format its command was pinned to at prewarm
    /// (`agent::pinned_preview_format`), which the taking session records.
    preview: crate::hub::questions::PreviewFormat,
    /// Its harness reported full access while MDM forced it off (`pool_reported`). Kept with
    /// the entry, so a report no ready or claimed entry held (one a chat was claiming) still keeps
    /// it from a chat, though the off is unset by then (review 76 of #23322).
    reported_off: Arc<AtomicBool>,
    /// MDM's off as its start began (`pool_want`): on once an off held or began since, though an
    /// unset followed. An entry a chat was claiming when an off came and went is out of the
    /// push's drain, and may not reach a chat or go back after the unset (review 120 of #23322).
    started: crate::hub::full_access_bound::OffLatch,
    /// MDM's off as the chat that claimed it began its claim (`pool_claim`), which may have waited
    /// on this start: an off that came and went before the start read it counts too (review 121).
    claimed_under: Option<crate::hub::full_access_bound::OffLatch>,
    /// The answer its claim's spec asked for the person's own `cmux` entry
    /// (`PoolSpec::answer`): the claiming chat's start reads it (`record_spawn_inputs`).
    codex_answer: Option<crate::agent_tools::CodexAnswer>,
    /// When it became ready on the hub's clock (`pool_want`), so an end soon after counts as
    /// churn (`breaker.rs`).
    ready_at: Duration,
    /// The harness's invalidation epoch when this entry was accepted (`pool_evict_harness`).
    harness_epoch: u64,
}

impl Pooled {
    /// MDM's off as it has seen it: the earlier of its start's read and its claim's (`started`,
    /// `claimed_under`). A chat that takes it judges it under this too (`reach_or_start`).
    pub(in crate::hub) fn lived_off(&self) -> crate::hub::full_access_bound::OffLatch {
        match &self.claimed_under {
            Some(claim) => self.started.merge(claim),
            None => self.started.clone(),
        }
    }

    /// Whether MDM's off held or began since its start or its claim began, though an unset
    /// followed (`lived_off`).
    fn lived_through_off(&self) -> bool {
        self.lived_off().off()
    }

    /// Whether an off began since a chat claimed it (`claimed_under`, review 69 of #23322).
    fn off_since_claim(&self) -> bool {
        self.claimed_under.as_ref().is_some_and(crate::hub::full_access_bound::OffLatch::began)
    }

    /// Whether its harness reported full access while MDM forced it off (`reported_off`), kept
    /// for the handoff after the entry is given up (review 77 of #23322).
    pub(super) fn reported_off(&self) -> Arc<AtomicBool> {
        self.reported_off.clone()
    }
}

/// What a pooled session is started from, and the key it is served under.
struct PoolSpec {
    key: PoolKey,
    #[cfg(unix)]
    pi_context: Option<crate::folder_instructions::PiContext>,
    spawn: HarnessProfile,
    draft: SessionMeta,
    /// Codex's answer for the person's own `cmux` entry, asked once for this spec off the runtime:
    /// its key (`tool_servers`), the spare it starts (`session/new`, prewarm and refill) and the
    /// chat that claims with it read this one.
    answer: crate::agent_tools::CodexAnswer,
}

impl PoolSpec {
    // Pi loads project instructions during session/new. Validate again
    // both when the session starts and when a waiting claim takes it.
    async fn context_current(&self) -> bool {
        #[cfg(unix)]
        if let Some(expected) = self.pi_context {
            return Self::read_pi_context(self.key.cwd.clone())
                .await
                .is_ok_and(|now| now == expected);
        }
        true
    }

    // Keep the spare owned by the pool through the last blocking
    // read, including after a claim waited on session/new. Cancelling
    // the request during that read must not strand a running host.
    async fn take_if_current<T>(&self, take: impl FnOnce() -> T) -> Option<T> {
        self.context_current().await.then(take)
    }

    #[cfg(unix)]
    async fn read_pi_context(
        cwd: PathBuf,
    ) -> Result<crate::folder_instructions::PiContext, RpcError> {
        tokio::task::spawn_blocking(move || crate::folder_instructions::pi_spare_context(&cwd))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
            .map_err(RpcError::internal)
    }
}

/// `_acpmux/prewarm`: the harness (and preset) the pane is about to use.
#[derive(Debug, Clone, Default)]
pub struct PrewarmRequest {
    pub harness: Option<String>,
    pub preset: Option<String>,
    pub cwd: Option<PathBuf>,
    /// Answer once the hinted entry is ready or failed (tests, benchmarks).
    pub wait: bool,
    /// Skip `pool.debounce_ms` and start warming immediately (committed Cloud chat prewarms
    /// where `agent-session-start` follows within milliseconds and would otherwise miss the pool).
    pub immediate: bool,
    /// Take the hint back instead (the person cleared a new chat's prompt or
    /// closed it unsent): the entry ends unless another role wants it.
    pub release: bool,
    /// Asked over a remote-origin connection: refused.
    pub remote: bool,
    /// Whether the request came from a gated LocalApp/Web path.
    pub trust_gate: bool,
    /// From a Web client or a peer forwarding for one: an auto-trust rule is no Trust answer
    /// (`trust::web_session_level`), also for the folder picked when the hint names none.
    pub trust_web: bool,
    /// What the chat this hint serves will ask on its `session/new` (a Cloud chat's start,
    /// cmux#45953), so the entry is keyed as that chat's own start keys it.
    pub shape: PrewarmShape,
}

/// The parts of a coming `session/new` a hint names beyond its harness and folder: the model it
/// pins (`_meta.acpmux.model`), its workspace (`_meta.acpmux.workspaceId`) and the owner's Cloud
/// credential (`_meta.acpmux.credentials`, this machine's own socket only). Hints carrying
/// API keys or Claude tokens are declined unless the credential names its owner's connection
/// binding, which a withdrawal reaches (`pool_withdraw_bindings`); endpoint credentials always
/// are. Other credentialed entries only live as long as the hint.
#[derive(Debug, Clone, Default)]
pub struct PrewarmShape {
    pub model: Option<String>,
    pub workspace_id: Option<String>,
    pub credential: Option<crate::agent_credentials::AgentCredential>,
    /// Its explicit Claude auth choice as session env (`claude_cloud_auth::requested_env`): a
    /// Cloud chat's start names one, so a hint without it warmed an agent that start never took.
    pub claude_auth: std::collections::BTreeMap<String, String>,
}

/// A pool lock. A panic while one was held leaves plain data behind, so a
/// poisoned lock is used as it is rather than taking the daemon down.
pub(super) fn lock<T>(m: &StdMutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn pool_dir() -> PathBuf {
    agent_host::pool_dir(&agent_host::hosts_dir())
}

pub(super) fn uses_prompt_suggestions(spawn: &HarnessProfile) -> bool {
    spawn.kind == crate::config::HarnessKind::ClaudeStdio
        || crate::codex_app_server::is_profile_launch(&spawn.argv)
}

/// The `agents.promptSuggestions` switch a pooled agent of `spawn` reads once as its host starts
/// (Claude Code's `initialize`, the Codex app-server translator), as `enabled` reads it now;
/// `None` for a harness that reads none, so a change there never discards it.
fn suggestions_at_start(spawn: &HarnessProfile, enabled: impl FnOnce() -> bool) -> Option<bool> {
    uses_prompt_suggestions(spawn).then(enabled)
}

/// The names of the agent tool servers `tools` gives a session whose spawn env is `env`
/// ([`PoolKey::tool_servers`]), as `agent_tools::acp_servers_for` gives them: for a Codex
/// session in `codex_cwd`, none named `cmux` beside the person's own HTTP `cmux` entry, so a spare
/// started before that entry appeared is never served.
fn tool_servers(
    tools: crate::agent_tools::AgentTools,
    env: &std::collections::BTreeMap<String, String>,
    codex: Option<crate::agent_tools::CodexLaunch<'_>>,
    family: Option<&str>,
) -> String {
    use crate::agent_tools::{CMUX_SERVER, TOOLS_ANSWER_ENV};
    let answer = match env.get(TOOLS_ANSWER_ENV).map(String::as_str) {
        _ if crate::agent_tools::cut_off(env) => "off",
        Some("on") => "on",
        Some(_) => "off",
        None if tools.cmux_for_agents => "on",
        None => "off",
    };
    let mut tools = tools.scoped(env).for_family(family);
    if let Some(launch) = codex {
        tools = tools.without_cmux_beside_an_http_entry(launch, env);
    }
    let mut names: Vec<String> = tools.servers.iter().map(|s| s.name.clone()).collect();
    names.push(format!("answer:{answer}"));
    if let Some(launch) = codex {
        let entry = crate::agent_tools::persons_cmux_entry(launch, env);
        let mut h = std::collections::hash_map::DefaultHasher::new();
        std::hash::Hash::hash(&entry, &mut h);
        names.push(format!("cmux-entry:{:016x}", std::hash::Hasher::finish(&h)));
        let listed = serde_json::Value::Array(names.iter().map(|n| json!({"name": n})).collect());
        if let Some(sent) = crate::agent_tools::person_entry_env(&listed, launch, env, "") {
            let entry_ans = sent
                .get(CMUX_SERVER)
                .and_then(|s| s.get("env"))
                .and_then(|e| e.get(TOOLS_ANSWER_ENV))
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default();
            names.push(format!("cmux-entry-env:{entry_ans}"));
        }
    }
    names.join(",")
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "suggestions_tests.rs"]
mod suggestions_tests;

/// The model and effort a pooled Claude Code agent for `draft` starts on: what `spawn_pooled`
/// hands `claude_stdio::spawn_plan`, spelled as that puts it on the command line (`--model`
/// takes `model_id`; "default" or nothing is the harness's own). `(None, None)` for any other
/// harness, whose model is in its argv (`${model}`) or set after start.
pub(super) fn started_on(
    spawn: &HarnessProfile,
    draft: &SessionMeta,
) -> (Option<String>, Option<String>) {
    if spawn.kind != crate::config::HarnessKind::ClaudeStdio {
        return (None, None);
    }
    let set = |v: Option<String>| v.filter(|v| !v.is_empty() && v != "default");
    let model = set(current_model(draft)).map(|m| crate::claude_stdio::model_id(&m));
    (model, set(current_effort(draft)))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "key_tests.rs"]
mod key_tests;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_tests.rs"]
mod model_tests;

#[cfg(all(test, acpmux_tests_hub, unix))]
mod prewarm_tests;

/// The pool's one-reaper claim (`PoolState::reaper`), held by the running reaper task. Dropping
/// it while held (the task unwinding from a panic) clears the flag, so `start_pool_reaper` starts
/// a new reaper instead of only waking one that is gone. Released by hand on the normal exit, where
/// a successor may already have claimed the flag.
struct ReaperClaim<'a> {
    flag: &'a AtomicBool,
    held: bool,
}

impl ReaperClaim<'_> {
    fn release(&mut self) {
        self.held = false;
        self.flag.store(false, Ordering::SeqCst);
    }
}

impl Drop for ReaperClaim<'_> {
    fn drop(&mut self) {
        if self.held {
            self.flag.store(false, Ordering::SeqCst);
        }
    }
}

/// The spawn env a pool key hashes: all of it but the sr2 person mark (`sr2_priority::mark`),
/// which says who made the chat, not what the agent runs. Every entry starts as the person's
/// (`pool_spec_in`), and only the person's chats take a pooled Claude Code, the one harness the
/// mark changes (`lifecycle.rs` `shaped`). Hashed whole, a chat whose creator was not drafted
/// the same way as its entry never matched it: from cmux#52363 until this, every person's chat
/// discarded the warm spare and started cold.
pub(super) fn key_env(
    env: &std::collections::BTreeMap<String, String>,
) -> std::collections::BTreeMap<&str, &str> {
    env.iter()
        .filter(|(k, _)| !crate::session_env::POOL_KEY_IGNORES.contains(&k.as_str()))
        // The session manifest's markers are the session's, not its launch's (`session_manifest.rs`).
        .filter(|(k, _)| {
            k.as_str() != crate::session_manifest::RECORDED_ENV
                && k.as_str() != crate::session_manifest::CODEX_ENV
        })
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect()
}

fn internal(e: impl std::fmt::Display) -> RpcError {
    RpcError::internal(e.to_string())
}

/// The `initialize` request acpmux sends every harness it runs (a pooled spawn and a
/// session's own, `lifecycle.rs`).
pub(in crate::hub) fn initialize_params() -> Value {
    json!({
        "protocolVersion": 1,
        "clientCapabilities": {
            // File reads and writes come through acpmux, so the permission
            // policy and rules gate every harness's edits, not only the ones
            // it chooses to ask about.
            "fs": {"readTextFile": true, "writeTextFile": true},
            // Structured form questions (`elicitation/create`, e.g.
            // Antigravity's `ask_question`) ask the person through a blocking
            // question card (`hub/elicitation.rs`).
            "elicitation": {"form": {}},
            // Subagents arrive as their own sessions (ACP draft #1992),
            // attributed by `crate::subagents`.
            "subagents": {},
            "terminal": false,
            // Compatibility path, not a second protocol: codex-acp 1.10.0 also
            // reads this JetBrains AIR capability, and its ACP schema strips
            // the draft `subagents` field above at initialize. Without it, Codex
            // reports subagents only as "Start subagent" tool calls and their
            // own turns never arrive. Remove once codex-acp keeps `subagents`.
            "_meta": {"jetbrains": {"air": {"version": 1, "capabilities": ["nativeSubagentSessions"]}}, "parameterizedModelPicker": true}
        },
        "clientInfo": {"name": "acpmux", "version": VERSION}
    })
}

impl Hub {
    async fn pool_enabled(&self) -> bool {
        !self.pool.stopping.load(Ordering::SeqCst)
            && !self.stopping.load(Ordering::SeqCst)
            && self.agent_hosts_enabled()
            && self.config.read().await.pool.enabled
    }

    /// Measure pooled hosts with `probe` instead of `ps` (tests).
    pub fn set_pool_rss_probe(&self, probe: RssProbe) {
        *lock(&self.pool.rss) = probe;
    }

    /// The pool as it is now (`_acpmux/status` `pool`). Never lists ids.
    pub fn pool_view_json(&self) -> Value {
        let pool = lock(&self.pool.pool);
        let entries: Vec<Value> = pool
            .view()
            .into_iter()
            .map(|v| {
                let mut roles = Vec::new();
                if v.last_used {
                    roles.push("lastUsed");
                }
                if v.hinted {
                    roles.push("hinted");
                }
                if v.reserved {
                    roles.push("reserved");
                }
                if v.spare {
                    roles.push("spare");
                }
                json!({"harness": v.key.harness, "preset": v.key.preset, "cwd": v.key.cwd,
                    "roles": roles, "state": v.state})
            })
            .collect();
        drop(pool);
        let rss: u64 = lock(&self.pool.pool).ready_mut().map(|p| p.rss).sum();
        let now = lock(&self.clock).now();
        let breaker = lock(&self.pool.breaker).view(now);
        json!({"entries": entries, "rssBytes": rss, "breaker": breaker})
    }

    /// The key and spawn line a new session drafted as `draft` would get.
    async fn pool_spec_for(
        &self,
        draft: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
    ) -> Result<PoolSpec, RpcError> {
        // The credential goes into the spawn as the session's own would (`spawn_profile_read`),
        // so the key's auth fingerprint below hashes it: only the same credential matches.
        let spawn = self.spawn_profile_with(draft, profile, defaults_env, credential).await?;
        let sha = match &draft.preset {
            Some(name) => self
                .config
                .read()
                .await
                .presets
                .get(name)
                .and_then(|p| p.system_prompt_sha256.clone()),
            None => None,
        };
        let family = draft.family.clone().unwrap_or_default();
        let (credentials, account) = self.pool.auth.fingerprint(&family, &spawn.env);
        let mut h = std::collections::hash_map::DefaultHasher::new();
        key_env(&spawn.env).hash(&mut h);
        credentials.hash(&mut h);
        // The start's Claude auth choice keys it even where the spawn env drops it (a team route).
        draft.session_env.get(crate::claude_cloud_auth::AUTH).hash(&mut h);
        #[cfg(unix)]
        let pi_context = if !draft.remote_origin
            && crate::config::store_family(&draft.harness, profile) == "pi"
        {
            let context = PoolSpec::read_pi_context(draft.cwd.clone()).await?;
            context.hash(&mut h);
            Some(context)
        } else {
            None
        };
        let answer = crate::agent_tools::CodexAnswer::default();
        let codex = crate::agent_tools::is_codex(draft, Some(profile));
        let family = crate::agent_tools::harness_family(draft, Some(&spawn));
        if codex {
            crate::agent_tools::warm_codex_answer(&draft.cwd, &spawn.argv, &spawn.env, &answer)
                .await;
        }
        let (model, effort) = started_on(&spawn, draft);
        let key = PoolKey {
            origin: if draft.remote_origin { Origin::Remote } else { Origin::Local },
            cwd: draft.cwd.clone(),
            harness: draft.harness.clone(),
            preset: draft.preset.clone(),
            args: spawn.argv.clone(),
            system_prompt_sha256: sha,
            auth: format!("{:016x}", h.finish()),
            account,
            machine: crate::vault::machine_stamp(),
            prompt_suggestions: suggestions_at_start(
                &spawn,
                crate::claude_stdio::prompt_suggestions::enabled_in_settings,
            ),
            settings_file: crate::user_settings::resolved_path(),
            tool_servers: tool_servers(
                crate::agent_tools::current(),
                &spawn.env,
                codex.then_some(crate::agent_tools::CodexLaunch {
                    cwd: &draft.cwd,
                    argv: &spawn.argv,
                    answer: Some(&answer),
                }),
                family.as_deref(),
            ),
            model,
            effort,
            binding: credential.and_then(|c| c.connection()).map(str::to_owned),
            session_rules: crate::context_inventory::new_session_rules(draft, &spawn),
        };
        Ok(PoolSpec {
            key,
            spawn,
            draft: draft.clone(),
            answer,
            #[cfg(unix)]
            pi_context,
        })
    }

    /// The spec for a new local session of `harness`/`preset` in `cwd`.
    async fn pool_spec(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: PathBuf,
    ) -> Result<PoolSpec, RpcError> {
        self.pool_spec_in(harness, preset, cwd, None, &PrewarmShape::default()).await
    }

    /// `pool_spec`; a `spare` (the shape of a session the person started in `cwd`, `Some` with
    /// that session's model request) asks for that model and may also start in the home folder
    /// off macOS (`protected_folders::spare_refusal`). `shape`: what a hinted chat's own
    /// `session/new` will name (its pinned model, workspace and credential), as that start reads them.
    async fn pool_spec_in(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: PathBuf,
        spare: Option<Option<String>>,
        shape: &PrewarmShape,
    ) -> Result<PoolSpec, RpcError> {
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        let r = {
            let cfg = self.config.read().await;
            self.resolve_new(&cfg, harness, &preset, None, false, None)?
        };
        let family = crate::config::derive_family(&r.agent, &r.profile);
        // A pooled agent starts before anyone asks for it: never in the home
        // folder, `/` or a privacy-protected folder.
        let refusal = if spare.is_some() {
            crate::protected_folders::spare_refusal(&cwd)
        } else {
            crate::protected_folders::unasked_refusal(&cwd)
        };
        if let Some(reason) = refusal {
            return Err(RpcError::invalid_params(reason));
        }
        let (cwd, _) = super::adoption::session_cwd(Some(cwd), None, &family, &[])?;
        let spawn_model = profile_takes_model_at_spawn(&r.profile)
            || r.defaults.env.values().any(|v| v.contains("${model}"));
        // The model a new chat here would start on (`new_session`): a spare keeps its session's;
        // a plain chat takes the start value (`start_defaults.rs`), which the key now carries
        // (`started_on`), so a prewarmed agent runs the model the chat it serves would.
        let start_model = || {
            let plain = r.preset_name.is_none()
                && r.folder_root.is_none()
                && r.profile.model.is_none()
                && !super::start_defaults::profile_sets_model(&r.profile, &r.defaults.env);
            if plain {
                self.start_defaults(&r.agent, &r.profile, &r.defaults, None).0.map(|s| s.value)
            } else {
                r.defaults.model.clone()
            }
        };
        let mut draft = super::resolve::draft_meta(super::resolve::Draft {
            id: String::new(),
            agent: &r.agent,
            profile: &r.profile,
            family: &family,
            preset: r.preset_name.clone(),
            // A model the chat pins is its spawn model, as `session/new` takes a request's
            // (`model_pinned`, lifecycle.rs).
            model_request: match (spawn_model, spare, &shape.model) {
                (false, ..) => None,
                (true, Some(model), _) => model,
                (true, None, Some(pinned)) => Some(pinned.clone()),
                (true, None, None) => start_model(),
            },
            cwd,
            agent_session_id: None,
            policy: r.defaults.policy,
            remote: false,
        });
        {
            let cfg = self.config.read().await;
            draft.cmux_preset_prompt = crate::context_inventory::preset_override(&draft, &cfg);
            // The rules a new chat captures go on its command line (`launch_args`): a pooled
            // agent started with the same ones has the same key, so the chat can take it.
            draft.cmux_context = Some(crate::context_inventory::snapshot_session(&draft, &cfg));
        }
        draft.workspace_id = shape.workspace_id.clone();
        if r.profile.kind == crate::config::HarnessKind::ClaudeStdio || family == "claude" {
            draft.session_env = shape.claude_auth.clone();
        }
        // Pooled entries start as a person's chat (`sr2_priority::mark`, `key_env`).
        draft.created_by = Some(crate::store::CreatedBy {
            kind: crate::store::CreatorKind::Person,
            workspace: shape.workspace_id.clone(),
            session: None,
            by: None,
            via: None,
        });
        self.pool_spec_for(&draft, &r.profile, &r.defaults.env, shape.credential.as_ref()).await
    }

    /// `_acpmux/prewarm`: accepted at once; after the debounce, the newest
    /// hint (and nothing older) starts warming in the background.
    pub async fn prewarm(self: &Arc<Self>, req: PrewarmRequest) -> Result<Value, RpcError> {
        if req.remote {
            return Err(RpcError::invalid_params(
                "a remote-origin connection never uses the session pool",
            ));
        }
        if req.release {
            return Ok(self.pool_release(req).await);
        }
        // Cloud opt-out and Disconnect reach bound sessions and, by the key's `binding`, the
        // entries warmed for them (`pool_withdraw_bindings`). A key or token with no binding has
        // nothing for a withdrawal to reach, and an endpoint credential is checked at launch:
        // both stay out of the pool, as Gemini and Grok credentials do.
        if req.shape.credential.as_ref().is_some_and(|credential| {
            let secret =
                credential.key_provider().is_some() || credential.uses_claude_subscription_token();
            matches!(credential.family(), CredentialFamily::Gemini | CredentialFamily::Grok)
                || credential.check_launch_destination().is_err()
                || (secret && credential.connection().is_none())
        }) {
            return Ok(json!({"accepted": false}));
        }
        if crate::launch_policy::agent_launch_disabled() {
            return Ok(
                json!({"accepted": false, "reason": crate::launch_policy::DISABLED_MESSAGE}),
            );
        }
        if !self.pool_enabled().await {
            return Ok(json!({"accepted": false, "reason": "the session pool is off"}));
        }
        // No folder named, no pooled agent: never the home folder or `/` by
        // default (LAUNCH-NO-TCC-PROMPTS).
        let Some(cwd) = req.cwd.clone().or_else(|| {
            self.sessions()
                .into_iter()
                .find(|s| !s.read_meta(|m| m.remote_origin))
                .map(|s| s.read_meta(|m| m.cwd.clone()))
        }) else {
            return Ok(json!({"accepted": false, "reason": "no folder to prewarm in"}));
        };
        if let Some(reason) = crate::protected_folders::unasked_refusal(&cwd) {
            return Ok(json!({"accepted": false, "reason": reason}));
        }
        let generation = self.pool.hint_gen.fetch_add(1, Ordering::SeqCst) + 1;
        let epochs = self.pool_harness_epochs();
        let debounce = if req.immediate {
            Duration::ZERO
        } else {
            Duration::from_millis(self.config.read().await.pool.debounce_ms)
        };
        let hub = self.clone();
        let PrewarmRequest { harness, preset, wait, trust_gate, trust_web, shape, .. } = req;
        let task = tokio::spawn(async move {
            if !debounce.is_zero() {
                let clock = lock(&hub.clock).clone();
                let at = clock.now() + debounce;
                clock.sleep_until(at).await;
            }
            if hub.pool.hint_gen.load(Ordering::SeqCst) != generation
                || harness.as_deref().is_some_and(|h| hub.pool_harness_evicted(h, &epochs))
            {
                return Ok(None);
            }
            hub.wait_startup().await;
            let spec = hub.pool_spec_in(harness, preset, cwd, None, &shape).await?;
            if trust_gate && let Some(paths) = hub.trust_gate() {
                let folder = spec.draft.cwd.to_string_lossy().into_owned();
                // Claude for a claude-stdio launcher (cmux#66062); the refusal names the folder.
                let family = hub.session_trust_family(&spec.draft).await;
                if !hub.folder_trusted_cwd(paths, folder.clone(), family, trust_web).await {
                    return Err(RpcError::invalid_params(format!(
                        "trust.pending: answer the trust question for the folder first ({folder})"
                    ))
                    .with_data(json!({"reason": "trust.pending", "cwd": folder})));
                }
            }
            let key = spec.key.clone();
            let epoch = epochs.get(&key.harness).copied().unwrap_or(0);
            if !hub.pool_want_checked(Role::Hinted, spec, Some(epoch), false).await {
                return Ok(None);
            }
            Ok::<_, RpcError>(Some(key))
        });
        if !wait {
            return Ok(json!({"accepted": true}));
        }
        let key = task.await.map_err(internal)??;
        if let Some(key) = &key {
            self.pool_settled(key).await;
        }
        Ok(json!({"accepted": true, "superseded": key.is_none(), "pool": self.pool_view_json()}))
    }

    /// `_acpmux/prewarm` with `release`: the hint for this harness in this cwd is taken back
    /// and its entry ends unless the last-used role still wants it. Starts nothing, so it
    /// needs no Trust answer. A debounced hint still waiting is not superseded: it may be
    /// another new chat's, in another folder.
    async fn pool_release(&self, req: PrewarmRequest) -> Value {
        let Some(cwd) = req.cwd else { return json!({"released": 0}) };
        // Resolve only the hint identity. Closing a draft must also
        // tear down a spare when its instructions are no longer readable.
        self.rediscover_head(req.harness.as_deref(), req.preset.as_deref()).await;
        let resolved = {
            let cfg = self.config.read().await;
            self.resolve_new(&cfg, req.harness, &req.preset, None, false, None)
        };
        let Ok(r) = resolved else { return json!({"released":0}) };
        let family = crate::config::derive_family(&r.agent, &r.profile);
        let Ok((cwd, _)) = super::adoption::session_cwd(Some(cwd), None, &family, &[]) else {
            return json!({"released":0});
        };
        let (released, ended) = lock(&self.pool.pool).release(&cwd, Some(&r.agent));
        self.pool_end_unused(ended);
        json!({"released": released})
    }

    /// Wait until `key` is not warming.
    async fn pool_settled(&self, key: &PoolKey) {
        loop {
            let rx = lock(&self.pool.pool).watch_warming(key);
            let Some(mut rx) = rx else { return };
            if rx.changed().await.is_err() {
                return;
            }
        }
    }

    /// Point `role` at `spec` and start it when nothing holds it.
    async fn pool_want(self: &Arc<Self>, role: Role, spec: PoolSpec) {
        self.pool_want_checked(role, spec, None, false).await;
    }

    /// [`pool_want`] for a spare a person's own new session wants again (`spare.rs`,
    /// `Start::Used`): paced one for one by those sessions, so it spends no breaker budget
    /// (`breaker.rs` `admit_paced`).
    async fn pool_want_paced(self: &Arc<Self>, role: Role, spec: PoolSpec) {
        self.pool_want_checked(role, spec, None, true).await;
    }

    /// [`pool_want`], aborting without inserting if `spec.key.harness` was evicted after
    /// `expected_epoch`. Returns whether the want was accepted. `paced`: a person's own new
    /// session wants it, so the breaker admits it without spending budget (`admit_paced`).
    async fn pool_want_checked(
        self: &Arc<Self>,
        role: Role,
        spec: PoolSpec,
        expected_epoch: Option<u64>,
        paced: bool,
    ) -> bool {
        let harness_epoch =
            expected_epoch.unwrap_or_else(|| self.pool_harness_gen(&spec.key.harness));
        // MDM's off as this pooled start begins: its one read, first, before any await or pool
        // lock (reviews 76 and 124), which every check of the start takes, at completion too
        // (reviews 73, 75 and 77 of #23322).
        let off = self.off_latch();
        if !self.pool_enabled().await {
            return false;
        }
        if lock(&self.pool.oversize).contains(&spec.key) {
            return false;
        }
        let (idle, spare_idle, per_harness) = {
            let cfg = self.config.read().await;
            (
                cfg.pool.idle(),
                cfg.pool.spare_idle(),
                usize::try_from(cfg.pool.hinted_per_harness).unwrap_or(usize::MAX),
            )
        };
        let now = lock(&self.clock).now();
        let wanted = {
            let mut pool = lock(&self.pool.pool);
            if self.pool_harness_gen(&spec.key.harness) != harness_epoch {
                return false;
            }
            pool.set_idle(idle);
            pool.set_spare_idle(spare_idle);
            pool.set_hinted_per_harness(per_harness);
            pool.want(role, spec.key.clone(), now)
        };
        self.pool_end_unused(wanted.evicted);
        self.start_pool_reaper();
        let Some(generation) = wanted.start else { return true };
        // Every background start spends the breaker's budget (`breaker.rs`); over it, or while
        // it is tripped, the key stays wanted with nothing started.
        let admitted = {
            let mut breaker = lock(&self.pool.breaker);
            if paced {
                breaker.admit_paced(&spec.key.harness, now)
            } else {
                breaker.admit(&spec.key.harness, now)
            }
        };
        if !admitted {
            lock(&self.pool.pool).failed(&spec.key, generation);
            return true;
        }
        #[cfg(debug_assertions)]
        crate::hub::full_access_bound::POOL_STARTS.send_modify(|n| *n += 1);
        let hub = self.clone();
        self.scope.spawn_named("pool-start", async move {
            match hub.spawn_pooled(&spec, &off).await {
                Ok(mut p) => {
                    p.ready_at = lock(&hub.clock).now();
                    let id = p.session_id.clone();
                    let back = if hub.pool.stopping.load(Ordering::SeqCst) {
                        Some(p)
                    } else {
                        let now = lock(&hub.clock).now();
                        // MDM forces full access off (#23322): an agent that came up in it is
                        // not kept, where nothing caps it until a chat takes it. The start's off is
                        // judged under the pool lock: an off pushed meanwhile has changed its
                        // count, and the push's drain takes the pool lock after it, so no entry
                        // slips between. The start-mode state's lock is never taken under the pool
                        // lock (review 76).
                        let mut pool = lock(&hub.pool.pool);
                        if (off.off() && p.runs_full_access(&spec.spawn.argv))
                            || hub.pool_harness_gen(&spec.key.harness) != harness_epoch
                        {
                            pool.failed(&spec.key, generation);
                            Some(p)
                        } else {
                            p.harness_epoch = harness_epoch;
                            pool.complete(&spec.key, generation, p, now)
                        }
                    };
                    // In the pool now (or ended below): `stop_pool` finds it there.
                    lock(&hub.pool.starting).remove(&id);
                    match back {
                        Some(p) => end_pooled(p).await,
                        None => hub.pool_after_ready().await,
                    }
                }
                Err(e) => {
                    tracing::warn!(harness = %spec.key.harness, "pooled session failed to start: {e:#}");
                    lock(&hub.pool.pool).failed(&spec.key, generation);
                }
            }
        });
        true
    }

    /// An entry became ready: measure the pool, keep it under the RSS cap
    /// (oldest first), and park ready harnesses when `pool.park` is on.
    async fn pool_after_ready(self: &Arc<Self>) {
        let (cap, park) = {
            let cfg = self.config.read().await;
            (cfg.pool.max_rss_mb.saturating_mul(1024 * 1024), cfg.pool.park)
        };
        // A ready entry whose host died (killed, OOM) is removed now rather than found dead at a
        // claim; a spare among them starts again (`spare.rs`).
        self.spare_replace_dead().await;
        let pids: Vec<u32> = lock(&self.pool.pool).ready_mut().map(|p| p.record.host_pid).collect();
        let probe = lock(&self.pool.rss).clone();
        let measured: HashMap<u32, u64> =
            tokio::task::spawn_blocking(move || pids.into_iter().map(|p| (p, probe(p))).collect())
                .await
                .unwrap_or_default();
        let (evicted, held) = {
            let mut pool = lock(&self.pool.pool);
            let mut guard = lock(&self.pool.spare_guard);
            for p in pool.ready_mut() {
                if let Some(rss) = measured.get(&p.record.host_pid) {
                    p.rss = *rss;
                }
                #[cfg(unix)]
                if park && !p.parked {
                    signal_harness(&p.record, libc::SIGSTOP);
                    p.parked = true;
                }
            }
            let evicted = pool.enforce_cap(cap, |p| p.rss);
            // A session over the cap on its own would only start again.
            let mut oversize = lock(&self.pool.oversize);
            let mut held = Vec::new();
            for (v, spare) in &evicted {
                if v.rss > cap {
                    oversize.insert(v.key.clone());
                }
                // Ended by the cap, a spare is held as if it idled out: nothing starts it again
                // on its own until the person uses its harness again (`spare_guard.rs`).
                if *spare && guard.evicted_by_cap(&v.key.harness) {
                    held.push(v.key.harness.clone());
                }
            }
            (evicted.into_iter().map(|(v, _)| v).collect::<Vec<_>>(), held)
        };
        if !evicted.is_empty() {
            tracing::info!(
                count = evicted.len(),
                "session pool over its RSS cap; oldest entries end"
            );
        }
        for harness in held {
            tracing::info!(
                %harness,
                "the RSS cap ended this spare; it starts again when the person uses the harness"
            );
        }
        self.pool_end_unused(evicted);
    }

    /// Hold a claimed entry for `session/new` until `ensure_child` takes it.
    pub(super) fn pool_claim_guard(self: &Arc<Self>, id: String) -> ClaimGuard {
        ClaimGuard { hub: self.clone(), id }
    }

    /// A claimed entry nobody took (the create failed or was cancelled):
    /// back to the pool while its key is still wanted, else it ends.
    fn pool_return_claimed(self: &Arc<Self>, id: &str) {
        let Some(p) = self.pool_take_claimed(id) else { return };
        if self.pool.stopping.load(Ordering::SeqCst) {
            self.pool_discard(vec![p]);
            return;
        }
        let now = lock(&self.clock).now();
        let key = p.key.clone();
        let restored = {
            // MDM forces full access off (#23322, review 27): a claimed entry never goes back,
            // since the push's drain may have passed it while it was claimed. Judged under the
            // pool lock, as at completion (`pool_want`), so a drain after this one finds it.
            let latch = self.off_latch();
            let mut pool = lock(&self.pool.pool);
            if latch.off()
                || p.lived_through_off()
                || p.reported_off.load(Ordering::SeqCst)
                || self.pool_harness_gen(&key.harness) != p.harness_epoch
            {
                Some(p)
            } else {
                pool.restore(&key, p, now)
            }
        };
        match restored {
            Some(p) => self.pool_discard(vec![p]),
            None => {
                tracing::info!(harness = %key.harness, "an unused claimed session went back to the pool");
                // Park it again and check the cap, as for a new entry.
                let hub = self.clone();
                if let Ok(rt) = tokio::runtime::Handle::try_current() {
                    rt.spawn(async move { hub.pool_after_ready().await });
                }
            }
        }
    }

    /// A pooled agent no chat took yet reported full access (`holding_tap`): under MDM's off its
    /// entry keeps that (`reported_off`), and it ends (`pool_end_reported`).
    pub(super) fn pool_reported(&self, id: &str, reported_off: &AtomicBool) {
        // The report's one read of MDM's off (reviews 73, 75 and 77 of #23322), before any pool
        // lock (review 76).
        let off = self.off_latch();
        if off.off() {
            reported_off.store(true, Ordering::SeqCst);
        }
        self.pool_end_reported(id, &off);
    }

    /// A pooled agent no chat took yet reported full access (`holding_tap`). Under MDM's off it
    /// ends now, ready or claimed, where nothing caps it until a chat takes it (review 46 of
    /// #23322); one still starting is judged when it completes (`pool_want`). Its argv was
    /// judged before it started (`spawn_pooled`).
    fn pool_end_reported(&self, id: &str, off: &crate::hub::full_access_bound::OffLatch) {
        if !off.off() {
            return;
        }
        let ready =
            lock(&self.pool.pool).remove_ready(|p| p.session_id == id && p.runs_full_access(&[]));
        let claimed = {
            let mut claimed = lock(&self.pool.claimed);
            let reported = claimed.get(id).is_some_and(|p| p.runs_full_access(&[]));
            if reported { claimed.remove(id) } else { None }
        };
        let ended: Vec<Pooled> = ready.into_iter().chain(claimed).collect();
        if !ended.is_empty() {
            tracing::info!(session = %id, "a pooled session reported full access, which MDM forces off: it ends");
        }
        self.pool_discard(ended);
    }

    /// `session/new` for `meta`: claim the pooled session of exactly this
    /// shape, waiting for one that is starting. Returns its reserved id,
    /// which the new session takes; None starts cold.
    /// `asked`: the answer the claim's spec asked for the person's own `cmux` entry, with its
    /// launch, whether or not a spare was found, so the session's first start reuses it.
    /// `missed`: on None, which way the claim missed ([`claim_miss`]), so a cold start's
    /// `startPoolWhy` says why it paid the agent boot (a Cloud start's row, goal M3 4 s p95).
    pub(super) async fn pool_claim(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
        asked: &mut Option<crate::agent_tools::AskedFor>,
        missed: &mut Option<String>,
    ) -> Option<String> {
        // MDM's off as this claim begins: its one read, first, before any await or pool lock
        // (reviews 76 and 122), kept with the entry it claims (`Pooled::claimed_under`, review 121
        // of #23322).
        let off = self.off_latch();
        // MDM's off comes and goes as the claim begins (reviews 120, 122 and 124).
        #[cfg(debug_assertions)]
        self.claim_blip_seam().await;
        // REMOTE-FLOOR v3: a remote-origin chain is never served.
        if meta.remote_origin || !self.pool_enabled().await {
            *missed = Some("pool_off".into());
            return None;
        }
        // A preset with a start mode or an approval starts cold: the approval
        // holds for the contents this session's own spawn reads, not the ones
        // a pooled harness started with (`hub/start_gate/preset_bind.rs`). Only
        // the person sets an approval, so no client can clear it for a claim
        // and get it back for the start.
        let approved = |p: &crate::config::Preset| p.mode.is_some() || p.mode_approval.is_some();
        if let Some(name) = &meta.preset
            && self.config.read().await.presets.get(name).is_some_and(approved)
        {
            *missed = Some("preset_approval".into());
            return None;
        }
        let Ok(spec) = self.pool_spec_for(meta, profile, defaults_env, credential).await else {
            *missed = Some("no_spec".into());
            return None;
        };
        if spec.answer.get().is_some() {
            *asked = Some(crate::agent_tools::AskedFor {
                cwd: spec.draft.cwd.clone(),
                argv: spec.spawn.argv.clone(),
                env: spec.spawn.env.clone(),
                answer: spec.answer.clone(),
            });
        }
        loop {
            // A credentialed start (cmux#45953) never ends another key's entry: only one
            // warmed with its own credential is its, and the folder's spare stays.
            // A Claude auth choice is the same: its entry is the hint's, never the plain spare.
            let plain = credential.is_none() && crate::session_env::bare(&meta.session_env);
            let Some((took, harness_epoch)) =
                spec.take_if_current(|| self.pool_take_with_epoch(&spec.key, plain)).await
            else {
                *missed = Some("folder_context_changed".into());
                return None;
            };
            match took {
                Take::Ready(mut p) => {
                    #[cfg(debug_assertions)]
                    self.claim_gap_report(&p);
                    #[cfg(debug_assertions)]
                    self.claim_off_seam();
                    // A dead host is ended; the session starts on a fresh host
                    // (`spawn_hosted_child`). A live host is kept even when its
                    // optional health query is slow: that query is a health
                    // observation, and must not turn a busy-machine wake into
                    // a cold-start failure.
                    // The link ends only once the reader sees the closed socket: a host
                    // killed just before this claim still looks live there, so its live lock
                    // decides too.
                    let lock_free =
                        p.child.host_record().is_some_and(|r| crate::agent_host::host_dead_now(&r));
                    if lock_free || !p.child.is_alive().await || p.child.is_stopped() {
                        tracing::warn!(
                            harness = %spec.key.harness,
                            "a pooled agent host is no longer live; it ends and the session starts on a fresh host"
                        );
                        self.pool_discard(vec![p]);
                        *missed = Some("host_not_live".into());
                        return None;
                    }
                    // A delivery or revocation since its key was made (also
                    // while this claim waited on its start): a cold start
                    // reads the machine's secrets afresh.
                    if p.key.machine != crate::vault::machine_stamp() {
                        tracing::info!(harness = %spec.key.harness, "pooled session discarded: the machine's delivered secrets changed");
                        self.pool_discard(vec![p]);
                        *missed = Some("secrets_changed".into());
                        return None;
                    }
                    // `stop_pool` may have drained the pool and the claims
                    // while the entry was out of both.
                    if self.pool.stopping.load(Ordering::SeqCst) {
                        self.pool_discard(vec![p]);
                        *missed = Some("pool_stopping".into());
                        return None;
                    }
                    #[cfg(unix)]
                    if p.parked {
                        signal_harness(&p.record, libc::SIGCONT);
                        p.parked = false;
                    }
                    let id = p.session_id.clone();
                    p.claimed_under = Some(off.clone());
                    p.codex_answer = Some(spec.answer.clone());
                    if let Err(p) = self.pool_insert_claimed(id.clone(), p, harness_epoch) {
                        self.pool_discard(vec![p]);
                        *missed = Some("auth_evicted".into());
                        return None;
                    }
                    // A home chat took the machine's reserved warm agent: the next home chat's
                    // folder is reserved and warmed now, so it starts warm too.
                    let (reserved, ended) = lock(&self.pool.pool).end_reserved(&spec.key);
                    self.pool_discard(ended);
                    if reserved {
                        self.refill_reserved_home(spec.key.cwd.clone());
                    }
                    return Some(id);
                }
                Take::Discard(old, fields) => {
                    tracing::info!(harness = %spec.key.harness, differing = %fields.join(","), "pooled session discarded: its key changed");
                    *missed = Some(claim_miss_key_changed(&fields));
                    self.pool_discard(old.into_iter().collect());
                    return None;
                }
                Take::Miss => {
                    *missed = Some("no_entry".into());
                    return None;
                }
                Take::Warming(mut settled) => {
                    // A live warming start is still the session the caller
                    // asked for. Wait for its process to settle; a failed or
                    // exited start notifies this watcher and the next pass
                    // falls back to a cold start. While it waits, the entry's
                    // warm call is not waited on (`claim_waits`).
                    let _waiting = self.pool_claim_waiting(&spec.key);
                    if settled.changed().await.is_err() {
                        *missed = Some("warming_ended".into());
                        return None;
                    }
                }
            }
        }
    }

    /// Count a claim waiting on `key`'s warming entry until the guard drops, and wake a warm
    /// call under way for it (`start.rs` `warm_claude`).
    fn pool_claim_waiting(&self, key: &PoolKey) -> ClaimWaiting<'_> {
        *lock(&self.pool.claim_waits).entry(key.clone()).or_insert(0) += 1;
        self.pool.claim_arrived.notify_waiters();
        ClaimWaiting { hub: self, key: key.clone() }
    }

    /// Whether a `session/new` claim waits on `key`'s warming entry now.
    pub(super) fn pool_claim_waits(&self, key: &PoolKey) -> bool {
        lock(&self.pool.claim_waits).get(key).is_some_and(|n| *n > 0)
    }

    /// The name the claimed pooled session for `id` was started with.
    pub(super) fn pool_claimed_name(&self, id: &str) -> Option<String> {
        lock(&self.pool.claimed).get(id).map(|p| p.name.clone())
    }

    /// The answer the claim of the pooled session for `id` asked for the person's own `cmux`
    /// entry (`Pooled::codex_answer`), if `session/new` claimed one.
    pub(super) fn pool_claimed_codex_answer(
        &self,
        id: &str,
    ) -> Option<crate::agent_tools::CodexAnswer> {
        lock(&self.pool.claimed).get(id).and_then(|p| p.codex_answer.clone())
    }

    /// The claimed pooled session for `id`, if `session/new` claimed one.
    pub(super) fn pool_take_claimed(&self, id: &str) -> Option<Pooled> {
        lock(&self.pool.claimed).remove(id)
    }

    /// The claimed pooled session for `id`, when it asks OpenCode to ask as `spawn` does
    /// (`opencode_ask.rs`) and runs the model and effort the chat `meta` now asks for. One
    /// claimed before the chat's policy, model or effort changed is ended, and the session
    /// starts cold: a pooled Claude Code never switches the model it was started on.
    pub(super) fn pool_take_claimed_for(
        &self,
        id: &str,
        spawn: &HarnessProfile,
        meta: &SessionMeta,
        off: &crate::hub::full_access_bound::OffLatch,
    ) -> Option<Pooled> {
        let p = self.pool_take_claimed(id)?;
        let (model, effort) = started_on(spawn, meta);
        if p.key.model != model || p.key.effort != effort {
            tracing::info!(
                session = %id,
                pooled = ?p.key.model,
                asked = ?model,
                "pooled session not taken: it runs another model or effort than the chat asks for"
            );
            self.pool_discard(vec![p]);
            return None;
        }
        // MDM forces full access off (#23322, review 32): an entry in full access by what it
        // reported while held (a mode its harness declares none for, an option) is not taken,
        // since `cap_full_access` may read the session before those reports reach it. Nor is one
        // that reported it while the off held, though it is unset now (review 76). The chat
        // starts cold under the bound.
        if p.reported_off.load(Ordering::SeqCst)
            || ((off.off() || p.lived_through_off()) && p.runs_full_access(&spawn.argv))
        {
            tracing::info!(session = %id, "pooled session not taken: it runs in full access, which MDM forces off");
            self.pool_discard(vec![p]);
            return None;
        }
        // Nor is one an off passed by while it was claimed (review 69). An off from here on finds
        // the agent once the chat runs it (`end_every_managed_full_access`).
        if p.off_since_claim() {
            tracing::info!(session = %id, "pooled session not taken: MDM forced full access off since its claim");
            self.pool_discard(vec![p]);
            return None;
        }
        if p.opencode_asks == spawn.env.contains_key(crate::opencode_ask::MARKER) {
            return Some(p);
        }
        tracing::info!(session = %id, "pooled session not taken: the chat's policy changed since the claim");
        self.pool_discard(vec![p]);
        None
    }

    /// `ensure_child` takes a claimed pooled session for `session`: move its
    /// record into the hosts directory, log its host start and held lines,
    /// switch it live, and record what its harness answered. An entry that
    /// cannot be promoted is ended and the caller starts cold. Also whether its
    /// held lines report full access (review 71 of #23322), read as they go live.
    pub(super) async fn adopt_pooled(
        self: &Arc<Self>,
        session: &Arc<Session>,
        mut p: Pooled,
    ) -> anyhow::Result<(Arc<ChildAgent>, bool)> {
        // As in `start_hosted`: the session's old host is gone, so a host this build could not
        // speak to no longer counts, cleared before the pooled record goes live so no off push in
        // between ends the pooled agent for it (#26337).
        session.floor.new_host_here();
        if let Err(e) = agent_host::promote(&pool_dir(), &agent_host::hosts_dir(), &p.record) {
            self.scope.spawn_named("end-pooled", end_pooled(p));
            return Err(e);
        }
        // Its record is in the hosts directory now (`host_view.rs`).
        self.hosts_changed(None);
        self.forget_adopted_caller(&session.id, &p.record.incarnation);
        self.record_preview_format(session, p.preview);
        let tap = self.session_tap(session);
        let mut started = json!({
            "incarnation": p.record.incarnation.clone(),
            "hostPid": p.record.host_pid,
            "hostBuild": p.record.host_build.clone()
        });
        if session.read_meta(|m| m.remote_origin) {
            started.set("remoteEnvPolicy", crate::agent::REMOTE_ENV_POLICY_ID.into());
        }
        self.append_host_started(session, started);
        // Its first adoption resumes from a checkpoint, not the whole log (`checkpoint.rs`).
        self.prime_adoption_checkpoint(session, &p.record.incarnation);
        // A new host: its log is read back again under MDM's off, no end is pending for it, and
        // none of its reports waits (`full_access_bound.rs`).
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        session.floor.full_access_end_pending.store(false, Ordering::SeqCst);
        session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        #[cfg(debug_assertions)]
        self.adopt_report(&p);
        let reported = {
            let mut slot = p.tap.lock().unwrap_or_else(|e| e.into_inner());
            let mut reported = false;
            if let TapSlot::Held(held) = &mut *slot {
                reported = start::held_reports_full_access(held, p.new_result.as_ref());
                for (dir, msg, host_seq) in held.drain(..) {
                    tap(dir, &msg, host_seq);
                }
            }
            *slot = TapSlot::Live(tap);
            reported
        };
        if let Some(target) = p.target.take() {
            let _ = target.send(session.inbound_tx().clone());
        }
        let child = p.child.clone();
        *session.child.lock().await = Some(child.clone());
        self.wake_idle_reaper();
        self.spawn_inbound_loop(session).await;
        let init = &p.init;
        let steering = super::steer_end::init_supports_steering(init);
        session.steering.store(steering, Ordering::SeqCst);
        {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            m.agent_info = init.get("agentInfo").cloned();
            m.agent_capabilities = init.get("agentCapabilities").cloned();
            m.steering = steering;
        }
        // What it says about asking before its tools, and whether acpmux believes it.
        self.note_asks_claim(session).await;
        if p.claude {
            let state = child.claude_state().await.unwrap_or_default();
            {
                let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                m.set_agent_session_id(state.session_id, "claude");
                // The pooled process started a fresh conversation: unstored
                // until its first turn ends.
                m.claude_unstored = true;
                m.claude_unstored_work = false;
                m.claude_profile = Some(m.harness.clone());
            }
            self.note_claude_store(session).await;
            self.write_mode_state(
                session,
                [ModeWrite::Modes(state.modes), ModeWrite::ConfigOptions(state.config_options)],
            );
        } else if let Some(res) = &p.new_result {
            let sid = res.get("sessionId").and_then(Value::as_str).map(str::to_owned);
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            // Its `session/new` carried the rules this chat captured (the key matched).
            m.cmux_rules_session = sid.clone().filter(|_| p.key.session_rules.is_some());
            m.set_agent_session_id(sid, "non-claude");
            drop(m);
            self.absorb_session_response(session, res);
        }
        self.append(session, "mux", "pool_taken", json!({"rssBytes": p.rss}));
        self.set_status(session, NotWaiting::Ready);
        self.note_launch(session, &child);
        // It started with the person's suggestions (`initialize_params`): right for theirs only.
        let asked_right = self.for_a_person(session);
        self.note_start_level(session, &child, asked_right);
        self.save_meta(session);
        let meta_now = session.meta();
        self.remember_models(&meta_now.harness, &meta_now);
        Ok((child, reported))
    }

    /// A local session was created: the harness used before it in that cwd
    /// takes the last-used role (the common back-and-forth is a hit).
    /// `claimable`: the session's own creation could have taken a pooled agent (no env, route,
    /// disallowed tools or extra folders of its own); only such a session's shape gets a spare.
    pub(super) fn pool_note_used(self: &Arc<Self>, session: &Session, claimable: bool) {
        let m = session.meta();
        if m.remote_origin {
            return;
        }
        if claimable {
            self.spare_note_used(
                &m.harness,
                m.preset.clone(),
                m.cwd.clone(),
                m.model_request.clone(),
            );
        }
        let spec: Spec = (m.harness.clone(), m.preset.clone());
        let previous = {
            let mut recent = lock(&self.pool.recent);
            let e = recent.entry(m.cwd.clone()).or_insert_with(|| (spec.clone(), None));
            if e.0 != spec {
                e.1 = Some(std::mem::replace(&mut e.0, spec));
            }
            e.1.clone()
        };
        let Some((harness, preset)) = previous else { return };
        let epoch = self.pool_harness_gen(&harness);
        let hub = self.clone();
        let cwd = m.cwd;
        tokio::spawn(async move {
            match hub.pool_spec(Some(harness), preset, cwd).await {
                Ok(spec) => {
                    hub.pool_want_checked(Role::LastUsed, spec, Some(epoch), false).await;
                }
                Err(e) => tracing::debug!("last-used harness not poolable: {}", e.message),
            }
        });
    }

    /// The owner withdrew these connection bindings (`agent/credentials.update`): every entry
    /// warmed with one ends, ready or warming, and so does one a `session/new` claimed but has
    /// not taken. A hint still in its debounce is superseded, so it never starts with a binding
    /// withdrawn meanwhile (another pending hint only starts cold).
    pub(crate) fn pool_withdraw_bindings(&self, bindings: &std::collections::BTreeSet<&str>) {
        if bindings.is_empty() {
            return;
        }
        let bound = |key: &PoolKey| key.binding.as_deref().is_some_and(|b| bindings.contains(b));
        self.pool.hint_gen.fetch_add(1, Ordering::SeqCst);
        self.pool_evict_where(None, bound);
    }

    /// Config reload: every entry ends; none started under the old catalog
    /// is served.
    pub(super) fn drain_pool(&self) {
        let all = lock(&self.pool.pool).clear();
        self.pool_discard(all);
    }

    /// Daemon shutdown: no entry starts again and every entry ends (they are
    /// hidden sessions, never handed to the next daemon). Bounded.
    pub(super) async fn stop_pool(&self) {
        self.pool.stopping.store(true, Ordering::SeqCst);
        // One reaper waits on it; a stored permit ends a reaper that is not
        // waiting yet.
        self.pool.stop.notify_one();
        let mut all = lock(&self.pool.pool).clear();
        all.extend(lock(&self.pool.claimed).drain().map(|(_, p)| p));
        // Starts still running: their hosts end by nonce proof; the start
        // itself then fails on its closed link.
        let starting: Vec<HostRecord> = lock(&self.pool.starting).drain().map(|(_, r)| r).collect();
        let ends = futures::future::join(
            futures::future::join_all(all.into_iter().map(end_pooled)),
            futures::future::join_all(starting.iter().map(end_pooled_host)),
        );
        if tokio::time::timeout(END_GRACE * 3, ends).await.is_err() {
            tracing::warn!("pooled sessions did not end in time; the next daemon ends them");
        }
    }

    /// At daemon start, before adoption: end every host a previous daemon
    /// left in the pool directory (its pooled sessions were never taken).
    pub(super) async fn sweep_pool_hosts(&self) {
        let dir = pool_dir();
        let Ok((good, bad)) = agent_host::load_records(&dir) else { return };
        for (_, record) in good {
            end_pooled_host(&record).await;
            // A crash between promote's two renames left the lock in hosts/.
            let hosts = agent_host::hosts_dir();
            if agent_host::liveness(&hosts, &record.session_id, &record.start_nonce)
                != Liveness::Dead
            {
                super::hosts::end_host_blocking(
                    hosts.clone(),
                    record.session_id.clone(),
                    Some(record.start_nonce.clone()),
                    Some(record.host_pid),
                )
                .await;
            }
            agent_host::remove_promoted(&dir, &record);
        }
        for b in bad {
            let ended = super::hosts::end_host_blocking(
                dir.clone(),
                b.session_id.clone(),
                b.start_nonce.clone(),
                b.host_pid,
            )
            .await;
            if ended {
                let _ = crate::home_fs::remove_file(&b.path);
            }
        }
    }

    /// One reaper task per hub while the pool holds entries; it stops when
    /// the pool empties, on `stop_pool`, or when `hub.shutdown` is notified.
    fn start_pool_reaper(self: &Arc<Self>) {
        if self.pool.reaper.swap(true, Ordering::SeqCst) {
            self.pool.wake.notify_one();
            return;
        }
        let hub = self.clone();
        tokio::spawn(async move {
            // A reaper that panics gives its claim back as it unwinds, so the next pooled entry
            // starts a new one instead of waking a reaper that is gone.
            let mut claim = ReaperClaim { flag: &hub.pool.reaper, held: true };
            loop {
                let shut = AtomicBool::new(false);
                let stopped = async {
                    tokio::select! {
                        _ = hub.shutdown.notified() => shut.store(true, Ordering::SeqCst),
                        _ = hub.pool.stop.notified() => shut.store(true, Ordering::SeqCst),
                    }
                };
                let state = hub.pool.clone();
                run_reaper(
                    &state.pool,
                    &state.wake,
                    stopped,
                    || {
                        let empty = lock(&state.pool).is_empty();
                        (!empty && !state.stopping.load(Ordering::SeqCst))
                            .then(|| lock(&hub.clock).clone())
                    },
                    |expired| {
                        tracing::info!(count = expired.len(), "idle pooled sessions exit");
                        hub.pool_end_unused(expired);
                    },
                    RSS_TICK,
                    || {
                        // An idle harness grows (opencode does): measure
                        // again and keep the pool under its cap.
                        let hub = hub.clone();
                        tokio::spawn(async move { hub.pool_after_ready().await });
                    },
                )
                .await;
                claim.release();
                // An entry added while the reaper was leaving restarts it.
                let again = !shut.load(Ordering::SeqCst)
                    && !lock(&hub.pool.pool).is_empty()
                    && !hub.pool.stopping.load(Ordering::SeqCst)
                    && !hub.stopping.load(Ordering::SeqCst)
                    && !hub.pool.reaper.swap(true, Ordering::SeqCst);
                claim.held = again;
                if !again {
                    return;
                }
            }
        });
    }
}

/// A claim on a pooled entry, held by `session/new` until `ensure_child`
/// takes the entry. Dropping it on any other path (an error after the
/// claim, or the request future dropped) puts the entry back or ends it.
pub(super) struct ClaimGuard {
    hub: Arc<Hub>,
    id: String,
}

impl Drop for ClaimGuard {
    fn drop(&mut self) {
        self.hub.pool_return_claimed(&self.id);
    }
}

/// Debug builds only: the mode in the file `ACPMUX_TEST_POOL_ADOPT_REPORT_FILE` names is held as a
/// report of `p`'s harness that came after the take's check and before its lines go to the chat
/// (review 71 of #23322); the chat's own reading of it never comes. Release builds have no seam.
/// "<mode> unset": then the report is noted as the tap notes one and MDM's off is unset before
/// the chat takes it (review 77).
#[cfg(debug_assertions)]
impl Hub {
    fn adopt_report(&self, p: &Pooled) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_ADOPT_REPORT_FILE") else { return };
        let Ok(text) = std::fs::read_to_string(file) else { return };
        let mut words = text.split_whitespace();
        hold_mode_report(p, words.next().unwrap_or_default());
        if words.next() == Some("unset") {
            self.pool_reported(&p.session_id, &p.reported_off);
            self.update_start_mode_state(None, |s| s.full_access_managed = None);
        }
    }

    /// Debug builds only: while the file `ACPMUX_TEST_POOL_CLAIM_OFF_FILE` names exists, MDM's off
    /// begins and is unset again while a chat claims a pooled agent, after the claim took it out
    /// of the pool and before its liveness check (review 69 of #23322).
    fn claim_off_seam(&self) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_CLAIM_OFF_FILE") else { return };
        if std::path::Path::new(&file).exists() {
            self.update_start_mode_state(None, |s| s.full_access_managed = Some(false));
            self.update_start_mode_state(None, |s| s.full_access_managed = None);
        }
    }

    /// Debug builds only: while the file `ACPMUX_TEST_POOL_TAKE_OFF_FILE` names exists, MDM's off
    /// is pushed and then unset as a chat takes the pooled agent it claimed, past the take's
    /// checks (review 69 of #23322).
    pub(super) fn take_off_seam(self: &Arc<Self>) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_TAKE_OFF_FILE") else { return };
        if std::path::Path::new(&file).exists() {
            let hub = self.clone();
            tokio::spawn(async move {
                hub.apply_full_access_push(Some(false)).await;
                hub.apply_full_access_push(None).await;
            });
        }
    }

    /// Debug builds only: the mode in the file `ACPMUX_TEST_POOL_CLAIM_REPORT_FILE` names is held as
    /// a report of `p`'s harness that came while a chat claimed it, out of both the ready and the
    /// claimed entries, as the tap reports one; then MDM's off is unset (review 76 of #23322).
    fn claim_gap_report(&self, p: &Pooled) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_CLAIM_REPORT_FILE") else { return };
        let Ok(mode) = std::fs::read_to_string(file) else { return };
        hold_mode_report(p, mode.trim());
        self.pool_reported(&p.session_id, &p.reported_off);
        self.update_start_mode_state(None, |s| s.full_access_managed = None);
    }
}

/// Holds `mode` as a `current_mode_update` of `p`'s harness session (the seams above).
#[cfg(debug_assertions)]
fn hold_mode_report(p: &Pooled, mode: &str) {
    let sid = p.new_result.as_ref().and_then(|r| r["sessionId"].as_str()).unwrap_or_default();
    let update = json!({"sessionId": sid, "update": {"sessionUpdate": "current_mode_update",
                                                     "currentModeId": mode}});
    let msg = Message::Notification {
        method: crate::rpc::method::SESSION_UPDATE.to_owned(),
        params: Some(update),
    };
    if let TapSlot::Held(held) = &mut *p.tap.lock().unwrap_or_else(|e| e.into_inner()) {
        held.push((Direction::In, msg, None));
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "reaper_claim_tests.rs"]
mod reaper_claim_tests;

/// A key-changed miss as `startPoolWhy` reads it: `key_changed` then each differing
/// [`PoolKey`] field in snake_case (`key_changed,machine,tool_servers`), within the 200 bytes
/// cmux-tui-core's start note takes.
pub(crate) fn claim_miss_key_changed(fields: &[&str]) -> String {
    let mut out = String::from("key_changed");
    for f in fields {
        let mut snake = String::new();
        for c in f.chars() {
            if c.is_ascii_uppercase() {
                snake.push('_');
                snake.push(c.to_ascii_lowercase());
            } else if c.is_ascii_lowercase() {
                snake.push(c);
            }
        }
        if out.len() + 1 + snake.len() > 200 {
            break;
        }
        out.push(',');
        out.push_str(&snake);
    }
    out
}

/// A claim counted in `claim_waits` until it stops waiting (`Hub::pool_claim_waiting`).
struct ClaimWaiting<'a> {
    hub: &'a Hub,
    key: PoolKey,
}

impl Drop for ClaimWaiting<'_> {
    fn drop(&mut self) {
        let mut waits = lock(&self.hub.pool.claim_waits);
        if let Some(n) = waits.get_mut(&self.key) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                waits.remove(&self.key);
            }
        }
    }
}
