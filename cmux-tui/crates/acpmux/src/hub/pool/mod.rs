//! Hidden pre-created sessions, so a harness switch skips a 1 to 15 s adapter
//! cold start (plans/cmux-next/acp-usability.md 2b).
//!
//! An entry is a warm `__agent-host` with `initialize` answered and its session created. A
//! reserved id and `hosts/pool/` (`agent_host::POOL_DIR_NAME`) keep it out of
//! `_acpmux/sessions`, status counts, the quit census and the store; its log stays in memory.
//!
//! `session/new` claims an exact key (origin, cwd, harness, preset, argv, system prompt sha256,
//! env and credential fingerprint, account); `ensure_child` takes it after host adoption,
//! moving the record to `hosts/` and the held log into the session log.
//!
//! Policy (`policy.rs`): two per cwd (previous and `_acpmux/prewarm`-hinted harness); one hinted
//! per harness (`pool.hintedPerHarness`), ended on `release`; one spare per used harness
//! (`spare.rs`, `pool.spareIdleMinutes`, persisted, replaced on death); 1 GB RSS cap; idle exit
//! (`pool.idleMinutes`, default 10) or `pool.park` (off, SIGSTOP). Never for remote-origin
//! chains (REMOTE-FLOOR v3). The next daemon sweeps a crashed one's (`sweep_pool_hosts`).
//!
//! `$/cancel_request` drops a `session/new` (`server/in_flight.rs`, `request_cancel.rs`);
//! `ClaimGuard` returns its entry.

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

/// Progress report interval, not a deadline.
const START_PROGRESS: Duration = Duration::from_secs(10);
/// Bound once a harness got CPU yet never answers.
// timeout: a fed but silent harness is wedged; frees prewarm resources.
const START_HAZARD: Duration = Duration::from_secs(30 * 60);
/// A long fallback for platforms that cannot expose one process's CPU signal.
// timeout: no per-process CPU, so a finite bound past starvation.
const START_UNREAD_HAZARD: Duration = Duration::from_secs(2 * 60 * 60);
/// How often the pool's RSS is measured again while it holds entries.
const RSS_TICK: Duration = Duration::from_secs(60);
/// Forwarded `session/new` envelope: the peer link's bound for a silent, open handler.
// timeout: a connected remote that never answers; keepalive catches dead peers. Well
// past the old 90 s pooled cutoff.
pub(crate) const SESSION_NEW_BUDGET: Duration = Duration::from_secs(9 * 60);
/// How long an ended entry's host gets before it is ended by nonce proof.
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
    auth: auth::AuthCache,
    /// Per cwd: newest and previous (harness, preset).
    recent: StdMutex<HashMap<PathBuf, (Spec, Option<Spec>)>>,
    rss: StdMutex<RssProbe>,
    /// Starting hosts by id; `stop_pool` ends them.
    starting: StdMutex<HashMap<String, HostRecord>>,
    /// Keys whose session alone is over the RSS cap: never started again.
    oversize: StdMutex<std::collections::HashSet<PoolKey>>,
    /// `pool-spares.json`, read lazily.
    spares: StdMutex<Option<Vec<spare::Remembered>>>,
    /// Serializes writes: newest list wins.
    spare_file: StdMutex<()>,
    /// Dead spares to restart (`spare.rs`).
    spare_restart: StdMutex<Vec<String>>,
    spare_wake: Notify,
    /// One person spare check at a time.
    spare_presence_busy: AtomicBool,
    /// Retry time after refused person spare (off, RSS cap, no spec).
    spare_presence_retry_at: StdMutex<Option<std::time::Instant>>,
    /// Holds capped, refuses unfit, rate-limits own spares (`spare_guard.rs`).
    spare_guard: StdMutex<spare_guard::SpareGuard>,
    /// The one budget every background start spends (`breaker.rs`).
    breaker: StdMutex<breaker::StartBreaker>,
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
            auth: auth::AuthCache::default(),
            recent: StdMutex::new(HashMap::new()),
            rss: StdMutex::new(Arc::new(tree_rss_bytes)),
            starting: StdMutex::new(HashMap::new()),
            oversize: StdMutex::new(Default::default()),
            spares: StdMutex::new(None),
            spare_file: StdMutex::new(()),
            spare_restart: StdMutex::new(Vec::new()),
            spare_wake: Notify::new(),
            spare_presence_busy: AtomicBool::new(false),
            breaker: StdMutex::new(breaker::StartBreaker::default()),
            spare_presence_retry_at: StdMutex::new(None),
            spare_guard: StdMutex::new(Default::default()),
        }
    }
}

/// One hidden session, ready for a `session/new` to take.
pub(super) struct Pooled {
    session_id: String,
    /// `ACPMUX_SESSION_NAME`; kept unless the request renames.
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
    /// Preview format pinned at prewarm (`agent::pinned_preview_format`).
    preview: crate::hub::questions::PreviewFormat,
    /// Reported full access under MDM's off (`pool_reported`); bars a chat even after unset
    /// (review 76 of #23322).
    reported_off: Arc<AtomicBool>,
    /// MDM's off since start (`pool_want`), sticky past unset: an entry claimed through an off
    /// never reaches a chat (review 120 of #23322).
    started: crate::hub::full_access_bound::OffLatch,
    /// MDM's off since claim (`pool_claim`), even before the start read it (review 121).
    claimed_under: Option<crate::hub::full_access_bound::OffLatch>,
    /// `PoolSpec::answer` for the `cmux` entry; read by `record_spawn_inputs`.
    codex_answer: Option<crate::agent_tools::CodexAnswer>,
    /// Ready time (`pool_want`), for churn (`breaker.rs`).
    ready_at: Duration,
}

impl Pooled {
    /// `started` merged with `claimed_under`; used by `reach_or_start`.
    pub(in crate::hub) fn lived_off(&self) -> crate::hub::full_access_bound::OffLatch {
        match &self.claimed_under {
            Some(claim) => self.started.merge(claim),
            None => self.started.clone(),
        }
    }

    /// An off held since start or claim (`lived_off`).
    fn lived_through_off(&self) -> bool {
        self.lived_off().off()
    }

    /// Off since claim (review 69 of #23322).
    fn off_since_claim(&self) -> bool {
        self.claimed_under.as_ref().is_some_and(crate::hub::full_access_bound::OffLatch::began)
    }

    /// `reported_off`, kept past the entry's end (review 77 of #23322).
    pub(super) fn reported_off(&self) -> Arc<AtomicBool> {
        self.reported_off.clone()
    }
}

/// What a pooled session is started from, and the key it is served under.
struct PoolSpec {
    key: PoolKey,
    spawn: HarnessProfile,
    draft: SessionMeta,
    /// Codex's `cmux` entry answer, asked once off the runtime; key, spare and claim share it.
    answer: crate::agent_tools::CodexAnswer,
}

/// `_acpmux/prewarm`: the harness (and preset) the pane is about to use.
#[derive(Debug, Clone, Default)]
pub struct PrewarmRequest {
    pub harness: Option<String>,
    pub preset: Option<String>,
    pub cwd: Option<PathBuf>,
    /// Answer once the hinted entry is ready or failed (tests, benchmarks).
    pub wait: bool,
    /// Withdraw the hint; its entry ends unless another role wants it.
    pub release: bool,
    /// Asked over a remote-origin connection: refused.
    pub remote: bool,
    /// Whether the request came from a gated LocalApp/Web path.
    pub trust_gate: bool,
    /// Web-origin: auto-trust isn't a Trust answer (`trust::web_session_level`).
    pub trust_web: bool,
    /// What this chat's `session/new` will ask (cmux#45953), so keys match.
    pub shape: PrewarmShape,
}

/// A hint's `session/new` parts beyond harness and folder: `_meta.acpmux.model`,
/// `.workspaceId`, `.credentials` (local socket only). Key/token hints need a binding
/// `pool_withdraw_bindings` reaches; endpoint ones are declined.
#[derive(Debug, Clone, Default)]
pub struct PrewarmShape {
    pub model: Option<String>,
    pub workspace_id: Option<String>,
    pub credential: Option<crate::agent_credentials::AgentCredential>,
    /// Claude auth env (`claude_cloud_auth::requested_env`); a Cloud start names one.
    pub claude_auth: std::collections::BTreeMap<String, String>,
}

/// Pool lock; poisoning is ignored (plain data), not fatal.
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

/// `agents.promptSuggestions` as `spawn`'s host reads it once at start; `None` if it reads none.
fn suggestions_at_start(spawn: &HarnessProfile, enabled: impl FnOnce() -> bool) -> Option<bool> {
    uses_prompt_suggestions(spawn).then(enabled)
}

/// Tool server names ([`PoolKey::tool_servers`]); Codex gets no `cmux` beside the
/// person's HTTP `cmux`, so older spares miss.
fn tool_servers(
    tools: crate::agent_tools::AgentTools,
    env: &std::collections::BTreeMap<String, String>,
    codex: Option<crate::agent_tools::CodexLaunch<'_>>,
) -> String {
    // The tools answer, even with no cmux CLI; spare env and entry carry it.
    let answer = match env.get(crate::agent_tools::TOOLS_ANSWER_ENV).map(String::as_str) {
        _ if crate::agent_tools::cut_off(env) => "off",
        Some("on") => "on",
        Some(_) => "off",
        None if tools.cmux_for_agents => "on",
        None => "off",
    };
    let tools = tools.scoped(env);
    let tools = match codex {
        Some(launch) => tools.without_cmux_beside_an_http_entry(launch, env),
        None => tools,
    };
    let mut names: Vec<String> = tools.servers.iter().map(|s| s.name.clone()).collect();
    names.push(format!("answer:{answer}"));
    // Hash the person's `cmux` entry (Codex's answer) and env answer: older spares miss.
    if let Some(launch) = codex {
        let entry = crate::agent_tools::persons_cmux_entry(launch, env);
        let mut h = std::collections::hash_map::DefaultHasher::new();
        std::hash::Hash::hash(&entry, &mut h);
        names.push(format!("cmux-entry:{:016x}", std::hash::Hasher::finish(&h)));
        let listed = serde_json::Value::Array(names.iter().map(|n| json!({"name": n})).collect());
        if let Some(sent) = crate::agent_tools::person_entry_env(&listed, launch, env, "") {
            let answer = sent
                .get(crate::agent_tools::CMUX_SERVER)
                .and_then(|server| server.get("env"))
                .and_then(|env| env.get(crate::agent_tools::TOOLS_ANSWER_ENV))
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
                .to_owned();
            names.push(format!("cmux-entry-env:{answer}"));
        }
    }
    names.join(",")
}

#[cfg(test)]
#[path = "suggestions_tests.rs"]
mod suggestions_tests;

/// Model and effort `spawn_pooled` passes `claude_stdio::spawn_plan` for `draft`, as on
/// the command line. `(None, None)` for non-Claude harnesses.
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

#[cfg(test)]
#[path = "key_tests.rs"]
mod key_tests;
#[cfg(test)]
#[path = "model_tests.rs"]
mod model_tests;

#[cfg(all(test, unix))]
mod prewarm_tests;

/// `PoolState::reaper` claim. Drop on panic clears the flag so `start_pool_reaper`
/// starts anew; normal exit releases by hand (a successor may hold it).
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
        .filter(|(k, _)| k.as_str() != crate::sr2_priority::PERSON_ENV)
        // Manifest markers are the session's.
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

/// `initialize` for every harness (pooled and own).
pub(in crate::hub) fn initialize_params() -> Value {
    json!({
        "protocolVersion": 1,
        "clientCapabilities": {
            // FS via acpmux so policy and rules gate all edits.
            "fs": {"readTextFile": true, "writeTextFile": true},
            // ACP draft #1992 (`crate::subagents`).
            "subagents": {},
            "terminal": false,
            // codex-acp 1.10.0 strips `subagents`, reads this JetBrains AIR flag instead;
            // without it subagent turns never arrive. Drop once fixed.
            "_meta": {"jetbrains": {"air": {"version": 1, "capabilities": ["nativeSubagentSessions"]}}}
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
        // Credential in the spawn, so the auth fingerprint matches only it.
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
        // Auth choice keys it even if env drops it.
        draft.session_env.get(crate::claude_cloud_auth::AUTH).hash(&mut h);
        // Codex's `cmux` answer, once per spec.
        let answer = crate::agent_tools::CodexAnswer::default();
        let codex = crate::agent_tools::is_codex(draft, Some(profile));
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
            ),
            model,
            effort,
            binding: credential.and_then(|c| c.connection()).map(str::to_owned),
        };
        Ok(PoolSpec { key, spawn, draft: draft.clone(), answer })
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

    /// `pool_spec`; a `spare` keeps its session's model, may use home off macOS
    /// (`protected_folders::spare_refusal`); `shape`: what the chat's `session/new` names.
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
        // Unasked: never home, `/` or a protected folder.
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
        // The model a chat here starts on: a spare's session's, else `start_defaults.rs`'s
        // (keyed by `started_on`).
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
            // A pinned model is the spawn model (`model_pinned`).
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
            // Captured rules go on argv (`launch_args`), so keys match.
            draft.cmux_context = Some(crate::context_inventory::snapshot_session(&draft, &cfg));
        }
        draft.workspace_id = shape.workspace_id.clone();
        draft.session_env = shape.claude_auth.clone();
        // The pool is the person's (an agent's create warms nothing, `lifecycle.rs`; a pooled
        // Claude Code starts for the person, `start.rs`): an entry starts as a person's chat
        // would, so its agent asks sr2 for the person's reserve (`sr2_priority::mark`) like the
        // chat that takes it. Drafted with no creator, it ran without, and its key (which hashed
        // the mark, `key_env`) never matched a person's chat.
        draft.created_by = Some(crate::store::CreatedBy {
            kind: crate::store::CreatorKind::Person,
            workspace: shape.workspace_id.clone(),
            session: None,
        });
        self.pool_spec_for(&draft, &r.profile, &r.defaults.env, shape.credential.as_ref()).await
    }

    /// `_acpmux/prewarm`: replies now; the newest hint warms later.
    pub async fn prewarm(self: &Arc<Self>, req: PrewarmRequest) -> Result<Value, RpcError> {
        if req.remote {
            return Err(RpcError::invalid_params(
                "a remote-origin connection never uses the session pool",
            ));
        }
        if req.release {
            return Ok(self.pool_release(req).await);
        }
        // Withdrawal reaches entries by `binding` (`pool_withdraw_bindings`); unbound keys,
        // tokens and endpoint credentials stay out, like Gemini, Grok.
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
        // No folder: no spare (LAUNCH-NO-TCC-PROMPTS).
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
        let debounce = Duration::from_millis(self.config.read().await.pool.debounce_ms);
        let hub = self.clone();
        let PrewarmRequest { harness, preset, wait, trust_gate, trust_web, shape, .. } = req;
        let task = tokio::spawn(async move {
            if !debounce.is_zero() {
                let clock = lock(&hub.clock).clone();
                let at = clock.now() + debounce;
                clock.sleep_until(at).await;
            }
            if hub.pool.hint_gen.load(Ordering::SeqCst) != generation {
                return Ok(None);
            }
            hub.wait_startup().await;
            let spec = hub.pool_spec_in(harness, preset, cwd, None, &shape).await?;
            if trust_gate && let Some(paths) = hub.trust_gate() {
                let folder = spec.draft.cwd.to_string_lossy().into_owned();
                // claude-stdio is Claude (cmux#66062).
                let family = hub.session_trust_family(&spec.draft).await;
                if !hub.folder_trusted_cwd(paths, folder.clone(), family, trust_web).await {
                    return Err(RpcError::invalid_params(format!(
                        "trust.pending: answer the trust question for the folder first ({folder})"
                    ))
                    .with_data(json!({"reason": "trust.pending", "cwd": folder})));
                }
            }
            let key = spec.key.clone();
            hub.pool_want(Role::Hinted, spec).await;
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

    /// `release`: entry ends unless last-used wants it; needs no Trust. A pending
    /// debounced hint stays (maybe another chat's).
    async fn pool_release(&self, req: PrewarmRequest) -> Value {
        let Some(cwd) = req.cwd else { return json!({"released": 0}) };
        // The key it was pooled under; none means nothing pooled.
        let Ok(spec) = self.pool_spec(req.harness, req.preset, cwd).await else {
            return json!({"released": 0});
        };
        let (released, ended) =
            lock(&self.pool.pool).release(&spec.key.cwd, Some(&spec.key.harness));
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
        // One read of MDM's off, before any await or lock (reviews 76, 124; 73, 75, 77 of #23322).
        let off = self.off_latch();
        if !self.pool_enabled().await {
            return;
        }
        if lock(&self.pool.oversize).contains(&spec.key) {
            return;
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
            pool.set_idle(idle);
            pool.set_spare_idle(spare_idle);
            pool.set_hinted_per_harness(per_harness);
            pool.want(role, spec.key.clone(), now)
        };
        self.pool_end_unused(wanted.evicted);
        self.start_pool_reaper();
        let Some(generation) = wanted.start else { return };
        // Spends breaker budget (`breaker.rs`); over it, nothing starts.
        if !lock(&self.pool.breaker).admit(&spec.key.harness, now) {
            lock(&self.pool.pool).failed(&spec.key, generation);
            return;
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
                        // MDM's off (#23322): an agent started in full access isn't kept. Judged under the
                        // pool lock so no entry slips past a drain; start-mode lock never nested (review 76).
                        let mut pool = lock(&hub.pool.pool);
                        if off.off() && p.runs_full_access(&spec.spawn.argv) {
                            pool.failed(&spec.key, generation);
                            Some(p)
                        } else {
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
    }

    /// Entry ready: cap RSS (oldest first), park if `pool.park`.
    async fn pool_after_ready(self: &Arc<Self>) {
        let (cap, park) = {
            let cfg = self.config.read().await;
            (cfg.pool.max_rss_mb.saturating_mul(1024 * 1024), cfg.pool.park)
        };
        // Drop ready entries whose host died; spares restart (`spare.rs`).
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
                // A cap-ended spare is held till its harness is used (`spare_guard.rs`).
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

    /// Unused claimed entry: back to pool if still wanted, else ends.
    fn pool_return_claimed(self: &Arc<Self>, id: &str) {
        let Some(p) = self.pool_take_claimed(id) else { return };
        if self.pool.stopping.load(Ordering::SeqCst) {
            self.pool_discard(vec![p]);
            return;
        }
        let now = lock(&self.clock).now();
        let key = p.key.clone();
        let restored = {
            // MDM's off (#23322, review 27): claimed entries never return; judged under the pool
            // lock (`pool_want`).
            let latch = self.off_latch();
            let mut pool = lock(&self.pool.pool);
            if latch.off() || p.lived_through_off() || p.reported_off.load(Ordering::SeqCst) {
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

    /// Unclaimed agent reported full access (`holding_tap`): see `pool_end_reported`.
    pub(super) fn pool_reported(&self, id: &str, reported_off: &AtomicBool) {
        // One MDM-off read, before any pool lock (#23322).
        let off = self.off_latch();
        if off.off() {
            reported_off.store(true, Ordering::SeqCst);
        }
        self.pool_end_reported(id, &off);
    }

    /// Under MDM's off, an unclaimed full-access reporter ends now, ready or claimed (review 46
    /// of #23322); starting ones are judged in `pool_want`.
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

    /// Claim the pooled session matching `meta` (waiting on a starting one); its reserved id
    /// or None (cold). `asked`: the `cmux` answer, reused by the first start.
    pub(super) async fn pool_claim(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
        asked: &mut Option<crate::agent_tools::AskedFor>,
    ) -> Option<String> {
        // One MDM-off read first (reviews 76, 122), kept with the claim (review 121, #23322).
        let off = self.off_latch();
        // MDM's off comes and goes as the claim begins (reviews 120, 122 and 124).
        #[cfg(debug_assertions)]
        self.claim_blip_seam().await;
        // REMOTE-FLOOR v3: a remote-origin chain is never served.
        if meta.remote_origin || !self.pool_enabled().await {
            return None;
        }
        // A preset with start mode or approval starts cold: approval covers this spawn's
        // reads (`hub/start_gate/preset_bind.rs`); only the person sets one.
        let approved = |p: &crate::config::Preset| p.mode.is_some() || p.mode_approval.is_some();
        if let Some(name) = &meta.preset
            && self.config.read().await.presets.get(name).is_some_and(approved)
        {
            return None;
        }
        let spec = self.pool_spec_for(meta, profile, defaults_env, credential).await.ok()?;
        if spec.answer.get().is_some() {
            *asked = Some(crate::agent_tools::AskedFor {
                cwd: spec.draft.cwd.clone(),
                argv: spec.spawn.argv.clone(),
                env: spec.spawn.env.clone(),
                answer: spec.answer.clone(),
            });
        }
        loop {
            // A credentialed or auth-choice start (cmux#45953) takes only its own entry; the spare stays.
            let plain = credential.is_none() && meta.session_env.is_empty();
            let took = lock(&self.pool.pool).take_or_keep(&spec.key, plain);
            match took {
                Take::Ready(mut p) => {
                    #[cfg(debug_assertions)]
                    self.claim_gap_report(&p);
                    #[cfg(debug_assertions)]
                    self.claim_off_seam();
                    // Dead host: end it, start fresh (`spawn_hosted_child`). A slow health query doesn't
                    // fail a live one. A just-killed host may look live to the reader, so the lock decides too.
                    let lock_free =
                        p.child.host_record().is_some_and(|r| crate::agent_host::host_dead_now(&r));
                    if lock_free || !p.child.is_alive().await || p.child.is_stopped() {
                        tracing::warn!(
                            harness = %spec.key.harness,
                            "a pooled agent host is no longer live; it ends and the session starts on a fresh host"
                        );
                        self.pool_discard(vec![p]);
                        return None;
                    }
                    // Secrets changed since keying (even mid-wait): cold start rereads them.
                    if p.key.machine != crate::vault::machine_stamp() {
                        tracing::info!(harness = %spec.key.harness, "pooled session discarded: the machine's delivered secrets changed");
                        self.pool_discard(vec![p]);
                        return None;
                    }
                    // `stop_pool` may have drained it meanwhile.
                    if self.pool.stopping.load(Ordering::SeqCst) {
                        self.pool_discard(vec![p]);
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
                    lock(&self.pool.claimed).insert(id.clone(), p);
                    // Home spare taken: reserve and warm the next one.
                    let (reserved, ended) = lock(&self.pool.pool).end_reserved(&spec.key);
                    self.pool_discard(ended);
                    if reserved {
                        self.refill_reserved_home(spec.key.cwd.clone());
                    }
                    return Some(id);
                }
                Take::Discard(old, fields) => {
                    tracing::info!(harness = %spec.key.harness, differing = %fields.join(","), "pooled session discarded: its key changed");
                    self.pool_discard(old.into_iter().collect());
                    return None;
                }
                Take::Miss => return None,
                Take::Warming(mut settled) => {
                    // Wait for the warming start to settle; failure falls back to cold.
                    if settled.changed().await.is_err() {
                        return None;
                    }
                }
            }
        }
    }

    /// The name the claimed pooled session for `id` was started with.
    pub(super) fn pool_claimed_name(&self, id: &str) -> Option<String> {
        lock(&self.pool.claimed).get(id).map(|p| p.name.clone())
    }

    /// The claim's `cmux` answer for `id` (`Pooled::codex_answer`).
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

    /// Claimed pooled session for `id` if its OpenCode policy (`opencode_ask.rs`), model and
    /// effort still match `meta`; else ended, cold start.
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
        // MDM's off (#23322, review 32): skip entries that reported full access while held
        // (`cap_full_access` may miss it) or under the off (review 76); start cold.
        if p.reported_off.load(Ordering::SeqCst)
            || ((off.off() || p.lived_through_off()) && p.runs_full_access(&spawn.argv))
        {
            tracing::info!(session = %id, "pooled session not taken: it runs in full access, which MDM forces off");
            self.pool_discard(vec![p]);
            return None;
        }
        // Nor one an off passed while claimed (review 69).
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

    /// Adopt a claimed pooled entry for `ensure_child`: promote, log, go live; failure
    /// ends it (cold). Also whether held lines report full access (review 71, #23322).
    pub(super) async fn adopt_pooled(
        self: &Arc<Self>,
        session: &Arc<Session>,
        mut p: Pooled,
    ) -> anyhow::Result<(Arc<ChildAgent>, bool)> {
        // As `start_hosted`: clear the old unjudged host before going live, so no off push
        // ends this agent (#26337).
        session.floor.unjudged_host.store(false, Ordering::SeqCst);
        if let Err(e) = agent_host::promote(&pool_dir(), &agent_host::hosts_dir(), &p.record) {
            self.scope.spawn_named("end-pooled", end_pooled(p));
            return Err(e);
        }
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
        self.append(session, "mux", "host_started", started);
        // Resume from checkpoint (`checkpoint.rs`).
        self.prime_adoption_checkpoint(session, &p.record.incarnation);
        // New host: reset the off-state floor (`full_access_bound.rs`).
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
        let steering =
            init.pointer("/_meta/steering/supported").and_then(Value::as_bool).unwrap_or(false);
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
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            m.set_agent_session_id(state.session_id, "claude");
            // Fresh conversation: unstored till turn 1.
            m.claude_unstored = true;
            m.claude_unstored_work = false;
            m.claude_profile = Some(m.harness.clone());
            drop(m);
            self.write_mode_state(
                session,
                [ModeWrite::Modes(state.modes), ModeWrite::ConfigOptions(state.config_options)],
            );
        } else if let Some(res) = &p.new_result {
            let sid = res.get("sessionId").and_then(Value::as_str).map(str::to_owned);
            session
                .meta
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .set_agent_session_id(sid, "non-claude");
            self.absorb_session_response(session, res);
        }
        self.append(session, "mux", "pool_taken", json!({"rssBytes": p.rss}));
        self.set_status(session, NotWaiting::Ready);
        self.note_launch(session, &child);
        // Person's suggestions: right for theirs.
        let asked_right = self.for_a_person(session);
        self.note_start_level(session, &child, asked_right);
        self.save_meta(session);
        let meta_now = session.meta();
        self.remember_models(&meta_now.harness, &meta_now);
        Ok((child, reported))
    }

    /// Local session created: the cwd's prior harness becomes last-used. `claimable`: could
    /// take a pooled agent; only those get a spare.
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
        let hub = self.clone();
        let cwd = m.cwd;
        tokio::spawn(async move {
            match hub.pool_spec(Some(harness), preset, cwd).await {
                Ok(spec) => hub.pool_want(Role::LastUsed, spec).await,
                Err(e) => tracing::debug!("last-used harness not poolable: {}", e.message),
            }
        });
    }

    /// Bindings withdrawn: end their entries (ready, warming, claimed); supersede a
    /// debounced hint so it never starts with one.
    pub(crate) fn pool_withdraw_bindings(&self, bindings: &std::collections::BTreeSet<&str>) {
        if bindings.is_empty() {
            return;
        }
        let bound = |key: &PoolKey| key.binding.as_deref().is_some_and(|b| bindings.contains(b));
        self.pool.hint_gen.fetch_add(1, Ordering::SeqCst);
        let mut ended = lock(&self.pool.pool).remove_keys(bound);
        {
            let mut claimed = lock(&self.pool.claimed);
            let ids: Vec<String> =
                claimed.iter().filter(|(_, p)| bound(&p.key)).map(|(id, _)| id.clone()).collect();
            ended.extend(ids.iter().filter_map(|id| claimed.remove(id)));
        }
        self.pool_discard(ended);
    }

    /// Config reload: end every entry.
    pub(super) fn drain_pool(&self) {
        let all = lock(&self.pool.pool).clear();
        self.pool_discard(all);
    }

    /// Shutdown: end all entries, start none. Bounded.
    pub(super) async fn stop_pool(&self) {
        self.pool.stopping.store(true, Ordering::SeqCst);
        // Stored permit ends a late reaper.
        self.pool.stop.notify_one();
        let mut all = lock(&self.pool.pool).clear();
        all.extend(lock(&self.pool.claimed).drain().map(|(_, p)| p));
        // Running starts: end hosts by nonce.
        let starting: Vec<HostRecord> = lock(&self.pool.starting).drain().map(|(_, r)| r).collect();
        let ends = futures::future::join(
            futures::future::join_all(all.into_iter().map(end_pooled)),
            futures::future::join_all(starting.iter().map(end_pooled_host)),
        );
        if tokio::time::timeout(END_GRACE * 3, ends).await.is_err() {
            tracing::warn!("pooled sessions did not end in time; the next daemon ends them");
        }
    }

    /// At start: end hosts a prior daemon left pooled.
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

    /// One reaper; stops on empty pool, `stop_pool` or `hub.shutdown`.
    fn start_pool_reaper(self: &Arc<Self>) {
        if self.pool.reaper.swap(true, Ordering::SeqCst) {
            self.pool.wake.notify_one();
            return;
        }
        let hub = self.clone();
        tokio::spawn(async move {
            // Panic releases the claim, so a new reaper can start.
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
                        // Idle opencode grows: recheck the cap.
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

/// Held by `session/new` until `ensure_child` takes it; dropped elsewhere, returns or ends it.
pub(super) struct ClaimGuard {
    hub: Arc<Hub>,
    id: String,
}

impl Drop for ClaimGuard {
    fn drop(&mut self) {
        self.hub.pool_return_claimed(&self.id);
    }
}

/// End: resume if parked, via host, then nonce proof.
pub(super) async fn end_pooled(p: Pooled) {
    #[cfg(unix)]
    if p.parked {
        signal_harness(&p.record, libc::SIGCONT);
    }
    let _ = tokio::time::timeout(END_GRACE, p.child.terminate(END_GRACE)).await;
    end_pooled_host_only(&p.record).await;
    // Ends its `cmux` (`mcp_gateway.rs`) too.
    crate::mcp_gateway::pooled_ended(
        &crate::config::home(),
        &p.session_id,
        p.claimed_under.is_some(),
    );
}

/// Debug seam: mode in `ACPMUX_TEST_POOL_ADOPT_REPORT_FILE` = a report between take check
/// and going live (review 71, #23322); "<mode> unset" also unsets MDM's off (review 77).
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

    /// Debug: while the env's file exists, MDM off toggles after unpooling, before
    /// liveness (review 69 of #23322).
    fn claim_off_seam(&self) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_CLAIM_OFF_FILE") else { return };
        if std::path::Path::new(&file).exists() {
            self.update_start_mode_state(None, |s| s.full_access_managed = Some(false));
            self.update_start_mode_state(None, |s| s.full_access_managed = None);
        }
    }

    /// Debug: while the env's file exists, MDM off toggles past the take's checks
    /// (review 69 of #23322).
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

    /// Debug: the file's mode as a mid-claim report of `p`, in neither pool entry;
    /// then MDM off unsets (review 76 of #23322).
    fn claim_gap_report(&self, p: &Pooled) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_POOL_CLAIM_REPORT_FILE") else { return };
        let Ok(mode) = std::fs::read_to_string(file) else { return };
        hold_mode_report(p, mode.trim());
        self.pool_reported(&p.session_id, &p.reported_off);
        self.update_start_mode_state(None, |s| s.full_access_managed = None);
    }
}

/// `p`'s `current_mode_update` of `mode`.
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

/// Ends a pooled host by nonce; removes files.
async fn end_pooled_host(record: &HostRecord) {
    end_pooled_host_only(record).await;
    // Unclaimed: its MCP side goes too.
    crate::mcp_gateway::pooled_ended(&crate::config::home(), &record.session_id, false);
}

/// [`end_pooled_host`] minus MCP, for [`end_pooled`].
async fn end_pooled_host_only(record: &HostRecord) {
    let dir = pool_dir();
    if agent_host::liveness(&dir, &record.session_id, &record.start_nonce) != Liveness::Dead {
        super::hosts::end_host_blocking(
            dir.clone(),
            record.session_id.clone(),
            Some(record.start_nonce.clone()),
            Some(record.host_pid),
        )
        .await;
    }
    // Killed host: harness exits on EOF; group leavers found only by its mark.
    let nonce = record.start_nonce.clone();
    let _ = tokio::task::spawn_blocking(move || agent_host::end_left_behind(&nonce)).await;
    agent_host::remove_artifacts(&dir, record);
}

#[cfg(test)]
#[path = "reaper_claim_tests.rs"]
mod reaper_claim_tests;
