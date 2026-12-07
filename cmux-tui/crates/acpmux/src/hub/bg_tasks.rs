//! Part of `Hub`; see `hub/mod.rs`. Background tasks the daemon owns (`bg_run.rs`,
//! docs/hibernation.md): an agent starts one with `_acpmux/bg/start`, and it runs under its own
//! runner, never under the harness, so a hibernated agent's tasks keep
//! running and a woken agent reads them by id (`bg_list`, `bg_output`). Leo, 2026-10-27: "also
//! when it comes to hibernation...can't you hibernate the agent but not hibernate the bg tasks?"
//!
//! A chat's tasks live in `<ACPMUX_HOME>/bg/<sessionId>/`: per task the runner's record, its
//! liveness lock, its stop FIFO and its bounded output. That folder is the only state: a task
//! runs while its runner holds the lock, so a restarted daemon lists the same tasks. A stop goes
//! through the FIFO, never a pid signal (`bg_run.rs`). They never keep a chat
//! awake (`idle.rs`): a harness's own background shells do, since its exit ends them. A task
//! runs until it ends, an agent or a person stops it, or its chat is purged.
//!
//! The folder is keyed by the chat's id, which names one chat: an import takes an id here only
//! for that same chat coming back (`transfer_in.rs` replaces a moved-away chat only when its
//! harness and agent session match), so the tasks it finds are its own.

use super::*;
use crate::bg_run::{self, Record};
use anyhow::{Context, anyhow};
use cmux_json::JsonSet as _;
use std::collections::BTreeMap;
use std::path::PathBuf;

fn internal(e: impl std::fmt::Display) -> RpcError {
    RpcError::internal(e.to_string())
}

/// The most a `bg/output` returns, and what one without `maxBytes` returns.
const OUTPUT_MAX: u64 = 1 << 20;
const OUTPUT_DEFAULT: u64 = 64 << 10;
/// The tail each listed task shows.
pub(super) const LIST_TAIL: u64 = 1 << 10;
/// How long a start waits for its runner's answer.
const START_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

/// Who a background task starts as: a workflow's stable id, or the Claude Code subagent
/// (`{id, type}`, plain words) whose MCP call starts it.
struct BgSpawn<'a> {
    fixed_id: Option<&'a str>,
    subagent: Option<Value>,
    /// The harness tool call that started it (`bg_run::Spec::tool_call_id`).
    tool_call_id: Option<String>,
    /// Its CPU class (`bg_start`'s `class`): a filler task's scope runs at `CPUWeight=idle`.
    class: crate::session_budget::TaskClass,
}

/// Whose tasks a list or a stop acts on. Incident 2026-11-14: a Claude Code subagent listed
/// every task of its chat and stopped all ten running ones, none of them its own (other
/// subagents' CI waits and the lead's stall watcher). So the chat's own agent acts on the tasks
/// its caller started unless it asks for more (`server/bg_tasks.rs`); the person, and the
/// daemon's own callers (workflows), act on every task.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum BgScope {
    /// Every task of the chat.
    #[default]
    Every,
    /// The tasks one caller of the chat's agent started: a Claude Code subagent (`{id, type}`,
    /// [`Record::subagent`]), or the lead agent itself (`None`, a task no subagent started).
    Caller(Option<Value>),
}

/// The subagent id a task was started by, or that a caller is (`None`: the lead agent).
fn owner_id(subagent: Option<&Value>) -> Option<&str> {
    subagent?.get("id")?.as_str()
}

/// A task's starter in words, for a refusal: "the general-purpose subagent a12" or the lead.
pub fn bg_owner_words(subagent: Option<&Value>) -> String {
    let word = |k: &str| subagent.and_then(|s| s.get(k)).and_then(Value::as_str);
    match (word("type"), word("id")) {
        (Some(kind), Some(id)) => format!("the {kind} subagent {id}"),
        (None, Some(id)) => format!("the subagent {id}"),
        _ => "the chat's lead agent (no subagent)".to_owned(),
    }
}

/// What a `_acpmux/bg/list` keeps of its scope's tasks (default: every one).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BgListFilter {
    /// Only tasks still running (`running: true`).
    pub running: bool,
    /// Only these task ids (`ids: [...]`), whatever their state.
    pub ids: Option<std::collections::HashSet<String>>,
}

impl BgListFilter {
    fn narrows(&self) -> bool {
        self.running || self.ids.is_some()
    }

    /// Whether the list keeps `task`: its id and state are read without making its view.
    fn keeps(&self, dir: &std::path::Path, task: &super::bg_folder::BgTask) -> bool {
        if let Some(ids) = &self.ids
            && !ids.contains(&task.record.id)
        {
            return false;
        }
        !self.running || (task.record.ended_at.is_none() && !task.gone(dir))
    }
}

impl BgScope {
    /// Whether this scope covers task `record`.
    fn covers(&self, record: &Record) -> bool {
        match self {
            Self::Every => true,
            Self::Caller(sub) => owner_id(sub.as_ref()) == owner_id(record.subagent.as_ref()),
        }
    }

    /// Whether a stop's answer reaches the one its task's end would tell: the chat's own agent
    /// stopping a task its caller started (a stop by the person, another agent, a workflow, or
    /// one of another caller's tasks is news to the chat, and its end still comes).
    fn told_by_its_answer(&self) -> bool {
        matches!(self, Self::Caller(_))
    }
}

impl Hub {
    pub(super) fn bg_dir(&self, session: &Session) -> PathBuf {
        crate::config::home().join("bg").join(&session.id)
    }

    /// Tests run the runner from the acpmux binary they name, and a smaller spool segment.
    pub fn set_bg_runner(&self, exe: PathBuf, segment: u64) {
        *self.bg_runner.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((crate::self_command::SelfCommand::new(exe, Vec::new()), segment));
    }

    /// `_acpmux/bg/start`: runs `command` in `cwd` (the chat's folder by default), in the
    /// environment the chat's agent runs with ([`Hub::bg_env`]). With `notify`, the chat gets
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
        tool_call_id: Option<String>,
        class: crate::session_budget::TaskClass,
    ) -> Result<Value, RpcError> {
        let spawn = BgSpawn { fixed_id: None, subagent, tool_call_id, class };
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
        let spawn = BgSpawn { fixed_id, subagent, tool_call_id: None, class: Default::default() };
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
        let BgSpawn { fixed_id, subagent, tool_call_id, class } = spawn;
        if command.trim().is_empty() {
            return Err(RpcError::invalid_params("command is empty"));
        }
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
        let mut env = self.bg_env(session, &meta).await?;
        let word = |key: &str| subagent.as_ref()?.get(key)?.as_str();
        if let (Some(kind), Some(sub)) = (word("type"), word("id")) {
            env.insert(crate::cli::sender::SUBAGENT_ENV.to_owned(), format!("{kind}:{sub}"));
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
            generation,
            gate: false,
            description: description.map(|d| d.trim().to_owned()).filter(|d| !d.is_empty()),
            notify,
            result_line,
            subagent,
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
        Ok(bg_view(&dir, &record, LIST_TAIL))
    }

    /// [`Self::bg_prune_ended`] over every chat's folder, once at the daemon's start: a chat that
    /// never starts a task again (an old coordinator's, 8,594 tasks) is still listed by every
    /// look over the chats.
    pub(super) fn bg_prune_every_folder(&self) -> usize {
        let Ok(folders) = std::fs::read_dir(crate::config::home().join("bg")) else { return 0 };
        let now = unix_ms_now();
        folders
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .map(|e| self.bg_prune_ended(&e.path(), now))
            .sum()
    }

    /// Removes the files of a folder's oldest ended tasks past [`BG_KEEP_ENDED`]: a task whose
    /// runner is gone, whose end was told (its `.notified` mark, or it asked for no message), that
    /// ended more than [`BG_PRUNE_AFTER_MS`] ago, and that is no workflow's (a `.claim`: its id is
    /// its identity). Runs only once the folder holds [`BG_PRUNE_SLACK`] more ended tasks than it
    /// keeps, so a start pays a scan once per that many starts, not each time.
    ///
    /// Why: one coordinator chat on Leo's Mac had run 8,594 tasks (34,339 files in one folder);
    /// every list, look and relist after a start walked them all, and nothing ever removed one.
    pub(super) fn bg_prune_ended(&self, dir: &std::path::Path, now_ms: u64) -> usize {
        let retention = BgRetention::read(&crate::config::home());
        self.bg_prune_ended_with(dir, now_ms, retention)
    }

    /// [`Self::bg_prune_ended`] with the folder's [`BgRetention`]: past its count, and, when it
    /// sets one, past its age.
    pub(super) fn bg_prune_ended_with(
        &self,
        dir: &std::path::Path,
        now_ms: u64,
        retention: BgRetention,
    ) -> usize {
        let folder = self.bg_records(dir);
        let mut ended: Vec<_> =
            folder.tasks.iter().filter(|t| t.record.ended_at.is_some()).collect();
        let aged = |t: &&Arc<super::bg_folder::BgTask>| retention.aged(t.record.ended_at, now_ms);
        if ended.len() <= retention.keep + BG_PRUNE_SLACK && !ended.iter().any(aged) {
            return 0;
        }
        // Newest last: by end, then start.
        ended.sort_by_key(|t| (t.record.ended_at, t.record.started_at));
        let past = ended.len().saturating_sub(retention.keep);
        let mut removed = 0;
        for (n, task) in ended.iter().enumerate() {
            if n >= past && !aged(task) {
                continue;
            }
            let id = &task.record.id;
            let told = !task.record.notify || bg_run::notified_path(dir, id).exists();
            let old =
                task.record.ended_at.is_some_and(|e| now_ms.saturating_sub(e) >= BG_PRUNE_AFTER_MS);
            if !told || !old || dir.join(format!("{id}.claim")).exists() || !task.gone(dir) {
                continue;
            }
            bg_remove_task_files(dir, id, folder.segments(id).unwrap_or_default());
            removed += 1;
        }
        if removed > 0 {
            tracing::info!(dir = %dir.display(), removed, "pruned ended background tasks past the kept bound");
        }
        removed
    }

    /// The environment the chat's agent runs with, so a task sees what the agent's own shell
    /// sees whatever its harness passes an MCP server (Codex passes only a few names): built by
    /// the launch's own builder (`agent::harness_command`) from the profile as a spawn builds it
    /// now (`Hub::spawn_profile_for`: defaults, preset, chat store, session env, expansions).
    /// That is the env the agent wakes with, since a hibernated agent starts again from it.
    pub(super) async fn bg_env(
        &self,
        session: &Session,
        meta: &SessionMeta,
    ) -> Result<BTreeMap<String, String>, RpcError> {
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
        let mut env = crate::agent::command_env(&cmd).into_iter().collect();
        // Its Go and cargo values sized to the tasks slice it runs in, not the harness's tool
        // cgroup (`heavy_tool_env.rs`).
        crate::heavy_tool_env::retarget_for_tasks(&mut env);
        Ok(env)
    }

    /// The folder's tasks, oldest first: only records of its own generation, so a runner that
    /// outlived a purge of an earlier folder of this name never shows here. Read once per change
    /// of the folder (`bg_folder.rs`).
    pub(super) fn bg_records(&self, dir: &std::path::Path) -> Arc<super::bg_folder::BgFolder> {
        self.bg_folders.look(dir)
    }

    /// How many of the folder's tasks `want` picks run: records not ended whose runner still
    /// holds its lock.
    pub(super) fn bg_running_in(
        &self,
        dir: &std::path::Path,
        want: impl Fn(&Record) -> bool,
    ) -> usize {
        self.bg_records(dir)
            .tasks
            .iter()
            .filter(|t| t.record.ended_at.is_none() && want(&t.record) && !t.gone(dir))
            .count()
    }

    /// The running tasks of the chat, as `(id, cwd)`.
    pub(super) fn bg_running_tasks(&self, session: &Session) -> Vec<(String, String)> {
        let dir = self.bg_dir(session);
        self.bg_records(&dir)
            .tasks
            .iter()
            .filter(|t| t.record.ended_at.is_none() && !t.gone(&dir))
            .map(|t| (t.record.id.clone(), t.record.cwd.clone()))
            .collect()
    }

    /// The chat's running tasks' records, for what a move would interrupt (`move_interrupts.rs`).
    pub(super) fn bg_running_records(&self, session: &Session) -> Vec<Record> {
        let dir = self.bg_dir(session);
        self.bg_records(&dir)
            .tasks
            .iter()
            .filter(|t| t.record.ended_at.is_none() && !t.gone(&dir))
            .map(|t| t.record.clone())
            .collect()
    }

    /// The chat's running tasks that are re-armable waits (`rearm.rs`), as `bgWaits` rows:
    /// `{id, kind, form, repo, number, sha, until, deadlineMs, description, notify, resultLine}`.
    /// A session move starts each again at the destination (`server/bg_rearm.rs`).
    pub(crate) fn bg_waits(&self, session: &Session) -> Vec<Value> {
        let dir = self.bg_dir(session);
        self.bg_records(&dir)
            .tasks
            .iter()
            .filter(|t| t.record.ended_at.is_none() && !t.gone(&dir))
            .filter_map(|t| {
                let r = &t.record;
                let mut row = crate::rearm::parse(&r.command, r.started_at)?.to_json();
                row.set("id", json!(r.id));
                row.set("description", json!(r.description));
                row.set("notify", json!(r.notify));
                row.set("resultLine", json!(r.result_line));
                // Its call, so its registry row names it again at the destination (`bg_rearm.rs`).
                row.set("toolCallId", json!(r.tool_call_id));
                Some(row)
            })
            .collect()
    }

    /// The running task `id` of the chat, when it is a re-armable wait.
    pub(crate) fn bg_wait(&self, session: &Session, id: &str) -> Option<crate::rearm::Wait> {
        let dir = self.bg_dir(session);
        let folder = self.bg_records(&dir);
        let t = folder.tasks.iter().find(|t| t.record.id == id)?;
        if t.record.ended_at.is_some() || t.gone(&dir) {
            return None;
        }
        crate::rearm::parse(&t.record.command, t.record.started_at)
    }

    /// One task's list view, when the chat's folder holds it.
    pub(crate) fn bg_task_view(&self, session: &Session, id: &str) -> Option<Value> {
        let dir = self.bg_dir(session);
        let folder = self.bg_records(&dir);
        let task = folder.tasks.iter().find(|t| t.record.id == id)?;
        Some(folder.view(&dir, task, LIST_TAIL))
    }

    /// Whether a task of the chat runs (`Hub::in_use`).
    pub(super) fn bg_running(&self, session: &Session) -> bool {
        self.bg_running_count(session) > 0
    }

    /// How many of the chat's tasks run.
    pub(super) fn bg_running_count(&self, session: &Session) -> usize {
        self.bg_running_in(&self.bg_dir(session), |_| true)
    }

    /// The pids of the chat's running tasks: roots of its process trees (`session_usage.rs`).
    pub(super) fn bg_running_pids(&self, session: &Session) -> Vec<u32> {
        let dir = self.bg_dir(session);
        self.bg_records(&dir)
            .tasks
            .iter()
            .filter(|t| t.record.ended_at.is_none() && t.record.pid > 0 && !t.gone(&dir))
            .map(|t| t.record.pid)
            .collect()
    }

    /// How many of the chat's tasks run that bring their end to the chat (`notify`,
    /// `bg_notify.rs`): each is sure to give the chat another turn.
    pub(super) fn bg_notifying_count(&self, session: &Session) -> usize {
        self.bg_running_in(&self.bg_dir(session), |r| r.notify)
    }

    /// Tests: a task of the chat that runs (its record, and its lock held while the returned
    /// file lives), with no runner behind it.
    #[cfg(all(test, unix))]
    pub(super) fn bg_fake_running(
        &self,
        session: &Session,
        notify: bool,
    ) -> std::io::Result<std::fs::File> {
        use std::os::fd::AsRawFd;
        let dir = self.bg_dir(session);
        std::fs::create_dir_all(&dir)?;
        let generation = bg_generation(&dir, true)?;
        let id = format!("t{}", uuid::Uuid::new_v4().simple());
        let record = Record {
            id: id.clone(),
            session_id: session.id.clone(),
            generation,
            notify,
            ..Record::default()
        };
        bg_run::write_record(&dir, &record)?;
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(bg_run::lock_path(&dir, &id))?;
        // SAFETY: flock on a descriptor this function owns.
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(lock)
    }

    /// `_acpmux/bg/list`: the chat's tasks, oldest first, each with the tail of its output.
    pub fn bg_list(&self, session: &Session) -> Value {
        self.bg_list_as(session, &BgScope::Every)
    }

    /// `_acpmux/bg/list` for `scope`: its tasks, and `otherOwners`, how many it leaves out.
    pub fn bg_list_as(&self, session: &Session, scope: &BgScope) -> Value {
        self.bg_list_where(session, scope, &BgListFilter::default())
    }

    /// `_acpmux/bg/list` for `scope` narrowed by `filter`: only the tasks it keeps get a view.
    /// `otherOwners` still counts the other callers' tasks the scope leaves out, and
    /// `filteredOut` how many of the scope's own the filter left out.
    ///
    /// Why: one coordinator chat on Leo's Mac had run 8,594 tasks, so every list answered about
    /// 10 MB (a 1 KB tail each), and hooks that only ask "does anything still run" or "how is
    /// task X" asked it 55 times a minute: 270 MB a minute of views, JSON and socket writes, the
    /// daemon at 150-190% of a core (Leo: "you guys are using 100% cpu").
    pub fn bg_list_where(
        &self,
        session: &Session,
        scope: &BgScope,
        filter: &BgListFilter,
    ) -> Value {
        let dir = self.bg_dir(session);
        let folder = self.bg_records(&dir);
        let (mine, others): (Vec<_>, Vec<_>) =
            folder.tasks.iter().partition(|t| scope.covers(&t.record));
        let kept: Vec<_> = mine.iter().filter(|t| filter.keeps(&dir, t)).collect();
        let filtered_out = mine.len() - kept.len();
        let tasks: Vec<Value> = kept.iter().map(|t| folder.view(&dir, t, LIST_TAIL)).collect();
        let mut out = json!({"tasks": tasks, "otherOwners": others.len()});
        if filter.narrows() {
            out.set("filteredOut", json!(filtered_out));
        }
        out
    }

    pub(crate) fn workflow_bg_uncertain(&self, session: &Session, id: &str) -> bool {
        let dir = self.bg_dir(session);
        dir.join(format!("{id}.claim")).exists() && bg_run::read_record(&dir, id).is_none()
    }

    /// Wait on the runner's liveness lock, including a runner adopted after daemon restart.
    /// No sampling timer; dropping the workflow's agent does not terminate this owned task.
    pub(crate) async fn workflow_bg_wait(
        &self,
        session: &Session,
        id: &str,
    ) -> Result<Value, RpcError> {
        let (dir, _) = self.bg_record(session, id)?;
        let path = bg_run::lock_path(&dir, id);
        workflow_bg_wait_lock(path).await?;
        let (dir, record) = self.bg_record(session, id)?;
        let view = tokio::task::spawn_blocking(move || workflow_bg_output(&dir, &record))
            .await
            .map_err(internal)??;
        if view.get("state").and_then(Value::as_str) != Some("exited")
            || view.get("exitCode").and_then(Value::as_i64) != Some(0)
        {
            return Err(
                RpcError::internal("workflow machine command did not succeed").with_data(view)
            );
        }
        Ok(view)
    }

    pub(super) fn bg_record(
        &self,
        session: &Session,
        id: &str,
    ) -> Result<(PathBuf, Record), RpcError> {
        let dir = self.bg_dir(session);
        let known = !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
        let generation = bg_generation(&dir, false).ok();
        let record = known.then(|| bg_run::read_record(&dir, id)).flatten();
        match record.filter(|r| Some(&r.generation) == generation.as_ref()) {
            Some(r) => Ok((dir, r)),
            None => Err(RpcError::not_found(format!("background task {id}"))),
        }
    }

    /// `_acpmux/bg/output`: up to `max` bytes from `from` (`None`: the last `max`).
    pub fn bg_output(
        &self,
        session: &Arc<Session>,
        id: &str,
        from: Option<u64>,
        max: Option<u64>,
    ) -> Result<Value, RpcError> {
        self.bg_output_as(session, id, from, max, &BgScope::Every)
    }

    /// `_acpmux/bg/output` for `scope`. A read by the chat's own agent of a task its caller
    /// started, once the task ended, through to its last byte, tells that agent its end: the
    /// end's notice counts as sent, and one already waiting behind the agent's turn leaves the
    /// queue. Such a notice only woke the chat to say again what the read showed (hq#15820:
    /// "Those notices are things I'd already acted on"). A read by the person, a workflow or
    /// another caller, or of part of the output, still leaves the end to come.
    pub fn bg_output_as(
        &self,
        session: &Arc<Session>,
        id: &str,
        from: Option<u64>,
        max: Option<u64>,
        scope: &BgScope,
    ) -> Result<Value, RpcError> {
        use base64::Engine;
        let (dir, record) = self.bg_record(session, id)?;
        let max = max.unwrap_or(OUTPUT_DEFAULT).min(OUTPUT_MAX);
        let read = bg_run::read_output(&dir, id, from, max).map_err(internal)?;
        let mut view = bg_view(&dir, &record, 0);
        let to_the_end = read.start + read.data.len() as u64 >= read.total;
        if scope.told_by_its_answer()
            && scope.covers(&record)
            && record.notify
            && to_the_end
            && view.get("state").and_then(Value::as_str) != Some("running")
        {
            self.bg_end_told(session, &dir, id);
        }
        // The bytes exactly (`data`), and as text for an agent to read (`text`).
        view.set("data", json!(base64::engine::general_purpose::STANDARD.encode(&read.data)));
        view.set("text", json!(String::from_utf8_lossy(&read.data)));
        view.set("fromByte", json!(read.start));
        view.set("nextByte", json!(read.start + read.data.len() as u64));
        view.set("skippedBytes", json!(from.map_or(0, |f| read.start.saturating_sub(f))));
        Ok(view)
    }

    /// `_acpmux/bg/stop`: asks the task's runner to stop it (SIGTERM to the task's group, SIGKILL
    /// to the group after the grace) and waits until the runner is gone, at most [`STOP_WAIT`].
    pub async fn bg_stop(&self, session: &Session, id: &str) -> Result<Value, RpcError> {
        self.bg_stop_as(session, id, &BgScope::Every).await
    }

    /// `_acpmux/bg/stop` for `scope`: a task outside it is refused, naming who started it and
    /// what to do instead, and nothing is signalled.
    pub async fn bg_stop_as(
        &self,
        session: &Session,
        id: &str,
        scope: &BgScope,
    ) -> Result<Value, RpcError> {
        let (dir, record) = self.bg_record(session, id)?;
        if !scope.covers(&record) {
            let owner = bg_owner_words(record.subagent.as_ref());
            let what = record.description.as_deref().unwrap_or(&record.command);
            return Err(RpcError::invalid_params(format!(
                "bg_stop refused: background task {id} ({what}) was started by {owner}, not by you, so it was left running. Stop only tasks you started (bg_list lists them); ask its owner or your lead to stop it, or, if it truly must stop now, call bg_stop again with force_other_owner: true"
            ))
            .with_data(json!({"id": id, "startedBy": record.subagent, "owner": owner})));
        }
        // A stop the chat's own agent asked for answers that agent with the task's end, so the
        // end's notice would only wake the chat to say it again: it counts as sent before the
        // stop, so the watch that sees the runner go finds it marked (`bg_notify.rs`). 45 of 115
        // such notices in 48 h woke a chat to a turn with no tool call (hq#15820).
        let mark = bg_run::notified_path(&dir, id);
        let quiet = scope.told_by_its_answer() && record.notify && !mark.exists();
        if quiet && let Err(e) = crate::home_fs::write(&mark, b"") {
            tracing::warn!(task = %id, "a stopped task's end was not marked told: {e}");
        }
        if bg_run::request_stop(&dir, id, &record.generation) {
            bg_wait_gone(&dir, id).await;
        }
        let record = bg_run::read_record(&dir, id).unwrap_or(record);
        // A runner that outlived the wait: its end is still news, so its notice is owed again.
        if quiet && record.ended_at.is_none() {
            let _ = crate::home_fs::remove_file(&mark);
        }
        Ok(bg_view(&dir, &record, LIST_TAIL))
    }

    /// Task `id`'s end reached the chat's own agent in an answer ([`Self::bg_output_as`]): its
    /// notice counts as sent (`bg_notify.rs` finds the mark and sends none), and one already
    /// queued behind the agent's turn, alone or to join a digest, is taken out.
    fn bg_end_told(&self, session: &Arc<Session>, dir: &std::path::Path, id: &str) {
        let mark = bg_run::notified_path(dir, id);
        if !mark.exists()
            && let Err(e) = crate::home_fs::write(&mark, b"")
        {
            tracing::warn!(task = %id, "a task end its agent read was not marked told: {e}");
        }
        let prompt_id = format!("{}{id}", super::bg_notify::PROMPT_PREFIX);
        self.remove_queued_because(session, &prompt_id, Some("its agent read the task's end"));
    }

    /// A purged chat's tasks are stopped at once and its folder goes at once, moved to
    /// `bg/.purged/<chat>-<uuid>` where no chat looks, so a purge never waits with the chat still
    /// open (a prompt meanwhile could reopen it) and a chat that later takes its id (an import)
    /// finds none. The runners exit on their own; a background wait ([`STOP_WAIT`]) then removes
    /// the moved folder, and each purge also clears earlier moved folders whose runners are all
    /// gone. A runner that writes later under the old path finds no folder, or a new one whose
    /// generation is not its own (its records never show there). A folder that neither moves nor
    /// goes fails the purge, so the chat stays (stopped) rather than leave its tasks to a later
    /// chat of this id. It holds the start lock, so a start in flight is either seen here or sees
    /// the chat closing.
    pub(super) async fn bg_purge(&self, session: &Session) -> Result<(), RpcError> {
        let _one = self.bg_starts.lock().await;
        let dir = self.bg_dir(session);
        let aside = crate::config::home().join("bg").join(".purged");
        bg_sweep(&aside);
        // Every task the folder holds, from its files, not its records: a record that cannot be
        // read still has a runner to stop. A folder that cannot be listed fails the purge.
        let ids = bg_task_ids(&dir).map_err(internal)?;
        if ids.is_empty() {
            let _ = crate::home_fs::remove_dir_all(&dir);
            return bg_cleared(&dir);
        }
        // The stops carry the folder's generation, so only its own runners act on them: a runner
        // of an earlier folder of this id whose FIFO landed here ignores them. A folder with no
        // generation started no task of its own (a start makes it first). One that cannot be
        // read fails the purge.
        let generation = match bg_generation(&dir, false) {
            Ok(g) => Some(g),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => return Err(internal(e)),
        };
        if let Some(generation) = &generation {
            for id in &ids {
                bg_run::request_stop(&dir, id, generation);
            }
        }
        let to = aside.join(format!("{}-{}", session.id, uuid::Uuid::now_v7().simple()));
        match crate::home_fs::create_dirs(&aside).and_then(|()| crate::home_fs::rename(&dir, &to)) {
            // The runners' locks moved with the folder (same files), so the wait reads them there.
            Ok(()) => {
                tokio::spawn(async move {
                    let waits = ids.iter().map(|id| bg_wait_gone(&to, id));
                    futures::future::join_all(waits).await;
                    bg_sweep_one(&to);
                });
            }
            // Where no move works, the folder goes; a runner keeps its open files.
            Err(e) => {
                tracing::warn!(dir = %dir.display(), "a purged chat's tasks could not be moved aside: {e}");
                let _ = crate::home_fs::remove_dir_all(&dir);
            }
        }
        bg_cleared(&dir)
    }
}

/// The runner can outlive this daemon, so its potentially unbounded lock wait must not use
/// Tokio's blocking pool: runtime shutdown waits for that pool even after the future is gone.
/// This detached thread owns only its descriptor and sender, and closes both when the runner
/// exits. Dropping the receiver neither stops the runner nor delays daemon shutdown.
async fn workflow_bg_wait_lock(path: PathBuf) -> Result<(), RpcError> {
    #[cfg(unix)]
    {
        let (finished, result) = tokio::sync::oneshot::channel();
        std::thread::Builder::new()
            .name("workflow-bg-wait".into())
            .spawn(move || {
                let wait = || -> Result<(), RpcError> {
                    let file = std::fs::File::open(path).map_err(internal)?;
                    wait_released(file).map_err(internal)
                };
                let _ = finished.send(wait());
            })
            .map_err(internal)?;
        result.await.map_err(internal)?
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        Err(RpcError::internal("workflow machine tasks require Unix"))
    }
}

/// Blocks until the runner that holds `file`'s lock lets go (a shared flock taken, as the
/// runner's exclusive one excludes it). The shared lock is unlocked before the file closes:
/// a child another daemon thread forked meanwhile keeps no lock, so the task's liveness probe
/// reads the ended runner as gone.
#[cfg(unix)]
fn wait_released(file: std::fs::File) -> std::io::Result<()> {
    cmux_file_lock::FileLock::take(file, cmux_file_lock::Kind::Shared).map(drop)
}

/// Clears the moved folders of earlier purges whose runners are all gone.
fn bg_sweep(aside: &std::path::Path) {
    for entry in std::fs::read_dir(aside).into_iter().flatten().flatten() {
        bg_sweep_one(&entry.path());
    }
}

/// Removes a purged chat's moved folder once nothing holds any of its locks. A folder that
/// cannot be listed stays.
fn bg_sweep_one(dir: &std::path::Path) {
    if bg_task_ids(dir).is_ok_and(|ids| ids.iter().all(|id| bg_gone(dir, id))) {
        let _ = crate::home_fs::remove_dir_all(dir);
    }
}

/// The ids of every task a folder holds files of (its lock or stop FIFO); none when the folder
/// is gone, an error when it cannot be listed.
fn bg_task_ids(dir: &std::path::Path) -> std::io::Result<Vec<String>> {
    let entries = match std::fs::read_dir(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        r => r?,
    };
    let mut ids = std::collections::BTreeSet::new();
    for entry in entries {
        let name = entry?.file_name();
        let name = name.to_string_lossy();
        if let Some(id) = name.strip_suffix(".lock").or_else(|| name.strip_suffix(".ctl")) {
            ids.insert(id.to_owned());
        }
    }
    Ok(ids.into_iter().collect())
}

/// How many ended tasks a chat's folder keeps (`Hub::bg_prune_ended`): a list and a look read
/// at most about this many, whatever the chat ran.
pub(super) const BG_KEEP_ENDED: usize = 500;
/// How far past [`BG_KEEP_ENDED`] a folder grows before a start prunes it back.
pub(super) const BG_PRUNE_SLACK: usize = 100;
/// An ended task stays at least this long (an hour) after its end, whatever the count.
pub(super) const BG_PRUNE_AFTER_MS: u64 = 60 * 60 * 1000;

/// What a chat's folder keeps of its ended tasks (`Hub::bg_prune_ended`): the newest `keep`,
/// and, when `max_age_ms` is set, none that ended longer ago than that (never under
/// [`BG_PRUNE_AFTER_MS`]). The default is the shipped bound: [`BG_KEEP_ENDED`], no age.
///
/// Why: on Leo's Mac 151,235 files in 197 chat folders (the largest 40,491) kept the daemon's
/// folder looks busy, and a chat that ran a few hundred tasks a day kept every day of them.
/// Leo, 2026-12-07: "we can trial it without changing what gets shipped out to users". So a
/// tighter bound is read from `<ACPMUX_HOME>/bg-retention.json` (`{"keepEnded": N,
/// "maxAgeHours": H}`, either optional) on our machines first; without that file nothing
/// changes. It is read at each prune, so a trial needs no restart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct BgRetention {
    pub(super) keep: usize,
    pub(super) max_age_ms: Option<u64>,
}

impl Default for BgRetention {
    fn default() -> Self {
        Self { keep: BG_KEEP_ENDED, max_age_ms: None }
    }
}

impl BgRetention {
    pub(super) const FILE: &'static str = "bg-retention.json";

    /// The home's retention file, or the default when it is missing or unreadable (a bad file
    /// never prunes more than the shipped bound would).
    pub(super) fn read(home: &std::path::Path) -> Self {
        std::fs::read(home.join(Self::FILE))
            .ok()
            .and_then(|bytes| Self::parse(&bytes))
            .unwrap_or_default()
    }

    pub(super) fn parse(bytes: &[u8]) -> Option<Self> {
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct File {
            keep_ended: Option<usize>,
            max_age_hours: Option<f64>,
        }
        let file: File = serde_json::from_slice(bytes).ok()?;
        let max_age_ms = match file.max_age_hours {
            Some(h) if h.is_finite() && h > 0.0 => {
                Some(((h * 3_600_000.0) as u64).max(BG_PRUNE_AFTER_MS))
            }
            Some(_) => return None,
            None => None,
        };
        Some(Self { keep: file.keep_ended.unwrap_or(BG_KEEP_ENDED), max_age_ms })
    }

    /// Whether a task that ended at `ended_at` is past the age this keeps.
    fn aged(&self, ended_at: Option<u64>, now_ms: u64) -> bool {
        match (self.max_age_ms, ended_at) {
            (Some(age), Some(end)) => now_ms.saturating_sub(end) >= age,
            _ => false,
        }
    }
}

fn unix_ms_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

/// An ended task's files: its record, output segments, end mark, stop FIFO and lock. The record
/// goes first, so a look between lists no task whose output is gone.
fn bg_remove_task_files(dir: &std::path::Path, id: &str, segments: &[u64]) {
    let _ = crate::home_fs::remove_file(dir.join(format!("{id}.json")));
    for start in segments {
        let _ = crate::home_fs::remove_file(bg_run::segment_path(dir, id, *start));
    }
    let _ = crate::home_fs::remove_file(bg_run::notified_path(dir, id));
    let _ = crate::home_fs::remove_file(bg_run::ctl_path(dir, id));
    let _ = crate::home_fs::remove_file(bg_run::lock_path(dir, id));
}

/// The folder's generation (`.generation`, made with the folder's first task when `make`). An
/// empty file (a write a crash or a full disk cut short) is no generation: no task ever started
/// with one, and `make` replaces it. A new one appears whole (written aside, then renamed), so a
/// runner's stops always match the generation its folder holds.
pub(super) fn bg_generation(dir: &std::path::Path, make: bool) -> std::io::Result<String> {
    let path = dir.join(".generation");
    let read = std::fs::read_to_string(&path).and_then(|g| match g.trim() {
        "" => Err(std::io::Error::new(std::io::ErrorKind::NotFound, "an empty generation")),
        g => Ok(g.to_owned()),
    });
    match read {
        Err(e) if make && e.kind() == std::io::ErrorKind::NotFound => {
            let generation = uuid::Uuid::now_v7().simple().to_string();
            let aside = dir.join(format!(".generation.{generation}"));
            crate::home_fs::write(&aside, &generation)
                .and_then(|()| crate::home_fs::rename(&aside, &path))
                .inspect_err(|_| {
                    let _ = crate::home_fs::remove_file(&aside);
                })?;
            Ok(generation)
        }
        r => r,
    }
}

/// A purge's end: the chat's folder is gone, or the purge fails.
fn bg_cleared(dir: &std::path::Path) -> Result<(), RpcError> {
    match std::fs::symlink_metadata(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        _ => Err(RpcError::internal(format!(
            "the chat's background tasks in {} could not be removed",
            dir.display()
        ))),
    }
}

/// How long a stop waits for the task's runner to exit: its two graces and 10 s.
const STOP_WAIT: std::time::Duration =
    std::time::Duration::from_secs(bg_run::GRACE.as_secs() * 2 + START_WAIT.as_secs());
/// How often that wait looks at the lock.
const STOP_LOOK: std::time::Duration = std::time::Duration::from_millis(50);

/// Whether the task's runner is surely gone: its lock is free or missing. A lock that cannot be
/// probed proves nothing, so it never counts. Counts and lists ask the folder's look instead
/// (`BgTask::gone`, `bg_folder.rs`), which keeps the answer; a stop's wait and a sweep ask here.
pub(super) fn bg_gone(dir: &std::path::Path, id: &str) -> bool {
    #[cfg(unix)]
    {
        matches!(
            crate::agent_host::liveness_of(&bg_run::lock_path(dir, id)),
            crate::agent_host::Liveness::Dead
        )
    }
    #[cfg(not(unix))]
    {
        let _ = (dir, id);
        true
    }
}

/// Waits until the task's runner exited (nothing holds its lock), at most [`STOP_WAIT`]: a
/// non-blocking look every [`STOP_LOOK`], so no thread or descriptor outlives the wait.
pub(super) async fn bg_wait_gone(dir: &std::path::Path, id: &str) -> bool {
    let deadline = tokio::time::Instant::now() + STOP_WAIT;
    while !bg_gone(dir, id) {
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(STOP_LOOK).await;
    }
    true
}

/// Workflow results are collected after the runner releases its liveness lock. Decode once:
/// a UTF-8 character can cross a read boundary, and binary output must round-trip exactly.
fn workflow_bg_output(dir: &std::path::Path, record: &Record) -> Result<Value, RpcError> {
    use base64::Engine;
    let mut output = Vec::new();
    let mut cursor = 0;
    loop {
        let read =
            bg_run::read_output(dir, &record.id, Some(cursor), OUTPUT_DEFAULT).map_err(internal)?;
        if read.start != cursor {
            return Err(RpcError::internal("workflow machine output was lost from its spool"));
        }
        let next = read.start + read.data.len() as u64;
        output.extend_from_slice(&read.data);
        if next >= read.total {
            break;
        }
        if next <= cursor {
            return Err(RpcError::internal("workflow machine output spool ended unexpectedly"));
        }
        cursor = next;
    }
    if record.output_error.is_some() {
        return Err(RpcError::internal("workflow machine output spool failed"));
    }
    let mut view = bg_view(dir, record, 0);
    view.set("data", json!(base64::engine::general_purpose::STANDARD.encode(&output)));
    view.set("text", json!(String::from_utf8_lossy(&output)));
    view.set("fromByte", json!(0));
    view.set("nextByte", json!(output.len()));
    view.set("skippedBytes", json!(0));
    Ok(view)
}

/// A task as the wire carries it: `state` is `running`, `exited`, `stopped`, `killed` (a signal
/// nobody here sent) or `lost` (its runner died without a word), with its last `tail` bytes.
pub(super) fn bg_view(dir: &std::path::Path, r: &Record, tail: u64) -> Value {
    bg_view_at(dir, r, tail, None)
}

/// [`bg_view`], given the task's segment starts a listing of the folder found (`bg_folder.rs`),
/// so the view lists the folder no more.
pub(super) fn bg_view_at(
    dir: &std::path::Path,
    r: &Record,
    tail: u64,
    segments: Option<&[u64]>,
) -> Value {
    bg_view_with(dir, r, tail, segments, || bg_gone(dir, &r.id))
}

/// [`bg_view_at`], with `gone` saying whether the task's runner is surely gone.
pub(super) fn bg_view_with(
    dir: &std::path::Path,
    r: &Record,
    tail: u64,
    segments: Option<&[u64]>,
    gone: impl FnOnce() -> bool,
) -> Value {
    // An exit the runner wrote is final; without one, only a free lock says the runner is gone.
    let running = r.ended_at.is_none() && !gone();
    let state = match (running, r.ended_at, r.stopped, r.signal) {
        (true, ..) => "running",
        (_, None, ..) => "lost",
        (_, _, true, _) => "stopped",
        (_, _, _, Some(_)) => "killed",
        _ => "exited",
    };
    let read = bg_run::read_output_at(dir, &r.id, None, tail, segments).unwrap_or_default();
    let mut view = json!({
        "id": r.id, "sessionId": r.session_id, "command": r.command, "cwd": r.cwd,
        "description": r.description, "notify": r.notify, "resultLine": r.result_line,
        "state": state, "pid": r.pid, "startedAt": r.started_at, "endedAt": r.ended_at,
        "exitCode": r.exit_code, "signal": r.signal, "totalBytes": read.total,
        "keptFromByte": read.kept_from, "tail": String::from_utf8_lossy(&read.data),
        // Set when the spool failed (a full disk): output after it is gone, so it is incomplete.
        "outputError": r.output_error,
        // The Claude Code subagent that started it (`{id, type}`); null: the lead agent.
        "startedBy": r.subagent,
        // The harness tool call that started it (the Bash call acpmux's hook rewrote); null: none.
        "toolCallId": r.tool_call_id,
    });
    if r.result_line {
        let end = bg_run::read_output_at(dir, &r.id, None, LIST_TAIL, segments).unwrap_or_default();
        let text = String::from_utf8_lossy(&end.data);
        let last = text.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or_default();
        view.set("lastLine", json!(last));
    }
    if let Some(why) = bg_run::exit_warning(&view) {
        view.set("exitWarning", json!(why));
    }
    let (summary, status) = bg_run::outcome(&view);
    view.set("summary", json!(summary));
    view.set("status", json!(status));
    view
}

/// Starts the runner in a session of its own and waits for its one-line answer: the task runs.
async fn bg_spawn(
    runner: &crate::self_command::SelfCommand,
    spec: &bg_run::Spec,
    class: crate::session_budget::TaskClass,
) -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    // This build's one supervisor runs every task (`bg_supervisor.rs`); a start that reaches
    // none runs under a runner of its own, as before.
    #[cfg(unix)]
    match crate::bg_supervisor::start_on_supervisor(runner, spec, class, START_WAIT).await {
        Ok(()) => return Ok(()),
        Err(Err(e)) => return Err(e),
        Err(Ok(crate::bg_supervisor::Unreached(e))) => {
            tracing::debug!("bg task {}: no supervisor, its own runner: {e:#}", spec.id);
        }
    }
    let mut cmd = tokio::process::Command::from(runner.command(&[bg_run::RUN_ARG]));
    cmd.stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(false);
    // SAFETY: setsid is async-signal-safe. The runner leads its own session, so it outlives the
    // daemon and is in no harness's group.
    #[cfg(unix)]
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = cmd
        .spawn()
        .with_context(|| format!("start the task's runner ({})", runner.program().display()))?;
    if let Some(pid) = child.id() {
        // The task's scope joins its session's slice, which holds the session's total
        // (`session_total.rs`); the hosts slice when that is off or not made.
        let slice = if crate::agent_host::scope::moves() {
            crate::session_total::ensure(&spec.session_id, std::time::Duration::from_secs(2)).await
        } else {
            None
        };
        crate::agent_host::scope::place_in(pid, slice, class).await;
    }
    let mut stdin = child.stdin.take().context("runner stdin")?;
    let stdout = child.stdout.take().context("runner stdout")?;
    let answer = tokio::time::timeout(START_WAIT, async {
        stdin.write_all(format!("{}\n", serde_json::to_string(spec)?).as_bytes()).await?;
        drop(stdin);
        let mut line = String::new();
        tokio::io::BufReader::new(stdout).read_line(&mut line).await?;
        anyhow::Ok(line)
    })
    .await;
    if !matches!(answer, Ok(Ok(_)))
        && let Some(pid) = child.id()
    {
        // SAFETY: still this process's unreaped child; its SIGTERM stops a task it started.
        #[cfg(unix)]
        unsafe {
            libc::kill(pid as i32, libc::SIGTERM);
        }
    }
    // Not this process's child for long: reaped in the background, never a zombie.
    tokio::spawn(async move {
        let _ = child.wait().await;
    });
    match answer {
        Ok(Ok(line)) if line.contains("\"pid\"") => Ok(()),
        Ok(Ok(_)) => Err(anyhow!("the task did not start")),
        Ok(Err(e)) => Err(e),
        Err(_) => Err(anyhow!("the task's runner did not answer in time")),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod workflow_output_tests {
    use super::*;
    use base64::Engine;

    #[cfg(unix)]
    #[test]
    fn workflow_lock_wait_does_not_delay_runtime_shutdown() {
        use std::future::Future as _;
        use std::os::fd::AsRawFd;

        let dir = cmux_unix_socket::short_test_dir("workflow-bg-shutdown");
        let path = dir.path().join("task.lock");
        let runner = std::fs::File::create(&path).unwrap();
        // SAFETY: the test owns this descriptor and holds it until after the shutdown check.
        assert_eq!(unsafe { libc::flock(runner.as_raw_fd(), libc::LOCK_EX) }, 0);
        let (shutdown, stopped) = std::sync::mpsc::channel();
        let daemon = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
            runtime.block_on(async {
                let mut wait = std::pin::pin!(workflow_bg_wait_lock(path));
                // Start the actual lock wait before dropping its future and the runtime.
                std::future::poll_fn(|cx| {
                    assert!(wait.as_mut().poll(cx).is_pending());
                    std::task::Poll::Ready(())
                })
                .await;
            });
            drop(runtime);
            let _ = shutdown.send(());
        });
        let shutdown_before_exit = stopped.recv_timeout(std::time::Duration::from_secs(5));
        // Release before joining or asserting: the old blocking-pool implementation must also
        // be able to clean up after its bounded failure, rather than hanging the test process.
        drop(runner);
        daemon.join().unwrap();
        assert!(shutdown_before_exit.is_ok(), "daemon shutdown waited for the machine task");
    }

    fn result(data: &[u8]) -> Value {
        let dir = cmux_unix_socket::short_test_dir("workflow-bg-result");
        let mut spool =
            bg_run::Spool::create_with_retention(dir.path(), "task", 1024, true).unwrap();
        spool.write(data).unwrap();
        drop(spool);
        let record = Record {
            id: "task".into(),
            ended_at: Some(1),
            exit_code: Some(0),
            ..Record::default()
        };
        workflow_bg_output(dir.path(), &record).unwrap()
    }

    #[test]
    fn workflow_output_decodes_utf8_once_across_read_boundaries() {
        let text = format!("{}🦀tail", "x".repeat((OUTPUT_DEFAULT - 1) as usize));
        let view = result(text.as_bytes());
        assert_eq!(view["text"], text);
        assert_eq!(
            base64::engine::general_purpose::STANDARD
                .decode(view["data"].as_str().unwrap())
                .unwrap(),
            text.as_bytes()
        );
        assert_eq!(view["fromByte"], 0);
        assert_eq!(view["nextByte"], text.len());
    }

    #[test]
    fn workflow_output_keeps_complete_binary_data() {
        let bytes: Vec<u8> =
            (0..(OUTPUT_DEFAULT as usize * 3 + 5)).map(|i| (i % 256) as u8).collect();
        let view = result(&bytes);
        assert_eq!(
            base64::engine::general_purpose::STANDARD
                .decode(view["data"].as_str().unwrap())
                .unwrap(),
            bytes
        );
        assert_eq!(view["text"], String::from_utf8_lossy(&bytes).as_ref());
        assert_eq!(view["totalBytes"], bytes.len());
        assert_eq!(view["nextByte"], bytes.len());
        assert_eq!(view["skippedBytes"], 0);
    }
}

#[cfg(all(test, acpmux_tests_hub, unix))]
mod wait_lock_tests {
    use super::*;

    /// A wait for a runner to end lets go of the lock it took, also while a child the daemon
    /// forked meanwhile has the descriptor: else the task's liveness probe reads the ended runner
    /// as running (the cap counts it, its chat's folder is not swept).
    #[test]
    fn a_finished_wait_leaves_the_lock_free_while_a_forked_child_keeps_its_descriptor() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("task.lock");
        std::fs::write(&path, b"").unwrap();
        let file = std::fs::File::open(&path).unwrap();
        let keeper = crate::fork_tests::Keeper::fork();
        wait_released(file).unwrap();
        let free = crate::fork_tests::free(&path);
        drop(keeper);
        assert!(free, "the wait left the runner's lock held");
    }
}
