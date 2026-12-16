//! Background task launch orchestration; see `bg_tasks.rs` for durable task state.

use super::*;
use super::{LIST_TAIL, bg_generation, bg_spawn, bg_view, unix_ms_now};
use crate::bg_run::{self, Record};
use cmux_json::JsonSet as _;
use std::collections::BTreeMap;
use std::path::PathBuf;

fn internal(e: impl std::fmt::Display) -> RpcError {
    RpcError::internal(e.to_string())
}

/// Who a background task starts as: a workflow's stable id, or the Claude Code subagent
/// (`{id, type}`, plain words) whose MCP call starts it.
struct BgSpawn<'a> {
    fixed_id: Option<&'a str>,
    timeout_seconds: Option<u64>,
    subagent: Option<Value>,
    /// The person started it on their own connection (`hub/person.rs`): it runs outside the
    /// chat's local sandbox. Anything else runs inside it (`sandbox_authority.rs`).
    by_person: bool,
    /// The harness tool call that started it (`bg_run::Spec::tool_call_id`).
    tool_call_id: Option<String>,
    /// Its CPU class (`bg_start`'s `class`): a filler task's scope runs at `CPUWeight=idle`.
    class: crate::session_budget::TaskClass,
}

impl Hub {
    /// `_acpmux/bg/start`: runs `command` in `cwd` (the chat's folder by default), in the
    /// environment the chat's agent runs with ([`Hub::bg_launch`]). With `notify`, the chat gets
    /// one message when it ends ([`Hub::bg_notify`]). With `subagent` (`{id, type}`, plain words:
    /// the Claude Code subagent whose MCP call starts it, `subagent_call.rs`), it runs as that
    /// subagent's Bash would (`cli::sender::SUBAGENT_ENV`), so an `acpmux send` in it names that
    /// subagent, and its end goes to that subagent while it runs (`bg_notify.rs`). With
    /// `tool_call_id` (the Bash call acpmux's hook rewrote), the process registry lists the task
    /// under that call (`bg_registry.rs`).
    #[allow(clippy::too_many_arguments)]
    pub async fn bg_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        command: &str,
        cwd: Option<PathBuf>,
        description: Option<String>,
        notify: bool,
        result_line: bool,
        subagent: Option<Value>,
        by_person: bool,
        tool_call_id: Option<String>,
        class: crate::session_budget::TaskClass,
        timeout_seconds: Option<u64>,
    ) -> Result<Value, RpcError> {
        let spawn =
            BgSpawn { fixed_id: None, timeout_seconds, subagent, by_person, tool_call_id, class };
        self.bg_start_as(session, command, cwd, spawn, description, notify, result_line).await
    }

    /// Workflow-only stable identity. The durable claim is written before spawning, so an
    /// uncertain launch is never executed a second time after a daemon crash. `subagent` is the
    /// subagent that started the workflow (`RunRecord::caller_subagent`): the task runs as it.
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn bg_start_with_id(
        self: &Arc<Self>,
        session: &Arc<Session>,
        command: &str,
        cwd: Option<PathBuf>,
        fixed_id: Option<&str>,
        subagent: Option<Value>,
        description: Option<String>,
        notify: bool,
        result_line: bool,
    ) -> Result<Value, RpcError> {
        let spawn = BgSpawn {
            fixed_id,
            subagent,
            by_person: false,
            tool_call_id: None,
            class: Default::default(),
            timeout_seconds: None,
        };
        self.bg_start_as(session, command, cwd, spawn, description, notify, result_line).await
    }

    async fn bg_start_as(
        self: &Arc<Self>,
        session: &Arc<Session>,
        command: &str,
        cwd: Option<PathBuf>,
        spawn: BgSpawn<'_>,
        description: Option<String>,
        notify: bool,
        result_line: bool,
    ) -> Result<Value, RpcError> {
        let BgSpawn { fixed_id, subagent, by_person, tool_call_id, class, timeout_seconds } = spawn;
        if command.trim().is_empty() {
            return Err(RpcError::invalid_params("command is empty"));
        }
        let (command, timeout_seconds) =
            bg_run::wait_command::prepare(command, fixed_id.is_some(), timeout_seconds)?;
        let command = command.as_ref();
        // One start at a time: a purge's stop sees every task.
        let _one = self.bg_starts.lock().await;
        // A chat stopped before a restart is Closed with no closing flag: both count.
        let closing = || {
            session.closing.load(Ordering::SeqCst)
                || session.purged.load(Ordering::SeqCst)
                || session.status() == SessionStatus::Closed
        };
        if closing() {
            return Err(RpcError::invalid_params("the chat is stopped; it starts no task"));
        }
        let meta = session.meta();
        if meta.remote_origin {
            return Err(RpcError::invalid_params("a remote chat runs no background task here"));
        }
        let cwd = cwd.unwrap_or(meta.cwd.clone());
        if !cwd.is_dir() {
            return Err(RpcError::invalid_params(format!("{} is not a folder", cwd.display())));
        }
        let dir = self.bg_dir(session);
        if let Some(id) = fixed_id {
            if id.is_empty() || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
                return Err(RpcError::invalid_params("invalid stable task id"));
            }
            if let Some(record) = bg_run::read_record(&dir, id) {
                if record.command != command || record.cwd != cwd.to_string_lossy() {
                    return Err(RpcError::invalid_params("stable task identity changed"));
                }
                return Ok(bg_view(&dir, &record, LIST_TAIL));
            }
        }
        // No count cap: a chat runs as many tasks as it starts (Leo, 2026-11-22: "shouldn't have
        // these arbitrary caps yo"). Each costs a constant: its own runner process, a spool of at
        // most two segments (`bg_run::SEGMENT`), and with `notify` one daemon watch thread
        // (`bg_notify.rs`, a small stack) holding one descriptor. A start reads no other task.
        let (mut env, boundary) = self.bg_launch(session, &meta).await?;
        // The chat's agent runs in the local sandbox: so does what the daemon runs for it
        // (cmuxterm-hq#32166). Only the person's own start runs outside it.
        let sandbox = boundary.filter(|_| !by_person);
        let word = |key: &str| subagent.as_ref()?.get(key)?.as_str();
        if let (Some(kind), Some(sub)) = (word("type"), word("id")) {
            env.insert(crate::sender::SUBAGENT_ENV.to_owned(), format!("{kind}:{sub}"));
        }
        crate::home_fs::create_dirs(&dir).map_err(internal)?;
        let generation = bg_generation(&dir, true).map_err(internal)?;
        let uuid = uuid::Uuid::now_v7().simple().to_string();
        let id = fixed_id
            .map(str::to_owned)
            .unwrap_or_else(|| format!("bg-{}", uuid.get(20..).unwrap_or(&uuid)));
        if fixed_id.is_some() {
            use std::io::Write as _;
            let claim = dir.join(format!("{id}.claim"));
            match crate::home_fs::OpenOptions::new().write(true).create_new(true).open(claim) {
                Ok(mut file) => {
                    file.write_all(command.as_bytes()).map_err(internal)?;
                    file.sync_all().map_err(internal)?;
                    std::fs::File::open(&dir).and_then(|f| f.sync_all()).map_err(internal)?;
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    return Err(RpcError::internal(
                        "workflow task launch is uncertain; refusing to execute it twice",
                    ));
                }
                Err(error) => return Err(internal(error)),
            }
        }
        let set = self.bg_runner.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let (runner, segment) = match set {
            Some(set) => set,
            None => {
                (crate::self_command::SelfCommand::current().map_err(internal)?, bg_run::SEGMENT)
            }
        };
        let spec = bg_run::Spec {
            dir: dir.clone(),
            id: id.clone(),
            session_id: session.id.clone(),
            command: command.to_owned(),
            cwd,
            env,
            segment,
            retain_all: fixed_id.is_some(),
            timeout_seconds,
            generation,
            gate: false,
            description: description.map(|d| d.trim().to_owned()).filter(|d| !d.is_empty()),
            notify,
            result_line,
            subagent,
            sandbox,
            tool_call_id: tool_call_id.filter(|c| !c.trim().is_empty()),
        };
        bg_spawn(&runner, &spec, class).await.map_err(|e| RpcError::internal(format!("{e:#}")))?;
        // A stop or purge that came meanwhile missed it: it ends here.
        if closing() {
            bg_run::request_stop(&dir, &id, &spec.generation);
            return Err(RpcError::invalid_params("the chat stopped; its task was stopped"));
        }
        let record = bg_run::read_record(&dir, &id);
        // Every task is watched, from its lock alone when its record cannot be read now (the
        // runner runs it all the same): its end reaches the process registry's clients, and with
        // `notify` its chat (`bg_notify.rs`). A listing gives such a task its row
        // (`bg_registry.rs` `bg_reconcile`).
        let watched = record.clone().unwrap_or_else(|| Record {
            id: id.clone(),
            session_id: session.id.clone(),
            generation: spec.generation.clone(),
            ..Record::default()
        });
        self.bg_watch(&dir, &watched);
        let record =
            record.ok_or_else(|| RpcError::internal("the task's runner wrote no record"))?;
        self.bg_publish(session, &dir, &record);
        // Each start bounds the ended tasks the folder keeps, off the start's path.
        let hub = self.clone();
        let pruned = dir.clone();
        drop(tokio::task::spawn_blocking(move || hub.bg_prune_ended(&pruned, unix_ms_now())));
        let mut view = bg_view(&dir, &record, LIST_TAIL);
        // The start answer reads the command as its start (`bg_exit_masking::check`), also when
        // a quick one has ended by now: a view reads an ended task as its end (`check_end`,
        // #77816), and that end stays quiet for an echo that carries `$?`.
        if !record.result_line {
            match crate::bg_exit_masking::check(&record.command) {
                Some(why) => {
                    view.set("exitWarning", json!(why));
                }
                None => {
                    if let Some(fields) = view.as_object_mut() {
                        fields.remove("exitWarning");
                    }
                }
            }
        }
        Ok(view)
    }

    /// The environment the chat's agent runs with, so a task sees what the agent's own shell
    /// sees whatever its harness passes an MCP server (Codex passes only a few names): built by
    /// the launch's own builder (`agent::harness_command`) from the profile as a spawn builds it
    /// now (`Hub::spawn_profile_for`: defaults, preset, chat store, session env, expansions).
    /// That is the env the agent wakes with, since a hibernated agent starts again from it.
    ///
    /// With it, the local sandbox that launch runs in (`sandbox_authority::command_prefix`):
    /// the daemon's own decision for the chat now, never one the agent sends.
    pub(super) async fn bg_launch(
        &self,
        session: &Session,
        meta: &SessionMeta,
    ) -> Result<(BTreeMap<String, String>, Option<Vec<String>>), RpcError> {
        let (profile, defaults) = {
            let cfg = self.config.read().await;
            let profile =
                super::resolve::session_profile(&cfg, &meta.harness, &meta.cwd, meta.remote_origin)
                    .map_err(RpcError::invalid_params)?;
            (profile, cfg.defaults_for(&meta.harness))
        };
        let profile = self.spawn_profile_for(meta, &profile, &defaults.env).await?;
        let at = Some((session.id.as_str(), meta.name.as_str()));
        let (cmd, scratch) =
            crate::agent::harness_command_ready(&meta.harness, &profile, &meta.cwd, None, at)
                .await
                .map_err(|e| RpcError::internal(format!("{e:#}")))?;
        if scratch.is_some() {
            return Err(RpcError::invalid_params(
                "GitHub Copilot credentials require an agent launch",
            ));
        }
        let boundary = crate::sandbox_authority::command_prefix(cmd.as_std());
        let mut env = crate::agent::command_env(&cmd).into_iter().collect();
        // Its Go and cargo values sized to the tasks slice it runs in, not the harness's tool
        // cgroup (`heavy_tool_env.rs`).
        crate::heavy_tool_env::retarget_for_tasks(&mut env);
        Ok((env, boundary))
    }
}
