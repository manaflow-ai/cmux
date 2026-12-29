//! Part of `Hub`; see `hub/mod.rs`. Background commands of an agent that speaks ACP itself
//! (`docs/background-processes.md`, "An agent that speaks ACP itself").
//!
//! Claude Code and Codex say when a command goes to the background: the translator and the bridge
//! send a `background_task_update`. An agent that speaks ACP itself says nothing, because ACP has
//! no process entity. Antigravity's `run_command` declares how long it waits for the command in
//! the foreground (`WaitMsBeforeAsync`). A command that still runs at that time goes on as an
//! Antigravity task, and the model reads its end later (`manage_task`). On the ACP connection the
//! call stays `in_progress` until the command exits, with no update between, while the turn goes
//! on (2026-12-06: a 24-minute build was one open call, and the composer showed no command).
//!
//! So the call's own input says when its command goes to the background. A timer at that time
//! (plus [`GRACE_MS`]) finds the call still open and logs a `background_task_update` `running`
//! for it (origin `auto_backgrounded`, `startedAt` the call's start, `stoppable: false`), as the
//! translator logs one for Claude Code. So the registry, the composer, Session Info and the
//! transcript read it as they read a Claude Code shell or a Codex terminal. The call's end logs the
//! process's end: `failed` for a failed call or a nonzero exit code, else `completed`.
//!
//! The rule reads the call, not the harness's name: any `execute` call that declares
//! `WaitMsBeforeAsync`. It never runs in a chat with its own bridge (Claude Code's translator,
//! Codex's app-server), whose background updates come from that bridge: their chats see no change,
//! also when one of their tools' inputs happens to name the field.

use super::*;
use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

/// The input field in which a call declares how long it waits for its command in the foreground.
const WAIT_FIELD: &str = "WaitMsBeforeAsync";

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

/// Chat `session`'s harness is gone: its open calls ended with it, and the registry ends their
/// processes (`processes_lost`). No timer announces them for a new harness.
pub(super) fn forget(session: &str) {
    followed().remove(session);
}

/// A record names no `stoppable` for a process `_acpmux/process/kill` stops.
pub(super) fn stoppable_default() -> bool {
    true
}

/// A stoppable process's record names no `stoppable`, as records did before it.
pub(super) fn stoppable_omitted(stoppable: &bool) -> bool {
    *stoppable
}

/// One open call that declared its foreground wait.
#[derive(Debug, Clone)]
struct Open {
    /// The hub clock's time (Unix ms) at which the call started.
    started_at: u64,
    /// When its command counts as gone to the background if the call is still open.
    due: u64,
    command: String,
    /// What the call says it does (Antigravity's `toolSummary`).
    description: Option<String>,
    /// Its `running` update is logged.
    background: bool,
}

/// The calls of one chat that may run past their foreground wait.
#[derive(Debug, Default)]
pub(super) struct AcpBackground {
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

/// The call a tool call update is about, when it says the call ended.
fn ended_call(update: &Value) -> Option<&str> {
    let kind = update.get("sessionUpdate").and_then(Value::as_str);
    let status = update.get("status").and_then(Value::as_str);
    if !matches!(kind, Some("tool_call" | "tool_call_update"))
        || !matches!(status, Some("completed" | "failed"))
    {
        return None;
    }
    update.get("toolCallId").and_then(Value::as_str).filter(|c| !c.is_empty())
}

/// The exit code a call's end reports (Antigravity's `rawOutput.exit_code`).
fn exit_code(update: &Value) -> Option<i64> {
    let output = update.get("rawOutput")?;
    output.get("exit_code").or_else(|| output.get("exitCode"))?.as_i64()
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

impl AcpBackground {
    /// Reads one live update of the chat's own (`hub/tap.rs`), before it is logged, at `now`
    /// (Unix ms). Returns the `background_task_update` to log first, if any (the end of a call
    /// that went to the background), and the time to look at the call again when it starts one
    /// that declares its wait ([`Self::tick`] then). `ran` says whether the registry runs this
    /// update's call as such a command: after a daemon restart this reader knows no calls, and the
    /// call's end still ends its process.
    pub(super) fn observe(
        &mut self,
        update: &Value,
        now: u64,
        ran: bool,
    ) -> (Option<Value>, Option<u64>) {
        if let Some(call) = ended_call(update) {
            let open = self.open.remove(call);
            if !open.as_ref().map_or(ran, |o| o.background) {
                return (None, None);
            }
            let code = exit_code(update);
            let failed = update.get("status").and_then(Value::as_str) == Some("failed")
                || code.is_some_and(|c| c != 0);
            let state = if failed { "failed" } else { "completed" };
            return (Some(task_update(call, state, json!({"exitCode": code}))), None);
        }
        let Some(wait) = declared_wait(update) else { return (None, None) };
        let Some(call) = update.get("toolCallId").and_then(Value::as_str).filter(|c| !c.is_empty())
        else {
            return (None, None);
        };
        if self.open.contains_key(call) {
            return (None, None);
        }
        if self.open.len() >= MAX_FOLLOWED {
            // The oldest call goes first: a harness that left it open forgot it.
            let oldest =
                self.open.iter().min_by_key(|(_, o)| o.started_at).map(|(id, _)| id.clone());
            if let Some(oldest) = oldest {
                self.open.remove(&oldest);
            }
        }
        let command = input_text(update, "CommandLine")
            .or_else(|| input_text(update, "command"))
            .or_else(|| update.get("title").and_then(Value::as_str))
            .unwrap_or("")
            .to_owned();
        let description = input_text(update, "toolSummary").map(str::to_owned);
        let due = now.saturating_add(wait).saturating_add(GRACE_MS);
        let open = Open { started_at: now, due, command, description, background: false };
        self.open.insert(call.to_owned(), open);
        (None, Some(due))
    }

    /// The `running` updates of the calls still open at `now` past their wait, oldest first.
    pub(super) fn tick(&mut self, now: u64) -> Vec<Value> {
        let mut due: Vec<(&String, &mut Open)> =
            self.open.iter_mut().filter(|(_, o)| !o.background && o.due <= now).collect();
        due.sort_by_erased(|(a, x), (b, y)| x.started_at.cmp(&y.started_at).then_with(|| a.cmp(b)));
        due.into_iter()
            .map(|(id, open)| {
                open.background = true;
                // Neither ACP nor the agent has a request that stops one command.
                let mut extra = json!({
                    "command": open.command,
                    "origin": "auto_backgrounded",
                    "startedAt": open.started_at,
                    "stoppable": false,
                });
                if let (Some(description), Some(fields)) =
                    (&open.description, extra.as_object_mut())
                {
                    fields.insert("description".into(), json!(description));
                }
                task_update(id, "running", extra)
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
    crate::claude_stdio::steers_by_info(meta.agent_info.as_deref())
        || crate::codex_app_server::is_profile_launch(&meta.harness_argv)
}

impl Hub {
    /// A live update of the chat's own, before it is logged (`tap.rs`): the end of a background
    /// command it shows is logged first, and folded into the registry as the translator's are;
    /// a call that declares its wait arms a timer ([`Self::acp_background_tick`]).
    pub(in crate::hub) fn acp_background(self: &Arc<Self>, session: &Arc<Session>, params: &Value) {
        let Some(update) = params.get("update") else { return };
        let ends = ended_call(update);
        // Most updates are neither: no lock, no read.
        if ends.is_none() && declared_wait(update).is_none() {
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
        let (end, arm) = {
            let mut chats = followed();
            if !chats.contains_key(&session.id) && chats.len() >= MAX_CHATS {
                let oldest = chats.iter().min_by_key(|(_, f)| f.newest()).map(|(id, _)| id.clone());
                if let Some(oldest) = oldest {
                    chats.remove(&oldest);
                }
            }
            let chat = chats.entry(session.id.clone()).or_default();
            if let Some(id) = params.get("sessionId").filter(|id| id.is_string()) {
                chat.agent_session = id.clone();
            }
            let seen = chat.observe(update, crate::store::now_ms(), ran);
            let agent_session = chat.agent_session.clone();
            if chat.open.is_empty() {
                chats.remove(&session.id);
            }
            (seen.0.map(|end| (agent_session, end)), seen.1)
        };
        if let Some((agent_session, end)) = end {
            self.log_acp_background(session, agent_session, end);
        }
        let Some(due) = arm else { return };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let (hub, chat) = (Arc::downgrade(self), Arc::downgrade(session));
        let wait = due.saturating_sub(crate::store::now_ms());
        runtime.spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(wait)).await;
            if let (Some(hub), Some(chat)) = (hub.upgrade(), chat.upgrade()) {
                hub.acp_background_tick(&chat, due);
            }
        });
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
