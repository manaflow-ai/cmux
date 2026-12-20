//! Part of `Hub`; see `hub/mod.rs`. `session/fork`: a new session from a
//! parent's conversation. The fork request supplies its per-session env. The
//! fork keeps the parent's cmux tools answer and same-harness Claude account
//! choice. `through` forks a Claude or Codex chat through an earlier turn
//! (`fork_at.rs`).
//!
//! A chat whose turn runs forks now, as it is (never "fork when the turn ends"):
//! a Claude or Codex chat resumes a copy of its transcript as it stands, another
//! agent forks by its own `session/fork`, and one that fails that mid-turn (OMP)
//! gets a new agent session that reads the chat's transcript with its first
//! prompt. The fork is idle: its copy of the running turn ends there as
//! cancelled, a tool call still running shown failed. The chat is not touched.

use super::*;
use cmux_json::JsonSet as _;
use std::sync::atomic::Ordering;

#[path = "fork_plan.rs"]
mod fork_plan;

/// Why a chat with no turn cannot fork: its agent holds no conversation to copy yet.
const NOTHING_TO_FORK: &str =
    "the chat has no turn yet, so there is nothing to fork; send a message first";

/// How the fork's agent gets the chat's conversation.
enum Made {
    /// A copy of the agent's own transcript (Claude, Codex), under this id.
    Copy(String),
    /// Claude's `--resume <parent> --fork-session` when the fork's process starts.
    ClaudeResume,
    /// The agent's `session/fork` answer and its new session id.
    Agent(Value, String),
    /// OpenCode's `session/fork` in the fork's own process when it starts
    /// (`fork_own_process.rs`); no agent call now.
    AgentInFork,
    /// A new agent session that gets acpmux's transcript of the chat with its first
    /// prompt (`rehydrate`): the agent could not fork the working chat.
    Fresh,
    /// An explicit empty prefix: no native resume and no transcript rehydration.
    Empty,
}

/// A fork onto another harness (`session/fork` with `_meta.acpmux.harness`): the person picked
/// another harness's model in a started chat and sent a message (Leo 2026-11-11: "if i switch to
/// a different model in a chat, it should just be able to seamlesly within the same pane do
/// stuff"). The fork runs that harness, starts on `model`, shows the chat's history by reference
/// as any fork does, and its first prompt carries the chat's transcript to the new agent
/// (`rehydrate`): no agent can resume another harness's conversation.
#[derive(Debug, Clone, Default)]
pub struct Retarget {
    /// A family or profile name, as `session/new` takes it; empty for the chat's own (a model
    /// change only).
    pub harness: String,
    /// The model the fork runs, on that harness or the chat's own (`fork_model.rs`): as the
    /// harness lists it, `HARNESS/MODEL` as `-m` spells it too, else the fork is refused.
    pub model: Option<String>,
    /// An explicit target account route for a baton-handoff fork (`Some(Some(route_id))` for a
    /// named route, `Some(None)` for the family's built-in CLI login). Starts fresh on that
    /// account and rehydrates the parent transcript, clearing the parent's `chat_store`.
    pub route: Option<Option<String>>,
    /// A remote device (the Web, or a peer forwarding for it) asked: the new harness starts as a
    /// chat that device starts would (`session/new`), remote-origin and in a reviewed asking
    /// mode the server settles (`remote_guard.rs` `settle_web_session_mode`), never in this
    /// Mac's start mode.
    pub remote: bool,
    /// The person picked it in this Mac's model menu (a person connection, not the Web): a
    /// harness with no mode that asks as much as the chat runs at its own level, as a new chat
    /// they start on it does. An agent's fork (`acpmux session fork`) is still refused
    /// (`subsession_guard.rs` `hold_mode`).
    pub person: bool,
}

/// The new harness a [`Retarget`] resolves to.
struct Target {
    /// The fork runs as a remote-origin chat ([`Retarget::remote`], or its parent was one).
    remote: bool,
    agent: String,
    profile: crate::config::HarnessProfile,
    family: String,
    spawn_model: bool,
    model: Option<String>,
    /// The names its model may be prefixed with (`fork_model::listed_model`): the harness as
    /// asked, its profile and its family.
    heads: Vec<String>,
    /// The switch named its model (`Retarget::model`): a harness that cannot run it fails the
    /// switch, as an explicit model fails `session/new`, rather than running its own default.
    explicit_model: bool,
    /// [`Retarget::person`].
    person: bool,
}

impl Hub {
    /// A fork's own turns: the turn results in its log after its `forked` record (the ones
    /// before it are the parent's, copied); its meta's `turn_count` starts at the parent's. None
    /// for a chat that is not a fork. Read once, at a first start that seeds the cost ledger
    /// (`hub/ledger` `seed`), parsing only those two kinds.
    pub(super) fn fork_own_turns(&self, meta: &SessionMeta) -> Option<u64> {
        meta.parent_id.as_ref()?;
        let (mut forked, mut turns) = (false, 0u64);
        let kinds = ["forked", "turn_result"];
        let scanned = self.store.scan_kinds(&meta.id, &kinds, &mut |e: EventRecord| {
            match e.kind.as_str() {
                "forked" => {
                    forked = true;
                    turns = 0;
                }
                _ => turns += u64::from(forked && e.dir == "mux"),
            }
            true
        });
        match scanned {
            Ok(()) => Some(turns),
            Err(e) => {
                tracing::debug!(session = %meta.id, "ledger seed: fork log: {e}");
                Some(0)
            }
        }
    }

    /// Whether the session runs Claude Code, and its profile env plus its
    /// preset's (`agent_tools::left_out`, where Claude keeps its store).
    pub(super) async fn harness_env(
        &self,
        meta: &SessionMeta,
    ) -> (bool, std::collections::BTreeMap<String, String>) {
        let cfg = self.config.read().await;
        let profile = cfg.profile(&meta.harness);
        let mut env = profile.map(|p| p.env.clone()).unwrap_or_default();
        if let Some(preset) = meta.preset.as_ref().and_then(|n| cfg.presets.get(n)) {
            env.extend(preset.env.clone());
        }
        meta.apply_chat_store(&mut env);
        (profile.is_some_and(|p| p.kind == crate::config::HarnessKind::ClaudeStdio), env)
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn fork(
        self: &Arc<Self>,
        session: &Arc<Session>,
        name: Option<String>,
        cwd: Option<PathBuf>,
        session_env: std::collections::BTreeMap<String, String>,
        workspace_id: Option<String>,
        through: Option<u64>,
        start_later: bool,
    ) -> Result<Arc<Session>, RpcError> {
        // The shared create future is large. Keep the public wrapper pointer-sized for
        // callers such as side sessions, which already nest several async operations.
        Box::pin(self.fork_with_boundary(
            session,
            name,
            cwd,
            session_env,
            workspace_id,
            through,
            None,
            start_later,
            None,
            None,
            super::fork_subagent::ForkStart::default(),
        ))
        .await
    }

    /// [`Hub::fork`] onto another harness ([`Retarget`]). A harness that resolves to the chat's
    /// own profile is an ordinary fork, on the model the retarget names (`fork_model.rs`).
    #[allow(clippy::too_many_arguments)]
    pub async fn fork_to(
        self: &Arc<Self>,
        session: &Arc<Session>,
        retarget: Retarget,
        name: Option<String>,
        cwd: Option<PathBuf>,
        session_env: std::collections::BTreeMap<String, String>,
        workspace_id: Option<String>,
        start_later: bool,
    ) -> Result<Arc<Session>, RpcError> {
        Box::pin(self.fork_with_boundary(
            session,
            name,
            cwd,
            session_env,
            workspace_id,
            None,
            None,
            start_later,
            None,
            Some(retarget),
            super::fork_subagent::ForkStart::default(),
        ))
        .await
    }

    /// [`Hub::fork`] of the chat as it is now, onto another harness or not, that starts as
    /// `start` says: a subagent's own conversation, a model, a permission mode
    /// (`fork_subagent.rs`).
    #[allow(clippy::too_many_arguments)]
    pub async fn fork_with_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        retarget: Option<Retarget>,
        name: Option<String>,
        cwd: Option<PathBuf>,
        session_env: std::collections::BTreeMap<String, String>,
        workspace_id: Option<String>,
        start_later: bool,
        start: super::fork_subagent::ForkStart,
    ) -> Result<Arc<Session>, RpcError> {
        Box::pin(self.fork_with_boundary(
            session,
            name,
            cwd,
            session_env,
            workspace_id,
            None,
            None,
            start_later,
            None,
            retarget,
            start,
        ))
        .await
    }

    /// The harness a [`Retarget`] names, or None when it is the chat's own profile, with the
    /// model a fork on the chat's own profile changes to.
    async fn retarget_to(
        &self,
        parent: &SessionMeta,
        mut retarget: Retarget,
        cwd: &Path,
    ) -> Result<(Option<Target>, Option<super::fork_model::OwnModel>), RpcError> {
        if retarget.harness.is_empty() {
            retarget.harness = parent.harness.clone();
        }
        self.rediscover_head(Some(retarget.harness.as_str()), None).await;
        let cfg = self.config.read().await;
        let remote = parent.remote_origin || retarget.remote;
        let r = self.resolve_new(
            &cfg,
            Some(retarget.harness.clone()),
            &None,
            retarget.model.as_deref(),
            remote,
            Some(cwd),
        )?;
        let family = crate::config::derive_family(&r.agent, &r.profile);
        // `${model}` in the profile or in its defaults' env, as `session/new` decides it
        // (`lifecycle.rs`): the model is a spawn parameter there, not a set_model call.
        let spawn_model = super::new_request::profile_takes_model_at_spawn(&r.profile)
            || r.defaults.env.values().any(|v| v.contains("${model}"));
        let mut heads = vec![retarget.harness.clone(), r.agent.clone(), family.clone()];
        heads.dedup();
        let head_refs: Vec<&str> = heads.iter().map(String::as_str).collect();
        // Fold catalog aliases before list validation and before a spawn-time model is saved.
        // Forks accept the same spellings as new sessions and set_model.
        retarget.model = retarget
            .model
            .as_deref()
            .map(|model| self.rewrite_model(None, &r.agent, &r.profile, model, "session/fork"))
            .transpose()?;
        if r.agent == parent.harness {
            // The chat's own harness: a model change, or an ordinary fork.
            let own = match retarget.model.as_deref() {
                Some(m) => Some(self.own_fork_model(
                    &cfg,
                    parent,
                    r.profile.kind,
                    &head_refs,
                    m,
                    spawn_model,
                )?),
                None => None,
            };
            return Ok((None, own));
        }
        if r.profile.kind == crate::config::HarnessKind::Terminal {
            return Err(super::new_request::terminal_harness_refusal(&r.agent));
        }
        let explicit_model = retarget.model.is_some();
        let mut model = retarget
            .model
            .or_else(|| r.profile.model.clone())
            .map(|model| self.rewrite_model(None, &r.agent, &r.profile, &model, "session/fork"))
            .transpose()?;
        // Taken at spawn (Claude Code): as the harness lists it (`claude/haiku` is `haiku`), and a
        // model the switch named that it does not list refused now, not at the first prompt.
        if spawn_model && let Some(m) = &model {
            let listed = self.listed_models(&cfg, &r.agent, None);
            let claude = r.profile.kind == crate::config::HarnessKind::ClaudeStdio;
            model = Some(match super::fork_model::listed_model(m, &head_refs, &listed, claude) {
                Some(m) => m,
                None if explicit_model => {
                    return Err(super::fork_model::not_listed(m, &r.agent, &listed));
                }
                None => m.clone(),
            });
        }
        Ok((
            Some(Target {
                remote,
                agent: r.agent.clone(),
                profile: r.profile.clone(),
                family,
                spawn_model,
                model,
                heads,
                explicit_model,
                person: retarget.person,
            }),
            None,
        ))
    }

    /// [`Hub::fork`] with an optional boundary (`fork_before.rs`), and with `sub` a fork that is
    /// `session`'s sub-session (`start_session` with `fork`, `hub/subsessions.rs`): its link and
    /// lineage are in its meta from the start, and its harness starts in the folder the start
    /// checked, pinned (`ensure_checked_child`), or the fork is closed and refused.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn fork_with_boundary(
        self: &Arc<Self>,
        session: &Arc<Session>,
        name: Option<String>,
        cwd: Option<PathBuf>,
        session_env: std::collections::BTreeMap<String, String>,
        workspace_id: Option<String>,
        through: Option<u64>,
        before: Option<(String, crate::store::ForkBefore)>,
        start_later: bool,
        sub: Option<SubsessionFork<'_>>,
        retarget: Option<Retarget>,
        start: super::fork_subagent::ForkStart,
    ) -> Result<Arc<Session>, RpcError> {
        let empty = before.as_ref().is_some_and(|(_, b)| b.through_seq.is_none());
        // A subagent, a model or a mode: the chat as it is now, as the person's own new chat.
        if !start.is_plain() && (before.is_some() || through.is_some() || sub.is_some()) {
            return Err(RpcError::invalid_params(
                "a fork of a subagent, or one on a picked model or mode, forks the chat as it is now",
            ));
        }
        let subagent = start.subagent.is_some();
        let (subsession, lineage, checked) = match sub {
            Some(SubsessionFork { link, lineage, checked }) => {
                (Some(link), Some(lineage), Some(checked))
            }
            None => (None, None, None),
        };
        let parent_meta = session.meta();
        // Tests only: the parent's turn records its rules while the fork is being made.
        #[cfg(test)]
        {
            let seam = self.fork_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        // Its agent started it (`created_by.rs`); a fork the person made records none.
        let created_by =
            lineage.as_ref().map(|l| super::created_by::agent(&l.parent, &parent_meta));
        let (is_claude, mut fork_env) = self.harness_env(&parent_meta).await;
        // The fork's workspace: the one the request names (typed or in its
        // env, `session_env::workspace_id`), else its parent's.
        let workspace_id = workspace_id.or_else(|| parent_meta.workspace_id.clone());
        crate::agent_displays::mark(&mut fork_env, workspace_id.as_deref());
        // The person's per-agent switch (cmux#49395), as a start gets it (`spawn.rs`), unless the
        // parent carries another Mac's answer (`cmux_tools_answer::inherited` keeps that one).
        if !parent_meta.session_env.contains_key(crate::agent_tools::TOOLS_ANSWER_ENV) {
            let family = parent_meta.family.as_deref().unwrap_or(&parent_meta.harness);
            crate::agent_tools::agent_switch_answer(
                &mut fork_env,
                crate::user_settings::text().as_deref(),
                crate::agent_tools::switch_agent(family),
            );
        }
        let cwd = cwd.unwrap_or_else(|| parent_meta.cwd.clone());
        // Its parent's recorded namespace while it works in the same folder: the fork's Codex
        // answer is read from it while its digest is the same (`session_manifest.rs`).
        crate::session_manifest::mark(&mut fork_env, parent_meta.manifest.as_ref(), &cwd);
        // The modern ForkStart route and an explicit own-harness retarget use the same
        // model validation and spawn handling.
        let mut start = start;
        let retarget = retarget.or_else(|| {
            start.model.take().map(|model| Retarget {
                harness: String::new(),
                model: Some(model),
                route: None,
                remote: parent_meta.remote_origin,
                person: false,
            })
        });
        let account_route = retarget.as_ref().and_then(|r| r.route.clone());
        // Onto another harness: its agent starts from the chat's transcript (`Made::Fresh`).
        let (target, own_model) = match retarget {
            Some(r) if before.is_none() && !empty && through.is_none() => {
                self.retarget_to(&parent_meta, r, &cwd).await?
            }
            Some(_) => {
                return Err(RpcError::invalid_params(
                    "a fork onto another harness forks the whole chat as it is now",
                ));
            }
            None => (None, None),
        };
        // Validate an explicit baton-handoff account route upfront before creating anything.
        let resolved_handoff_route: Option<(std::path::PathBuf, Option<String>)> =
            if let Some(route_choice) = account_route.clone() {
                let (dir, state, target_family, target_profile) = {
                    let cfg = self.config.read().await;
                    let (dir, state) = crate::routes::places(&cfg);
                    let (harness_name, profile) = match &target {
                        Some(t) => (t.agent.clone(), Some(t.profile.clone())),
                        None => (
                            parent_meta.harness.clone(),
                            super::resolve::session_profile(
                                &cfg,
                                &parent_meta.harness,
                                &cwd,
                                parent_meta.remote_origin,
                            )
                            .ok(),
                        ),
                    };
                    let family = profile
                        .as_ref()
                        .map(|p| crate::config::derive_family(&harness_name, p))
                        .unwrap_or_else(|| {
                            parent_meta.family.clone().unwrap_or_else(|| harness_name.clone())
                        });
                    (dir, state, family, profile)
                };
                let effective_id = match route_choice {
                    Some(id) => Some(id),
                    None => match target_family.as_str() {
                        "codex" => Some(crate::routes::CODEX_LOGIN_ROUTE_ID.to_owned()),
                        "claude" => Some(crate::routes::CLAUDE_LOGIN_ROUTE_ID.to_owned()),
                        "antigravity" => Some(crate::routes::ANTIGRAVITY_LOGIN_ROUTE_ID.to_owned()),
                        _ => None,
                    },
                };
                if let Some(ref id) = effective_id {
                    let found = crate::routes::find(dir.as_deref(), id)
                        .map_err(|e| super::route_error(&e))?;
                    if found.file.disabled {
                        return Err(super::route_error(&crate::routes::RouteError::BadParams(
                            format!(
                                "{} is turned off: turn it on before switching to it",
                                found.id
                            ),
                        )));
                    }
                    found
                        .check_local_harness(target_profile.as_ref())
                        .map_err(|e| super::route_error(&e))?;
                    let state2 = state.clone();
                    let fam2 = target_family.clone();
                    tokio::task::spawn_blocking(move || {
                        crate::routes::env_for(&found, &fam2, &state2)
                    })
                    .await
                    .map_err(|e| RpcError::internal(e.to_string()))?
                    .map_err(|e| super::route_error(&e))?;
                }
                Some((state, effective_id))
            } else {
                None
            };
        let account_handoff = resolved_handoff_route.is_some();
        // These forks do not carry the source's model connection. Refuse before copying
        // history that the new agent would otherwise replay on the machine's default.
        if !empty
            && target.is_none()
            && ((matches!(
                parent_meta.family.as_deref().unwrap_or(&parent_meta.harness),
                "gemini" | "grok"
            ) && (parent_meta.credential_withdrawn || self.has_delivered_credential(session)))
                || self.uses_local_chatgpt_plan(session).await)
        {
            return Err(super::credentials::credential_needed());
        }
        let keeps_claude_auth = target.is_none() && subsession.is_none();
        if is_claude
            && keeps_claude_auth
            && !empty
            && super::spawn::launch_requires_claude_machine_login(&parent_meta)
        {
            // Read native Claude transcripts from the store used by the parent's launch.
            let account = crate::server::claude_machine_login_env(&*self.config.read().await)
                .ok_or_else(|| {
                    super::spawn::claude_route_unavailable("claude.fork.no_machine_login")
                })?;
            fork_env.remove("CLAUDE_CONFIG_DIR");
            let config_dir = account
                .get("CLAUDE_CONFIG_DIR")
                .map(PathBuf::from)
                .or_else(|| account.get("HOME").map(|home| Path::new(home).join(".claude")));
            if let Some(dir) = config_dir {
                fork_env.insert("CLAUDE_CONFIG_DIR".into(), dir.to_string_lossy().into_owned());
            }
        }
        // What this fork shares with the chat, logged once it is made (`fork_spec.rs`).
        let spec = crate::fork_spec::ForkSpec::hub(
            checked.is_some(),
            subagent,
            target.is_some(),
            through.is_some() || before.is_some(),
        );
        // A mode of the chat's own harness is checked before anything is made; another
        // harness's — or a `cloud-v2` fork whose model switches agents — once it is up
        // (`apply_fork_start`).
        let cloud_v2_model_switch = own_model.is_some()
            && (parent_meta.harness == crate::config::CLOUD_V2_PROFILE
                || parent_meta.family.as_deref() == Some(crate::config::CLOUD_V2_PROFILE));
        if target.is_none()
            && !cloud_v2_model_switch
            && let Some(mode) = &start.mode
        {
            super::fork_subagent::check_mode(&parent_meta, mode)?;
        }
        let sid = parent_meta
            .agent_session_id
            .clone()
            // A fork whose own agent has not forked its chat yet holds that chat's conversation.
            .or_else(|| session.agent_fork_parent())
            .or_else(|| (empty || target.is_some() || subagent).then(String::new))
            .ok_or_else(|| {
                if before.is_some() {
                    super::fork_before::refused(
                        "fork.unreconstructable",
                        "no native conversation for the retained prefix",
                    )
                } else {
                    RpcError::internal("no agent session")
                }
            })?;
        // The fork's own folder as it is now, not the parent's start (`git_state.rs`).
        let git = {
            let cwd = cwd.clone();
            tokio::task::spawn_blocking(move || crate::git_state::GitState::read(&cwd))
                .await
                .unwrap_or_default()
        };
        // A `requestId`'s reserved id (`fork_request.rs`), so a retry finds this fork.
        let id = before
            .as_ref()
            .map(|(id, _)| id.clone())
            .or_else(super::fork_request::reserved_id)
            .unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
        let (turn_cut, codex_fork, opencode_fork, fork_family) = {
            let cfg = self.config.read().await;
            let profile = cfg.profile(&parent_meta.harness);
            let family = crate::agent_tools::harness_family(&parent_meta, profile);
            let opencode = family.as_deref() == Some("opencode");
            (
                profile.and_then(|p| crate::config::turn_cut(&parent_meta.harness, p)),
                // A Codex parent's profile argv, for the HTTP `cmux` entry check.
                crate::agent_tools::is_codex(&parent_meta, profile)
                    .then(|| profile.map(|p| p.argv.clone()).unwrap_or_default()),
                opencode,
                family,
            )
        };
        if before.is_some() && turn_cut.is_none() {
            return Err(super::fork_before::refused(
                "fork.unsupported",
                "the source harness no longer supports prompt boundaries",
            ));
        }
        let cut = through.filter(|_| turn_cut.is_some());
        let working = matches!(parent_meta.status, SessionStatus::Running | SessionStatus::Waiting);
        // The chat's running turn, which the fork copies cut off now.
        // A subagent's fork copies the subagent, not the chat's running turn.
        let running =
            if !empty && !subagent && working && cut.is_none() { session.turn() } else { None };
        // Claude forks by `--resume <parent> --fork-session`, which needs a stored
        // conversation; a chat with no turn has none, and its fork would fail at its
        // first prompt ("No conversation found"). Refuse before a chat is made.
        if !empty
            && !subagent
            && target.is_none()
            && !account_handoff
            && is_claude
            && cut.is_none()
            && parent_meta.turn_count == 0
            && !working
        {
            return Err(RpcError::invalid_params(NOTHING_TO_FORK));
        }
        let mut turn_count = parent_meta.turn_count;
        let mut note: Option<String> = None;
        let fresh_note = |harness: &str| {
            format!(
                "{harness} cannot fork a chat mid-turn, so this fork's agent starts from the chat's transcript"
            )
        };
        // The parent's recorded rules as its agent's transcript was copied, read under
        // `input_handoff`: a prompt written before the copy has recorded what it carried
        // (`steer_end.rs` runs its `on_sent` under the handoff), and one written after it is
        // not in the copy. The handoff is held for a file copy, and for `session/fork` only
        // until its request is written: never while an agent answers.
        let rules_of = |m: &SessionMeta| (m.cmux_rules_in_transcript, m.cmux_rules_seq);
        let mut rules_at_copy = None;
        // A fork through a turn copies through its `turn_result`, before which the log holds
        // nothing back. A fork of now copies the tool output the log holds back too
        // (`store/deferred.rs`), read with the seq it copies through.
        // The fork shows the chat's history by reference: none of it is copied, so a fork costs
        // the same however long the chat (`store/fork_view.rs`). A fork before a prompt keeps its
        // copy and its durable journal (`fork_before.rs`); a store that cannot write a fork's
        // history later copies it too.
        // A subagent's fork shows the subagent's turns, written into its own log.
        let referenced = !empty && !subagent && before.is_none() && self.store.writes_history();
        // The fork's cut, its held output and its reference to the chat's history, taken
        // together under the chat's append lock.
        let take_cut = || -> Result<(u64, Vec<Value>, Option<Reserved>), RpcError> {
            let _order = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
            let (fork_seq, held) = match cut {
                Some(cut) => (cut, Vec::new()),
                None => (
                    session.seq.load(Ordering::SeqCst),
                    session.log_deferral.lock().unwrap_or_else(|e| e.into_inner()).pending(),
                ),
            };
            // Named the chat's fork now, under the lock its records are appended under: a delete
            // or compaction of the chat from here on writes the history into the fork first.
            let reserved = if referenced {
                let reference =
                    crate::store::HistoryRef { session: session.id.clone(), through_seq: fork_seq };
                self.store
                    .reserve_reference(&id, &reference)
                    .map_err(|e| RpcError::internal(e.to_string()))?;
                Some(Reserved { store: &*self.store, fork: Some(id.clone()) })
            } else {
                None
            };
            Ok((fork_seq, held, reserved))
        };
        let mut cut_at_request = None;
        // An idle Codex chat: a copy of its rollout as it stands now, under a thread id of the
        // fork's own. Codex lets one process write a thread, and the chat's process keeps a
        // thread it forked: `thread/unsubscribe` does not let go of it, so the fork's own
        // process was refused it ("already has an active writer") and the fork fell back to a
        // fresh thread fed acpmux's transcript, its tool state lost. With nothing stored yet,
        // the chat's agent forks it (`session/fork`, below) as before.
        let idle_codex_copy = if !empty
            && !subagent
            && target.is_none()
            && before.is_none()
            && cut.is_none()
            && running.is_none()
            && matches!(turn_cut, Some(crate::config::TurnCut::Codex))
            && cwd == parent_meta.cwd
        {
            let homes = self.harness_homes().with_env(&[&fork_env]);
            let handoff = session.input_handoff.clone().lock_owned().await;
            let copy = super::fork_at::codex_rollout_through(&homes.codex, &sid, u64::MAX);
            let rules = session.read_meta(rules_of);
            drop(handoff);
            match copy {
                Ok(copy) => {
                    rules_at_copy = Some(rules);
                    Some(copy)
                }
                Err(e) => {
                    tracing::info!(session = %session.id, "fork of an idle Codex chat by its agent: {e}");
                    None
                }
            }
        } else {
            None
        };
        // An OpenCode chat is forked by the fork's own agent as it starts (`fork_own_process.rs`).
        let own_process = !empty
            && target.is_none()
            && cut.is_none()
            && !is_claude
            && super::fork_own_process::applies(
                {
                    let cfg = self.config.read().await;
                    cfg.profile(&parent_meta.harness)
                        .is_some_and(|p| super::policy_mode::is_opencode(&parent_meta, p))
                },
                offers_fork(session.read_meta(|m| m.agent_capabilities.clone()).as_ref()),
                cwd == parent_meta.cwd,
            );
        // The chat's input, held from the cut until the fork's agent asks for the fork.
        let mut parent_hold = None;
        // The subagent's own conversation, copied (`fork_subagent.rs`).
        let mut sub_copy: Option<super::fork_subagent::SubagentCopy> = None;
        let made = if empty {
            turn_count = 0;
            Made::Empty
        } else if let Some(named) = &start.subagent {
            // Claude resumes from the project directory the copy sits in, and Codex from the
            // folder its rollout names.
            if cwd != parent_meta.cwd {
                return Err(RpcError::invalid_params(
                    "a fork of a subagent keeps the chat's folder",
                ));
            }
            let copy = self.subagent_copy(session, named, &fork_env, turn_cut).await?;
            rules_at_copy = Some(session.read_meta(rules_of));
            turn_count = copy.turns.len() as u64;
            let made = if target.is_some() {
                // Onto another harness: its agent reads the subagent's turns (`rehydrate`), not
                // the copy, which no one resumes.
                let _ = crate::home_fs::remove_file(&copy.file);
                Made::Fresh
            } else {
                Made::Copy(copy.copy.clone())
            };
            sub_copy = Some(copy);
            made
        } else if target.is_some() || account_handoff {
            // Another harness or account home: start fresh on the target and rehydrate the transcript.
            rules_at_copy = Some(session.read_meta(rules_of));
            Made::Fresh
        } else if let Some(through) = cut {
            // The fork resumes a copy of the agent's transcript through that turn.
            // The chat moved past that turn at its next event, which acpmux logs
            // before the next prompt reaches Claude. One pass that stops there; no
            // record is kept.
            let mut cut_ms = u64::MAX;
            let mut turns = 0u64;
            let mut prompts = 0usize;
            self.scan_off(&session.id, 0, &mut |e: EventRecord| {
                if e.seq > through {
                    cut_ms = e.at;
                    return false;
                }
                turns += u64::from(e.kind == "turn_result");
                prompts += usize::from(e.kind == "user_message");
                true
            })
            .map_err(|e| RpcError::internal(e.to_string()))?;
            turn_count = turns;
            // Claude resumes from the project directory the copy sits in, and
            // Codex from the folder its rollout names.
            if cwd != parent_meta.cwd {
                return Err(RpcError::invalid_params(
                    "a fork through an earlier turn keeps the chat's folder",
                ));
            }
            let homes = self.harness_homes().with_env(&[&fork_env]);
            let handoff = session.input_handoff.clone().lock_owned().await;
            // The chat may be older than Claude's retention: its kept transcript (claude_keep.rs).
            if is_claude {
                self.restore_claude_transcript(session, homes.claude.clone(), sid.clone(), true)
                    .await;
            }
            let copy = match turn_cut {
                Some(crate::config::TurnCut::Codex) => {
                    super::fork_at::codex_rollout_through_checked(
                        &homes.codex,
                        &sid,
                        cut_ms,
                        before.as_ref().map(|_| prompts),
                    )
                }
                _ if before.is_none() => {
                    super::fork_at::claude_transcript_through(&homes.claude, &sid, cut_ms)
                }
                _ => super::fork_at::claude_transcript_through_checked(
                    &homes.claude,
                    &sid,
                    cut_ms,
                    Some(prompts),
                ),
            }
            .map_err(|e| {
                if before.is_some() {
                    super::fork_before::refused(
                        "fork.unreconstructable",
                        &format!("fork through turn: {e}"),
                    )
                } else {
                    RpcError::internal(format!("fork through turn: {e}"))
                }
            })?;
            rules_at_copy = Some(session.read_meta(rules_of));
            drop(handoff);
            Made::Copy(copy)
        } else if running.is_some() && turn_cut.is_some() && cwd == parent_meta.cwd {
            // A working Claude or Codex chat: a copy of its transcript as it stands now.
            let homes = self.harness_homes().with_env(&[&fork_env]);
            let handoff = session.input_handoff.clone().lock_owned().await;
            let copy = match turn_cut {
                Some(crate::config::TurnCut::Codex) => {
                    super::fork_at::codex_rollout_through(&homes.codex, &sid, u64::MAX)
                }
                _ => {
                    let streamed =
                        running.as_ref().map(|t| self.streamed_reply(session, t.turn_seq));
                    super::fork_at::claude_transcript_now(
                        &homes.claude,
                        &sid,
                        streamed.as_deref().unwrap_or_default(),
                    )
                }
            };
            rules_at_copy = Some(session.read_meta(rules_of));
            drop(handoff);
            match copy {
                Ok(copy) => Made::Copy(copy),
                // Nothing stored yet (its first turn just began): acpmux's transcript.
                Err(e) => {
                    tracing::info!(session = %session.id, "fork of a working chat from acpmux's transcript: {e}");
                    note = Some(fresh_note(&parent_meta.harness));
                    Made::Fresh
                }
            }
        } else if let Some(copy) = idle_codex_copy {
            Made::Copy(copy)
        } else if own_process {
            let handoff = session.input_handoff.clone().lock_owned().await;
            rules_at_copy = Some(session.read_meta(rules_of));
            parent_hold = Some(handoff);
            Made::AgentInFork
        } else if is_claude {
            // The fork happens when the new session's process starts with
            // --resume <parent> --fork-session; no agent call now.
            Made::ClaudeResume
        } else if !offers_fork(session.read_meta(|m| m.agent_capabilities.clone()).as_ref())
            || !self.offers_fork_once_started(session).await?
        {
            // An agent that does not offer session/fork (pi, Kimi, DeepSeek) is not asked: the
            // fork gets a new agent session that reads the chat's transcript, idle or working
            // (#50089), as a working chat's fork always did.
            if parent_meta.turn_count == 0 && !working {
                return Err(RpcError::invalid_params(NOTHING_TO_FORK));
            }
            note = Some(no_fork_note(&parent_meta.harness, working));
            Made::Fresh
        } else {
            // The idle pass never ends the parent's harness under its session/fork (`idle.rs`).
            self.touch(session);
            let _using = session.harness_use.read().await;
            let child = self.child_for(session).await?;
            // The list the parent's agent got at its start (`spawn.rs`).
            let all = child.all_tools.load(std::sync::atomic::Ordering::Relaxed);
            // Codex's answer for the person's own `cmux` entry, asked once for this fork, off the
            // runtime.
            let answer = crate::agent_tools::CodexAnswer::default();
            if let Some(argv) = codex_fork.as_deref() {
                crate::agent_tools::warm_codex_answer(&cwd, argv, &fork_env, &answer).await;
            }
            let codex = codex_fork.as_deref().map(|argv| crate::agent_tools::CodexLaunch {
                cwd: &cwd,
                argv,
                answer: Some(&answer),
            });
            let servers = crate::agent_tools::acp_servers_for(
                parent_meta.remote_origin,
                &fork_env,
                &id,
                all,
                crate::agent_tools::takes_http(
                    session.read_meta(|m| m.agent_capabilities.clone()).as_ref(),
                ),
                std::path::Path::new(&cwd),
                codex,
                fork_family.as_deref(),
            );
            // The person's own stdio `cmux` entry learns which chat starts it, where cmux gives none.
            // With the parent's answer, for a chat another Mac started (`cmux_tools_answer.rs`).
            let mut answer_env =
                super::cmux_tools_answer::inherited(fork_env.clone(), &parent_meta.session_env);
            crate::agent_tools::remote_origin_answer(&mut answer_env, parent_meta.remote_origin);
            let entry_env = codex.and_then(|launch| {
                crate::agent_tools::person_entry_env(&servers, launch, &answer_env, &id)
            });
            let servers = parent_side_servers(opencode_fork, servers);
            let mut fork_params = json!({"sessionId": sid, "cwd": cwd, "mcpServers": servers});
            crate::agent_tools::send_person_entry_env(&mut fork_params, entry_env);
            // The parent's folders, as its own start gave them (`additional_dirs.rs`).
            if let Some(dirs) = super::additional_dirs::acp_value(&parent_meta) {
                fork_params.set(super::additional_dirs::FIELD, dirs);
            }
            // Let go once the request is written: an agent may take long to answer, or never.
            // The cut is taken then too: the agent's fork holds what it read before this request,
            // so a prompt the chat takes while it answers is not in the fork's history either.
            let handoff = session.input_handoff.clone().lock_owned().await;
            let seen = std::sync::Mutex::new(None);
            // What the agent sends for the new session while it answers (OpenCode replays the
            // whole conversation under its id) is the fork's, not this chat's (`fork_replay.rs`).
            let replay_wait = session.fork_replay.asking();
            // Bounded (`forward_wait.rs`): an agent alive that never answers its fork ends this
            // request, and the `harness_use` read it holds, at its start budget instead of never.
            // A chat that works then forks from the transcript, as any failed mid-turn fork does.
            let bound = self.config.read().await.agent_start_timeout();
            let mut wait = cmux_bounded::Driver::<
                super::forward_wait::ForwardWait,
                tokio::time::Instant,
            >::new(super::forward_wait::ForwardWait::asked(bound));
            let asked = tokio::select! {
                asked = child.request_with_hook(method::SESSION_FORK, fork_params, None, || {
                    *seen.lock().unwrap_or_else(|e| e.into_inner()) =
                        Some((session.read_meta(rules_of), take_cut()));
                    drop(handoff);
                }) => {
                    wait.feed(super::forward_wait::Event::Answered);
                    asked
                }
                () = wait.expired() => {
                    wait.expire_due();
                    Err(super::forward_wait::no_answer(method::SESSION_FORK, bound))
                }
            };
            if let Some((rules, cut)) = seen.into_inner().unwrap_or_else(|e| e.into_inner()) {
                rules_at_copy = Some(rules);
                cut_at_request = Some(cut);
            }
            let working_now = matches!(
                session.read_meta(|m| m.status),
                SessionStatus::Running | SessionStatus::Waiting
            );
            match asked {
                Ok(res) => {
                    let new_sid = res
                        .get("sessionId")
                        .and_then(Value::as_str)
                        .ok_or_else(|| RpcError::internal("session/fork returned no sessionId"))?
                        .to_owned();
                    // Before the wait ends, so no late update of it reads as this chat's.
                    session.fork_replay.made(&new_sid);
                    drop(replay_wait);
                    Made::Agent(res, new_sid)
                }
                // An agent that fails a fork while the chat works (OMP answers a bare
                // "Internal error"): the fork is made from acpmux's transcript instead.
                Err(e) if working || working_now => {
                    tracing::info!(session = %session.id, "agent fork mid-turn failed, forking from the transcript: {}", e.message);
                    note = Some(fresh_note(&parent_meta.harness));
                    Made::Fresh
                }
                // The agent's own error is often bare ("Internal error"): say whose fork failed,
                // and why when the chat has no turn (Claude's ACP adapter fails those).
                Err(e) => {
                    let why = if parent_meta.turn_count == 0 {
                        NOTHING_TO_FORK.to_owned()
                    } else {
                        e.message.clone()
                    };
                    return Err(RpcError {
                        message: format!("{} could not fork this chat: {why}", parent_meta.harness),
                        ..e
                    });
                }
            }
        };
        let (res, new_sid) = match &made {
            Made::Agent(res, sid) => (res.clone(), Some(sid.clone())),
            Made::Copy(copy) => (json!({}), Some(copy.clone())),
            Made::ClaudeResume | Made::AgentInFork | Made::Fresh | Made::Empty => (json!({}), None),
        };
        // An agent's `session/fork` took its cut as its request was written (above); any other
        // fork takes it now.
        let (fork_seq, held_output, reserved) = match cut_at_request {
            Some(taken) => taken?,
            None => take_cut()?,
        };
        let name_given = name.is_some();
        let name = name.unwrap_or_else(|| self.unique_name(&format!("{}-fork", parent_meta.name)));
        let now = now_ms();
        let fork_dirs =
            super::additional_dirs::without_cwd(parent_meta.additional_directories.clone(), &cwd);
        // A fork into another folder takes that folder's guidance and instructions, sent with
        // its first turn even when the parent had already sent its own.
        let moved = !parent_meta.remote_origin && !same_folder(&cwd, &parent_meta.cwd);
        // A subagent's conversation holds none of the chat's guidance: it is sent again, as a
        // fresh start's is.
        let fresh = matches!(made, Made::Fresh | Made::Empty) || subagent;
        let cmux_context = if !parent_meta.remote_origin
            && (empty
                || moved
                || ((matches!(made, Made::Fresh) || subagent)
                    && parent_meta.cmux_context.is_none()))
        {
            let cfg = self.config.read().await;
            let family = crate::context_inventory::family_for_folder(&cfg, &parent_meta.harness);
            let parts =
                crate::context_inventory::snapshot_for(&cfg, &cwd, &parent_meta.harness, false);
            // A native fork's agent keeps the parent's transcript, the old folder's
            // instructions in it: the new ones say those no longer apply.
            if moved && matches!(made, Made::Agent(..) | Made::ClaudeResume) {
                Some(crate::folder_instructions::moved(parts, &family, &cwd, &parent_meta.cwd))
            } else {
                Some(crate::folder_instructions::retarget(parts, &family, &cwd))
            }
        } else {
            parent_meta.cmux_context.clone()
        };
        // A fork that copied nothing now (`--resume --fork-session` at its start) reads them
        // after the cut: its parent's turn may have recorded its rules since `parent_meta`.
        let (recorded, recorded_seq) = rules_at_copy.unwrap_or_else(|| session.read_meta(rules_of));
        let rules_kept = !fresh
            && !moved
            && crate::context_inventory::fork_keeps_rules(recorded, recorded_seq, fork_seq);
        // Rules the parent's agent session has from its `session/new`: its agent's own fork
        // of that session keeps them. A fork that starts a new session takes them with it.
        let rules_session =
            new_sid.clone().filter(|_| !fresh && !moved && parent_meta.rules_in_session());
        // A same-harness conversation keeps the parent's explicit Claude account choice.
        let keeps_claude_recovery =
            keeps_claude_auth && super::credentials::uses_claude_machine_login(&parent_meta);
        let mut session_env =
            super::cmux_tools_answer::inherited(session_env, &parent_meta.session_env);
        if keeps_claude_auth {
            let team = crate::claude_cloud_auth::REQUIRED_TEAM;
            if super::spawn::launch_requires_claude_team(&parent_meta) {
                session_env.insert(team.into(), "1".into());
                session_env.insert("CMUX_CLAUDE_AUTH".into(), "team".into());
            } else if super::spawn::launch_requires_claude_machine_login(&parent_meta) {
                session_env.remove(team);
                session_env.insert("CMUX_CLAUDE_AUTH".into(), "own".into());
            }
        }
        // A fork keeps the name its chat showed, which no first prompt or harness title replaces (`titles.rs`).
        let (title, title_source) = super::titles::fork_title(&parent_meta);
        let title = if target.is_none() && own_model.is_none() {
            self.distinct_fork_title(title)
        } else {
            title
        };
        // Its parent's namespace while it works in the same folder (`session_manifest.rs`).
        let fork_manifest = crate::session_manifest::for_fork(parent_meta.manifest.as_ref(), &cwd);
        // Its parent still runs helpers and background tasks that the copied conversation shows:
        // the fork is told they stay with the parent (`fork_helpers.rs`).
        let helpers_part = if parent_meta.remote_origin || subagent {
            None
        } else {
            self.fork_helpers_part(session, &parent_meta.name, &name, running.is_some())
        };
        let delivered_before = !fresh && !moved && parent_meta.cmux_context_delivered;
        let cmux_context = match helpers_part {
            Some(part) => Some(fork_helpers::with_part(cmux_context, delivered_before, part)),
            None => cmux_context,
        };
        let helpers_noted = cmux_context
            .as_deref()
            .is_some_and(|parts| parts.iter().any(|p| p.source == fork_helpers::SOURCE));
        let mut meta = SessionMeta {
            schema: META_SCHEMA.into(),
            id: id.clone(),
            name,
            handle: None,
            icon: None,
            name_given,
            former_names: Vec::new(),
            succeeds: Vec::new(),
            roles: Vec::new(),
            harness: parent_meta.harness.clone(),
            harness_argv: parent_meta.harness_argv.clone(),
            spawn_argv: None,
            credential_connection: None,
            credential_withdrawn: false,
            credential_model: None,
            claude_token_recovery: parent_meta
                .claude_token_recovery
                .filter(|_| keeps_claude_recovery),
            // The fork has no previous host to restart.
            claude_login_restart_pending: keeps_claude_recovery.then_some(false),
            launch_digest: None,
            family: parent_meta.family.clone(),
            preset: parent_meta.preset.clone(),
            model_request: parent_meta.model_request.clone(),
            effort_request: parent_meta.effort_request.clone(),
            capacity_fallback: None,
            cwd,
            // A fork sees what its parent saw, but never its own folder twice.
            additional_directories: fork_dirs,
            // A fork is the person's new chat: its parent's stop condition (a Chief's goal) and
            // whether an agent opened it for the person stay with the parent.
            stop_condition: None,
            stop_condition_sent: false,
            // A fork of a read-only chat stays read-only (`restricted.rs`).
            restricted: parent_meta.restricted,
            opened_for_person: false,
            // A new chat: never its parent's native session ids (parent_id reaches its history).
            previous_agent_session_ids: Vec::new(),
            retired_agent_session_ids: Vec::new(),
            // The id was produced by this fork's actual harness, not by the parent's creation
            // family (which can be stale after a profile switch).
            agent_session_family: new_sid
                .as_ref()
                .map(|_| if is_claude { "claude".to_owned() } else { "non-claude".to_owned() }),
            agent_session_id: new_sid,
            status: SessionStatus::Idle,
            created_at: now,
            updated_at: now,
            // A referencing fork's own records follow the history it shows.
            last_seq: if referenced { fork_seq } else { 0 },
            transcript_seq: if referenced { fork_seq } else { 0 },
            recovered_after: None,
            parent_id: Some(session.id.clone()),
            fork_seq: if empty { None } else { Some(fork_seq) },
            fork_before: before.as_ref().map(|(_, b)| b.clone()),
            history_from: referenced.then(|| crate::store::HistoryRef {
                session: session.id.clone(),
                through_seq: fork_seq,
            }),
            history_kept_through: None,
            fork_requests: Default::default(),
            fork_start: None,
            fork_parent_verified: Some(true),
            agent_info: parent_meta.agent_info.clone(),
            agent_capabilities: parent_meta.agent_capabilities.clone(),
            steering: parent_meta.steering,
            html_previews: parent_meta.html_previews,
            // The chat's own mode, model and effort, which the fork's agent is told again when it
            // loads (`replay_config`): an agent may answer session/fork with its defaults
            // instead (Codex), and the fork would then run another model than the chat.
            // A mode cmux set on the chat stays cmux's on its fork, which runs it too; the fork's
            // agent gets the mark back once it is put in that mode (`restore_mode_mark`).
            mode_set_by_cmux: parent_meta.mode_set_by_cmux.clone().filter(|mode| {
                crate::web_modes::mode_of(&parent_meta).as_deref() == Some(mode.as_str())
            }),
            // A mode the chat holds for its next agent is the fork's too (`hub/held_mode.rs`).
            mode_held: parent_meta.mode_held.clone(),
            modes: parent_meta
                .modes
                .clone()
                .or_else(|| res.get("modes").cloned().filter(|v| !v.is_null())),
            config_options: parent_meta.config_options.clone().or_else(|| {
                res.get("configOptions").cloned().filter(|v| !v.is_null()).map(Into::into)
            }),
            models: super::fork_model::fork_models(parent_meta.models.as_ref(), res.get("models")),
            permission_policy: parent_meta.permission_policy.clone(),
            policy_source: parent_meta.policy_source.clone(),
            title,
            title_source,
            title_prompt: None,
            title_asking: false,
            title_failures: 0,
            title_thin: false,
            start_pool: None,
            start_pool_why: None,
            last_prompt: if before.is_some() || subagent {
                None
            } else {
                parent_meta.last_prompt.clone()
            },
            preview: if before.is_some() || subagent { None } else { parent_meta.preview.clone() },
            event_count: 0,
            turn_count,
            usage: None,
            cold_batch_due: None,
            context_breakdown: None,
            cmux_context,
            cmux_preset_prompt: parent_meta.cmux_preset_prompt.clone(),
            // Fresh reconstruction copies visible history only; hidden guidance must
            // reach the new harness again. Native transcript forks already retain it.
            cmux_context_delivered: delivered_before && !helpers_noted,
            // Rules the parent's transcript carries, which a native fork keeps when its cut is
            // after the turn that carried them; from its own start on, so its own forks keep
            // them at any cut.
            cmux_rules_in_transcript: rules_kept,
            cmux_rules_seq: rules_kept.then_some(0),
            cmux_rules_session: rules_session,
            // The account's limits, which the fork shares.
            usage_limits: parent_meta.usage_limits.clone(),
            available_commands: parent_meta.available_commands.clone(),
            goal: None,
            permission_rules: None,
            tags: Default::default(),
            unread: false,
            seen_seq: None,
            unread_turns: 0,
            last_return: None,
            away_recap: None,
            approved_plan: None,
            read_through: Default::default(),
            claude_unstored: false,
            claude_unstored_work: false,
            // Never the parent's: only its creator asks (`SessionMeta::wait_start`).
            wait_start: false,
            throwaway: false,
            create_key: None,
            placed_by: None,
            agent_behind_seq: None,
            hibernated_ms: 0,
            idle_gaps_ms: Vec::new(),
            close: None,
            idle_launch: None,
            start_level: None,
            moved_to: None,
            claude_profile: None,
            last_turn: None,
            auth_change: None,
            harness_failures: Default::default(),
            harness_sandbox: Default::default(),
            // A fork of a remote-origin session stays remote-origin, and a remote device's switch
            // onto another harness is that device's new chat ([`Retarget::remote`]).
            remote_origin: parent_meta.remote_origin || target.as_ref().is_some_and(|t| t.remote),
            vm_boundary: parent_meta.vm_boundary,
            // Set below, with the credential the fork carries.
            owner_credential: false,
            session_env,
            workspace_id,
            // The fork resumes the parent from its store, and its conversation lands there.
            chat_store: parent_meta.chat_store.clone(),
            adopted_cwd: None,
            harness_roots: vec![],
            watching: None,
            composer_draft: None,
            pinned: false,
            // It runs the parent's mode: a spawn from other preset contents leaves it too.
            preset_mode_approval: parent_meta.preset_mode_approval.clone(),
            // The chat's marks on the history the fork shows by reference, under their own seqs;
            // a copy fills them below with the fork's seqs of the marked prompts it copies.
            bookmarks: if referenced {
                parent_meta.bookmarks.iter().copied().filter(|seq| *seq <= fork_seq).collect()
            } else {
                Default::default()
            },
            // The fork keeps the chat's tools off (`hub/tools.rs`); its spawn lists them again.
            tools: crate::store::ToolInventory {
                off: parent_meta.tools.off.clone(),
                ..Default::default()
            },
            git_branch: git.branch,
            git_head: git.head,
            // Read for the fork's own folder when its agent starts.
            worktree: None,
            // The fork's own spend. Claude Code restores the parent's running cost into a
            // whole-chat fork; a fork through an earlier turn has no known baseline.
            totals: None,
            pull_requests: vec![],
            pull_request_times: Default::default(),
            closed_pull_requests: vec![],
            touched_files: vec![],
            taint: Default::default(),
            harness_cost_usd: if matches!(made, Made::ClaudeResume) {
                parent_meta.harness_cost_usd
            } else {
                None
            },
            task_cost_usd: None,
            cache_rebuild: Default::default(),
            // A fork is the person's new chat, never a sub-session of the parent's parent; one
            // an agent started of its own chat is that chat's sub-session (`sub`).
            subsession,
            subsession_limits: Default::default(),
            races: Default::default(),
            plan_builds: Default::default(),
            // A fork is the person's branch of the chat, never a spawn (`lineage.rs`), unless
            // its agent started it (`sub`).
            created_by,
            lineage,
            subagent_retry_open: false,
            // The person's setting for the chat it came from, not for the fork.
            turn_cap_ms: None,
            turn_cap_noticed: None,
            delegator: None,
            cold: None,
            fork_of_subagent: sub_copy.as_ref().map(|c| crate::store::SubagentForkOf {
                session_id: session.id.clone(),
                subagent_id: c.subagent_id.clone(),
                agent_id: Some(c.agent_id.clone()),
                name: c.name.clone(),
            }),
            // A fork is a new chat: Auto, whatever its parent was pinned to.
            place_mode: None,
            manifest: fork_manifest,
        };
        // The subagent's name and its last prompt, as an adopted chat's past sets them.
        if let Some(c) = &sub_copy {
            meta.title = c
                .name
                .as_deref()
                .or_else(|| {
                    c.turns.iter().find_map(|t| t.prompt.lines().find(|l| !l.trim().is_empty()))
                })
                .map(|t| short_text(t.trim(), 80));
            // The name the subagent's tab showed, kept as a chat's is (`titles.rs` `KEPT`).
            meta.title_source = meta.title.as_ref().map(|_| super::titles::KEPT.to_owned());
            meta.last_prompt = c.turns.iter().rev().find(|t| !t.prompt.is_empty()).map(|t| {
                short_text(&super::prompt_line::prompt_line(&t.prompt, "fork", None), 200)
            });
        }
        // Onto another harness: the new one's own launch, and nothing its agent would not know
        // (the old agent's modes, options, models, commands and store). The mode and model are
        // set once it is up (below).
        if let Some(t) = &target {
            meta.harness = t.agent.clone();
            meta.harness_argv = t.profile.argv.clone();
            meta.family = Some(t.family.clone());
            meta.preset = None;
            meta.model_request = if t.spawn_model { t.model.clone() } else { None };
            meta.effort_request = None;
            meta.agent_info = None;
            meta.agent_capabilities = None;
            meta.mode_set_by_cmux = None;
            meta.modes = None;
            meta.config_options = None;
            meta.models = None;
            meta.usage_limits = None;
            meta.available_commands = None;
            meta.chat_store = None;
            meta.preset_mode_approval = None;
            meta.harness_cost_usd = None;
        }
        // A baton handoff onto another account starts in the target account's home, never the parent's.
        if account_handoff {
            meta.chat_store = None;
            meta.usage_limits = None;
            meta.harness_cost_usd = None;
        }
        // A model change on the chat's own harness that takes its model at spawn: its first start.
        if let Some(own) = own_model.as_ref().filter(|o| o.spawn) {
            meta.model_request = Some(own.model.clone());
            // The model its first start replays is that one, not the chat's (`replay_config`).
            super::fork_model::record_model(&mut meta, &own.model);
        }
        if (empty || target.is_some()) && !meta.remote_origin {
            let cfg = self.config.read().await;
            meta.cmux_preset_prompt = crate::context_inventory::preset_override(&meta, &cfg);
            meta.cmux_context = Some(crate::context_inventory::snapshot_session(&meta, &cfg));
        }
        // A Cloud chat's launch credential lives in this daemon's memory only (`agent_credentials.rs`):
        // a fork of it onto the same family carries it, or the fork's agent started on the machine's own
        // route and said "Claude Code is signed out" (cmux#57418). Another family's fork goes without.
        let carried =
            session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone().filter(|c| {
                target.as_ref().is_none_or(|t| {
                    crate::agent_credentials::Family::of_harness(&t.family) == Some(c.family())
                })
            });
        meta.owner_credential = carried.is_some();
        if let Some((ref state, ref route_id)) = resolved_handoff_route {
            let binding = format!("chat:{id}");
            crate::routes::set_binding(state, &binding, route_id.as_deref())
                .map_err(|e| super::route_error(&e))?;
        }
        let new = self.make_session(meta);
        *new.credential.lock().unwrap_or_else(|e| e.into_inner()) = carried;
        self.keep_held_credential(&new);
        match made {
            Made::ClaudeResume => *new.fork_from.lock().unwrap() = Some(sid.clone()),
            Made::AgentInFork => {
                if let Some(hold) = parent_hold.take() {
                    self.arm_agent_fork(&new, sid.clone(), hold);
                }
            }
            // Its first prompt carries the chat's transcript (`hub/turns.rs`).
            Made::Fresh => {
                // A fork onto another harness: its agent is told it was forked from the chat, and
                // whose the earlier replies are (Leo, 2026-11-11: "ChatGPT can have, like, a small
                // little briefing of, like, you were forked from this chat").
                let briefing = if let Some(c) = sub_copy.as_ref().filter(|_| target.is_some()) {
                    let who = c.name.as_deref().unwrap_or(&c.subagent_id);
                    format!(
                        "this chat was forked from {}'s subagent {who} in chat {} ({}) when the person switched to you; the subagent's conversation so far is below, and the earlier replies are {}'s, not yours; carry on from where it ended; tool state was not restored",
                        parent_meta.harness, parent_meta.name, session.id, parent_meta.harness
                    )
                } else if new.read_meta(|m| m.harness.clone()) != parent_meta.harness {
                    format!(
                        "this chat was forked from {} chat {} ({}) when the person switched to you; the conversation so far is below, and the earlier replies are {}'s, not yours; carry on from where it ended; tool state was not restored",
                        parent_meta.harness, parent_meta.name, session.id, parent_meta.harness
                    )
                } else if account_handoff {
                    format!(
                        "this chat was handed off from another account of {} (chat {}, {}); the conversation so far is below and the earlier replies are yours; carry on from where it ended; tool state was not restored",
                        parent_meta.harness, parent_meta.name, session.id
                    )
                } else {
                    // Its own harness, whose agent could not fork the chat itself (#50089).
                    format!(
                        "this chat was forked from chat {} ({}); the conversation so far is below and the earlier replies are yours; carry on from where it ended; tool state was not restored",
                        parent_meta.name, session.id
                    )
                };
                *new.rehydrate_note.lock().unwrap_or_else(|e| e.into_inner()) = Some(briefing);
                new.rehydrate.store(true, Ordering::SeqCst)
            }
            Made::Copy(_) | Made::Agent(..) | Made::Empty => {}
        }
        // Kept in its meta until its agent took it, and the fork marked unmade until its history
        // is in: a restart before either starts it the same or closes it (`fork_start.rs`).
        new.keep_fork_start(false);
        if let Err(e) = self.write_meta(&new) {
            // Never published: no session owns the conversation this fork copied or its agent
            // made, so remove it rather than leave a discoverable orphan (an inline /btw's fork
            // asks about a chat that must not outlive the question).
            if let Some(copied) =
                new.read_meta(|m| m.agent_session_id.clone()).filter(|copied| *copied != sid)
            {
                let family =
                    parent_meta.family.clone().unwrap_or_else(|| parent_meta.harness.clone());
                let homes = self.harness_homes().with_env(&[&fork_env]);
                super::btw::remove_transcript_in(&homes, &family, &copied);
            }
            return Err(RpcError::internal(e.to_string()));
        }
        // The fork copies transcript records, never the parent's reported Git branch.
        self.restore_git_branch(&new, new.read_meta(|m| m.git_branch.clone()));
        {
            let mut sessions = self.sessions.lock().unwrap();
            sessions.insert(id.clone(), new.clone());
            super::admission::claim(&id);
        }
        self.update_live_session_index(&new);
        // A session that came may be another row's parent: every closed row is built again.
        self.session_came(&new);
        // Indexed again once published (`transfer.rs` `import_into`).
        self.child_tags.note(&new);
        let creation_guard = super::lifecycle::CreationGuard::new(self.clone(), new.clone(), 0);
        // From here a failed fork is purged, and its reference with it.
        if let Some(reserved) = reserved {
            reserved.disarm();
        }
        // Copy the transcript-relevant history so attach replays it.
        // Read one record at a time; only these kinds are parsed. The copies are stored under one
        // hold of the fork's append lock and sent to no client one by one: nothing is attached
        // to the fork yet, and every watcher of every chat heard each copied turn's records (a
        // summary per record, the app's whole list lagging past 8192). Watchers hear of the
        // fork once, from its `forked` record; an attach replays the copy from the log. Each
        // record's paths were made canonical when its chat stored it.
        const COPIED: &[&str] = crate::store::HISTORY_KINDS;
        // The running turn's tool calls not settled yet, and its start's seq in the fork.
        let mut open_tools: Vec<(String, String)> = Vec::new();
        let mut running_turn_seq: Option<u64> = None;
        // Cancel stops the copy where it is; the fork is then discarded whole (`fork_cancel.rs`).
        let mut cancelled = false;
        // A copy the journal refused is neither stored nor heard (`append_record_locked`): the
        // fork would read as whole with history missing, so it fails instead and is purged.
        let mut refused = false;
        if referenced {
            // Only the running turn is read, from its start: which of its tool calls still run.
            if let Some(turn) = &running {
                running_turn_seq = Some(turn.turn_seq);
                self.store
                    .scan(&session.id, turn.turn_seq.saturating_sub(1), &mut |e: EventRecord| {
                        if e.seq > fork_seq {
                            return false;
                        }
                        note_open_tool(&mut open_tools, &e);
                        true
                    })
                    .map_err(|e| RpcError::internal(e.to_string()))?;
            }
        } else if let Some(c) = &sub_copy {
            // The subagent's turns, read from its copy: they count in the chat's cost, not here.
            self.ledger.suppress(&new.id);
            if !self.append_subagent_turns(&new, &c.turns) {
                self.ledger.unsuppress(&new.id);
                return Err(super::fork_before::refused(
                    "fork.incomplete",
                    "the journal refused a copied record",
                ));
            }
        } else {
            // The copies are the parent's turns: they count in the parent's cost, not here, until
            // the fork's own `forked` record below.
            self.ledger.suppress(&new.id);
            let order = new.append_lock.lock().unwrap_or_else(|e| e.into_inner());
            self.catch_up_locked(&new, false);
            let copied = self.scan_kinds_off(&session.id, COPIED, &mut |e: EventRecord| {
                if empty || e.seq > fork_seq {
                    return false;
                }
                if super::fork_cancel::cancelled() {
                    cancelled = true;
                    return false;
                }
                if running.is_some() {
                    note_open_tool(&mut open_tools, &e);
                }
                let starts_running = e.kind == "turn_started"
                    && running.as_ref().is_some_and(|t| t.turn_seq == e.seq);
                {
                    // Each keeps its time: a later fork through it cuts Claude's
                    // transcript there (`fork_at.rs`), and a replay plays it then.
                    // A prompt's mark, or an answer's Pin (its `turn_result`), follows it.
                    let marked = parent_meta.bookmarks.contains(&e.seq)
                        && matches!(e.kind.as_str(), "user_message" | "turn_result");
                    if before.is_some() && e.kind == "user_message" {
                        new.meta.lock().unwrap_or_else(|e| e.into_inner()).last_prompt = e
                            .msg
                            .get("text")
                            .and_then(Value::as_str)
                            .map(|text| short_text(text, 200));
                    }
                    let (copy, stored) = self.append_at_locked(
                        &new,
                        &e.dir,
                        &e.kind,
                        e.msg,
                        None,
                        Some(e.at),
                        false,
                        false,
                    );
                    if !stored {
                        refused = true;
                        return false;
                    }
                    if starts_running {
                        running_turn_seq = Some(copy.seq);
                    }
                    if marked {
                        new.meta
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .bookmarks
                            .insert(copy.seq);
                    }
                }
                true
            });
            drop(order);
            if cancelled {
                self.ledger.unsuppress(&new.id);
                return Err(super::fork_cancel::cancelled_refusal());
            }
            if refused {
                self.ledger.unsuppress(&new.id);
                return Err(super::fork_before::refused(
                    "fork.incomplete",
                    "the journal refused a copied record",
                ));
            }
            if before.is_some()
                && let Err(e) = copied
            {
                self.ledger.unsuppress(&new.id);
                return Err(super::fork_before::refused("fork.incomplete", &e.to_string()));
            }
        }
        // These too go to no watcher: the `forked` record below is the first one heard.
        // A subagent's fork holds none of the chat's records, its held output included.
        for output in held_output.into_iter().filter(|_| !subagent) {
            self.append_quiet(&new, "in", "tool_call_update", output);
        }
        // The fork's copy of the running turn ends now: its tool calls still running did not
        // finish here, and the turn is cancelled, so the fork is idle and its partial reply
        // reads as cut off. The chat's own turn goes on.
        if let Some(turn) = &running {
            for (call, dir) in &open_tools {
                let update = json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "failed", "_meta": {"acpmux": {"forkCut": true}}});
                let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": update}});
                self.append_quiet(&new, dir, "tool_call_update", msg);
            }
            let result = json!({"status": "cancelled", "stopReason": "cancelled", "detail": "forked", "turnId": turn.turn_id, "promptId": turn.prompt_id, "turnSeq": running_turn_seq, "harness": parent_meta.harness});
            self.append_quiet(&new, "mux", "turn_result", result);
        }
        // The copied turn results are the parent's attempts, not the fork's: it starts unstuck,
        // and a restore scans only past them.
        {
            let mut m = new.meta.lock().unwrap_or_else(|e| e.into_inner());
            m.harness_failures = crate::session_liveness::HarnessFailures::after(m.last_seq);
            // Its own harness: a refusal the parent's records carry is not the fork's.
            m.harness_sandbox = Default::default();
        }
        let mut forked = json!({"parentId": session.id, "forkSeq": new.read_meta(|m| m.fork_seq)});
        if let Some((_, b)) = &before {
            forked.set("beforePromptId", json!(b.prompt_id));
            forked.set("promptSeq", json!(b.prompt_seq));
        }
        if running.is_some() {
            forked.set("midTurn", json!(true));
        }
        if let Some(note) = &note {
            forked.set("note", json!(note));
            forked.set("from", json!("transcript"));
            forked.set("harness", json!(parent_meta.harness));
        }
        if let Some(c) = &sub_copy {
            forked.set("source", json!("subagent"));
            forked.set("subagentId", json!(c.subagent_id));
            forked.set("agentId", json!(c.agent_id));
            if let Some(name) = &c.name {
                forked.set("subagentName", json!(name));
            }
            if c.cut {
                // A running subagent: the fork holds it through its last settled step.
                forked.set("subagentCut", json!(true));
            }
        }
        if let Some(t) = &target {
            forked.set("from", json!("transcript"));
            forked.set("harness", json!(t.agent));
            forked.set("fromHarness", json!(parent_meta.harness));
            // The person's own switch in the model menu: the app draws one Switched models line in
            // place of Forked from. An agent's fork onto another harness makes a separate chat.
            if t.person {
                forked.set("switch", json!(true));
            }
            // The models on each side, as the switch's line names them (the app's ModelSwitchLine).
            if let Some(m) = super::model_options::current_model(&parent_meta) {
                forked.set("fromModel", json!(m));
            }
            if let Some(m) = &t.model {
                forked.set("model", json!(m));
            }
        }
        self.ledger.unsuppress(&new.id);
        self.append(&new, "mux", "forked", forked);
        if before.is_none() {
            let mut child = json!({"childId": id});
            if let Some(c) = &sub_copy {
                child.set("subagentId", json!(c.subagent_id));
            }
            self.append(session, "mux", "fork_child", child);
        }
        // The forked agent session lives in the parent's process. Load it in
        // its own process so one session keeps one child. Fork Conversation
        // (`start_later`) answers first: the fork's model, effort, env and
        // history are all in its meta and log by now, a harness start takes
        // seconds, and the fork's first prompt waits for this start (`child_for`
        // holds the spawn lock). A start that fails says why at that prompt.
        // Cancelled once the copy was done: still discarded whole, before its agent starts.
        if super::fork_cancel::cancelled() {
            return Err(super::fork_cancel::cancelled_refusal());
        }
        let parent_family = parent_meta.family.as_deref().unwrap_or(&parent_meta.harness);
        if target.as_ref().is_none_or(|target| target.family == parent_family) {
            let (_, home) = crate::routes::places(&*self.config.read().await);
            crate::routes::copy_chat_binding(&home, &session.id, &new.id)
                .map_err(|e| RpcError::internal(format!("copying chat route binding: {e}")))?;
        }
        if before.is_some() {
            // The route and transcript must both exist before the reservation is
            // acknowledged. In particular, a crash during route inheritance cannot
            // turn an unfinished Edit and Resend into a successful retry.
            if new.append_errors.load(Ordering::SeqCst) != 0 {
                return Err(super::fork_before::refused(
                    "fork.incomplete",
                    "child journal could not be stored",
                ));
            }
            self.store
                .flush_session(&new.id)
                .map_err(|e| super::fork_before::refused("fork.incomplete", &e.to_string()))?;
            new.fork_made();
            let mut meta = new.meta.lock().unwrap_or_else(|e| e.into_inner());
            let mut ready = meta.clone();
            if let Some(boundary) = ready.fork_before.as_mut() {
                boundary.ready = true;
            }
            self.store
                .save(&ready)
                .and_then(|()| self.store.flush_session(&new.id))
                .map_err(|e| super::fork_before::refused("fork.incomplete", &e.to_string()))?;
            *meta = ready;
        } else {
            new.fork_made();
            self.save_meta(&new);
        }
        creation_guard.disarm();
        crate::fork_spec::log(&spec, &session.id, &new.id);
        if let Some(checked) = checked {
            // A sub-session's harness runs only in the folder its start checked, or not at all.
            if let Err(e) = self.start_checked_child(&new, checked).await {
                return Err(self.close_refused(&new, e).await);
            }
        } else if let Some(t) = &target {
            // Onto another harness: up, on the picked model and at the chat's permission level,
            // before the reply, so the first prompt runs there (as `new_session`).
            if let Err(e) = self.start_retargeted(&new, t, start.mode.as_deref()).await {
                return Err(self.close_refused(&new, e).await);
            }
            if start.mode.is_some() {
                let mode = super::fork_subagent::ForkStart { model: None, ..start.clone() };
                if let Err(e) = self.apply_fork_start(&new, &mode).await {
                    return Err(self.close_refused(&new, e).await);
                }
            }
        } else if let Some(own) = own_model.as_ref().filter(|o| !o.spawn) {
            // A model change on the chat's own harness: up and on that model before the reply,
            // as a switch onto another harness is, or no fork.
            if let Err(e) = self.start_on_model(&new, own, &parent_meta).await {
                return Err(self.close_refused(&new, e).await);
            }
            // Then the picked mode, over the one a new chat of that harness starts in.
            if start.mode.is_some() {
                let mode = super::fork_subagent::ForkStart { model: None, ..start.clone() };
                if let Err(e) = self.apply_fork_start(&new, &mode).await {
                    return Err(self.close_refused(&new, e).await);
                }
            }
        } else if start.model.is_some() || start.mode.is_some() {
            // On the picked model and in the picked mode before the reply, so the first prompt
            // runs there, or the fork is closed and refused.
            if let Err(e) = self.apply_fork_start(&new, &start).await {
                return Err(self.close_refused(&new, e).await);
            }
        } else if start_later {
            let hub = self.clone();
            let fork = new.clone();
            tokio::spawn(async move {
                if let Err(e) = hub.child_for(&fork).await {
                    tracing::warn!(session = %fork.id, "fork child start failed: {e}");
                    // In the fork too, not only the log: a fork whose agent never started looked
                    // like a fork that worked (Leo's, 2026-11-06, agent session "-"). Its first
                    // prompt starts the agent again.
                    hub.append(&fork, "mux", "fork_start_failed", json!({"error": e.message}));
                }
            });
        } else if let Err(e) = self.child_for(&new).await {
            tracing::warn!(session = %new.id, "fork child start failed: {e}");
        }
        Ok(new)
    }
}

impl Hub {
    /// Starts a fork onto another harness ([`Retarget`]): its agent, its model when the
    /// harness takes it after spawn, and the chat's own permission level in that harness's
    /// modes (`start_mode.rs` "Inherit"). Soft, as a new chat's start defaults: a step that fails is recorded
    /// on the fork, and its first prompt starts the agent again. Except a model the switch named
    /// that the harness takes over ACP: its agent must be up and take it, or the switch fails
    /// (the caller closes the fork), since the next prompt's start would run the harness's own
    /// default, another model than the one picked (review of cmux#41030, F2). A model taken at
    /// spawn is in the fork's `model_request`, which every start of its agent uses.
    async fn start_retargeted(
        self: &Arc<Self>,
        fork: &Arc<Session>,
        target: &Target,
        requested_mode: Option<&str>,
    ) -> Result<(), RpcError> {
        let must_set = target.explicit_model && !target.spawn_model;
        let (remote, parent) = fork.read_meta(|m| (m.remote_origin, m.parent_id.clone()));
        let inherits_mode = super::start_mode::mode_eligible(true, remote, false, &target.profile);
        // Claude's mode is a spawn argument. Seed its known mode list so inheritance is
        // resolved before launch, rather than briefly starting in its broader default.
        if inherits_mode && target.profile.kind == crate::config::HarnessKind::ClaudeStdio {
            let modes: Vec<Value> =
                crate::claude_stdio::MODES.iter().map(|(id, ..)| json!({"id": id})).collect();
            fork.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner).modes =
                Some(json!({"availableModes": modes}));
            let mode = if let Some(mode) = requested_mode {
                super::fork_subagent::check_mode(&fork.meta(), mode)?;
                Some(mode.to_owned())
            } else if self.parent_plans(parent.as_deref()) {
                Some(fork_plan::PLAN.to_owned())
            } else {
                Box::pin(self.start_mode_for(fork, parent.as_deref())).await
            };
            if let Some(mode) = mode {
                let mut meta = fork.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                meta.modes.get_or_insert_with(|| json!({}))["currentModeId"] = json!(mode);
            }
        }
        // The chat's effort, where the new harness has that level: Claude Code takes it at spawn,
        // another harness once it is up (below). Dropped, a Claude chat on `low` forked onto
        // Codex ran at Codex's default (Leo's ask c-0e429cbe77).
        let effort = parent
            .as_deref()
            .and_then(|id| self.resolve(id).ok())
            .and_then(|p| chat_effort(&p.meta()))
            .filter(|e| e != "default");
        if target.profile.kind == crate::config::HarnessKind::ClaudeStdio
            && let Some(e) =
                effort.as_deref().filter(|e| crate::claude_stdio::takes_effort_at_spawn(e))
        {
            fork.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner).effort_request =
                Some(e.to_owned());
        }
        if let Err(e) = self.child_for(fork).await {
            tracing::warn!(session = %fork.id, "fork child start failed: {e}");
            if must_set {
                return Err(e);
            }
            self.append(fork, "mux", "fork_start_failed", json!({"error": e.message}));
            return Ok(());
        }
        let model = match &target.model {
            // As the harness, now up, lists it (`claude/haiku` is Claude Code's `haiku`); a model
            // the switch named that it does not list fails the switch here, not its first prompt.
            Some(m) if !target.spawn_model => {
                let heads: Vec<&str> = target.heads.iter().map(String::as_str).collect();
                let kind = target.profile.kind;
                let listed =
                    self.started_fork_model(fork, &target.agent, kind, &heads, m, must_set).await?;
                Some(listed)
            }
            _ => None,
        };
        if let Some(model) = &model
            && let Err(e) = Box::pin(self.set_model(fork, model)).await
        {
            if must_set {
                return Err(RpcError::invalid_params(format!(
                    "model {model:?} for {}: {}",
                    target.agent, e.message
                )));
            }
            tracing::warn!(session = %fork.id, model = %model, "fork model skipped: {}", e.message);
            self.append(
                fork,
                "mux",
                "start_default_skipped",
                json!({"model": model, "error": e.message}),
            );
        }
        if target.profile.kind != crate::config::HarnessKind::ClaudeStdio
            && let Some(e) = effort.as_deref().filter(|e| effort_listed(&fork.meta(), e))
            && let Err(err) = Box::pin(self.set_config(fork, "effort", json!(e))).await
        {
            tracing::warn!(session = %fork.id, effort = %e, "fork effort skipped: {}", err.message);
            self.append(
                fork,
                "mux",
                "start_default_skipped",
                json!({"effort": e, "error": err.message}),
            );
        }
        // The chat's own level, as a chat it starts inherits it (`start_mode.rs` "Inherit"): its
        // mode where the new harness has it, its full access, its asking, else the harness's own
        // mode; never the level a new chat starts at, which ran a pi chat under `ask` on as a
        // Claude Code fork in `bypassPermissions` (cmux#50094). Only where `session/new` would
        // set one (`start_mode::mode_eligible`): never over a profile that pins its mode
        // (`--permission-mode default`), nor on a remote chain, whose mode the remote guard
        // settles.
        if inherits_mode
            && requested_mode.is_none()
            && !(self.parent_plans(parent.as_deref()) && fork_plan::offers_plan_mode(&fork.meta()))
            && let Some(mode) = Box::pin(self.start_mode_for(fork, parent.as_deref())).await
            && let Err(e) = Box::pin(self.set_mode(fork, &mode)).await
        {
            tracing::warn!(session = %fork.id, mode = %mode, "fork mode skipped: {}", e.message);
            self.append(
                fork,
                "mux",
                "start_default_skipped",
                json!({"modeId": mode, "error": e.message}),
            );
        }
        // A chat in plan stays in plan on the new harness, where it has plan (`fork_plan.rs`).
        if requested_mode.is_none() && self.parent_plans(parent.as_deref()) {
            Box::pin(self.carry_plan(fork)).await;
        }
        // A refused or unavailable asking mode must refuse the fork, rather than leave
        // it running at a broader level after recording a skipped setting. Except the
        // person's own pick on this Mac of a harness that has no mode that asks (Antigravity,
        // Cloud): it runs as a new chat they start there does. Refused, the model menu could
        // not switch a chat onto those harnesses at all.
        if requested_mode.is_none()
            && let Some(parent) = parent.as_deref().and_then(|id| self.resolve(id).ok())
        {
            match self.hold_mode(&parent.meta(), fork).await {
                Err(e) if target.person && super::subsession_guard::is_cannot_ask(&e) => {
                    tracing::info!(session = %fork.id, harness = %target.agent, "person's switch asks less than its chat: {}", e.message);
                }
                held => held?,
            }
        }
        Ok(())
    }
}

/// The thinking effort `m` runs at: Claude Code's (Ultracode too), else the value of its effort
/// option, whatever the harness calls it (`reasoning_effort` in Codex, `thinking_level` in
/// Antigravity, `thought_level` in Pi).
fn chat_effort(m: &SessionMeta) -> Option<String> {
    super::model_options::current_effort(m)
}

/// Whether `m`'s effort option lists `effort` as a value.
fn effort_listed(m: &SessionMeta, effort: &str) -> bool {
    let Some(opts) = m.config_options.as_deref().and_then(Value::as_array) else { return false };
    opts.iter()
        .filter(|o| {
            o.get("id").and_then(Value::as_str).is_some_and(super::start_defaults::is_effort_id)
        })
        .flat_map(|o| o.get("options").and_then(Value::as_array).into_iter().flatten())
        .any(|v| v.get("value").and_then(Value::as_str) == Some(effort))
}

/// A fork that is its parent's sub-session ([`Hub::fork_with_boundary`]).
pub(super) struct SubsessionFork<'a> {
    pub link: crate::store::SubsessionLink,
    pub lineage: crate::store::Lineage,
    /// The folder `start_session` checked, the parent's.
    pub checked: &'a super::subsession_guard::CheckedFolder,
}

/// A tool call `e` starts that has not settled, or one it settles: the running turn's calls
/// still open when the fork cuts it.
impl Hub {
    /// The running turn (from its `turn_started` at `turn_seq`) of `session`'s own reply text as
    /// the chat streamed it, by API message id, in order: what a fork of the working chat shows
    /// of it, which Claude Code stores only once each message's text ends
    /// (`fork_at::claude_transcript_now`). A subagent's chunks name its own session and are left
    /// out, as are chunks with no message id: whether the transcript holds them is unknown.
    fn streamed_reply(&self, session: &Session, turn_seq: u64) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = Vec::new();
        let scanned =
            self.store.scan(&session.id, turn_seq.saturating_sub(1), &mut |e: EventRecord| {
                if e.kind != "agent_message_chunk" {
                    return true;
                }
                let params = e.msg.get("params");
                if params.and_then(|p| p.get("sessionId")).and_then(Value::as_str)
                    != Some(session.id.as_str())
                {
                    return true;
                }
                let update = params.and_then(|p| p.get("update"));
                let message = update.and_then(|u| u.get("messageId")).and_then(Value::as_str);
                let text = update.and_then(|u| u.pointer("/content/text")).and_then(Value::as_str);
                let (Some(message), Some(text)) = (message, text) else { return true };
                match out.iter_mut().find(|(m, _)| m == message) {
                    Some((_, so_far)) => so_far.push_str(text),
                    None => out.push((message.to_owned(), text.to_owned())),
                }
                true
            });
        if let Err(e) = scanned {
            tracing::info!(session = %session.id, "fork of a working chat: its streamed reply unread: {e}");
        }
        out
    }
}

fn note_open_tool(open_tools: &mut Vec<(String, String)>, e: &EventRecord) {
    let update = e.msg.pointer("/params/update");
    let call = update.and_then(|u| u.get("toolCallId")).and_then(Value::as_str);
    let settled = update
        .and_then(|u| u.get("status"))
        .and_then(Value::as_str)
        .is_some_and(|s| matches!(s, "completed" | "failed"));
    match (e.kind.as_str(), call) {
        ("tool_call", Some(call)) if !settled => open_tools.push((call.to_owned(), e.dir.clone())),
        ("tool_call" | "tool_call_update", Some(call)) if settled => {
            open_tools.retain(|(c, _)| c != call);
        }
        _ => {}
    }
}

impl Hub {
    /// Whether the chat's agent offers `session/fork`, starting it to learn so when its
    /// capabilities are not known yet (it never started here).
    async fn offers_fork_once_started(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) -> Result<bool, RpcError> {
        if session.read_meta(|m| m.agent_capabilities.clone()).is_some() {
            return Ok(true);
        }
        self.touch(session);
        self.child_for(session).await?;
        Ok(offers_fork(session.read_meta(|m| m.agent_capabilities.clone()).as_ref()))
    }
}

/// What a fork of a chat whose agent offers no `session/fork` says of itself (its `forked` note).
fn no_fork_note(harness: &str, working: bool) -> String {
    if working {
        format!(
            "{harness} cannot fork a chat mid-turn, so this fork's agent starts from the chat's transcript"
        )
    } else {
        format!(
            "{harness} cannot fork a chat, so this fork's agent starts from the chat's transcript"
        )
    }
}

/// Whether an ACP agent's `initialize` capabilities offer `session/fork`. Capabilities
/// not known yet (the agent never started) count as offered: the agent then answers.
/// The MCP servers the parent's agent gets with its `session/fork`. OpenCode gets none: its MCP
/// clients are one set per folder in its process, by name, so the fork's servers (each URL naming
/// the fork) replaced the parent's own, and the parent's tools then acted as the fork (measured
/// 2026-11-22, OpenCode 1.19.0: the parent's `list_sessions` answered with the fork's id). Its
/// forked session in the parent's process never runs a turn: the fork loads it in its own
/// process, with its own servers (`fork_child`). Starting them there also cost about 0.9 s.
fn parent_side_servers(opencode: bool, servers: Value) -> Value {
    if opencode { json!([]) } else { servers }
}

pub(crate) fn offers_fork(caps: Option<&Value>) -> bool {
    caps.is_none_or(|c| c.pointer("/sessionCapabilities/fork").is_some_and(|f| !f.is_null()))
}

/// Whether two session folders are the same folder: `/repo` and `/repo/.` or a link to it
/// are one folder, compared by where they resolve, or as written when one cannot resolve.
fn same_folder(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => a == b,
    }
}

/// A fork's reservation of its chat's history ([`Store::reserve_reference`]), taken back if the
/// fork is not made before its creation guard takes over.
struct Reserved<'a> {
    store: &'a dyn crate::store::Store,
    /// None once disarmed.
    fork: Option<String>,
}

impl Reserved<'_> {
    fn disarm(mut self) {
        self.fork = None;
    }
}

impl Drop for Reserved<'_> {
    fn drop(&mut self) {
        if let Some(fork) = &self.fork {
            self.store.forget_reference(fork);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_same_folder_tests.rs"]
mod same_folder_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_parent_side_servers_tests.rs"]
mod parent_side_servers_tests;
