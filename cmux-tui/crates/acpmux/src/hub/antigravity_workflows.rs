//! The phases, agents and end of an Antigravity (`agy acp`) background workflow.
//!
//! agy reports a `run_workflow` over ACP only as its tool call, which a background launch
//! completes at once (`subagents_antigravity_workflow.rs`). Its progress is in its task log,
//! `<antigravity_home>/brain/<conversationId>/.system_generated/tasks/task-N.log`, which agy
//! rewrites whole as the script runs:
//!
//! ```text
//! - [phase] Land PRs
//! - [agent:self] Land #86407: running (a7b0b963-b8ce-44ab-8d68-bebd3578aab7)
//! - [agent:self] Probe 1: done (71b85f7e-8fd0-4bed-b05a-f84a8d1a9092): "ok1"
//! - results ['ok1', 'ok2']
//! Output:
//! done
//! ```
//!
//! and its end only in the parent conversation's `transcript.jsonl`, as the notice agy gives the
//! model (`Task id "<conversationId>/task-N" finished with result:` or `failed with result:`).
//!
//! While a chat has such a task, one per-session task reads both each second and writes what
//! changed into the chat's log as the workflow's `subagent_progress` (its `phases`, every agent
//! whole in `workflowAgents` with `workflowAgentsFull`, and `agents` counts) and, at its end, its
//! `subagent_state_update`. Without it the Workflow panel read "0/0 0 agents" while 8 ran (Leo,
//! 2026-12-17: "UHH THIS IS NOT RENDERED WELL").

use super::*;
use std::collections::BTreeMap;

/// Most bytes read of a task log: agy writes a line per agent and log call.
const LOG_BYTES: u64 = 512 * 1024;
/// Most characters kept of an agent's result or a workflow's output or error.
const TEXT_CHARS: usize = 2000;

/// Per-(Hub, session) workflow readers, so at most one runs per chat.
fn active() -> &'static StdMutex<HashSet<(usize, String)>> {
    static ACTIVE: OnceLock<StdMutex<HashSet<(usize, String)>>> = OnceLock::new();
    ACTIVE.get_or_init(|| StdMutex::new(HashSet::new()))
}

/// One agent line of a task log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct LogAgent {
    pub(super) label: String,
    pub(super) kind: String,
    /// The wire state: `queued`, `running`, `completed`, `failed` or `cancelled`.
    pub(super) state: &'static str,
    pub(super) phase: Option<usize>,
    pub(super) conversation: Option<String>,
    pub(super) result: Option<String>,
}

/// A task log as read.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct TaskLog {
    pub(super) phases: Vec<String>,
    pub(super) agents: Vec<LogAgent>,
    /// Its latest `log()` line.
    pub(super) action: Option<String>,
    /// What the script printed, once it ended (`Output:`).
    pub(super) output: Option<String>,
}

/// How a workflow ended, from its parent's transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct TaskEnd {
    pub(super) failed: bool,
    pub(super) text: Option<String>,
}

fn cut(text: &str) -> String {
    text.chars().take(TEXT_CHARS).collect()
}

fn agent_state(word: &str) -> Option<&'static str> {
    Some(match word {
        "running" | "started" => "running",
        "done" | "completed" | "finished" => "completed",
        "failed" | "error" | "errored" => "failed",
        "cancelled" | "canceled" | "timed out" | "timeout" => "cancelled",
        "pending" | "queued" | "waiting" => "queued",
        _ => return None,
    })
}

fn plain(id: &str) -> bool {
    super::super::super::subagent_transcript::plain_id(id)
}

/// `- [agent:<kind>] <label>: <state> (<conversationId>)[: <result>]`, the conversation absent
/// before agy made one.
fn parse_agent(line: &str, phase: Option<usize>) -> Option<LogAgent> {
    let rest = line.strip_prefix("- [agent:")?;
    let (kind, rest) = rest.split_once("] ")?;
    let agent = |head: &str, conversation: Option<&str>, result: Option<&str>| {
        let (label, word) = head.rsplit_once(": ")?;
        Some(LogAgent {
            label: label.trim().to_owned(),
            kind: kind.trim().to_owned(),
            state: agent_state(word.trim())?,
            phase,
            conversation: conversation.map(str::to_owned),
            result: result.map(str::trim).filter(|r| !r.is_empty()).map(cut),
        })
    };
    for (at, _) in rest.match_indices(" (") {
        let Some(after) = rest.get(at.saturating_add(2)..) else { continue };
        let Some(close) = after.find(')') else { continue };
        let (Some(id), Some(tail), Some(head)) =
            (after.get(..close), after.get(close.saturating_add(1)..), rest.get(..at))
        else {
            continue;
        };
        if !plain(id) {
            continue;
        }
        let result = tail.strip_prefix(':');
        if (tail.is_empty() || result.is_some())
            && let Some(found) = agent(head, Some(id), result)
        {
            return Some(found);
        }
    }
    agent(rest, None, None)
}

/// Reads one task log.
pub(super) fn parse_log(text: &str) -> TaskLog {
    let mut log = TaskLog::default();
    let mut output: Option<Vec<&str>> = None;
    for line in text.lines() {
        let line = line.trim_end_matches('\r');
        if let Some(out) = output.as_mut() {
            out.push(line);
            continue;
        }
        if line == "Output:" {
            output = Some(Vec::new());
        } else if let Some(name) = line.strip_prefix("- [phase] ") {
            log.phases.push(name.trim().to_owned());
        } else if let Some(agent) = parse_agent(line, log.phases.len().checked_sub(1)) {
            log.agents.push(agent);
        } else if let Some(said) = line.strip_prefix("- ").map(str::trim).filter(|s| !s.is_empty())
        {
            log.action = Some(cut(said));
        }
    }
    log.output = output.map(|lines| cut(lines.join("\n").trim())).filter(|o| !o.is_empty());
    log
}

/// The end of task `task_ref` (`<conversationId>/task-N`) in a tail of its parent's transcript.
pub(super) fn find_end(transcript: &str, task_ref: &str) -> Option<TaskEnd> {
    let needle = format!("Task id \\\"{task_ref}\\\"");
    let line = transcript.lines().rev().find(|line| line.contains(&needle))?;
    let value: Value = serde_json::from_str(line).ok()?;
    let content = value.get("content").and_then(Value::as_str)?;
    let head = format!("Task id \"{task_ref}\" ");
    let (_, rest) = content.split_once(&head)?;
    let (failed, rest) = if let Some(rest) = rest.strip_prefix("failed with result:") {
        (true, rest)
    } else if let Some(rest) = rest.strip_prefix("finished with result:") {
        (false, rest)
    } else {
        return None;
    };
    let rest = rest.split("\nLog: file://").next().unwrap_or(rest);
    let text = if failed {
        rest.lines().map(str::trim).find(|l| !l.is_empty()).map(cut)
    } else {
        rest.split_once("\nOutput:\n").map(|(_, out)| cut(out.trim())).filter(|o| !o.is_empty())
    };
    Some(TaskEnd { failed, text })
}

/// Sets `key` on the object `value` (a no-op on a non-object), without `Value` indexing.
fn set(value: &mut Value, key: &str, field: Value) {
    if let Some(object) = value.as_object_mut() {
        object.insert(key.to_owned(), field);
    }
}

/// The workflow's `subagent_progress` for `log`.
pub(super) fn progress_update(call: &str, run: &str, log: &TaskLog) -> Value {
    let phases: Vec<Value> =
        log.phases.iter().enumerate().map(|(i, t)| json!({"index": i, "title": t})).collect();
    let mut counts = BTreeMap::<&str, usize>::new();
    let agents: Vec<Value> = log
        .agents
        .iter()
        .enumerate()
        .map(|(index, agent)| {
            let seen = counts.entry(agent.state).or_default();
            *seen = seen.saturating_add(1);
            let mut row = json!({"index": index, "label": agent.label, "state": agent.state,
                "kind": agent.kind});
            if let Some(phase) = agent.phase {
                set(&mut row, "phaseIndex", json!(phase));
                if let Some(title) = log.phases.get(phase) {
                    set(&mut row, "phase", json!(title));
                }
            }
            if let Some(id) = &agent.conversation {
                set(&mut row, "agentId", json!(id));
            }
            if let Some(result) = &agent.result {
                set(&mut row, "result", json!(result));
            }
            row
        })
        .collect();
    let count = |state: &str| counts.get(state).copied().unwrap_or(0);
    let mut tally = json!({"done": count("completed"), "started": log.agents.len()});
    for (key, state) in [("failed", "failed"), ("queued", "queued")] {
        if count(state) > 0 {
            set(&mut tally, key, json!(count(state)));
        }
    }
    let mut update = json!({
        "sessionUpdate": "subagent_progress",
        "subagentSessionId": call,
        "background": true,
        "runId": run,
        "phases": phases,
        "workflowAgents": agents,
        "workflowAgentsFull": true,
        "agents": tally,
    });
    if let Some(action) = &log.action {
        set(&mut update, "action", json!(action));
    }
    update
}

/// The workflow's `subagent_state_update` for its end.
pub(super) fn end_update(call: &str, end: &TaskEnd, log: Option<&TaskLog>) -> Value {
    let mut update = json!({
        "sessionUpdate": "subagent_state_update",
        "subagentSessionId": call,
        "state": if end.failed { "failed" } else { "completed" },
        "background": true,
    });
    let said = end.text.clone().or_else(|| log.and_then(|l| l.output.clone()));
    if let Some(said) = said {
        set(&mut update, if end.failed { "error" } else { "lastMessage" }, json!(said));
    }
    update
}

/// What one pass read of one workflow.
struct TaskRead {
    call: String,
    run: String,
    log: Option<TaskLog>,
    end: Option<TaskEnd>,
}

fn read_below(homes: &[PathBuf], parts: [&str; 5], tail: bool) -> Option<String> {
    let parts: Vec<std::ffi::OsString> = parts.iter().map(Into::into).collect();
    for home in homes {
        let Ok(mut file) = super::super::super::media_read::open_regular_below(home, &parts) else {
            continue;
        };
        if tail {
            let len = file.metadata().ok()?.len();
            std::io::Seek::seek(
                &mut file,
                std::io::SeekFrom::Start(len.saturating_sub(TAIL_BYTES)),
            )
            .ok()?;
        }
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut std::io::Read::take(file, LOG_BYTES), &mut bytes).ok()?;
        return Some(String::from_utf8_lossy(&bytes).into_owned());
    }
    None
}

fn read_task(homes: &[PathBuf], call: String, conversation: &str, task: &str) -> TaskRead {
    let file = format!("{task}.log");
    let log =
        read_below(homes, ["brain", conversation, ".system_generated", "tasks", &file], false)
            .map(|text| parse_log(&text));
    let transcript = read_below(
        homes,
        ["brain", conversation, ".system_generated", "logs", "transcript.jsonl"],
        true,
    );
    let end = transcript.and_then(|t| find_end(&t, &format!("{conversation}/{task}")));
    TaskRead { call, run: format!("wf_{task}"), log, end }
}

impl Hub {
    /// Starts `session`'s workflow reader when it has a background workflow task and none runs.
    pub(in crate::hub) fn ensure_antigravity_workflow_tailer(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        if session.purged.load(Ordering::SeqCst) || self.stopping.load(Ordering::SeqCst) {
            return;
        }
        let tasks = session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .antigravity_workflow_tasks();
        if tasks.is_empty() {
            return;
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else { return };
        let key = (Arc::as_ptr(self) as usize, session.id.clone());
        if !active().lock().unwrap_or_else(|e| e.into_inner()).insert(key.clone()) {
            return;
        }
        let (hub, chat) = (Arc::downgrade(self), Arc::downgrade(session));
        handle.spawn(async move {
            let mut seen: HashMap<String, TaskLog> = HashMap::new();
            loop {
                let (Some(hub), Some(session)) = (hub.upgrade(), chat.upgrade()) else { break };
                if hub.stopping.load(Ordering::SeqCst)
                    || !hub.poll_workflows(&session, &mut seen).await
                {
                    // Under the set's lock: a task added meanwhile finds no reader and starts one.
                    let mut active = active().lock().unwrap_or_else(|e| e.into_inner());
                    let more = !hub.stopping.load(Ordering::SeqCst)
                        && !session.purged.load(Ordering::SeqCst)
                        && !session
                            .subagents
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .antigravity_workflow_tasks()
                            .is_empty();
                    if !more {
                        active.remove(&key);
                        return;
                    }
                }
                tokio::select! {
                    _ = tokio::time::sleep(POLL_INTERVAL) => {}
                    _ = hub.shutdown.notified() => break,
                }
            }
            active().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        });
    }

    /// One pass over `session`'s workflow tasks; whether any is left.
    async fn poll_workflows(&self, session: &Session, seen: &mut HashMap<String, TaskLog>) -> bool {
        if session.purged.load(Ordering::SeqCst) {
            return false;
        }
        let tasks = session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .antigravity_workflow_tasks();
        if tasks.is_empty() {
            return false;
        }
        let homes = self.antigravity_homes_for(session).await;
        let reads = tokio::task::spawn_blocking(move || {
            tasks
                .into_iter()
                .map(|(call, conv, task)| read_task(&homes, call, &conv, &task))
                .collect()
        })
        .await
        .unwrap_or_else(|_| Vec::<TaskRead>::new());
        let mut updates = Vec::new();
        let mut agents = Vec::new();
        let mut ended = Vec::new();
        for read in reads {
            if let Some(log) = read.log.as_ref().filter(|log| seen.get(&read.call) != Some(*log)) {
                updates.push(("subagent_progress", progress_update(&read.call, &read.run, log)));
                let ids = log.agents.iter().filter_map(|a| a.conversation.clone()).collect();
                agents.push((read.call.clone(), ids));
                seen.insert(read.call.clone(), log.clone());
            }
            if let Some(end) = &read.end {
                updates.push((
                    "subagent_state_update",
                    end_update(&read.call, end, read.log.as_ref()),
                ));
                seen.remove(&read.call);
                ended.push(read.call);
            }
        }
        if updates.is_empty() {
            return true;
        }
        let now = crate::store::now_ms();
        let (records, before, after, left) = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            let before = tree.running_count();
            tree.set_clock(now);
            for (call, ids) in agents {
                tree.note_antigravity_workflow_agents(&call, ids);
            }
            let mut records = Vec::with_capacity(updates.len());
            for (kind, update) in updates {
                let mut params = json!({"sessionId": session.id, "update": update});
                tree.annotate_live(&mut params, true);
                records.push((
                    kind,
                    json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE,
                    "params": params}),
                ));
            }
            for call in &ended {
                tree.end_antigravity_workflow_task(call);
            }
            (records, before, tree.running_count(), !tree.antigravity_workflow_tasks().is_empty())
        };
        for (kind, record) in records {
            self.append(session, "in", kind, record);
        }
        if after != before {
            self.subagents_running(session, after);
        }
        self.refresh_work_below(session);
        left
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_workflows_tests.rs"]
mod tests;
