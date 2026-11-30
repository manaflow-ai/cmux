//! `Hub` (`hub/mod.rs`): `session/fork`, with the request's env, parent's cmux
//! tools answer and Claude account; `through` an earlier turn (`fork_at.rs`).
//! A working chat forks now: Claude/Codex copy the transcript, others `session/fork`,
//! a mid-turn failure (OMP) a fresh session fed it. The fork's copy of the turn ends
//! cancelled; chat untouched.

use super::*;
use cmux_json::JsonSet as _;
use std::sync::atomic::Ordering;

#[path = "fork_plan.rs"]
mod fork_plan;

/// No turn: nothing for the agent to copy.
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
    /// OpenCode, at its start (`fork_own_process.rs`).
    AgentInFork,
    /// Agent can't fork: fresh session, transcript (`rehydrate`).
    Fresh,
    /// An explicit empty prefix: no native resume and no transcript rehydration.
    Empty,
}

/// Fork onto another harness (`_meta.acpmux.harness`), on `model` (Leo 2026-11-11: "if i
/// switch to a different model in a chat, it should just be able to seamlesly within the same
/// pane do stuff"). Its first prompt carries the transcript (`rehydrate`).
#[derive(Debug, Clone, Default)]
pub struct Retarget {
    /// Family or profile name; empty keeps the chat's own.
    pub harness: String,
    /// Fork's model (`fork_model.rs`): as listed or `HARNESS/MODEL`, else refused.
    pub model: Option<String>,
    /// Remote device asked: remote-origin, in the mode `remote_guard.rs`
    /// `settle_web_session_mode` settles, never this Mac's start mode.
    pub remote: bool,
}

/// The new harness a [`Retarget`] resolves to.
struct Target {
    /// Remote-origin fork (or parent was).
    remote: bool,
    agent: String,
    profile: crate::config::HarnessProfile,
    family: String,
    spawn_model: bool,
    model: Option<String>,
    /// Model prefixes: harness as asked, profile, family.
    heads: Vec<String>,
    /// Switch named a model: a harness lacking it fails, not falls back to default.
    explicit_model: bool,
}

impl Hub {
    /// A fork's turn results after its `forked` record; None for a non-fork. Read once at
    /// the first start, seeding `hub/ledger` `seed`.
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

    /// Claude-ness and profile+preset env (`agent_tools::left_out`).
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
        // The create future is large; box it so nesting callers stay small.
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

    /// [`Hub::fork`] to a [`Retarget`]; own profile: plain fork on its model.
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

    /// [`Hub::fork`] of the chat now, started per `start` (`fork_subagent.rs`).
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

    /// [`Retarget`]'s harness, None if own, plus own-profile model.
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
        // `${model}` in profile/defaults env: model is a spawn param (`lifecycle.rs`).
        let spawn_model = super::new_request::profile_takes_model_at_spawn(&r.profile)
            || r.defaults.env.values().any(|v| v.contains("${model}"));
        let mut heads = vec![retarget.harness.clone(), r.agent.clone(), family.clone()];
        heads.dedup();
        let head_refs: Vec<&str> = heads.iter().map(String::as_str).collect();
        // Fold aliases first, as new sessions and set_model do.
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
        // Spawn model: as listed (`claude/haiku` is `haiku`); unlisted refused now.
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
            }),
            None,
        ))
    }

    /// [`Hub::fork`] with a boundary (`fork_before.rs`); `sub`: a sub-session
    /// (`hub/subsessions.rs`) pinned to the checked folder (`ensure_checked_child`).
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
        // Subagent, model or mode: fork as is now.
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
        // Request's (`session_env::workspace_id`) or parent's.
        let workspace_id = workspace_id.or_else(|| parent_meta.workspace_id.clone());
        crate::agent_displays::mark(&mut fork_env, workspace_id.as_deref());
        // Per-agent switch (cmux#49395, `spawn.rs`) unless parent has another Mac's.
        if !parent_meta.session_env.contains_key(crate::agent_tools::TOOLS_ANSWER_ENV) {
            let family = parent_meta.family.as_deref().unwrap_or(&parent_meta.harness);
            crate::agent_tools::agent_switch_answer(
                &mut fork_env,
                crate::user_settings::text().as_deref(),
                crate::agent_tools::switch_agent(family),
            );
        }
        let cwd = cwd.unwrap_or_else(|| parent_meta.cwd.clone());
        // Same folder: parent's namespace, for Codex (`session_manifest.rs`).
        crate::session_manifest::mark(&mut fork_env, parent_meta.manifest.as_ref(), &cwd);
        // ForkStart and own retarget share model handling.
        let mut start = start;
        let retarget = retarget.or_else(|| {
            start.model.take().map(|model| Retarget {
                harness: String::new(),
                model: Some(model),
                remote: parent_meta.remote_origin,
            })
        });
        // Other harness: fresh from transcript.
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
        // No model connection carried: refuse before copying history.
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
        // Own mode checked now; another's once up (`apply_fork_start`).
        if target.is_none()
            && let Some(mode) = &start.mode
        {
            super::fork_subagent::check_mode(&parent_meta, mode)?;
        }
        let sid = parent_meta
            .agent_session_id
            .clone()
            // Not yet forked: holds the chat's.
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
        let (turn_cut, codex_fork, opencode_fork) = {
            let cfg = self.config.read().await;
            let profile = cfg.profile(&parent_meta.harness);
            let family = parent_meta
                .family
                .clone()
                .or_else(|| profile.map(|p| crate::config::derive_family(&parent_meta.harness, p)));
            (
                profile.and_then(|p| crate::config::turn_cut(&parent_meta.harness, p)),
                // A Codex parent's profile argv, for the HTTP `cmux` entry check.
                crate::agent_tools::is_codex(&parent_meta, profile)
                    .then(|| profile.map(|p| p.argv.clone()).unwrap_or_default()),
                family.as_deref() == Some("opencode"),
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
        // Running turn, cut off now; a subagent fork skips it.
        let running =
            if !empty && !subagent && working && cut.is_none() { session.turn() } else { None };
        // Claude's `--fork-session` needs a stored conversation; refuse a turnless chat now.
        if !empty
            && !subagent
            && target.is_none()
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
        // Parent's rules at copy time, under `input_handoff` (`steer_end.rs` `on_sent` holds it
        // too). Held for a copy or until `session/fork` is written, never while agents answer.
        let rules_of = |m: &SessionMeta| (m.cmux_rules_in_transcript, m.cmux_rules_seq);
        let mut rules_at_copy = None;
        // Through a turn: up to its `turn_result`; now: plus held output (`store/deferred.rs`).
        // History is by reference, so cost is constant (`store/fork_view.rs`); a fork before a
        // prompt (`fork_before.rs`) or a store that can't write history copies. Subagent forks
        // log its turns.
        let referenced = !empty && !subagent && before.is_none() && self.store.writes_history();
        // Cut, held output and history ref, under the append lock.
        let take_cut = || -> Result<(u64, Vec<Value>, Option<Reserved>), RpcError> {
            let _order = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
            let (fork_seq, held) = match cut {
                Some(cut) => (cut, Vec::new()),
                None => (
                    session.seq.load(Ordering::SeqCst),
                    session.log_deferral.lock().unwrap_or_else(|e| e.into_inner()).pending(),
                ),
            };
            // Under the append lock: delete/compaction later writes history in first.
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
        // Idle Codex: copy its rollout under a fork-own thread id. Codex allows one writer per
        // thread and `thread/unsubscribe` doesn't release it ("already has an active writer").
        // Nothing stored: `session/fork`.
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
        // OpenCode (`fork_own_process.rs`).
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
            // Claude/Codex resume in the copy's folder.
            if cwd != parent_meta.cwd {
                return Err(RpcError::invalid_params(
                    "a fork of a subagent keeps the chat's folder",
                ));
            }
            let copy = self.subagent_copy(session, named, &fork_env, turn_cut).await?;
            rules_at_copy = Some(session.read_meta(rules_of));
            turn_count = copy.turns.len() as u64;
            let made = if target.is_some() {
                // Other harness reads turns (`rehydrate`), not copy.
                let _ = crate::home_fs::remove_file(&copy.file);
                Made::Fresh
            } else {
                Made::Copy(copy.copy.clone())
            };
            sub_copy = Some(copy);
            made
        } else if target.is_some() {
            // No cross-harness resume: read chat's.
            rules_at_copy = Some(session.read_meta(rules_of));
            Made::Fresh
        } else if let Some(through) = cut {
            // Resume a transcript copy through that turn, read in one pass that stops at the
            // chat's next logged event.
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
            // Claude/Codex resume in the copy's folder.
            if cwd != parent_meta.cwd {
                return Err(RpcError::invalid_params(
                    "a fork through an earlier turn keeps the chat's folder",
                ));
            }
            let homes = self.harness_homes().with_env(&[&fork_env]);
            let handoff = session.input_handoff.clone().lock_owned().await;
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
            // Forked at spawn by `--resume --fork-session`.
            Made::ClaudeResume
        } else if !offers_fork(session.read_meta(|m| m.agent_capabilities.clone()).as_ref())
            || !self.offers_fork_once_started(session).await?
        {
            // No `session/fork` (pi, Kimi, DeepSeek): a fresh session reads the transcript (#50089).
            if parent_meta.turn_count == 0 && !working {
                return Err(RpcError::invalid_params(NOTHING_TO_FORK));
            }
            note = Some(no_fork_note(&parent_meta.harness, working));
            Made::Fresh
        } else {
            // Idle pass spares it (`idle.rs`).
            self.touch(session);
            let _using = session.harness_use.read().await;
            let child = self.child_for(session).await?;
            // The list the parent's agent got at its start (`spawn.rs`).
            let all = child.all_tools.load(std::sync::atomic::Ordering::Relaxed);
            // Codex's `cmux` answer, once, off-runtime.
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
            );
            // `cmux` entry learns its chat; parent's answer kept (`cmux_tools_answer.rs`).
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
            // Released once written: answers may never come. Cut taken then, so prompts during the
            // answer aren't in the fork.
            let handoff = session.input_handoff.clone().lock_owned().await;
            let seen = std::sync::Mutex::new(None);
            // Replays during the answer (OpenCode) are the fork's (`fork_replay.rs`).
            let replay_wait = session.fork_replay.asking();
            // Bounded at start budget (`forward_wait.rs`), freeing `harness_use`; a working
            // chat then uses the transcript.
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
                // Mid-turn failure (OMP "Internal error"): use the transcript.
                Err(e) if working || working_now => {
                    tracing::info!(session = %session.id, "agent fork mid-turn failed, forking from the transcript: {}", e.message);
                    note = Some(fresh_note(&parent_meta.harness));
                    Made::Fresh
                }
                // Bare agent errors: name whose fork failed, and no-turn reason.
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
        // `session/fork` cut at request; others now.
        let (fork_seq, held_output, reserved) = match cut_at_request {
            Some(taken) => taken?,
            None => take_cut()?,
        };
        let name_given = name.is_some();
        let name = name.unwrap_or_else(|| self.unique_name(&format!("{}-fork", parent_meta.name)));
        let now = now_ms();
        let fork_dirs =
            super::additional_dirs::without_cwd(parent_meta.additional_directories.clone(), &cwd);
        // New folder: its guidance goes with the first turn regardless.
        let moved = !parent_meta.remote_origin && !same_folder(&cwd, &parent_meta.cwd);
        // Subagents lack guidance: resend, like fresh.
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
            // Native forks keep old instructions: say they're void.
            if moved && matches!(made, Made::Agent(..) | Made::ClaudeResume) {
                Some(crate::folder_instructions::moved(parts, &family, &cwd, &parent_meta.cwd))
            } else {
                Some(crate::folder_instructions::retarget(parts, &family, &cwd))
            }
        } else {
            parent_meta.cmux_context.clone()
        };
        // Spawn-time forks read rules after the cut; the parent may have recorded since.
        let (recorded, recorded_seq) = rules_at_copy.unwrap_or_else(|| session.read_meta(rules_of));
        let rules_kept = !fresh
            && !moved
            && crate::context_inventory::fork_keeps_rules(recorded, recorded_seq, fork_seq);
        // Same harness keeps the Claude account.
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
        // Keeps the chat's name (`titles.rs`).
        let (title, title_source) = super::titles::fork_title(&parent_meta);
        // Same folder: parent's namespace.
        let fork_manifest = crate::session_manifest::for_fork(parent_meta.manifest.as_ref(), &cwd);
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
            // A Chief's goal stays with the parent.
            stop_condition: None,
            stop_condition_sent: false,
            // A fork of a read-only chat stays read-only (`restricted.rs`).
            restricted: parent_meta.restricted,
            // Parent transcript via parent_id; no inherited native ids.
            previous_agent_session_ids: Vec::new(),
            retired_agent_session_ids: Vec::new(),
            // From the fork's harness; the parent's family may be stale.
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
            // Chat's mode, model, effort, replayed on load (`replay_config`): Codex may fork with
            // defaults. A cmux-set mode stays cmux's; marked back via `restore_mode_mark`.
            mode_set_by_cmux: parent_meta.mode_set_by_cmux.clone().filter(|mode| {
                crate::web_modes::mode_of(&parent_meta).as_deref() == Some(mode.as_str())
            }),
            modes: parent_meta
                .modes
                .clone()
                .or_else(|| res.get("modes").cloned().filter(|v| !v.is_null())),
            config_options: parent_meta.config_options.clone().or_else(|| {
                res.get("configOptions").cloned().filter(|v| !v.is_null()).map(Into::into)
            }),
            models: parent_meta.models.clone(),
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
            // Fresh rebuilds need hidden guidance again; native forks keep it.
            cmux_context_delivered: !fresh && !moved && parent_meta.cmux_context_delivered,
            // Rules a native fork keeps past their turn; set from start so its forks keep them.
            cmux_rules_in_transcript: rules_kept,
            cmux_rules_seq: rules_kept.then_some(0),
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
            // Remote-origin parent or remote switch ([`Retarget::remote`]).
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
            // Chat's bookmarks by seq when referenced; a copy maps them below.
            bookmarks: if referenced {
                parent_meta.bookmarks.iter().copied().filter(|seq| *seq <= fork_seq).collect()
            } else {
                Default::default()
            },
            // Keeps tools off (`hub/tools.rs`).
            tools: crate::store::ToolInventory {
                off: parent_meta.tools.off.clone(),
                ..Default::default()
            },
            git_branch: git.branch,
            git_head: git.head,
            // Read for the fork's own folder when its agent starts.
            worktree: None,
            // Own spend: Claude restores it; through-turn forks lack a baseline.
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
            // Person's chat, or a sub-session if an agent made it (`sub`).
            subsession,
            subsession_limits: Default::default(),
            races: Default::default(),
            plan_builds: Default::default(),
            // A branch, not a spawn (`lineage.rs`), unless `sub`.
            created_by,
            lineage,
            subagent_retry_open: false,
            // The person's setting for the chat it came from, not for the fork.
            turn_cap_ms: None,
            turn_cap_noticed: None,
            delegator: None,
            cold: None,
            // A fork is a new chat: it takes the setting's default, not its source's Auto.
            auto_session: None,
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
        // Other harness: its own launch, none of the old agent's state; mode and model set
        // once up.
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
        // Own-harness spawn-time model: first start.
        if let Some(own) = own_model.as_ref().filter(|o| o.spawn) {
            meta.model_request = Some(own.model.clone());
            // Replayed instead (`replay_config`).
            super::fork_model::record_model(&mut meta, &own.model);
        }
        if (empty || target.is_some()) && !meta.remote_origin {
            let cfg = self.config.read().await;
            meta.cmux_preset_prompt = crate::context_inventory::preset_override(&meta, &cfg);
            meta.cmux_context = Some(crate::context_inventory::snapshot_session(&meta, &cfg));
        }
        // Cloud credential is in memory only (`agent_credentials.rs`): same-family forks carry it
        // or show signed out (cmux#57418).
        let carried =
            session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone().filter(|c| {
                target.as_ref().is_none_or(|t| {
                    crate::agent_credentials::Family::of_harness(&t.family) == Some(c.family())
                })
            });
        meta.owner_credential = carried.is_some();
        let new = self.make_session(meta);
        *new.credential.lock().unwrap_or_else(|e| e.into_inner()) = carried;
        match made {
            Made::ClaudeResume => *new.fork_from.lock().unwrap() = Some(sid.clone()),
            Made::AgentInFork => {
                if let Some(hold) = parent_hold.take() {
                    self.arm_agent_fork(&new, sid.clone(), hold);
                }
            }
            // Its first prompt carries the chat's transcript (`hub/turns.rs`).
            Made::Fresh => {
                // Leo 2026-11-11: "ChatGPT can have, like, a small little briefing of, like, you
                // were forked from this chat"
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
        // Meta keeps it, fork unmade, until taken; restarts redo or close (`fork_start.rs`).
        new.keep_fork_start(false);
        if let Err(e) = self.write_meta(&new) {
            // Unpublished: remove the orphaned conversation (a /btw fork must not outlive it).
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
        // Maybe a parent: rebuild closed rows.
        self.session_came(&new);
        // Indexed again once published (`transfer.rs` `import_into`).
        self.child_tags.note(&new);
        let creation_guard = super::lifecycle::CreationGuard::new(self.clone(), new.clone(), 0);
        // From here a failed fork is purged, and its reference with it.
        if let Some(reserved) = reserved {
            reserved.disarm();
        }
        // Copy transcript history so attach replays it, one record at a time, only these kinds.
        // Stored under one append-lock hold and broadcast to no one (per-record summaries lagged
        // the app's list past 8192); watchers hear the `forked` record. Paths are already canonical.
        const COPIED: &[&str] = crate::store::HISTORY_KINDS;
        // Open tool calls; turn start seq.
        let mut open_tools: Vec<(String, String)> = Vec::new();
        let mut running_turn_seq: Option<u64> = None;
        // Cancel: discard all (`fork_cancel.rs`).
        let mut cancelled = false;
        // Journal refused a copy (`append_record_locked`): purge, lest it look whole.
        let mut refused = false;
        if referenced {
            // Running turn only: open tool calls.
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
            // Subagent turns: chat's cost, not ours.
            self.ledger.suppress(&new.id);
            if !self.append_subagent_turns(&new, &c.turns) {
                self.ledger.unsuppress(&new.id);
                return Err(super::fork_before::refused(
                    "fork.incomplete",
                    "the journal refused a copied record",
                ));
            }
        } else {
            // Copies cost the parent until the `forked` record below.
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
                    // Time kept for forks (`fork_at.rs`) and replay.
                    // Marks and Pins (`turn_result`) follow.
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
        // Unheard: `forked` below is heard first. Subagent forks hold none.
        for output in held_output.into_iter().filter(|_| !subagent) {
            self.append_quiet(&new, "in", "tool_call_update", output);
        }
        // The fork's copy ends: open calls fail, turn cancelled, fork idle; the chat's goes on.
        if let Some(turn) = &running {
            for (call, dir) in &open_tools {
                let update = json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "failed", "_meta": {"acpmux": {"forkCut": true}}});
                let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": update}});
                self.append_quiet(&new, dir, "tool_call_update", msg);
            }
            let result = json!({"status": "cancelled", "stopReason": "cancelled", "detail": "forked", "turnId": turn.turn_id, "promptId": turn.prompt_id, "turnSeq": running_turn_seq});
            self.append_quiet(&new, "mux", "turn_result", result);
        }
        // Parent's attempts: fork starts unstuck; restore scans past.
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
        }
        self.ledger.unsuppress(&new.id);
        self.append(&new, "mux", "forked", forked);
        if before.is_none() {
            let mut child = json!({"childId": id});
            if let Some(c) = &sub_copy {
                child.set("subagentId", json!(c.subagent_id));
            }
            self.append(session, "mux", "fork_child", child);
        } else {
            // Publish before any await. Partial journal: reserved, never done.
            if new.append_errors.load(Ordering::SeqCst) != 0 {
                return Err(super::fork_before::refused(
                    "fork.incomplete",
                    "child journal could not be stored",
                ));
            }
            self.store
                .flush_session(&new.id)
                .map_err(|e| super::fork_before::refused("fork.incomplete", &e.to_string()))?;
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
        }
        // Load the fork in its own process: one session, one child. Fork Conversation
        // (`start_later`) replies first; the first prompt waits (`child_for` spawn lock)
        // and sees a failed start. Cancelled post-copy: discarded before it starts.
        if super::fork_cancel::cancelled() {
            return Err(super::fork_cancel::cancelled_refusal());
        }
        new.fork_made();
        self.save_meta(&new);
        creation_guard.disarm();
        crate::fork_spec::log(&spec, &session.id, &new.id);
        if let Some(checked) = checked {
            // Only the checked folder, or none.
            if let Err(e) = self.start_checked_child(&new, checked).await {
                return Err(self.close_refused(&new, e).await);
            }
        } else if let Some(t) = &target {
            // Up on picked model and chat's level before reply (as `new_session`).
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
            // Same harness, new model: up on it before reply, or no fork.
            if let Err(e) = self.start_on_model(&new, &own.model).await {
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
            // Picked model and mode before reply, or closed and refused.
            if let Err(e) = self.apply_fork_start(&new, &start).await {
                return Err(self.close_refused(&new, e).await);
            }
        } else if start_later {
            let hub = self.clone();
            let fork = new.clone();
            tokio::spawn(async move {
                if let Err(e) = hub.child_for(&fork).await {
                    tracing::warn!(session = %fork.id, "fork child start failed: {e}");
                    // In the fork: unstarted looked fine (Leo's, 2026-11-06, session "-"); prompt retries.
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
    /// Starts a fork on another harness ([`Retarget`]): agent, post-spawn model, chat's
    /// level (`start_mode.rs` "Inherit"). Soft: failures are recorded; the first prompt
    /// restarts. But an ACP model the switch named must be taken, or the switch fails and
    /// the caller closes the fork (review of cmux#41030, F2). Spawn models: `model_request`.
    async fn start_retargeted(
        self: &Arc<Self>,
        fork: &Arc<Session>,
        target: &Target,
        requested_mode: Option<&str>,
    ) -> Result<(), RpcError> {
        let must_set = target.explicit_model && !target.spawn_model;
        let (remote, parent) = fork.read_meta(|m| (m.remote_origin, m.parent_id.clone()));
        let inherits_mode = super::start_mode::mode_eligible(true, remote, false, &target.profile);
        // Claude's mode is a spawn arg: seed its modes so it never starts broader.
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
        // Chat's effort: Claude at spawn, others once up; else `low` ran at Codex's default
        // (Leo's ask c-0e429cbe77).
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
            // As listed (`claude/haiku` is `haiku`); unlisted fails here, not at first prompt.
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
        // Inherit the chat's level (`start_mode.rs` "Inherit") where the harness has it, else
        // its own mode; never a new chat's (pi `ask` became `bypassPermissions`, cmux#50094).
        // Only if `start_mode::mode_eligible`: no pinned-mode profile, no remote chain.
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
        // Keep plan if offered (`fork_plan.rs`).
        if requested_mode.is_none() && self.parent_plans(parent.as_deref()) {
            Box::pin(self.carry_plan(fork)).await;
        }
        // Asking mode refused or missing: refuse the fork, never run broader.
        if requested_mode.is_none()
            && let Some(parent) = parent.as_deref().and_then(|id| self.resolve(id).ok())
        {
            self.hold_mode(&parent.meta(), fork).await?;
        }
        Ok(())
    }
}

/// `m`'s effort: Claude's (Ultracode too), else its option (`reasoning_effort`).
fn chat_effort(m: &SessionMeta) -> Option<String> {
    super::model_options::current_effort(m).or_else(|| {
        let opts = m.config_options.as_deref().and_then(Value::as_array)?;
        opts.iter()
            .filter(|o| {
                o.get("id").and_then(Value::as_str).is_some_and(super::start_defaults::is_effort_id)
            })
            .find_map(|o| o.get("currentValue").and_then(Value::as_str).map(str::to_owned))
    })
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

/// A call `e` opens or settles; ones still open get cut.
impl Hub {
    /// Reply text streamed since `turn_seq`, by API message id: what a fork of the
    /// working chat shows; Claude Code stores a message once done
    /// (`fork_at::claude_transcript_now`). Skips subagent, id-less chunks.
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
    /// Whether the agent offers `session/fork`; starts it if unknown.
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

/// The `forked` note without `session/fork`.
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

/// Whether `initialize` offers `session/fork`; unknown counts as offered.
/// MCP servers for the parent's `session/fork`. None for OpenCode: one client set per
/// folder by name, so the fork's replaced the parent's (1.19.0, 2026-11-22: its
/// `list_sessions` gave the fork's id). The fork runs its own (`fork_child`), saving 0.9 s.
fn parent_side_servers(opencode: bool, servers: Value) -> Value {
    if opencode { json!([]) } else { servers }
}

pub(crate) fn offers_fork(caps: Option<&Value>) -> bool {
    caps.is_none_or(|c| c.pointer("/sessionCapabilities/fork").is_some_and(|f| !f.is_null()))
}

/// Same folder by resolved path (`/repo`, `/repo/.`, a link), else as written.
fn same_folder(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => a == b,
    }
}

/// [`Store::reserve_reference`] hold; undone unless the guard takes it.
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

#[cfg(test)]
#[path = "fork_same_folder_tests.rs"]
mod same_folder_tests;

#[cfg(test)]
#[path = "fork_parent_side_servers_tests.rs"]
mod parent_side_servers_tests;
