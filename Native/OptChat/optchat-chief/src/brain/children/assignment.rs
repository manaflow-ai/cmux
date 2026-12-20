//! Project a shared child's event stream onto one Chief assignment.
//! A directly addressed turn, carry, or task notice belongs in the child
//! conversation. Its answer must never become the parent's result.

use super::{
    AcpmuxEvent, BACKGROUND_KEPT, Value, bg_ids, inbox_notice_messages, inbox_notice_threads,
    is_notice,
};
use crate::state::{SubRecord, TaskGroup as Notifications};
use std::collections::HashMap;

fn assigned_prompt(id: &str, prompt: &str) -> bool {
    let Some(raw) = prompt.strip_prefix(crate::subagents::PROMPT_PREFIX) else {
        return false;
    };
    let mut parts = raw.split(':');
    matches!(parts.next(), Some("tell" | "fyi" | "sub")) && parts.next() == Some(id)
}

struct Sources<'a>(&'a mut Vec<(String, Option<String>)>);

impl Sources<'_> {
    fn remembers(&self, id: &str) -> bool {
        self.0.iter().any(|(known, _)| known == id)
    }
    fn remember(&mut self, id: &str, tool: Option<&str>) {
        if let Some((_, call)) = self.0.iter_mut().find(|(known, _)| known == id) {
            if call.is_none() {
                *call = tool.map(str::to_owned);
            }
            return;
        }
        if id.is_empty() {
            return;
        }
        self.0.push((id.to_owned(), tool.map(str::to_owned)));
        let excess = self.0.len().saturating_sub(BACKGROUND_KEPT * 2);
        self.0.drain(..excess);
    }
    fn owns_prompt(&self, prompt: &str) -> bool {
        let Some(task) = prompt.strip_prefix("bg-done-") else {
            return false;
        };
        self.0.iter().any(|(id, _)| {
            id == task
                || id.rsplit_once('/').is_some_and(|(_, suffix)| {
                    suffix == task || task.split_once('-').is_some_and(|(_, part)| part == suffix)
                })
        })
    }
    fn knows_call(&self, call: &str) -> bool {
        self.0.iter().any(|(_, id)| id.as_deref() == Some(call))
    }
    fn knows_task(&self, task: &str) -> bool {
        self.0
            .iter()
            .any(|(id, _)| id == task || id.rsplit_once('/').is_some_and(|(_, end)| end == task))
    }
    // A digest can contain several unrelated completions. Accept all
    // parts or none, including inbox wakes that only carry prompt ids.
    fn notice(&self, e: &AcpmuxEvent) -> bool {
        if !is_notice(&e.msg) {
            return false;
        }
        let provenance = e.msg.get("_meta").and_then(|m| m.get("provenance"));
        let owns = |p: &Value| {
            p.get("processId")
                .is_none_or(|v| v.as_str().is_some_and(|id| self.remembers(id)))
                && p.get("bgTaskId").is_none_or(|v| {
                    v.as_str()
                        .is_some_and(|id| self.owns_prompt(&format!("bg-done-{id}")))
                })
        };
        let prompt_ok = |p: Option<&Value>| {
            p.and_then(Value::as_str)
                .is_none_or(|id| !id.starts_with("bg-done-") || self.owns_prompt(id))
        };
        provenance.is_some_and(owns)
            && prompt_ok(e.msg.get("promptId"))
            && provenance
                .and_then(|p| p.get("messages"))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .chain(inbox_notice_messages(provenance))
                .all(|m| m.get("provenance").is_none_or(owns) && prompt_ok(m.get("promptId")))
            && inbox_notice_threads(provenance)
                .flat_map(|t| {
                    t.get("promptIds")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                })
                .all(|id| prompt_ok(Some(id)))
    }
}

/// A read may extend past the last report or excluded end the Chief
/// consumes. Save the group at the cursor it actually commits.
#[derive(Default)]
pub(in super::super) struct Projection {
    pub(in super::super) consumed: Option<u64>,
    groups: HashMap<u64, Notifications>,
}
impl Projection {
    pub(in super::super) fn commit(&self, sub: &mut SubRecord, seq: u64) {
        sub.report_group = self.groups.get(&seq).copied().map(|group| (seq, group));
    }
}

/// The daemon chooses a single cause for a whole group. No reply
/// that might also address a private task can go to this assignment.
impl Notifications {
    fn observe(slot: &mut Option<bool>, owned: bool) {
        *slot = Some(slot.unwrap_or(true) && owned);
    }
    fn owns(&mut self, sources: &Sources<'_>, event: &AcpmuxEvent, goal: bool) -> bool {
        let group = std::mem::take(self);
        match event.msg.get("trigger").and_then(Value::as_str) {
            Some("task_notification") => {}
            // Only a continuing goal may take a system turn. A scheduled
            // /loop or unrelated wake never owns the waiting assignment.
            Some("system") => return goal,
            _ => return false,
        }
        let origin = event
            .msg
            .get("cause")
            .and_then(|c| c.get("origin"))
            .and_then(Value::as_str);
        if let Some(call) = origin {
            return sources.knows_call(call) && group.tasks != Some(false);
        }
        group.tasks.or(group.exits) == Some(true)
    }
}

/// Project the replies and advance past any excluded turn ends. A
/// queued prompt may precede the previous end. Do not change ownership
/// until turn_started names it. A carry can omit a fresh user_message.
pub(in super::super) fn assignment_events(
    sub: &mut SubRecord,
    events: &mut Vec<AcpmuxEvent>,
) -> Projection {
    let id = &sub.id;
    let ours = |p: &str| assigned_prompt(id, p);
    let mut tasks = Sources(&mut sub.report_tasks);
    for key in &sub.background {
        tasks.remember(key, None);
    }
    for (prompt, _) in &sub.waiting_wakes {
        if let Some(key) = prompt.strip_prefix("bg-done-") {
            tasks.remember(key, None);
        }
    }
    let mut pending = HashMap::new();
    let mut next = None;
    let mut standalone = false;
    let mut active = false;
    let mut projection = Projection::default();
    let mut notifications = sub
        .report_group
        .filter(|(seq, _)| *seq == sub.floor)
        .map(|(_, group)| group)
        .unwrap_or_default();
    let mut since = None;
    let mut goal = sub.goal_held;
    let mut background = None;
    events.retain(|e| {
        if e.dir == "in" && e.kind == "claude.system.task_notification" {
            let known = e.msg.get("task_id").and_then(Value::as_str);
            let call = e.msg.get("tool_use_id").and_then(Value::as_str);
            let owned = known
                .map(|id| tasks.knows_task(id))
                .unwrap_or_else(|| call.is_some_and(|id| tasks.knows_call(id)));
            Notifications::observe(&mut notifications.tasks, owned);
            return owned;
        }
        if e.dir == "mux" {
            let prompt = e.msg.get("promptId").and_then(Value::as_str);
            match e.kind.as_str() {
                "user_message" => {
                    let private = !prompt.is_some_and(ours) && !tasks.notice(e);
                    if let Some(p) = prompt {
                        pending.insert(p.to_owned(), private);
                    }
                    if e.msg.get("steer") != Some(&Value::Bool(true)) {
                        next = Some(private);
                    }
                    // A mixed notice still settles daemon task IDs in
                    // background_after. Its reply is excluded at the
                    // matching turn_started, as for any private input.
                    return !private
                        || (is_notice(&e.msg)
                            && super::notice_task_ids(&e.msg)
                                .iter()
                                .any(|key| tasks.knows_task(key)));
                }
                "turn_started" => {
                    notifications = Notifications::default();
                    background = None;
                    let fallback = next.take();
                    let private = |p: &str| !ours(p) && !tasks.owns_prompt(p);
                    let carried = e
                        .msg
                        .get("carried")
                        .and_then(|c| c.get("promptIds"))
                        .and_then(Value::as_array);
                    standalone = if let Some(ids) = carried.filter(|ids| !ids.is_empty()) {
                        ids.iter().any(|v| {
                            v.as_str().is_none_or(|p| {
                                pending.get(p).copied().unwrap_or_else(|| private(p))
                            })
                        })
                    } else {
                        prompt
                            .map(|p| pending.remove(p).unwrap_or_else(|| private(p)))
                            .or(fallback)
                            .unwrap_or(false)
                    };
                    since = e.at;
                    active = true;
                }
                "turn_end" | "turn_error" => {
                    // acpmux excludes notifications during prompted turns
                    // from the next cause. Retain the process updates above.
                    notifications = Notifications::default();
                    active = false;
                    if standalone {
                        projection.consumed = Some(e.seq);
                        standalone = false;
                        return false;
                    }
                }
                "process_update" => {
                    let Some(p) = e.msg.get("process") else {
                        return false;
                    };
                    let Some(key) = p["id"].as_str() else {
                        return false;
                    };
                    let running = p["state"] == "running";
                    // Process rows repeat when a preview, command or output file
                    // becomes known. Only its first launch can acquire ownership.
                    let refresh = p.get("preview").is_some_and(|v| !v.is_null())
                        || p.get("startedAt")
                            .and_then(Value::as_u64)
                            .zip(since)
                            .is_some_and(|(at, start)| at < start)
                        || sub.other_processes.iter().any(|other| other == key);
                    let owned = tasks.remembers(key)
                        || (running
                            && !refresh
                            && !standalone
                            && (active || background == Some(true)));
                    if running && !owned && !sub.other_processes.iter().any(|other| other == key) {
                        sub.other_processes.push(key.to_owned());
                        let excess = sub
                            .other_processes
                            .len()
                            .saturating_sub(2 * BACKGROUND_KEPT);
                        sub.other_processes.drain(..excess);
                    }
                    if !running {
                        Notifications::observe(&mut notifications.exits, owned);
                    }
                    if owned {
                        tasks.remember(key, p["toolCallId"].as_str());
                    }
                    return owned;
                }
                "background_turn"
                    if e.msg.get("state").and_then(Value::as_str) == Some("started") =>
                {
                    since = e.at;
                    background = Some(notifications.owns(&tasks, e, goal));
                }
                "background_turn" => {
                    if notifications != Notifications::default() {
                        projection.groups.insert(e.seq, notifications);
                    }
                    if background.take() == Some(false) {
                        projection.consumed = Some(e.seq);
                        return false;
                    }
                }
                "inbox" if is_notice(&e.msg) => return tasks.notice(e),
                "inbox" | "inbox_removed" | "inbox_read" | "inbox_noticed" => return true,
                _ => {}
            }
        }
        if standalone || background == Some(false) {
            return false;
        }
        if let Some(snapshot) = super::goal_of(e) {
            goal = snapshot.get("status").and_then(Value::as_str) == Some("active");
        }
        if e.dir == "in" && e.kind == "tool_call_update" {
            let text = Value::Object(e.msg.clone()).to_string();
            if text.contains("bg_start") {
                for key in bg_ids(&text) {
                    tasks.remember(&key, None);
                }
            }
        }
        true
    });
    projection
}
