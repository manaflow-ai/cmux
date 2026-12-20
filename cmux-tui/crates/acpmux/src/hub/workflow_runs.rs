//! Workflow process ownership. Scripts execute in cmux's existing code-mode process;
//! the daemon owns only pinned inputs, lifecycle fences and child handles.
use super::*;
use crate::workflow_runs::{Child, RunRecord, State};
use anyhow::{Context, Result};
use std::collections::BTreeMap;
use std::process::Stdio;

/// The current trusted launch inputs for one workflow host request.  Resolve
/// the owner's profile once, then derive every value from that same snapshot.
#[derive(Clone, Debug)]
pub(crate) struct WorkflowToolSnapshot {
    pub allowed_tools: Option<Vec<String>>,
    pub upstreams: String,
    pub upstream_names: Vec<String>,
}

impl Hub {
    /// Starts workflow `name` of chat `owner`. `caller_subagent` is the Claude Code subagent
    /// (`{id, type}`) whose MCP call starts it, when one does (`subagent_call.rs`): the run's
    /// commands and its runner's tool calls run as that subagent (`RunRecord::caller_subagent`).
    pub async fn workflow_start(
        self: &Arc<Self>,
        owner: &Arc<Session>,
        name: String,
        source: String,
        args: Value,
        local_principal: bool,
        caller_subagent: Option<Value>,
    ) -> Result<RunRecord> {
        let meta = owner.meta();
        anyhow::ensure!(!meta.remote_origin, "a remote chat starts no local workflow");
        let profile = self.workflow_tool_profile(&meta).await?;
        let allowed_tools = workflow_profile_tools(&profile, &meta);
        let id = format!("wf-{}", uuid::Uuid::now_v7().simple());
        let run = self.workflow_runs.store().start(RunRecord {
            version: 1,
            id,
            name,
            owner_session_id: owner.id.clone(),
            local_principal,
            source,
            source_hash: String::new(),
            args,
            allowed_tools,
            cwd: meta.cwd.clone(),
            generation: 1,
            state: State::Running,
            activities: BTreeMap::new(),
            outcome: None,
            caller_subagent,
        })?;
        let _gate = self.workflow_runs.gate(&run.id).lock_owned().await;
        self.workflow_launch(&run).await?;
        Ok(run)
    }

    /// Current preset restrictions can narrow a pinned run, never grant it new tools.
    pub async fn workflow_allowed_tools(&self, run: &RunRecord) -> Result<Option<Vec<String>>> {
        Ok(self.workflow_tool_snapshot(run).await?.allowed_tools)
    }

    /// Resolve the owner's current profile once for a host request.  The
    /// pinned run ceiling intersects with that one profile, and the same
    /// profile supplies the folded upstream configuration.
    pub(crate) async fn workflow_tool_snapshot(
        &self,
        run: &RunRecord,
    ) -> Result<WorkflowToolSnapshot> {
        Ok(self.workflow_inputs(run, false).await?.0)
    }

    /// Resolve launch routing and the tools ceiling from the same session
    /// profile. A read of the ceiling alone stays available offline.
    async fn workflow_inputs(
        &self,
        run: &RunRecord,
        launch: bool,
    ) -> Result<(WorkflowToolSnapshot, Option<BTreeMap<String, String>>)> {
        let owner = self.resolve(&run.owner_session_id).map_err(|e| anyhow::anyhow!(e.message))?;
        let meta = owner.meta();
        let profile = self.workflow_tool_profile(&meta).await?;
        let current = workflow_profile_tools(&profile, &meta);
        let allowed_tools = match (&run.allowed_tools, current) {
            (None, current) => current,
            (Some(pinned), None) => Some(pinned.clone()),
            (Some(pinned), Some(current)) => {
                Some(pinned.iter().filter(|tool| current.contains(tool)).cloned().collect())
            }
        };

        let route = if launch && meta.preset.is_some() && !meta.remote_origin {
            #[cfg(unix)]
            {
                let preset = meta.preset.clone();
                let remote = meta.remote_origin;
                let requested = profile.env.clone();
                tokio::task::spawn_blocking(move || {
                    crate::config::chief_builtins::kept_route(preset.as_deref(), remote, &requested)
                })
                .await?
                .map_err(anyhow::Error::msg)?
            }
            #[cfg(not(unix))]
            {
                None
            }
        } else {
            None
        };
        // The serialized upstreams override the runner's environment,
        // including the shared helper. Fold them from the exact same
        // owner pins, never a socket supplied in a session's profile.
        let mut profile = profile;
        if let Some(pins) = &route {
            for key in crate::config::chief_builtins::ROUTE_KEYS {
                profile.env.remove(*key);
            }
            profile.env.extend(pins.clone());
        }
        let env = &profile.env;
        let upstreams = if crate::agent_tools::left_out(meta.remote_origin, env, &profile.argv) {
            "[]".into()
        } else {
            let family = crate::agent_tools::harness_family(&meta, Some(&profile));
            let config = crate::agent_tools::current()
                .scoped(env)
                .for_family(family.as_deref())
                .without_off(env)
                .for_session(&run.owner_session_id)
                .folded()
                .mcp_config();
            config
                .as_ref()
                .and_then(|config| config.pointer("/mcpServers/cmux/env/CMUX_MCP_UPSTREAMS"))
                .and_then(Value::as_str)
                .unwrap_or("[]")
                .to_owned()
        };
        let specs: Vec<Value> = serde_json::from_str(&upstreams)?;
        let upstream_names = specs
            .iter()
            .filter_map(|spec| spec.get("name").and_then(Value::as_str).map(str::to_owned))
            .collect();
        Ok((WorkflowToolSnapshot { allowed_tools, upstreams, upstream_names }, route))
    }

    async fn workflow_tool_profile(
        &self,
        meta: &SessionMeta,
    ) -> Result<crate::config::HarnessProfile> {
        // Tool folding reads the resolved session profile before harness_command
        // strips fold-only OFF_ENV and WORKSPACE_KEY from the agent process env.
        let (profile, defaults) = {
            let config = self.config.read().await;
            let profile = super::resolve::session_profile(
                &config,
                &meta.harness,
                &meta.cwd,
                meta.remote_origin,
            )
            .map_err(|error| anyhow::anyhow!(error))?;
            (profile, config.defaults_for(&meta.harness))
        };
        let mut profile = self
            .read_profile_for(meta, &profile, &defaults.env)
            .await
            .map_err(|error| anyhow::anyhow!(error.message))?;
        tokio::task::spawn_blocking(move || {
            profile.env = crate::agent::resolved_profile_env(&profile)?;
            Ok(profile)
        })
        .await?
    }

    pub async fn workflow_resume(self: &Arc<Self>, id: &str, owner: &str) -> Result<RunRecord> {
        let _gate = self.workflow_runs.gate(id).lock_owned().await;
        let run = self.workflow_runs.store().resume(id, owner, false)?;
        self.workflow_launch(&run).await?;
        Ok(run)
    }

    pub async fn workflow_pause(self: &Arc<Self>, id: &str, owner: &str) -> Result<RunRecord> {
        let _gate = self.workflow_runs.gate(id).lock_owned().await;
        let run = self.workflow_runs.store().pause(id, owner)?;
        self.workflow_finish_pause(run).await
    }

    async fn workflow_finish_pause(self: &Arc<Self>, run: RunRecord) -> Result<RunRecord> {
        if run.state == State::Paused {
            return Ok(run);
        }
        self.workflow_runs.stop_runner(&run.id).await;
        self.workflow_cancel_children(&run).await?;
        self.workflow_runs.store().paused(&run.id, run.generation)
    }

    pub async fn workflow_cancel_children(self: &Arc<Self>, run: &RunRecord) -> Result<()> {
        let mut errors = Vec::new();
        for activity in run.activities.values().filter(|a| a.outcome.is_none()) {
            let result: Result<()> = async {
                match &activity.child {
                    Child::CiMachine { intent } => {
                        self.workflow_ci_cancel(activity, intent)
                            .await
                            .map_err(|error| anyhow::anyhow!(error.message))?;
                    }
                    Child::Agent { session_id, prompt_id, host } => {
                        if host.as_deref().is_some_and(|host| host != "local") {
                            self.workflow_cancel_remote(run, activity)
                                .await
                                .map_err(|e| anyhow::anyhow!(e.message))?;
                            return Ok(());
                        }
                        let session = match self.resolve(session_id) {
                            Ok(session) => session,
                            Err(error) if error.code == RpcError::not_found("").code => {
                                return Ok(());
                            }
                            Err(error) => return Err(anyhow::anyhow!(error.message)),
                        };
                        self.remove_queued(&session, prompt_id);
                        self.cancel_prompt(&session, prompt_id)
                            .await
                            .map_err(|e| anyhow::anyhow!(e.message))?;
                    }
                    Child::Machine { session_id, task_id, host } => {
                        anyhow::ensure!(
                            host.as_deref().is_none_or(|host| host == "local"),
                            "remote workflow machine cancellation is not supported on this route"
                        );
                        let session = match self.resolve(session_id) {
                            Ok(session) => session,
                            Err(error) if error.code == RpcError::not_found("").code => {
                                return Ok(());
                            }
                            Err(error) => return Err(anyhow::anyhow!(error.message)),
                        };
                        match self.bg_stop(&session, task_id).await {
                            Err(error)
                                if error.code == RpcError::not_found("").code
                                    && !self.workflow_bg_uncertain(&session, task_id) => {}
                            Err(error) => return Err(anyhow::anyhow!(error.message)),
                            Ok(_) => {}
                        }
                    }
                }
                Ok(())
            }
            .await;
            if let Err(error) = result {
                errors.push(format!("{}: {error}", activity.id));
            }
        }
        anyhow::ensure!(
            errors.is_empty(),
            "workflow child cleanup incomplete: {}",
            errors.join("; ")
        );
        Ok(())
    }

    /// One pass after adoption; no polling task and no credentials survive a daemon restart.
    pub async fn recover_workflows(self: &Arc<Self>) {
        let records = match self.workflow_runs.store().list() {
            Ok(records) => records,
            Err(error) => {
                tracing::warn!(%error, "read workflow recovery records");
                return;
            }
        };
        for run in records {
            let _gate = self.workflow_runs.gate(&run.id).lock_owned().await;
            // Requests may have changed this run while recovery waited for its gate.
            // Never restart a pause or stop a new generation from the listed snapshot.
            let current = match self.workflow_runs.store().get(&run.id) {
                Ok(current)
                    if current.generation == run.generation && current.state == run.state =>
                {
                    current
                }
                Ok(_) => continue,
                Err(error) => {
                    tracing::warn!(%error,"reload workflow recovery record");
                    continue;
                }
            };
            let run = current;
            if run.state == State::Running
                && self.workflow_runs.owns_runner(&run.id, run.generation)
            {
                continue;
            }
            let result = match run.state {
                State::Pausing => self.workflow_finish_pause(run).await.map(|_| ()),
                State::Running => {
                    match self.workflow_runs.store().resume(&run.id, &run.owner_session_id, true) {
                        Ok(run) => self.workflow_launch(&run).await,
                        Err(error) => Err(error),
                    }
                }
                State::Failed => self.workflow_cancel_children(&run).await,
                _ => Ok(()),
            };
            if let Err(error) = result {
                tracing::warn!(%error, "recover native workflow");
            }
        }
    }

    async fn workflow_launch(self: &Arc<Self>, run: &RunRecord) -> Result<()> {
        match self.workflow_spawn(run).await {
            Ok(()) => Ok(()),
            Err(error) => {
                self.workflow_runs.retire_runner(&run.id, run.generation);
                if let Ok(failed) = self.workflow_runs.store().settle(
                    &run.id,
                    run.generation,
                    &run.owner_session_id,
                    Err(json!({"message": error.to_string()})),
                ) && let Err(cleanup_error) = self.workflow_cancel_children(&failed).await
                {
                    tracing::warn!(run_id = %run.id, %cleanup_error, "cancel unlaunchable workflow children");
                }
                Err(error)
            }
        }
    }

    async fn workflow_spawn(self: &Arc<Self>, run: &RunRecord) -> Result<()> {
        let mut command = workflow_runner_command()?;
        let (tools, owner_route) = self.workflow_inputs(run, true).await?;
        let Some(token) = self.workflow_runs.issue_runner(run)? else {
            return Ok(());
        };
        command.args([
            "workflow",
            "__run",
            "--run-id",
            &run.id,
            "--generation",
            &run.generation.to_string(),
        ]);
        runner_environment(&mut command, owner_route.as_ref());
        command.envs(super::person::caller_env(&run.owner_session_id));
        // The runner may outlive this daemon run: the next one knows it by this token too.
        self.caller_issued(&run.owner_session_id);
        command.env("ACPMUX_SESSION_ID", &run.owner_session_id);
        command.env(crate::agent_tools::AGENT_SESSION_ENV, &run.owner_session_id);
        command.env(crate::workflow_runs::RUNNER_TOKEN_ENV, token);
        // The subagent that started the run, as its Bash would be marked (`bg_hook.rs`): the
        // acpmux MCP server the runner starts names it on the script's sends and tasks.
        if let Some(mark) = workflow_subagent_mark(run) {
            command.env(crate::sender::SUBAGENT_ENV, mark);
        }
        command.env(crate::agent_tools::UPSTREAMS_ENV, tools.upstreams);
        if let Some(allowed) = tools.allowed_tools {
            command.env(crate::agent_tools::MCP_TOOLS_ENV, allowed.join(","));
        }
        command
            .current_dir(&run.cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        command.kill_on_drop(true);
        #[cfg(unix)]
        command.process_group(0);
        let mut child = command.spawn().context("start native workflow runner")?;
        let (mut stop, finished) = self.workflow_runs.track_runner(&run.id, run.generation);
        let hub = self.clone();
        let run = run.clone();
        tokio::spawn(async move {
            let result = tokio::select! {
                result = child.wait() => Some(result),
                _ = &mut stop => { let _ = child.kill().await; None }
            };
            let _ = finished.send(());
            let _gate = hub.workflow_runs.gate(&run.id).lock_owned().await;
            if let Some(result) = result {
                // A successful script settles explicitly. An unacknowledged exit never
                // leaves an apparently running workflow with no owner process.
                if hub
                    .workflow_runs
                    .store()
                    .authorize(&run.id, run.generation, &run.owner_session_id)
                    .is_ok()
                {
                    let message = match result {
                        Ok(status) => format!("workflow runner exited before settling ({status})"),
                        Err(error) => format!("workflow runner wait failed: {error}"),
                    };
                    if let Ok(failed) = hub.workflow_runs.store().settle(
                        &run.id,
                        run.generation,
                        &run.owner_session_id,
                        Err(json!({"message": message})),
                    ) && let Err(error) = hub.workflow_cancel_children(&failed).await
                    {
                        tracing::warn!(run_id = %run.id, %error, "cancel failed workflow children");
                    }
                }
            }
            hub.workflow_runs.retire_runner(&run.id, run.generation);
        });
        Ok(())
    }
}

fn workflow_profile_tools(
    profile: &crate::config::HarnessProfile,
    meta: &SessionMeta,
) -> Option<Vec<String>> {
    if crate::agent_tools::left_out(meta.remote_origin, &profile.env, &profile.argv)
        || meta.tools.off.iter().any(|tool| tool == "mcp:cmux")
    {
        return Some(Vec::new());
    }
    profile.env.get(crate::agent_tools::MCP_TOOLS_ENV).map(|value| {
        value.split(',').map(str::trim).filter(|name| !name.is_empty()).map(str::to_owned).collect()
    })
}

/// `TYPE:ID` of the subagent that started `run` (`cli::sender::SUBAGENT_ENV`), when its words are
/// plain (`cli::sender::subagent_word`).
fn workflow_subagent_mark(run: &RunRecord) -> Option<String> {
    let sub = run.caller_subagent.as_ref()?;
    let word = |key: &str| {
        sub.get(key).and_then(Value::as_str).filter(|w| crate::sender::subagent_word(w))
    };
    Some(format!("{}:{}", word("type")?, word("id")?))
}

/// What a workflow runner keeps of the daemon's environment; `CMUX_BUILD_SPACE` keeps its
/// Cloud calls in the daemon's build space.
const RUNNER_ENV: [&str; 7] =
    ["PATH", "HOME", "USER", "TMPDIR", "XDG_RUNTIME_DIR", "ACPMUX_HOME", "CMUX_BUILD_SPACE"];

fn runner_environment(
    command: &mut tokio::process::Command,
    owner: Option<&BTreeMap<String, String>>,
) {
    command.env_clear();
    for key in RUNNER_ENV {
        if key == cmux_build_space::ENV && owner.is_some() {
            continue;
        }
        if let Some(value) = std::env::var_os(key) {
            command.env(key, value);
        }
    }
    // Never copy the owner's full profile, launcher credentials or
    // internal markers. A shared Nightly has no build-space variable.
    if let Some(owner) = owner {
        for key in
            crate::config::chief_builtins::ROUTE_KEYS.iter().copied().chain([cmux_build_space::ENV])
        {
            if let Some(value) = owner.get(key) {
                command.env(key, value);
            }
        }
    }
}

fn workflow_runner_command() -> Result<tokio::process::Command> {
    let own = crate::self_command::SelfCommand::current()?;
    if !own.prefix.is_empty() {
        let mut command = tokio::process::Command::new(own.program());
        #[cfg(unix)]
        command.arg0("cmux");
        return Ok(command);
    }
    // Standalone acpmux is not cmux. Resolve only a sibling installed product binary,
    // never a configurable executable or a shell command supplied by the script.
    let parent = own.exe.parent().context("acpmux executable has no parent")?;
    for name in ["cmux", "cmux-tui"] {
        let path = parent.join(name);
        if path.is_file() {
            return Ok(tokio::process::Command::new(path));
        }
    }
    anyhow::bail!("native workflows require the cmux executable beside acpmux")
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "workflow_runs_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "workflow_runs_build_space_tests.rs"]
mod build_space_tests;
