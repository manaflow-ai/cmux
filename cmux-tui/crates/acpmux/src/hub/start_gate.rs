//! Starting a session in a mode that does not ask without the person:
//! the caller token (inherit), approved presets and the refusal that names
//! where to approve. The rules and the threat model are in `hub/person.rs`
//! ("Starting in a mode that does not ask"), (a), (b) and (d).

use super::person::{REASON, person_required, valid_key};
use super::*;
use cmux_json::JsonSet as _;

mod preset_bind;
pub(crate) use preset_bind::StartGrant;

pub use crate::meta_fields::CALLER_FIELD;
pub use crate::person_tokens::{
    CALLER_ENV_KEYS, CALLER_SOCKET_ENV, CALLER_TOKEN_ENV, caller_env, caller_token,
};
/// `_meta.acpmux` field of `session/new`: the mode the session starts in.
pub const START_MODE_FIELD: &str = "mode";

/// Caller tokens of an earlier daemon run, by session: the one each host
/// this run adopted started its harness with (`Hub::adopt_caller_token`).
/// An agent host outlives its daemon (an update restarts acpmux), and its
/// harness and MCP servers keep the earlier run's token, so the host keeps
/// it in its owner-only record (`HostRecord::caller_token`) beside its
/// `owner_token`, which grants more (the harness's own stdio): reading the
/// record gains nothing that token did not already give. The run that adopts
/// the host accepts it for that one session until a new host of the session
/// starts. A token that proves nothing is refused with how to get a new one
/// (`acpmux session restart`, `server/subsessions.rs`).
fn adopted_callers() -> &'static std::sync::Mutex<HashMap<String, String>> {
    static ADOPTED: std::sync::OnceLock<std::sync::Mutex<HashMap<String, String>>> =
        std::sync::OnceLock::new();
    ADOPTED.get_or_init(Default::default)
}

/// Whether `token` is the caller token of `session_id` (constant time).
pub fn caller_proves(session_id: &str, token: &str) -> bool {
    valid_key(token) && cmux_local_auth::tokens_match(token, &caller_token(session_id))
}

/// Remove `_meta.acpmux.callerSession` from any request's params and return
/// its `(sessionId, token)`. Only a first `initialize` is ever read
/// (`server/mod.rs`); everywhere else it is dropped unread.
pub fn take_caller(params: &mut Value) -> Option<(String, String)> {
    let taken = params
        .pointer_mut("/_meta/acpmux")
        .and_then(Value::as_object_mut)
        .and_then(|m| m.remove(CALLER_FIELD))?;
    let field = |k: &str| taken.get(k).and_then(Value::as_str).map(str::to_owned);
    Some((field("sessionId")?, field("token")?))
}

/// The name of this host the refusal names (module docs, (d)): the host
/// name without a trailing `.local`, as the person sees it in cmux NEXT.
pub fn host_label() -> &'static str {
    static HOST: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    HOST.get_or_init(|| {
        let name = read_host_name().unwrap_or_default();
        let name = name.trim();
        let name = name.strip_suffix(".local").unwrap_or(name);
        if name.is_empty() { "this machine".to_owned() } else { name.to_owned() }
    })
}

#[cfg(unix)]
fn read_host_name() -> Option<String> {
    let mut buf = [0u8; 256];
    // SAFETY: a writable buffer of the length passed; gethostname writes at
    // most that many bytes.
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
    Some(String::from_utf8_lossy(&buf[..end]).into_owned())
}

#[cfg(not(unix))]
fn read_host_name() -> Option<String> {
    std::env::var("COMPUTERNAME").ok()
}

/// The refusal of a mode that does not ask (module docs, (d)): one
/// sentence that names where the person approves it. `start`: a
/// `session/new`; else a mode change of a running session. `local`: the
/// unix socket or the local app; a Web or peer client never learns this
/// host's name (it reads "the Mac that runs it" instead, and no `host`).
pub fn mode_person_required(
    mode: &str,
    preset: Option<&str>,
    start: bool,
    local: bool,
) -> RpcError {
    let host = if local { host_label() } else { "the Mac that runs it" };
    let message = match (start, preset) {
        (true, Some(p)) => format!(
            "mode {mode} does not ask before it acts, so only the person starts a session in it: approve preset {p} once in cmux NEXT on {host}, or start the session there"
        ),
        (true, None) => format!(
            "mode {mode} does not ask before it acts, so only the person starts a session in it: start it in cmux NEXT on {host}, approve a preset with this mode there once and use acpmux new --preset NAME, or start without --mode: the session then runs in the person's own start mode"
        ),
        (false, _) => format!(
            "mode {mode} does not ask before it acts, so only the person sets it: set it in cmux NEXT on {host}, or start the session from a preset approved there once"
        ),
    };
    let mut data = json!({"reason": REASON, "mode": mode, "preset": preset});
    if local {
        data.set("host", json!(host));
    }
    RpcError::new(-32000, message).with_data(data)
}

/// What a `session/new` asks to start in (module docs, (a) and (b)).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StartMode {
    /// `_meta.acpmux.mode`, else the preset's mode.
    pub mode: String,
    /// The preset the request names, for the refusal.
    pub preset: Option<String>,
    /// The request starts the named preset as it is: its own mode, its
    /// harness, no adopted conversation and no model, effort, policy, route
    /// or env of its own (module docs, (b)); a folder is fine. A route swaps
    /// the provider's base URL and keys, so it counts as env.
    pub preset_fits: bool,
    /// `preset_fits`, and the person approved the preset's current contents.
    /// The start checks it again against the contents the session resolved
    /// and spawned with (`start_gate/preset_bind.rs`).
    pub preset_approved: bool,
    /// The request adopts a conversation (`_meta.acpmux.adopt`), which may be
    /// a session already running: a mode that does not ask never applies to
    /// it without the person.
    pub adopts: bool,
}

impl StartMode {
    /// From `session/new` params against `cfg`; None when no mode is asked.
    pub fn of(params: &Value, cfg: &crate::config::Config) -> Option<Self> {
        let meta = params.pointer("/_meta/acpmux");
        let pick = |key: &str| -> Option<String> {
            meta.and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .or_else(|| params.get(key).and_then(Value::as_str))
                .map(str::to_owned)
        };
        let requested =
            meta.and_then(|m| m.get(START_MODE_FIELD)).and_then(Value::as_str).map(str::to_owned);
        let preset_name = pick("preset");
        let preset = preset_name.as_deref().and_then(|n| cfg.presets.get(n));
        let mode = requested.or_else(|| preset.and_then(|p| p.mode.clone()))?;
        let adopts = meta.and_then(|m| m.get("adopt")).is_some_and(|v| !v.is_null());
        let harness = pick("harness");
        let given = |key: &str| meta.and_then(|m| m.get(key)).or_else(|| params.get(key));
        let overrides =
            ["model", "effort", "policy", "route"].into_iter().any(|k| pick(k).is_some())
                || given("env")
                    .is_some_and(|e| !e.is_null() && e.as_object().is_none_or(|o| !o.is_empty()));
        let preset_fits = preset.is_some_and(|p| {
            p.mode.as_deref() == Some(mode.as_str())
                && harness.as_deref().is_none_or(|h| h == p.harness)
                && !adopts
                && !overrides
        });
        let preset_approved = preset_fits && preset.is_some_and(|p| p.mode_approved());
        Some(Self { mode, preset: preset_name, preset_fits, preset_approved, adopts })
    }
}

/// The start mode a `session/new` names (`StartMode`), with who asks it, carried into the start
/// (`NewRequest::start_mode_ask`): a fresh Claude Code chat spawns in it when it passes the same
/// checks `Hub::start_in_mode` runs after the start (`start_mode.rs` `claude_spawn_asked_mode`),
/// so no `set_permission_mode` waits out Claude Code's boot. `start_in_mode` still checks it.
#[derive(Clone, Debug)]
pub struct StartModeAsk {
    pub(crate) start: StartMode,
    /// The connection is the person (`Conn::is_person`).
    pub(crate) person: bool,
    /// The proven caller session (`Conn::caller`).
    pub(crate) caller: Option<String>,
}

/// What a start-level grant checks (`Hub::names_start_level`): the request as it
/// resolves now, or the session as it started.
#[derive(Clone, Copy)]
pub(crate) enum LevelTarget<'a> {
    /// The resolved profile name, profile and whether it is a folder profile.
    Request { agent: &'a str, profile: &'a HarnessProfile, folder: bool },
    /// The started session.
    Session(&'a crate::store::SessionMeta),
}

impl Hub {
    /// The session a first unix socket `initialize` proved it runs in
    /// (`hub/person.rs` (a)): `(sessionId, token)` from [`take_caller`],
    /// when the token is that session's on this run and the session is here.
    pub fn proven_caller(&self, (id, token): (String, String)) -> Option<String> {
        let proves = self.caller_known(&id, &token);
        if proves && self.resolve(&id).is_ok_and(|s| s.id == id) { Some(id) } else { None }
    }

    /// Before a first unix socket `initialize` binds its caller: a token that proves nothing yet
    /// waits for this run's adoption of the hosts a restart left (`adopt_agent_hosts`). An
    /// agent's MCP servers connect anew for each call, so right after an update they reach this
    /// run with the earlier run's token before adoption knows it (`adopt_caller_token`); bound
    /// then, the call was refused as another chat's (bg tasks lost on 2026-11-01). Waits for
    /// nothing outside a restart; a token adoption does not know is still refused after it.
    pub(crate) async fn settle_caller(&self, session_id: &str, token: &str) {
        if self.caller_known(session_id, token) {
            return;
        }
        let _ = self.adoption_ready.subscribe().wait_for(|ready| *ready).await;
    }

    /// Whether `token` proves session `session_id` to this run: its own token, the one the
    /// adopted host's record kept, or one an earlier run gave out that the session still
    /// accepts (`caller_registry.rs`), so an agent that outlived its daemon is known from the
    /// first request, before or without its host's adoption.
    fn caller_known(&self, session_id: &str, token: &str) -> bool {
        caller_proves(session_id, token)
            || self.adopted_caller_proves(session_id, token)
            || self.caller_registry.proves(session_id, token)
    }

    /// This run gave session `session_id`'s token to a process other than its harness (a
    /// workflow runner): a later run knows it too (`caller_registry.rs`).
    pub(crate) fn caller_issued(&self, session_id: &str) {
        self.caller_registry.issued(session_id, &caller_token(session_id));
    }

    /// Whether `token` is the caller token session `session_id`'s adopted
    /// host started its harness with under an earlier daemon run (constant time).
    fn adopted_caller_proves(&self, session_id: &str, token: &str) -> bool {
        let adopted = adopted_callers().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        adopted
            .get(session_id)
            .is_some_and(|known| valid_key(token) && cmux_local_auth::tokens_match(token, known))
    }

    /// A host of session `session_id` was adopted (`hosts.rs`): its harness
    /// and the MCP servers it started keep the caller token from the host's
    /// record, so this run knows the session by that token too. A token of
    /// this run, a malformed one or none (a host of an older build) records
    /// nothing. Answers whether the agent holds a token this run knows (the
    /// record's, or the one the registry kept for host `incarnation`,
    /// `caller_registry.rs`): false asks for a restart between turns
    /// (`Hub::restart_unproven`).
    pub(super) fn adopt_caller_token(
        &self,
        session_id: &str,
        token: Option<String>,
        incarnation: &str,
    ) -> bool {
        let known = token.as_deref().is_some_and(valid_key)
            || self.caller_registry.knows_host(session_id, incarnation);
        let mut adopted =
            adopted_callers().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        match token.filter(|t| valid_key(t) && !caller_proves(session_id, t)) {
            Some(token) => adopted.insert(session_id.to_owned(), token),
            None => adopted.remove(session_id),
        };
        known
    }

    /// A new host `incarnation` of session `session_id` started: its harness
    /// has this run's token, which the registry keeps for the next run
    /// (`caller_registry.rs`), and the adopted one's process group is gone.
    pub(super) fn forget_adopted_caller(&self, session_id: &str, incarnation: &str) {
        adopted_callers()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(session_id);
        self.caller_registry.host_started(session_id, &caller_token(session_id), incarnation);
    }

    /// A `session/new` without the person (module docs, (a), (b)): a mode
    /// that does not ask only through an approved preset or from a caller
    /// session in that mode. Checked against the harness the request
    /// resolves to now; the handler checks the started session again.
    pub(super) async fn session_new_check(
        &self,
        caller: Option<&str>,
        params: &Value,
    ) -> Result<(), RpcError> {
        let meta = params.pointer("/_meta/acpmux");
        let pick = |key: &str| {
            meta.and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .or_else(|| params.get(key).and_then(Value::as_str))
                .map(str::to_owned)
        };
        // A session on a peer: that peer checks it.
        if pick("peer").is_some_and(|p| !p.is_empty()) {
            return Ok(());
        }
        let adopted =
            crate::adopt::AdoptRequest::from_meta(meta).ok().flatten().and_then(|a| a.harness);
        let harness = pick("harness").or(adopted);
        // As the handler does next (`rediscover.rs`): a harness installed since the catalog
        // loaded is checked here too, never skipped as not startable and then started.
        self.rediscover_head(harness.as_deref(), pick("preset").as_deref()).await;
        let (family, target, bridge, start) = {
            let cfg = self.config.read().await;
            let Some(start) = StartMode::of(params, &cfg) else { return Ok(()) };
            let cwd = params.get("cwd").and_then(Value::as_str).map(std::path::Path::new);
            match self.resolve_new(
                &cfg,
                harness,
                &pick("preset"),
                pick("model").as_deref(),
                false,
                cwd,
            ) {
                Ok(r) => (
                    crate::config::derive_family(&r.agent, &r.profile),
                    (r.agent.clone(), r.profile.clone(), r.folder_root.is_some()),
                    crate::codex_app_server::is_profile_launch(&r.profile.argv),
                    start,
                ),
                // Not startable: the handler answers why.
                Err(_) => return Ok(()),
            }
        };
        let (agent, profile, folder) = target;
        let target = LevelTarget::Request { agent: &agent, profile: &profile, folder };
        self.start_mode_check(caller, &family, target, bridge, &start).await.map(|_| ())
    }

    /// Whether a client that is not the person may start a session of
    /// `family` in `start` (module docs, (a), (b)), and why; the refusal
    /// names where to approve it (d). An adopt never takes a mode that does
    /// not ask: it may find a session already running, which only the
    /// person widens (`session/set_mode`). A mode that asks needs nothing:
    /// one the asking table lists for `family`, or on the Codex bridge
    /// (`bridge`) its `ask` or `read-only` (`start_mode.rs` `NARROW_MODES`),
    /// which the table leaves out because it refuses Codex for the Web. An
    /// adopt never takes the bridge's: the session it finds may run another
    /// harness than the one it was created on. A caller in the bridge lends
    /// its mode only to the bridge: the same id on another Codex harness (the
    /// codex-acp adapter's `read-only`) may be wider.
    pub(crate) async fn start_mode_check(
        &self,
        caller: Option<&str>,
        family: &str,
        target: LevelTarget<'_>,
        bridge: bool,
        start: &StartMode,
    ) -> Result<StartGrant, RpcError> {
        // The family whose modes the configured harness offers (`Hub::trusted_mode_family`): a
        // launcher profile of Claude Code (`claude-sr2`) asks in Claude's `default` and `plan`
        // too; an agent that only names itself Claude Code does not.
        let modes_of = match target {
            LevelTarget::Request { agent, profile, folder } => {
                crate::web_modes::trusted_mode_family(
                    (!folder).then_some(profile),
                    crate::config::derive_family(agent, profile),
                )
            }
            LevelTarget::Session(meta) => self.trusted_mode_family(meta),
        };
        if self.web_modes().config_value_asks(&modes_of, None, Some(start.mode.as_str()))
            || (bridge
                && !start.adopts
                && super::start_mode::NARROW_MODES.contains(&start.mode.as_str()))
        {
            return Ok(StartGrant::Asks);
        }
        if start.adopts {
            return Err(mode_person_required(&start.mode, start.preset.as_deref(), true, true));
        }
        if start.preset_approved {
            return Ok(StartGrant::Preset);
        }
        if self.names_start_level(caller, target, start).await {
            return Ok(StartGrant::StartLevel);
        }
        // A caller in full access names a full-access mode of any family: a start that names
        // none inherits it anyway (`full_access_children.rs`).
        if !start.adopts
            && start.preset.is_none()
            && super::start_mode::is_full_access(&start.mode)
            && self.starter_runs_full_access(caller)
        {
            return Ok(StartGrant::Inherit);
        }
        // The caller's mode now, on the session the daemon bound it to.
        let inherits = match caller.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id)) {
            Some(s) => {
                let m = s.meta();
                crate::web_modes::family_of(&m) == family
                    && crate::web_modes::mode_of(&m).as_deref() == Some(start.mode.as_str())
                    && (bridge || !self.may_run_bridge(&m).await)
            }
            None => false,
        };
        if inherits {
            Ok(StartGrant::Inherit)
        } else {
            Err(mode_person_required(&start.mode, start.preset.as_deref(), true, true))
        }
    }

    /// Whether a plain `session/new` that names full-access mode `start.mode`
    /// asks for nothing a start that names no mode does not already get
    /// (cmux#37392: a Chief's `cmux chat new --mode bypassPermissions` was
    /// refused although every agent runs in bypass by the person's rule): no
    /// adopt and no preset (a preset's chat keeps its harness's own mode), and
    /// the target would start in exactly that mode with none named
    /// (`Hub::plain_start_is` for the request: the person's start level for the
    /// profile is full access with `sessions.allowFullAccess` on, the mode is
    /// the full-access one the harness offers, no folder profile and no profile
    /// that pins its mode; `Hub::plain_session_is` again on the started
    /// session). Also Claude Code's own Auto, which a running chat may move to
    /// without the person under the same start level or the harness's own
    /// (`Hub::plain_own_start_is`). A proven caller session must itself run
    /// full access: a chat it starts is never wider than it
    /// (`hub/start_mode.rs`, "Inherit").
    async fn names_start_level(
        &self,
        caller: Option<&str>,
        target: LevelTarget<'_>,
        start: &StartMode,
    ) -> bool {
        if start.adopts || start.preset.is_some() {
            return false;
        }
        // The full-access mode a start naming none gets here, or Claude Code's own Auto under a
        // start level that covers it (`plain_own_start_is`).
        let plain = match target {
            LevelTarget::Request { agent, profile, folder } => {
                self.plain_start_is(agent, profile, folder, &start.mode).await
                    || self.plain_own_start_is(agent, profile, folder, &start.mode).await
            }
            LevelTarget::Session(meta) => {
                self.plain_session_is(meta, &start.mode).await
                    || self.plain_own_session_is(meta, &start.mode).await
            }
        };
        if !plain {
            return false;
        }
        match caller {
            None => true,
            Some(id) => self.resolve(id).ok().filter(|s| s.id == id).is_some_and(|s| {
                crate::web_modes::mode_of(&s.meta())
                    .is_some_and(|m| super::start_mode::is_full_access(&m))
            }),
        }
    }

    /// Whether session `s` runs the Codex bridge both as it was created (its
    /// recorded argv) and as its harness is configured now, which a respawn
    /// (`lifecycle.rs` `child_for`) starts (`web_modes::any_mode_for_web`).
    async fn runs_bridge(&self, s: &Session) -> bool {
        let meta = s.meta();
        crate::web_modes::any_mode_for_web(&meta, self.profile_now(&meta).await.as_ref())
    }

    /// The profile session `m` would start from now, as a respawn resolves it
    /// (`lifecycle.rs` `child_for`): its catalog harness or its folder profile.
    async fn profile_now(&self, m: &crate::store::SessionMeta) -> Option<HarnessProfile> {
        let cfg = self.config.read().await;
        super::resolve::session_profile(&cfg, &m.harness, &m.cwd, m.remote_origin).ok()
    }

    /// Whether session `m` may run the Codex bridge: as it was created (its
    /// recorded argv) or as its harness is configured now.
    async fn may_run_bridge(&self, m: &crate::store::SessionMeta) -> bool {
        crate::codex_app_server::is_profile_launch(&m.harness_argv)
            || self
                .profile_now(m)
                .await
                .is_some_and(|p| crate::codex_app_server::is_profile_launch(&p.argv))
    }

    /// Whether a `session/new` keeps the harness's own start mode rather
    /// than the default one (`hub/start_mode.rs`): it names its own
    /// (`StartMode`, set after the start), or a caller session (`caller`,
    /// never the person) runs in a mode that asks, so a chat it starts is
    /// never wider than it ((a)). A caller that is the chat's starter
    /// ([`Hub::starter_of`]) instead gives it its own level (`start_mode.rs`,
    /// "Inherit").
    pub(crate) async fn keeps_harness_mode(&self, caller: Option<&str>, params: &Value) -> bool {
        if StartMode::of(params, &*self.config.read().await).is_some() {
            return true;
        }
        if self.starter_of(false, caller).is_some() {
            return false;
        }
        let caller = caller.and_then(|id| self.resolve(id).ok());
        caller.is_some_and(|s| {
            let m = s.meta();
            let family = self.trusted_mode_family(&m);
            self.web_modes().config_value_asks(
                &family,
                None,
                crate::web_modes::mode_of(&m).as_deref(),
            )
        })
    }

    /// The caller session a `session/new` inherits from (`start_mode.rs`, "Inherit"): the one
    /// `caller` proved (an agent's call, never the person), unless the connection is `web` (a
    /// remote one, which has none), or the session is one a remote connection started.
    pub(crate) fn starter_of(&self, web: bool, caller: Option<&str>) -> Option<String> {
        let id = caller.filter(|_| !web)?;
        let s = self.resolve(id).ok().filter(|s| s.id == id)?;
        (!s.read_meta(|m| m.remote_origin)).then(|| s.id.clone())
    }

    /// A `_acpmux/presets` write without the person (module docs, (b)): no
    /// approval, and no `mode` that does not ask for the preset's family.
    pub(super) async fn preset_mode_check(&self, params: &Value) -> Result<(), RpcError> {
        if params.get("approveMode").and_then(Value::as_bool) == Some(true) {
            return Err(person_required("approving a preset's mode"));
        }
        let Some(mode) = params.pointer("/set/mode").filter(|v| !v.is_null()) else {
            return Ok(());
        };
        let refused = || person_required("a preset mode that does not ask");
        let mode = mode.as_str().ok_or_else(refused)?;
        let family = {
            let cfg = self.config.read().await;
            let name = params.get("name").and_then(Value::as_str);
            let harness = params
                .pointer("/set/harness")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .or_else(|| name.and_then(|n| cfg.presets.get(n)).map(|p| p.harness.clone()));
            harness.and_then(|h| cfg.resolve_harness(&h).ok()).map(|profile| {
                crate::web_modes::profile_mode_family(&profile, &cfg.harnesses[&profile])
            })
        };
        match family {
            Some(f) if self.web_modes().config_value_asks(&f, None, Some(mode)) => Ok(()),
            _ => Err(refused()),
        }
    }

    /// The start mode `params` names, for a spawn in it (`StartModeAsk`): never a preset's (its
    /// approval is bound to what the session resolved, `preset_bind.rs`) nor an adopt's.
    pub(crate) async fn start_mode_ask(
        &self,
        person: bool,
        caller: Option<&str>,
        params: &Value,
    ) -> Option<StartModeAsk> {
        let start = StartMode::of(params, &*self.config.read().await)?;
        (start.preset.is_none() && !start.adopts).then(|| StartModeAsk {
            start,
            person,
            caller: caller.map(str::to_owned),
        })
    }

    /// A new session's start mode (`hub/person.rs` (a), (b)):
    /// `_meta.acpmux.mode`, else its preset's. The request check ran
    /// against the harness the request resolved to; this checks again
    /// against the session as it started (`person`: the connection is the
    /// person), with a preset's approval held against the contents the
    /// session resolved and spawned with, then sets the mode. A refused or
    /// failed mode ends a session this request created (never one an adopt
    /// found already running).
    pub(crate) async fn start_in_mode(
        self: &Arc<Self>,
        person: bool,
        caller: Option<&str>,
        params: &Value,
        s: &Arc<Session>,
        adopting: bool,
    ) -> Result<(), RpcError> {
        let Some((start, bound)) = self.bound_start(params, s).await else { return Ok(()) };
        // A start mode that would not ask, on a chat whose narrower policy needs one that does
        // (`policy_mode.rs`): the chat keeps its policy's mode and starts anyway.
        let wanted = json!({"modeId": start.mode});
        if let Err(e) = self.refuse_wider_mode(s, method::SESSION_SET_MODE, &wanted).await {
            // Spawned in that mode (`claude_spawn_asked_mode`, a policy changed since): it never
            // runs wider than its policy, so the start fails as a refused mode does.
            if !adopting && spawned_in(s, &start.mode) {
                let _ = self.kill(s, true).await;
                return Err(e);
            }
            tracing::warn!(session = %s.id, mode = %start.mode, "start mode skipped: {}", e.message);
            self.append(
                s,
                "mux",
                "start_default_skipped",
                json!({"modeId": start.mode, "error": e.message}),
            );
            return Ok(());
        }
        let bridge = !person && self.runs_bridge(s).await;
        let checked = if person {
            Ok(StartGrant::Person)
        } else {
            let meta = s.meta();
            self.start_mode_check(
                caller,
                &crate::web_modes::family_of(&meta),
                LevelTarget::Session(&meta),
                bridge,
                &start,
            )
            .await
        };
        let applied = match checked {
            Ok(grant) => match self.start_set_mode(s, &start.mode, adopting).await {
                // The bridge's mode set on what runs now: `set_mode` may have respawned the
                // harness from a profile changed since the check.
                Ok(_)
                    if bridge
                        && matches!(grant, StartGrant::Asks)
                        && !self.runs_bridge(s).await =>
                {
                    Err(mode_person_required(&start.mode, start.preset.as_deref(), true, true))
                }
                Ok(_) => {
                    // A mode granted because the caller runs in it is cmux's own only when the
                    // caller's is: a mode the caller's harness reported by itself passes on no
                    // `mode_set_by_cmux` (`trust_wait.rs` `full_access_by_cmux`).
                    // A start-level grant from a caller is no wider than the caller either
                    // (`names_start_level`), so it is held to the same rule.
                    if matches!(grant, StartGrant::Inherit | StartGrant::StartLevel)
                        && caller.is_some()
                        && !self.mode_is_cmux_set(caller)
                    {
                        s.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_set_by_cmux = None;
                        self.save_meta(s);
                    }
                    self.note_start_grant(s, grant, bound);
                    Ok(())
                }
                Err(e) => Err(e),
            },
            Err(e) => Err(e),
        };
        if let Err(e) = applied {
            if !adopting {
                let _ = self.kill(s, true).await;
            }
            return Err(e);
        }
        Ok(())
    }

    /// `set_mode` for `start_in_mode`. A chat that spawned in the mode (`claude_spawn_asked_mode`)
    /// already runs it: the switch's own gates (`forward_as`) run, and nothing goes to the agent,
    /// whose answer would come only once Claude Code booted.
    async fn start_set_mode(
        self: &Arc<Self>,
        s: &Arc<Session>,
        mode: &str,
        adopting: bool,
    ) -> Result<Value, RpcError> {
        if adopting || !spawned_in(s, mode) {
            return self.set_mode(s, mode).await;
        }
        let params = json!({"modeId": mode});
        if super::start_mode::requests_full_access(method::SESSION_SET_MODE, &params)
            && !self.off_latch().allows_full_access()
        {
            return Err(super::start_mode::full_access_off());
        }
        self.refuse_wider_mode(s, method::SESSION_SET_MODE, &params).await?;
        self.append(s, "mux", "mode", params.clone());
        Ok(params)
    }

    /// Whether session `caller` runs in the mode cmux last set on it (`SessionMeta::mode_set_by_cmux`).
    fn mode_is_cmux_set(&self, caller: Option<&str>) -> bool {
        caller.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id)).is_some_and(|s| {
            let m = s.meta();
            m.mode_set_by_cmux.is_some() && crate::web_modes::mode_of(&m) == m.mode_set_by_cmux
        })
    }

    /// A bare "agent process closed" from a process that died while it
    /// started (`initialize`, `session/new`): the same error with the last
    /// stderr line that says why, once the inbound loop has taken what the
    /// process printed. Any other error is returned as is.
    pub(super) async fn explain_start_failure(session: &Session, mut e: RpcError) -> RpcError {
        if e.message != "agent process closed" {
            return e;
        }
        let last = || {
            // The tail holds cleaned lines (`Session::stderr_stream`).
            session
                .stderr_tail
                .lock()
                .unwrap()
                .iter()
                .rev()
                .find(|l| super::exit_reason::explains_exit(l))
                .cloned()
        };
        Self::drain_inbound(session).await;
        let mut found = last();
        if found.is_none() {
            // The stderr reader can trail stdout's close by a moment: one
            // bounded wait for its last lines, then the bare error.
            tokio::time::sleep(std::time::Duration::from_millis(150)).await;
            Self::drain_inbound(session).await;
            found = last();
        }
        if let Some(line) = found {
            e.message = format!(
                "agent process closed ({}): {line}",
                session.read_meta(|m| m.harness.clone())
            );
        }
        e
    }
}

/// Whether `s` runs `mode` because cmux set it (`SessionMeta::mode_set_by_cmux`), as a Claude Code
/// chat spawned in its start mode does (`lifecycle.rs`).
fn spawned_in(s: &Session, mode: &str) -> bool {
    let m = s.meta();
    m.mode_set_by_cmux.as_deref() == Some(mode)
        && crate::web_modes::mode_of(&m).as_deref() == Some(mode)
}
