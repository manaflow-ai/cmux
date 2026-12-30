//! Continuation of `Translator::inbound` (result, system lifecycle, subagent tasks, helpers).

use super::*;
use cmux_json::JsonSet as JsonExt;

impl Translator {
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn inbound_tail(
        &self,
        kind: &str,
        sub: &str,
        parent: Option<&str>,
        main_line: bool,
        compaction_fenced: bool,
        sid: &str,
        line: &Value,
        out: &mut Vec<Message>,
    ) {
        let upd = |u: Value| {
            Message::notification(method::SESSION_UPDATE, json!({"sessionId": sid, "update": u}))
        };
        match kind {
            "result" => {
                // A compaction's summary comes before its turn's result.
                self.awaiting_summary.store(false, Ordering::SeqCst);
                let cancelled_compaction = main_line
                    && self.cancelled_compaction.load(Ordering::SeqCst)
                    && self.cancelled_compaction_boundary.swap(false, Ordering::SeqCst);
                if cancelled_compaction {
                    self.cancelled_compaction.store(false, Ordering::SeqCst);
                }
                // Whether the result fails its turn, and with what (`api_error::verdict`).
                let (api_failure, is_error, soft_errors) =
                    super::api_error::verdict(line, self.api_error.lock().await.take());
                // A resumed process emits one empty result (num_turns 0, no
                // API time) right after its system/init, before the real
                // turn. That is startup noise, not the end of our prompt; a
                // failed result is never noise. A local slash command's result
                // looks the same but follows its output, and ends the prompt.
                // 2.1.305 can replay /compact after that output, clearing
                // turn_output. Its explicit local_command still proves it ended.
                let local_command = line
                    .get("local_command")
                    .and_then(Value::as_str)
                    .is_some_and(|command| !command.is_empty());
                let startup_noise = sub == "success"
                    && !is_error
                    && !local_command
                    && !self.turn_output.load(Ordering::SeqCst)
                    && line.get("num_turns").and_then(Value::as_u64) == Some(0)
                    && line.get("duration_api_ms").and_then(Value::as_u64) == Some(0)
                    && !cancelled_compaction
                    && !self.cancelled.load(Ordering::SeqCst);
                if startup_noise {
                    return;
                }
                // A call named early whose whole call never came ends with its turn.
                out.extend(self.end_announced().await);
                // This result's main-loop calls; the next turn counts its own from here.
                let calls = self.turn_calls.swap(0, Ordering::SeqCst);
                // Every result ends the step its calls ran in, also one that returns below
                // (an abandoned prompt's, or a stopped turn that still runs an unread steer):
                // a call whose result never came runs in the foreground no more.
                self.foreground_ended().await;
                // The window Claude Code reports for the chat's model: the pane's
                // context ring fills by used over it (cx-ncc.79).
                if let Some(window) = self.result_ring_window(line, parent.is_none()).await {
                    let used = self.context_used.load(Ordering::SeqCst);
                    if used > 0 && parent.is_none() {
                        let mut usage =
                            json!({"sessionUpdate": "usage_update", "used": used, "size": window});
                        if self.context_from_compaction.load(Ordering::SeqCst) {
                            usage.set("_meta", json!({"acpmux": {"compactionDerived": true}}));
                        }
                        out.push(upd(self.cache.resend(usage)));
                    }
                }
                // The result of a turn acpmux already ended (a Stop Claude Code
                // answered late): it ends only the abandoned prompts. It comes
                // before Claude Code read the next prompt, or after its echo but
                // before any of its output (cx-he737). A result after the next
                // prompt's own output is that prompt's: the stopped turn never
                // had one, and it ends them all.
                let abandoned = std::mem::take(&mut *self.abandoned.lock().await);
                let next_unread = self.prompt_echo.lock().await.is_some();
                if !abandoned.is_empty()
                    && (cancelled_compaction
                        || next_unread
                        || !self.turn_output.load(Ordering::SeqCst))
                {
                    for k in abandoned.iter().cloned() {
                        self.pending.lock().await.remove(&k);
                        let id: Id = serde_json::from_str(&k).unwrap_or(Value::String(k));
                        out.push(Message::ok(id, json!({"stopReason": "cancelled"})));
                    }
                    return;
                }
                // The result of a turn Claude Code ran while the prompt waited in its queue (a task
                // notification's, a loop tick's): the prompt has not started, so this is not its
                // end. The prompt, its steers and the turn stay as they are; the prompt's own
                // result ends it. A stopped chat's result still ends it (the stop is for the whole
                // turn), and a local command's (no model turn) cannot be another turn's.
                if self.prompt_queued.load(Ordering::SeqCst)
                    && !self.cancelled.load(Ordering::SeqCst)
                    && !cancelled_compaction
                    && !local_command
                    && (line.get("num_turns").and_then(Value::as_u64).unwrap_or(0) > 0
                        || line.get("duration_api_ms").and_then(Value::as_u64).unwrap_or(0) > 0)
                {
                    return;
                }
                // A normal result from the new prompt means the cancelled compaction did not
                // produce a result. Resolve its abandoned request independently, then continue
                // settling the new prompt; do not let the stale marker consume this result.
                if !abandoned.is_empty() {
                    for k in abandoned.iter().cloned() {
                        self.pending.lock().await.remove(&k);
                        let id: Id = serde_json::from_str(&k).unwrap_or(Value::String(k));
                        out.push(Message::ok(id, json!({"stopReason": "cancelled"})));
                    }
                }
                // A steered line Claude Code has not read yet: it runs it next, as a turn of its
                // own (when echoes come at all; without them the steer fails below). A clean end,
                // or the step a Send now stopped, ends this prompt's turn here, and the next turn
                // is that one (`carry.rs`; Leo, 2026-11-03: "idk why we're getting into these
                // weird thinking states"). A stopped or failed turn runs it as one more turn of
                // this prompt, whose result ends it; a stop stays in force for that turn
                // (`cancelled` is kept).
                let step_stopped = self.step_stopped.swap(false, Ordering::SeqCst);
                // Who stopped that step, when no person did (`STEP_BY_WATCHDOG`): its turn ends
                // `end_turn` and says so, never `cancelled`, which every client draws as the
                // person's Stop.
                let step_by = self
                    .step_by
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .filter(|_| step_stopped);
                let unread = !self.steers.lock().await.is_empty();
                let mut carried = None;
                // The turn a Send now ended: it ends `cancelled`, whatever the stopped step said.
                let mut sent_now = false;
                if unread && self.prompt_echo.lock().await.is_none() {
                    let stopped = self.cancelled.load(Ordering::SeqCst);
                    let clean = !stopped && !is_error && !sub.starts_with("error");
                    if !clean && (stopped || !step_stopped) {
                        return;
                    }
                    sent_now = !clean;
                    carried = Some(self.carry_unread().await);
                }
                if carried.is_none() {
                    // Out of the turn first: a steer that takes the steer locks after
                    // `fail_steers` finds it ended and is not left waiting (`steer_batch.rs`
                    // `write_steer`).
                    self.in_turn.store(false, Ordering::SeqCst);
                    out.extend(self.fail_steers().await);
                }
                self.cancelled_compaction.store(false, Ordering::SeqCst);
                self.cancelled_compaction_boundary.store(false, Ordering::SeqCst);
                *self.prompt_echo.lock().await = None;
                // A Ctrl-B still unanswered leaves no mark past its turn.
                self.end_background_asks(false, |_, _| true).await;
                // What the context holds now, as Claude Code's /context breaks it down; its
                // answer comes after the turn ended (`context_breakdown`). `summary` answers
                // from the last response's usage, with no token-count API call.
                let n = self.next_control.fetch_add(1, Ordering::SeqCst);
                self.stdin_replies.lock().await.push(json!({"type": "control_request", "request_id": format!("ctx-{n}"), "request": {"subtype": "get_context_usage", "detail": "summary"}}));
                // Before `pending` is read: a carried turn's prompt that comes meanwhile either
                // waits there or finds this answer kept (`carry.rs`).
                let mut carry = self.carry.lock().await;
                let waiting: Vec<String> = self
                    .pending
                    .lock()
                    .await
                    .iter()
                    .filter(|(k, p)| {
                        matches!(p, Pending::Prompt) && !abandoned.iter().any(|old| old == *k)
                    })
                    .map(|(k, _)| k.clone())
                    .collect();
                let cancelled = self.cancelled.swap(false, Ordering::SeqCst);
                // acpmux stopped the step, and no person's Stop came since.
                let system_stop = step_by.is_some() && !cancelled;
                let stop = if system_stop {
                    "end_turn"
                } else if cancelled
                    || sent_now
                    || (sub == "error_during_execution"
                        && line.get("result").map(Value::is_null).unwrap_or(true))
                {
                    "cancelled"
                } else if sub == "error_max_turns" {
                    "max_turn_requests"
                } else if sub.starts_with("error") {
                    "refusal"
                } else {
                    "end_turn"
                };
                // An interrupted turn stops its foreground subagents;
                // background ones run on until their task_notification.
                if stop == "cancelled" {
                    let background = self.background_subagents.lock().await;
                    let mut subagents = self.subagents.lock().await;
                    let mut ended: Vec<String> = subagents
                        .iter()
                        .filter(|(tool, _)| !background.contains(*tool))
                        .map(|(_, child)| child.clone())
                        .collect();
                    subagents.retain(|tool, _| background.contains(tool));
                    drop((subagents, background));
                    ended.sort();
                    for child in ended {
                        out.push(upd(json!({
                            "sessionUpdate": "subagent_state_update",
                            "subagentSessionId": child,
                            "state": "cancelled",
                        })));
                    }
                }
                // The turn's dedupe counts, on its result while the feature is on.
                let dedupe_counts = Some(self.dedupe.turn_ended()).filter(|_| dedupe::enabled());
                // The turn's stop-hook continuations (`hub/stop_condition.rs`), likewise.
                let continue_counts =
                    Some(self.stop_continue.lock().await.turn_ended()).filter(|_| {
                        self.stop_condition.load(Ordering::Relaxed)
                            && crate::runtime::runtime().stop_continue_enabled()
                    });
                // And its path rules' counts, while that feature is on (path_rules.rs).
                let path_rule_counts =
                    Some(self.path_rules.turn_ended()).filter(|_| path_rules::enabled());
                let dir_rule_counts =
                    Some(self.dir_rules.turn_ended()).filter(|_| dir_rules::enabled());
                // The bytes hooks added to the turn's context (RFD 0179 build 10).
                let hook_bytes = self.hook_bytes.turn_ended();
                // The turn's cache misses by cause (RFD 0158 §1); the hub drops them when the
                // alarm is off (`hub/cache_alarm.rs`).
                let cache_misses = self.cache.take_turn_misses().to_json();
                // Its calls' cache rebuilds (`hub/cache_rebuild.rs`).
                let cache_rebuilds = self.cache.take_turn_rebuilds();
                // Hitting the turn limit is a normal stop, not a failure.
                let answer = if (sub.starts_with("error") || is_error)
                    && !cancelled
                    && !system_stop
                    && stop != "cancelled"
                    && stop != "max_turn_requests"
                {
                    Err(RpcError::internal(
                        api_failure
                            .as_deref()
                            .or_else(|| line.get("result").and_then(Value::as_str))
                            .unwrap_or(sub),
                    ))
                } else {
                    let mut claude = json!({"subtype": sub, "cost_usd": line.get("total_cost_usd"), "usage": line.get("usage"), "num_turns": line.get("num_turns")});
                    // `usage` adds every call's reads up, and each call reads the whole context
                    // again, so a long turn's sum is many times what the context holds: the
                    // context at the turn's end and how many calls made the sum go beside it
                    // (hub/turn_usage.rs).
                    let context = self.context_end.load(Ordering::SeqCst);
                    if context > 0 {
                        claude.set("contextTokens", json!(context));
                    }
                    if calls > 0 {
                        claude.set("modelCalls", json!(calls));
                        claude.set("cacheRebuild", cache_rebuilds.to_json());
                    }
                    if let Some(next) = &carried {
                        claude.set("carried", next.clone());
                    }
                    if let Some(bytes) = &hook_bytes {
                        claude.set("hookBytes", bytes.clone());
                    }
                    if let Some(errors) = &soft_errors {
                        claude.set("errors", json!(errors));
                    }
                    let mut meta = json!({"claude": claude});
                    if let Some(by) = step_by.filter(|_| system_stop) {
                        meta.set(
                            "acpmux",
                            json!({"stoppedBy": {"origin": by, "text": STEP_BY_WATCHDOG_TEXT}}),
                        );
                    }
                    let mut hm = serde_json::Map::new();
                    if let Some(dedupe) = dedupe_counts {
                        hm.insert("dedupe".into(), dedupe.to_json());
                    }
                    if let Some(counts) = path_rule_counts {
                        hm.insert(path_rules::FEATURE.into(), counts.to_json());
                    }
                    if let Some(rules) = dir_rule_counts {
                        hm.insert("dirRules".into(), rules.to_json());
                    }
                    if let Some(misses) = cache_misses {
                        hm.insert("cacheAlarm".into(), misses);
                    }
                    if let Some(counts) = continue_counts {
                        hm.insert(crate::runtime::runtime().stop_continue_feature().into(), counts);
                    }
                    if !hm.is_empty() {
                        meta.set("harnessMagic", Value::Object(hm));
                    }
                    Ok(json!({"stopReason": stop, "_meta": meta}))
                };
                // No prompt waits: the carried turn's prompt still to come takes it.
                if waiting.is_empty() {
                    carry.keep(answer.clone());
                }
                self.carry_settled(&mut carry, carried.is_some());
                for k in waiting {
                    self.pending.lock().await.remove(&k);
                    let id: Id = serde_json::from_str(&k).unwrap_or(Value::String(k.clone()));
                    out.push(match answer.clone() {
                        Ok(v) => Message::ok(id, v),
                        Err(e) => Message::err(id, e),
                    });
                }
                drop(carry);
            }
            // A compaction left the context smaller than the last message held:
            // the ring waits for the next message rather than refill (cx-ncc.79).
            "system" if sub == "compact_boundary" && parent.is_none() => {
                // There is no source turn id. Neither a fresh running status nor a
                // boundary count proves that this is not the stopped compaction's tail.
                // Keep turn-result attribution separate from GUI/context metadata.
                if compaction_fenced {
                    self.awaiting_summary.store(false, Ordering::SeqCst);
                    return;
                }
                let after = line.pointer("/compact_metadata/post_tokens").and_then(Value::as_u64);
                self.context_used.store(after.unwrap_or(0), Ordering::SeqCst);
                self.context_end.store(after.unwrap_or(0), Ordering::SeqCst);
                self.context_from_compaction.store(true, Ordering::SeqCst);
                self.cache.compacted();
                self.awaiting_summary.store(true, Ordering::SeqCst);
                // What was read before is in the summary at most (dedupe.rs).
                self.dedupe.reset();
                // The rules said before it are gone from the context: due again (path_rules.rs).
                self.path_rules.reset();
                self.dir_rules.reset();
                // Keep the cancelled boundary marker until its result; consuming it
                // here would let that zero-turn result answer the next echoed prompt.
                if !self.cancelled_compaction_boundary.load(Ordering::SeqCst) {
                    out.push(upd(compaction_update("completed", line)));
                }
            }
            // Claude Code 2.1.303 says `status: compacting` when a compaction
            // starts, and clears it with `compact_result` when it ends.
            "system" if sub == "status" && parent.is_none() => {
                let result = line.get("compact_result").and_then(Value::as_str);
                match (line.get("status").and_then(Value::as_str), result) {
                    (Some("compacting"), _) => out.push(upd(compaction_update("running", line))),
                    (None, Some(result)) if result != "success" && !compaction_fenced => {
                        out.push(upd(compaction_update("failed", line)))
                    }
                    _ => {}
                }
            }
            // Claude Code retrying a model call it was refused (429, 529, no response). Without
            // this a turn that only retries reads as running with no activity: the offload
            // probes' 2026-12-01 haiku seeds sat 122 s at `activity: null` (`hub/activity.rs`
            // names it as the turn's activity).
            "system" if sub == "api_retry" && parent.is_none() => {
                let field = |key: &str| line.get(key).cloned().unwrap_or(Value::Null);
                out.push(upd(json!({
                    "sessionUpdate": "session_info_update",
                    "_meta": {"acpmux": {"modelRetry": {
                        "attempt": field("attempt"),
                        "maxRetries": field("max_retries"),
                        "retryDelayMs": field("retry_delay_ms"),
                        "errorStatus": field("error_status"),
                        "error": field("error"),
                    }}},
                })));
            }
            // The account's plan usage limits, newest per window (`usage_limits.rs`).
            "rate_limit_event" => out.extend(self.usage_limits_update(line).await),
            "prompt_suggestion" if parent.is_none() => {
                out.extend(self.suggestion_update(line).map(upd))
            }
            // Another session's message Claude Code holds instead of giving it to the model, and
            // how that hold ends (`hub/native_messaging.rs`). Information only: Claude Code has
            // no host approval for it.
            "system" if sub == "peer_message_hold" => {
                let field = |key: &str| line.get(key).cloned().unwrap_or(Value::Null);
                out.push(upd(json!({
                    "sessionUpdate": crate::native_messaging::HOLD_UPDATE,
                    "state": field("state"),
                    "messageUuid": field("message_uuid"),
                    "lane": field("lane"),
                    "from": field("from"),
                    "fromName": field("from_name"),
                    "cause": field("cause"),
                    "outcome": field("outcome"),
                })));
            }
            "system" if sub.starts_with("task_") => {
                if let Some(update) = self.background_shell_task(sub, line, sid).await {
                    out.push(update);
                }
                // A run's snapshot: its agents' shells not yet attributed are looked for again.
                if sub == "task_progress" && line.get("workflow_progress").is_some() {
                    out.extend(self.attribute_workflow_shells().await);
                }
                if let Some(progress) = self.subagent_progress(sub, line).await {
                    out.push(upd(progress));
                }
                if let Some((update, ended)) = self.subagent_task(sub, line).await {
                    if let Some(tool) = ended {
                        out.extend(self.end_announced_of(&tool).await);
                    }
                    out.push(upd(update));
                }
            }
            _ => {}
        }
    }

    async fn subagent_task(&self, sub: &str, line: &Value) -> Option<(Value, Option<String>)> {
        let task = line.get("task_id").and_then(Value::as_str).unwrap_or("");
        // SendMessage resumed an agent that ended (failed, or done and given more work): its task
        // starts again under the SendMessage call, and it is that subagent running again (its
        // lines still name its Agent call).
        let resumed = {
            let mut ended = self.ended_agents.lock().await;
            let at = ended.iter().position(|(agent, _, _)| !task.is_empty() && agent == task);
            at.filter(|_| sub == "task_started").and_then(|at| ended.remove(at))
        };
        if let Some((_, tool, child)) = resumed {
            return Some((self.running_again(task, &tool, &child).await, None));
        }
        let Some(tool) = self.task_tool(line).await else {
            // A resume of an agent this harness never started (a harness before it ran it): its
            // first line names its Agent call (`place_resume`).
            if sub == "task_started"
                && !task.is_empty()
                && line.get("task_type").and_then(Value::as_str) == Some("local_agent")
            {
                let mut unplaced = self.unplaced_resumes.lock().await;
                if !unplaced.iter().any(|agent| agent == task) {
                    if unplaced.len() >= MAX_ENDED_AGENTS {
                        unplaced.pop_front();
                    }
                    unplaced.push_back(task.to_owned());
                }
            }
            return None;
        };
        if !self.subagents.lock().await.contains_key(&tool) {
            return None;
        }
        if !task.is_empty() {
            self.subagent_tasks.lock().await.insert(task.to_owned(), tool.clone());
        }
        let backgrounded = match sub {
            "task_started" => line.get("is_backgrounded"),
            "task_updated" => line.pointer("/patch/is_backgrounded"),
            _ => None,
        };
        if backgrounded == Some(&Value::Bool(true)) {
            let child = self.subagents.lock().await.get(&tool)?.clone();
            if !self.background_subagents.lock().await.insert(tool) {
                return None;
            }
            return Some((
                json!({
                    "sessionUpdate": "subagent_progress",
                    "subagentSessionId": child,
                    "background": true,
                }),
                None,
            ));
        }
        // A workflow's task_updated that ends it counts too: Claude Code sends no
        // notification after it pauses a workflow (which stops its agents; a
        // resume is a new task with the same run id) and may send none after a
        // stop.
        let status = match sub {
            "task_notification" => {
                Some(line.get("status").and_then(Value::as_str).unwrap_or("completed"))
            }
            // Only a workflow: a plain agent always ends with its notification.
            "task_updated" if self.workflows.lock().await.contains_key(&tool) => {
                super::workflows::ended_status(line)
            }
            _ => None,
        }?;
        if !self.background_subagents.lock().await.remove(&tool) {
            return None;
        }
        self.subagent_tasks.lock().await.retain(|_, t| *t != tool);
        let workflow = self.workflows.lock().await.remove(&tool).is_some();
        let child = self.subagents.lock().await.remove(&tool)?;
        let state = match status {
            "failed" => "failed",
            "stopped" | "killed" | "paused" => "cancelled",
            _ => "completed",
        };
        let mut update = json!({
            "sessionUpdate": "subagent_state_update",
            "subagentSessionId": child,
            "state": state,
        });
        if status == "paused" {
            update.set("reason", json!("paused"));
        }
        // A workflow resumes by its run id, never by SendMessage: it names no agent.
        let agent = (!workflow && !task.is_empty()).then(|| task.to_owned());
        if state == "failed" {
            let error = line.get("summary").and_then(Value::as_str).unwrap_or_default();
            self.failed_with(&mut update, &tool, &child, agent, error).await;
        } else if let Some(agent) = agent {
            // Any end says which agent it was, so a page holding only the end names it
            // (cmux#33292), and is kept: a SendMessage that continues it reports it running.
            update.set("agentId", json!(agent));
            self.remember_ended(agent, &tool, &child).await;
        }
        Some((update, Some(tool)))
    }

    /// A resumed agent tracked again under its Agent call `tool` and session `child`, and its
    /// `subagent_state_update` saying it runs in the background: the hub counts it as work
    /// below the chat (`subagentsRunning`), so the idle pass leaves its harness up.
    async fn running_again(&self, task: &str, tool: &str, child: &str) -> Value {
        self.subagents.lock().await.insert(tool.to_owned(), child.to_owned());
        self.background_subagents.lock().await.insert(tool.to_owned());
        self.subagent_tasks.lock().await.insert(task.to_owned(), tool.to_owned());
        json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": child,
            "state": "running", "agentId": task, "background": true})
    }

    /// A subagent line of a resume this harness never started (`unplaced_resumes`): its
    /// `agent_id` and its Agent call (`parent_tool_use_id`) place it, and it runs again.
    pub(super) async fn place_resume(&self, line: &Value) -> Option<Value> {
        let agent = line.get("agent_id").and_then(Value::as_str).filter(|v| !v.is_empty())?;
        let tool = line.get("parent_tool_use_id").and_then(Value::as_str)?;
        {
            let mut unplaced = self.unplaced_resumes.lock().await;
            let at = unplaced.iter().position(|a| a == agent)?;
            unplaced.remove(at);
        }
        if self.subagents.lock().await.contains_key(tool) {
            return None;
        }
        let child = self.line_session(Some(tool));
        Some(self.running_again(agent, tool, &child).await)
    }

    /// The Agent call a task line is about: its `tool_use_id` when that is a subagent's, else
    /// the call its task id ran under (a resumed agent's lines name the SendMessage call).
    pub(super) async fn task_tool(&self, line: &Value) -> Option<String> {
        let text = |key: &str| line.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
        if let Some(tool) = text("tool_use_id")
            && self.subagents.lock().await.contains_key(tool)
        {
            return Some(tool.to_owned());
        }
        self.subagent_tasks.lock().await.get(text("task_id")?).cloned()
    }

    /// A failed subagent's end says why (`error`) and, when Claude named its agent, the
    /// `agentId` SendMessage resumes it by; a resume then reports it running again.
    pub(crate) async fn failed_with(
        &self,
        update: &mut Value,
        tool: &str,
        child: &str,
        agent: Option<String>,
        error: &str,
    ) {
        if !error.is_empty() {
            let error: String = error.chars().take(MAX_FAILURE_CHARS).collect();
            update.set("error", json!(error));
        }
        if let Some(agent) = agent {
            update.set("agentId", json!(agent));
            self.remember_ended(agent, tool, child).await;
        }
    }

    /// Keeps an ended plain agent for a SendMessage resume (`ended_agents`).
    async fn remember_ended(&self, agent: String, tool: &str, child: &str) {
        let mut ended = self.ended_agents.lock().await;
        ended.retain(|(a, _, _)| *a != agent);
        if ended.len() >= MAX_ENDED_AGENTS {
            ended.pop_front();
        }
        ended.push_back((agent, tool.to_owned(), child.to_owned()));
    }

    /// Records a new Agent or Workflow tool call as a subagent session and
    /// returns its `subagent_spawned` update. Claude's short `description`
    /// names an agent; a workflow, which always runs in the background, is
    /// named by its saved name until its launch names the run.
    pub(crate) async fn spawn_subagent(
        &self,
        tool_use_id: &str,
        tool: &str,
        input: &Value,
    ) -> Value {
        let child = self.line_session(Some(tool_use_id)).into_owned();
        self.subagents.lock().await.insert(tool_use_id.to_owned(), child.clone());
        let workflow = tool == "Workflow";
        let background = workflow || input.get("run_in_background") == Some(&Value::Bool(true));
        if background {
            self.background_subagents.lock().await.insert(tool_use_id.to_owned());
        }
        let s = |k: &str| input.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
        let task = s("description").or(s("name")).or(s("subagent_type"));
        let task = task.unwrap_or(if workflow { "Workflow" } else { "Agent" });
        let kind = if workflow { Some(&json!("workflow")) } else { input.get("subagent_type") };
        let model = Some(
            s("model")
                .filter(|m| *m != "inherit")
                .map(str::to_owned)
                .unwrap_or(self.model.lock().await.clone()),
        );
        let effort = s("effort")
            .or(s("reasoning_effort"))
            .map(str::to_owned)
            .or(Some(self.effort.lock().await.clone()));
        if workflow {
            self.workflows
                .lock()
                .await
                .insert(tool_use_id.to_owned(), workflows::WorkflowRun::new(input, effort.clone()));
        }
        let mut update = json!({
            "sessionUpdate": "subagent_spawned",
            "subagentSessionId": child,
            "name": s("name").unwrap_or(task),
            "task": task,
            "prompt": input.get("prompt"),
            "capabilities": {},
            "_meta": {"claude": {"subagentType": kind, "toolUseId": tool_use_id}}
        });
        if let Some(model) = model {
            update.set("model", json!(model));
        }
        if let Some(effort) = effort {
            update.set("effort", json!(effort));
        }
        // The chat's permission mode as it starts (Leo, 2026-11-22: "are their permissions/model
        // locked right then and there?"). Claude Code runs a subagent's tool calls under its
        // chat's permissions, so the card says which; its model above is fixed here, at spawn.
        let mode = self.mode.lock().await.clone();
        if !mode.is_empty() {
            update.set("permissionMode", json!(mode));
        }
        // It outlives a stopped turn: a client keeps it running past one.
        if background {
            update.set("background", json!(true));
        }
        update
    }
}

/// A `compaction` update: a compaction of the chat's context `state`
/// (`running`, `completed`, `failed`), with what Claude's line says about it.
/// Claude Code repeats `running` every 30 seconds while it compacts; clients
/// keep one compaction on one row.
/// `reason` is set by a wrapper that compacted for its own purpose (the
/// subrouter relay compacts before moving the chat to another account).
fn compaction_update(state: &str, line: &Value) -> Value {
    let meta = line.get("compact_metadata");
    let field = |key: &str| meta.and_then(|m| m.get(key)).cloned().filter(|v| !v.is_null());
    let mut update = json!({"sessionUpdate": "compaction", "state": state});
    for (from, to) in [
        ("trigger", "trigger"),
        ("reason", "reason"),
        ("pre_tokens", "preTokens"),
        ("post_tokens", "postTokens"),
    ] {
        if let Some(v) = field(from) {
            update.set(to, v);
        }
    }
    // Why it failed, in Claude Code's words (2.1.305 `compact_error`).
    if state == "failed"
        && let Some(error) = line.get("compact_error").and_then(Value::as_str)
        && !error.trim().is_empty()
    {
        update.set("error", json!(error.trim()));
    }
    update
}

/// The text of a compaction's summary line (string or text-block content).
pub(crate) fn compaction_summary_text(line: &Value) -> Option<String> {
    let text = match line.pointer("/message/content")? {
        Value::String(s) => s.clone(),
        // A tool result is never a summary; the general user arm reads it.
        Value::Array(blocks)
            if blocks
                .iter()
                .any(|b| b.get("type").and_then(Value::as_str) == Some("tool_result")) =>
        {
            return None;
        }
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return None,
    };
    (!text.trim().is_empty()).then_some(text)
}

/// The reason of a Stop hook's block, from the synthetic user line Claude Code writes for it
/// (`Stop hook feedback:\n<reason>`); None for any other line, and for a head with no reason.
pub(crate) fn stop_hook_feedback(line: &Value) -> Option<String> {
    const HEAD: &str = "Stop hook feedback:";
    let text = compaction_summary_text(line)?;
    let reason = text.trim_start().strip_prefix(HEAD)?.trim();
    (!reason.is_empty()).then(|| reason.to_owned())
}

/// The output file a background Bash launch's result names ("… Output is
/// being written to: PATH"), as Claude Code words it; None for any other text.
pub(crate) fn launch_output_file(text: &str) -> Option<String> {
    const MARK: &str = "Output is being written to: ";
    let (_, rest) = text.split_once(MARK)?;
    let path = rest.lines().next()?.trim();
    (path.starts_with('/') && path.ends_with(".output")).then(|| path.to_owned())
}

/// The exit code a Claude Code task summary ends with: the number after its
/// last "exit code " ("… completed (exit code 0)", "… failed with exit code 1").
/// The last, so a command's description that says those words is not read.
pub(crate) fn summary_exit_code(summary: &str) -> Option<i64> {
    let (_, rest) = summary.rsplit_once("exit code ")?;
    let end = rest
        .char_indices()
        .find(|&(i, c)| !(c.is_ascii_digit() || (i == 0 && c == '-')))
        .map_or(rest.len(), |(i, _)| i);
    rest.get(..end)?.parse().ok()
}

/// Claude Code's own one-line description of a `can_use_tool` ask, unless it is only the head of
/// acpmux's subagent mark line: for a subagent's Bash call with no description of its own (a
/// safety check's ask), Claude Code describes it by the command's first line, which is
/// `export ACPMUX_CALLER_SUBAGENT=...` (`bg_hook::subagent_mark`). Leo, 2026-11-23, on a card
/// that read so: "this is \"ok\" but could be improved".
pub(crate) fn ask_description(req: &Value) -> Option<&str> {
    req.get("description")
        .and_then(Value::as_str)
        .filter(|d| !crate::runtime::runtime().starts_with_subagent_mark(d))
}

/// Claude Code's result for a shell it moved to the background says "manually backgrounded by
/// user" whenever the move came through Ctrl-B's request, which acpmux also sends on its own
/// (`hub/auto_background.rs`). For a move the person did not ask for, the chat says it was moved.
pub(crate) fn relabel_auto_background(text: &str) -> String {
    match text.strip_prefix("Command was manually backgrounded by user with ID: ") {
        Some(rest) => match rest.split_once(". Output") {
            Some((id, tail)) => {
                format!("Command was moved to the background (ID: {id}). Output{tail}")
            }
            None => format!("Command was moved to the background (ID: {rest})"),
        },
        None => text.to_owned(),
    }
}

#[cfg(test)]
#[path = "inbound_relabel_tests.rs"]
mod relabel_tests;
