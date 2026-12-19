//! Part of `Hub`; see `hub/mod.rs`. Background commands of an agent that speaks ACP itself
//! (`docs/background-processes.md`, "An agent that speaks ACP itself").
//!
//! Claude Code and Codex say when a command goes to the background: the translator and the bridge
//! send a `background_task_update`. An agent that speaks ACP itself says nothing, because ACP has
//! no process entity. Antigravity's `run_command` declares how long it waits for the command in
//! the foreground (`WaitMsBeforeAsync`). A command that still runs at that time goes on as an
//! Antigravity task, and the model reads its end later (`manage_task`). Over ACP, the harness
//! either keeps the call `in_progress` until the command exits (2026-12-06: a 24-minute build was
//! one open call, and the composer showed no command) or completes the launch call with a
//! background-task handoff receipt (`"Tool is running as a background task with task id: ..."`)
//! whose lifecycle is later inspected or killed via `manage_task`.
//!
//! So the call's own input and handoff output say when its command goes to the background:
//! - A call awaiting permission (`status: "pending"`) records its declared wait without arming a
//!   timer until execution actually starts (`status: "in_progress"`).
//! - A timer at `started_at + WaitMsBeforeAsync + GRACE_MS` finds the call still open and logs a
//!   `background_task_update` `running` for it (origin `auto_backgrounded`, `startedAt` the call's
//!   start, `stoppable: false`), as the translator logs one for Claude Code.
//! - A `completed` update that is a background-task handoff receipt (no exit code, explicit task
//!   id or `"Tool is running as a background task..."`) promotes the command to `running`
//!   immediately (recording its `taskId`) instead of ending or dropping it, and matching
//!   `manage_task` `kill` / terminal `status` completions end the tracked task.
//! - Cancelled/denied calls (`cancelled` / `canceled`) drop cleanly before backgrounding or emit
//!   `stopped` once already running, and every live delay timer is aborted when its call ends or
//!   its harness exits.
//! - Across a daemon restart (`hosts.rs` `recover_work`), open calls from the adopted turn are
//!   restored with their original start timestamps so in-flight waits are never lost.
//!
//! The rule reads the call, not the harness's name: any `execute` call that declares
//! `WaitMsBeforeAsync` or hands off to a background task. It never runs in a chat with its own
//! bridge (Claude Code's translator, Codex's app-server), whose background updates come from that
//! bridge: their chats see no change, also when one of their tools' inputs happens to name the
//! field.

use super::*;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

/// The input field in which a call declares how long it waits for its command in the foreground.
const WAIT_FIELD: &str = "WaitMsBeforeAsync";

/// Prefix Antigravity emits when a command exceeds `WaitMsBeforeAsync` and hands off to an async
/// background task.
const BACKGROUND_TASK_MARKER: &str = "Tool is running as a background task";

/// Marker introducing the async background task id in a handoff receipt.
const TASK_ID_PREFIX: &str = "with task id:";

/// How long after its declared wait an open call counts as gone to the background: a command
/// that ends just after its wait never flashes in the composer.
pub(super) const GRACE_MS: u64 = 1_000;

/// The most calls one chat follows at once: a harness that never ends its calls cannot grow it
/// without bound. Antigravity runs a few at a time.
const MAX_FOLLOWED: usize = 256;

/// The most chats followed at once; past it the chat whose newest call is oldest goes.
const MAX_CHATS: usize = 1_024;

/// Each chat's followed calls, by its acpmux session id. A chat leaves once it follows none, or
/// when its harness is gone ([`forget`]).
static FOLLOWED: LazyLock<Mutex<HashMap<String, AcpBackground>>> = LazyLock::new(Default::default);

/// The chats' followed calls, locked.
fn followed() -> std::sync::MutexGuard<'static, HashMap<String, AcpBackground>> {
    FOLLOWED.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Aborts a single call's pending delay timer, if any.
fn abort_timer(open: &mut Open) {
    if let Some(handle) = open.timer.take() {
        handle.abort();
    }
}

/// Aborts every pending delay timer held by `chat`.
fn abort_all_timers(chat: &mut AcpBackground) {
    for open in chat.open.values_mut() {
        abort_timer(open);
    }
}

/// Chat `session`'s harness is gone: its open calls ended with it, and the registry ends their
/// processes (`processes_lost`). No timer announces them for a new harness.
pub(super) fn forget(session: &str) {
    if let Some(mut chat) = followed().remove(session) {
        abort_all_timers(&mut chat);
    }
}

/// A record names no `stoppable` for a process `_acpmux/process/kill` stops.
pub(super) fn stoppable_default() -> bool {
    true
}

/// A stoppable process's record names no `stoppable`, as records did before it.
pub(super) fn stoppable_omitted(stoppable: &bool) -> bool {
    *stoppable
}

/// One open call that declared its foreground wait or handed off to an async background task.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct Open {
    /// The hub clock's time (Unix ms) at which the call started executing.
    started_at: u64,
    /// Declared foreground wait in ms (`WaitMsBeforeAsync`).
    #[serde(default)]
    wait_ms: u64,
    /// When its command counts as gone to the background if the call is still open.
    due: u64,
    command: String,
    /// What the call says it does (Antigravity's `toolSummary`).
    description: Option<String>,
    /// Awaiting permission approval (`status: "pending"`): no background timer armed yet.
    #[serde(default)]
    pending: bool,
    /// Its `running` update is logged.
    background: bool,
    /// Async background task id reported on handoff (e.g. `<conversation>/task-7`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    task_id: Option<String>,
    /// Live delay timer for this call (aborted on completion, cancellation, eviction or `forget`).
    #[serde(skip)]
    timer: Option<tokio::task::AbortHandle>,
}

/// The calls of one chat that may run past their foreground wait.
#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
pub(in crate::hub) struct AcpBackground {
    open: HashMap<String, Open>,
    /// The agent's session id its updates name, for the updates logged here.
    agent_session: Value,
}

/// The input of a tool call update: `rawInput`, else Antigravity's copy in `args`.
fn input(update: &Value) -> Option<&Value> {
    update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"))
}

/// The foreground wait an `execute` call declares, in ms.
fn declared_wait(update: &Value) -> Option<u64> {
    if update.get("kind").and_then(Value::as_str) != Some("execute") {
        return None;
    }
    input(update)?.get(WAIT_FIELD)?.as_u64()
}

/// `key`'s nonempty string in the call's input.
fn input_text<'a>(update: &'a Value, key: &str) -> Option<&'a str> {
    input(update)?.get(key)?.as_str().map(str::trim).filter(|s| !s.is_empty())
}

/// The tool call id of a `tool_call` or `tool_call_update`.
fn tool_call_id(update: &Value) -> Option<&str> {
    let kind = update.get("sessionUpdate").and_then(Value::as_str);
    if !matches!(kind, Some("tool_call" | "tool_call_update")) {
        return None;
    }
    update.get("toolCallId").and_then(Value::as_str).filter(|c| !c.is_empty())
}

/// The call a tool call update is about, when it says the call ended.
fn ended_call(update: &Value) -> Option<&str> {
    let status = update.get("status").and_then(Value::as_str);
    if !matches!(status, Some("completed" | "failed" | "cancelled" | "canceled")) {
        return None;
    }
    tool_call_id(update)
}

/// The exit code a call's end reports (Antigravity's `rawOutput.exit_code`).
fn exit_code(update: &Value) -> Option<i64> {
    let output = update.get("rawOutput")?;
    output.get("exit_code").or_else(|| output.get("exitCode"))?.as_i64()
}

/// Plain text returned by a tool call update: `content` text blocks, else `rawOutput` text fields.
fn output_text(update: &Value) -> Option<&str> {
    let from_content = update.get("content").and_then(Value::as_array).and_then(|parts| {
        parts.iter().find_map(|p| {
            p.pointer("/content/text")
                .or_else(|| p.get("text"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
    });
    if from_content.is_some() {
        return from_content;
    }
    let raw = update.get("rawOutput")?;
    raw.as_str()
        .or_else(|| raw.get("output").and_then(Value::as_str))
        .or_else(|| raw.get("text").and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// Whether `update` is an async background-task handoff receipt rather than a finished command:
/// returns `Some(task_id)` when `status == "completed"`, no exit code is reported, the call is an
/// `execute`/`run_command` (or already tracked here), and either `rawOutput` carries a task id or
/// the output starts with [`BACKGROUND_TASK_MARKER`]. Requiring prefix match + no exit code avoids
/// false-positiving on commands that merely echo the marker phrase in stdout.
fn background_handoff(update: &Value, tracked: bool) -> Option<Option<String>> {
    if update.get("status").and_then(Value::as_str) != Some("completed") {
        return None;
    }
    if exit_code(update).is_some() {
        return None;
    }
    let is_execute = tracked
        || update.get("kind").and_then(Value::as_str) == Some("execute")
        || update.get("name").and_then(Value::as_str) == Some("run_command");
    if !is_execute {
        return None;
    }
    if let Some(raw) = update.get("rawOutput") {
        for key in ["taskId", "task_id", "backgroundTaskId"] {
            if let Some(id) =
                raw.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
            {
                return Some(Some(id.to_owned()));
            }
        }
    }
    let text = output_text(update)?;
    if !text.starts_with(BACKGROUND_TASK_MARKER) {
        return None;
    }
    let task_id = text
        .split_once(TASK_ID_PREFIX)
        .and_then(|(_, rest)| rest.split_whitespace().next())
        .map(|s| s.trim_end_matches(|c: char| matches!(c, '.' | ',' | ';' | ')' | ']')))
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    Some(task_id)
}

/// Parses `"Command exited with code N"` from a `manage_task` status output.
fn parse_exited_code(text: &str) -> Option<i64> {
    let (_, rest) = text.split_once("Command exited with code ")?;
    let digits = rest
        .trim_start()
        .split(|c: char| !c.is_ascii_digit() && c != '-')
        .next()
        .filter(|s| !s.is_empty())?;
    digits.parse::<i64>().ok()
}

/// Extracts `(task_id, state, exit_code)` when a completed `manage_task` call proves a tracked
/// async background task has ended (`Action: "kill"` or `Action: "status"` reporting a terminal
/// status).
fn manage_task_end(update: &Value) -> Option<(&str, &'static str, Option<i64>)> {
    if update.get("status").and_then(Value::as_str) != Some("completed") {
        return None;
    }
    let is_manage = update.get("name").and_then(Value::as_str) == Some("manage_task")
        || update.get("title").and_then(Value::as_str).is_some_and(|t| t.contains("manage_task"));
    if !is_manage {
        return None;
    }
    let task_id = input_text(update, "TaskId")
        .or_else(|| input_text(update, "taskId"))
        .or_else(|| input_text(update, "task_id"))?;
    let action = input_text(update, "Action").or_else(|| input_text(update, "action"))?;
    if action.eq_ignore_ascii_case("kill") {
        return Some((task_id, "stopped", None));
    }
    if !action.eq_ignore_ascii_case("status") {
        return None;
    }
    let text = output_text(update)?;
    let parsed_code = exit_code(update).or_else(|| parse_exited_code(text));
    for line in text.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed
            .strip_prefix("Status:")
            .or_else(|| trimmed.strip_prefix("status:"))
        else {
            continue;
        };
        let status = rest.trim().to_ascii_uppercase();
        if status.starts_with("RUNNING") || status.starts_with("PENDING") {
            return None;
        }
        if status.starts_with("KILLED")
            || status.starts_with("CANCELLED")
            || status.starts_with("CANCELED")
            || status.starts_with("STOPPED")
        {
            return Some((task_id, "stopped", parsed_code));
        }
        if status.starts_with("FAILED") || status.starts_with("ERROR") {
            return Some((task_id, "failed", parsed_code));
        }
        if status.starts_with("COMPLETED")
            || status.starts_with("EXITED")
            || status.starts_with("FINISHED")
            || status.starts_with("DONE")
        {
            let state = if parsed_code.is_some_and(|c| c != 0) { "failed" } else { "completed" };
            return Some((task_id, state, parsed_code));
        }
    }
    if let Some(code) = parsed_code {
        let state = if code != 0 { "failed" } else { "completed" };
        return Some((task_id, state, Some(code)));
    }
    None
}

/// Extracts command and description fields from a tool call update.
fn command_and_description(update: &Value) -> (String, Option<String>) {
    let command = input_text(update, "CommandLine")
        .or_else(|| input_text(update, "command"))
        .or_else(|| update.get("title").and_then(Value::as_str))
        .unwrap_or("")
        .to_owned();
    let description = input_text(update, "toolSummary").map(str::to_owned);
    (command, description)
}

/// A `background_task_update` for `call`.
fn task_update(call: &str, state: &str, extra: Value) -> Value {
    let mut update = json!({
        "sessionUpdate": "background_task_update",
        "toolCallId": call,
        "state": state,
    });
    if let (Some(update), Value::Object(extra)) = (update.as_object_mut(), extra) {
        update.extend(extra);
    }
    update
}

/// Builds the `running` `background_task_update` payload for `open`.
fn running_task_update(call: &str, open: &Open) -> Value {
    // Neither ACP nor the agent has a request that stops one command.
    let mut extra = json!({
        "command": open.command,
        "origin": "auto_backgrounded",
        "startedAt": open.started_at,
        "stoppable": false,
    });
    if let Some(fields) = extra.as_object_mut() {
        if let Some(description) = &open.description {
            fields.insert("description".into(), json!(description));
        }
        if let Some(task_id) = &open.task_id {
            fields.insert("taskId".into(), json!(task_id));
        }
    }
    task_update(call, "running", extra)
}

impl AcpBackground {
    /// Whether no open calls are currently tracked.
    pub(in crate::hub) fn is_empty(&self) -> bool {
        self.open.is_empty()
    }

    /// Clears all tracked calls (used when a turn or harness resets during log fold).
    pub(in crate::hub) fn clear(&mut self) {
        abort_all_timers(self);
        self.open.clear();
    }

    /// Whether `call` is currently tracked as awaiting permission (`status: "pending"`).
    fn has_pending(&self, call: &str) -> bool {
        self.open.get(call).is_some_and(|o| o.pending)
    }

    /// Finds the tracked `toolCallId` whose async background `task_id` matches `task_id`.
    fn find_by_task_id(&self, task_id: &str) -> Option<String> {
        self.open
            .iter()
            .find(|(_, o)| o.task_id.as_deref() == Some(task_id))
            .map(|(call, _)| call.clone())
    }

    /// Evicts the oldest tracked call if at [`MAX_FOLLOWED`], aborting its timer.
    fn evict_if_full(&mut self) {
        if self.open.len() >= MAX_FOLLOWED {
            // The oldest call goes first: a harness that left it open forgot it.
            let oldest =
                self.open.iter().min_by_key(|(_, o)| o.started_at).map(|(id, _)| id.clone());
            if let Some(oldest) = oldest
                && let Some(mut removed) = self.open.remove(&oldest)
            {
                abort_timer(&mut removed);
            }
        }
    }

    /// Folds one logged `session/update` (`tool_call`, `tool_call_update`, or
    /// `background_task_update`) from an open turn during daemon-restart adoption
    /// (`hosts/journal.rs`).
    pub(in crate::hub) fn observe_logged(&mut self, params: &Value, at: u64) {
        let Some(update) = params.get("update") else { return };
        if let Some(id) = params.get("sessionId").filter(|id| id.is_string()) {
            self.agent_session = id.clone();
        }
        if update.get("sessionUpdate").and_then(Value::as_str) == Some("background_task_update") {
            let Some(call) = update.get("toolCallId").and_then(Value::as_str) else { return };
            match update.get("state").and_then(Value::as_str) {
                Some("running") => {
                    if let Some(open) = self.open.get_mut(call) {
                        open.pending = false;
                        open.background = true;
                        if let Some(tid) = update
                            .get("taskId")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                        {
                            open.task_id = Some(tid.to_owned());
                        }
                    }
                }
                Some("completed" | "failed" | "stopped") => {
                    self.open.remove(call);
                }
                _ => {}
            }
            return;
        }
        let _ = self.observe_with_task(update, at, false, None);
    }

    /// Reads one live update of the chat's own (`hub/tap.rs`), before it is logged, at `now`
    /// (Unix ms). Returns the `background_task_update` to log first, if any (the end of a call
    /// that went to the background, or an immediate async handoff to `running`), and the time to
    /// look at the call again when it starts one that declares its wait ([`Self::tick`] then).
    /// `ran` says whether the registry runs this update's call as such a command: after a daemon
    /// restart this reader knows no calls, and the call's end still ends its process.
    pub(super) fn observe(
        &mut self,
        update: &Value,
        now: u64,
        ran: bool,
    ) -> (Option<Value>, Option<u64>) {
        let (event, armed) = self.observe_with_task(update, now, ran, None);
        (event, armed.map(|(_, due)| due))
    }

    /// Same as [`Self::observe`], also returning the `toolCallId` when arming a timer and
    /// accepting `ran_task_call` (a running process's `toolCallId` matched in the registry by
    /// `task_id` after a daemon restart when `manage_task` ends it).
    fn observe_with_task(
        &mut self,
        update: &Value,
        now: u64,
        ran: bool,
        ran_task_call: Option<&str>,
    ) -> (Option<Value>, Option<(String, u64)>) {
        if let Some((task_id, state, code)) = manage_task_end(update) {
            let matched = self.find_by_task_id(task_id).or_else(|| ran_task_call.map(str::to_owned));
            let Some(call) = matched else {
                return (None, None);
            };
            if let Some(mut open) = self.open.remove(&call) {
                abort_timer(&mut open);
            }
            return (Some(task_update(&call, state, json!({"exitCode": code}))), None);
        }

        if let Some(call) = ended_call(update) {
            let tracked = self.open.contains_key(call);
            if let Some(task_id) = background_handoff(update, tracked) {
                if let Some(open) = self.open.get_mut(call) {
                    abort_timer(open);
                    open.pending = false;
                    if let Some(tid) = task_id {
                        open.task_id = Some(tid);
                    }
                    if !open.background {
                        open.background = true;
                        return (Some(running_task_update(call, open)), None);
                    }
                    return (None, None);
                }
                self.evict_if_full();
                let (command, description) = command_and_description(update);
                let open = Open {
                    started_at: now,
                    wait_ms: declared_wait(update).unwrap_or(0),
                    due: now,
                    command,
                    description,
                    pending: false,
                    background: true,
                    task_id,
                    timer: None,
                };
                let running = running_task_update(call, &open);
                self.open.insert(call.to_owned(), open);
                return (Some(running), None);
            }

            let open = self.open.remove(call).map(|mut o| {
                abort_timer(&mut o);
                o
            });
            if !open.as_ref().map_or(ran, |o| o.background) {
                return (None, None);
            }
            let code = exit_code(update);
            let status = update.get("status").and_then(Value::as_str);
            let state = if matches!(status, Some("cancelled" | "canceled")) {
                "stopped"
            } else if status == Some("failed") || code.is_some_and(|c| c != 0) {
                "failed"
            } else {
                "completed"
            };
            return (Some(task_update(call, state, json!({"exitCode": code}))), None);
        }

        let Some(call) = tool_call_id(update) else {
            return (None, None);
        };
        let status = update.get("status").and_then(Value::as_str);

        // Permission-pending calls have not started executing yet: cache their wait metadata
        // without arming the background timer until `in_progress` arrives.
        if status == Some("pending") {
            let Some(wait) = declared_wait(update) else { return (None, None) };
            if self.open.contains_key(call) {
                return (None, None);
            }
            self.evict_if_full();
            let (command, description) = command_and_description(update);
            self.open.insert(
                call.to_owned(),
                Open {
                    started_at: now,
                    wait_ms: wait,
                    due: u64::MAX,
                    command,
                    description,
                    pending: true,
                    background: false,
                    task_id: None,
                    timer: None,
                },
            );
            return (None, None);
        }

        if let Some(existing) = self.open.get_mut(call) {
            if existing.pending {
                if let Some(wait) = declared_wait(update) {
                    existing.wait_ms = wait;
                }
                let (command, description) = command_and_description(update);
                if !command.is_empty() {
                    existing.command = command;
                }
                if description.is_some() {
                    existing.description = description;
                }
                existing.pending = false;
                existing.started_at = now;
                existing.due = now.saturating_add(existing.wait_ms).saturating_add(GRACE_MS);
                return (None, Some((call.to_owned(), existing.due)));
            }
            return (None, None);
        }

        let Some(wait) = declared_wait(update) else { return (None, None) };
        self.evict_if_full();
        let (command, description) = command_and_description(update);
        let due = now.saturating_add(wait).saturating_add(GRACE_MS);
        let open = Open {
            started_at: now,
            wait_ms: wait,
            due,
            command,
            description,
            pending: false,
            background: false,
            task_id: None,
            timer: None,
        };
        self.open.insert(call.to_owned(), open);
        (None, Some((call.to_owned(), due)))
    }

    /// The `running` updates of the calls still open at `now` past their wait, oldest first.
    pub(super) fn tick(&mut self, now: u64) -> Vec<Value> {
        let mut due: Vec<(&String, &mut Open)> = self
            .open
            .iter_mut()
            .filter(|(_, o)| !o.pending && !o.background && o.due <= now)
            .collect();
        due.sort_by(|(a, x), (b, y)| x.started_at.cmp(&y.started_at).then_with(|| a.cmp(b)));
        due.into_iter()
            .map(|(id, open)| {
                open.background = true;
                open.timer = None;
                running_task_update(id, open)
            })
            .collect()
    }

    /// The newest call's start: how recently the chat used this reader.
    fn newest(&self) -> u64 {
        self.open.values().map(|o| o.started_at).max().unwrap_or(0)
    }
}

/// Whether the chat's agent has its own bridge that reports its background commands: Claude Code
/// (`claude_stdio`) or Codex's app-server (`codex_app_server`).
fn bridged(meta: &SessionMeta) -> bool {
    crate::claude_stdio::steers_by_info(meta.agent_info.as_ref())
        || crate::codex_app_server::is_profile_launch(&meta.harness_argv)
}

impl Hub {
    /// A live update of the chat's own, before it is logged (`tap.rs`): the end of a background
    /// command (or an immediate async `TaskId` handoff) is logged first, and folded into the
    /// registry as the translator's are; a call that starts with a declared wait arms an
    /// abortable timer ([`Self::acp_background_tick`]).
    pub(in crate::hub) fn acp_background(self: &Arc<Self>, session: &Arc<Session>, params: &Value) {
        let Some(update) = params.get("update") else { return };
        let Some(call_id) = tool_call_id(update) else { return };
        let ends = ended_call(update);
        let managed = manage_task_end(update);
        let status = update.get("status").and_then(Value::as_str);
        // Most updates are none of these: avoid taking locks on ordinary tool updates.
        if ends.is_none()
            && managed.is_none()
            && declared_wait(update).is_none()
            && !(status != Some("pending")
                && followed().get(&session.id).is_some_and(|f| f.has_pending(call_id)))
        {
            return;
        }
        if session.read_meta(bridged) {
            return;
        }
        // Only the end of a call this reader does not follow (a daemon restart) asks the registry,
        // off this reader's lock.
        let ran = ends.is_some_and(|call| {
            let known = followed().get(&session.id).is_some_and(|f| f.open.contains_key(call));
            !known && self.runs_acp_command(session, call)
        });
        let ran_task_call = managed.and_then(|(task_id, _, _)| {
            let known =
                followed().get(&session.id).is_some_and(|f| f.find_by_task_id(task_id).is_some());
            if known { None } else { self.find_acp_command_by_task_id(session, task_id) }
        });
        let (event, arm) = {
            let mut chats = followed();
            if !chats.contains_key(&session.id) && chats.len() >= MAX_CHATS {
                let oldest = chats.iter().min_by_key(|(_, f)| f.newest()).map(|(id, _)| id.clone());
                if let Some(oldest) = oldest
                    && let Some(mut evicted) = chats.remove(&oldest)
                {
                    abort_all_timers(&mut evicted);
                }
            }
            let chat = chats.entry(session.id.clone()).or_default();
            if let Some(id) = params.get("sessionId").filter(|id| id.is_string()) {
                chat.agent_session = id.clone();
            }
            let seen =
                chat.observe_with_task(update, crate::store::now_ms(), ran, ran_task_call.as_deref());
            let agent_session = chat.agent_session.clone();
            if chat.open.is_empty() {
                chats.remove(&session.id);
            }
            (seen.0.map(|ev| (agent_session, ev)), seen.1)
        };
        if let Some((agent_session, ev)) = event {
            self.log_acp_background(session, agent_session, ev);
        }
        if let Some((call, due)) = arm {
            self.arm_acp_background_timer(session, call, due);
        }
    }

    /// Restores open `WaitMsBeforeAsync` calls recovered from an adopted turn's log
    /// (`hosts.rs` `recover_work`) so a daemon restart during a command's foreground wait never
    /// drops its background announcement.
    pub(in crate::hub) fn recover_acp_background(
        self: &Arc<Self>,
        session: &Arc<Session>,
        mut recovered: AcpBackground,
    ) {
        if recovered.is_empty() || session.read_meta(bridged) {
            return;
        }
        // Mark any call already running in the persisted process table so it is never announced
        // a second time.
        for (call, open) in &mut recovered.open {
            if !open.background && self.runs_acp_command(session, call) {
                open.pending = false;
                open.background = true;
            }
        }
        let now = crate::store::now_ms();
        let (agent_session, immediate, arms) = {
            let mut chats = followed();
            if !chats.contains_key(&session.id) && chats.len() >= MAX_CHATS {
                let oldest = chats.iter().min_by_key(|(_, f)| f.newest()).map(|(id, _)| id.clone());
                if let Some(oldest) = oldest
                    && let Some(mut evicted) = chats.remove(&oldest)
                {
                    abort_all_timers(&mut evicted);
                }
            }
            let chat = chats.entry(session.id.clone()).or_default();
            if chat.agent_session.is_null() && !recovered.agent_session.is_null() {
                chat.agent_session = recovered.agent_session;
            }
            for (call, open) in recovered.open {
                if !chat.open.contains_key(&call) {
                    chat.evict_if_full();
                    chat.open.insert(call, open);
                }
            }
            let immediate = chat.tick(now);
            let arms: Vec<(String, u64)> = chat
                .open
                .iter()
                .filter(|(_, o)| !o.pending && !o.background && o.timer.is_none())
                .map(|(call, o)| (call.clone(), o.due))
                .collect();
            (chat.agent_session.clone(), immediate, arms)
        };
        for update in immediate {
            self.log_acp_background(session, agent_session.clone(), update);
        }
        for (call, due) in arms {
            self.arm_acp_background_timer(session, call, due);
        }
    }

    /// Spawns an abortable timer for `call` due at `due` (Unix ms) and stores its `AbortHandle`
    /// on the tracked entry; aborts immediately if the call already completed or transitioned.
    fn arm_acp_background_timer(
        self: &Arc<Self>,
        session: &Arc<Session>,
        call: String,
        due: u64,
    ) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let (hub, chat) = (Arc::downgrade(self), Arc::downgrade(session));
        let wait = due.saturating_sub(crate::store::now_ms());
        let handle = runtime.spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(wait)).await;
            if let (Some(hub), Some(chat)) = (hub.upgrade(), chat.upgrade()) {
                hub.acp_background_tick(&chat, due);
            }
        });
        let abort = handle.abort_handle();
        let mut chats = followed();
        if let Some(open) = chats.get_mut(&session.id).and_then(|c| c.open.get_mut(&call))
            && !open.pending
            && !open.background
        {
            abort_timer(open);
            open.timer = Some(abort);
        } else {
            abort.abort();
        }
    }

    /// A call's timer, at `now`: each call still open past its wait is a background command.
    pub(in crate::hub) fn acp_background_tick(&self, session: &Session, now: u64) {
        let (agent_session, updates) = match followed().get_mut(&session.id) {
            Some(chat) => (chat.agent_session.clone(), chat.tick(now)),
            None => return,
        };
        for update in updates {
            self.log_acp_background(session, agent_session.clone(), update);
        }
    }

    /// Whether the registry runs an ACP agent's command for tool call `call`: the only rows
    /// marked `stoppable: false`.
    pub(in crate::hub) fn runs_acp_command(&self, session: &Session, call: &str) -> bool {
        let table = self.process_table(session);
        table
            .find_harness_tool(call)
            .and_then(|i| table.processes.get(i))
            .is_some_and(|p| p.state == ProcessState::Running && !p.stoppable)
    }

    /// Finds the `toolCallId` of a running ACP command in the registry matching async `task_id`
    /// (so `manage_task` can still end it after a daemon restart).
    fn find_acp_command_by_task_id(&self, session: &Session, task_id: &str) -> Option<String> {
        let table = self.process_table(session);
        table
            .processes
            .iter()
            .find(|p| p.state == ProcessState::Running && !p.stoppable && p.task_id == task_id)
            .map(|p| p.tool_call_id.clone())
    }

    /// Logs one `background_task_update` under the agent's session id and folds it into the
    /// registry, as a harness's own is (`tap.rs`).
    fn log_acp_background(&self, session: &Session, agent_session: Value, update: Value) {
        let msg = json!({
            "jsonrpc": "2.0",
            "method": crate::rpc::method::SESSION_UPDATE,
            "params": {"sessionId": agent_session, "update": update},
        });
        let (rec, _) = self.append_logged(session, "in", "background_task_update", msg, None);
        self.note_process(session, &rec, None);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "acp_background_tests.rs"]
mod tests;
