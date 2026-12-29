//! claude stdout → ACP: stream-json lines become session updates and replies.

use super::*;
pub(super) use crate::inbound_result::summary_exit_code;
use crate::inbound_result::{
    ask_description, compaction_summary_text, launch_output_file, relabel_auto_background,
    stop_hook_feedback,
};
use cmux_json::JsonSet as JsonExt;

impl Translator {
    /// Translate one line from claude's stdout into ACP messages for the hub.
    pub async fn inbound(&self, line: &Value) -> Vec<Message> {
        // A Ctrl-B the hub stopped waiting for leaves no mark (`end_background_asks`).
        let now = std::time::Instant::now();
        self.end_background_asks(false, |_, deadline| deadline.is_some_and(|d| d <= now)).await;
        // A `/rename` acpmux wrote is never the chat's (`live_name.rs`).
        if let Some(answer) = self.rename_line(line).await {
            return answer;
        }
        let kind = line.get("type").and_then(Value::as_str).unwrap_or("");
        let sub = line.get("subtype").and_then(Value::as_str).unwrap_or("");
        let main_line = line.get("parent_tool_use_id").and_then(Value::as_str).is_none();
        // A hook run's report (`--include-hook-events`): counted (hook_bytes.rs), and a run that
        // said something becomes one bounded `hook_run` row the Verbose view shows (hook_runs.rs);
        // the raw line itself stays out of the log.
        if hook_bytes::unlogged(line) {
            if let Some(counted) = hook_bytes::response_bytes(line) {
                self.hook_bytes.add(counted);
            }
            let parent = line.get("parent_tool_use_id").and_then(Value::as_str);
            let sid = self.line_session(parent);
            let Some(run) = self.hook_bytes.failures.accept(&sid, line) else { return Vec::new() };
            return vec![Message::notification(
                method::SESSION_UPDATE,
                json!({"sessionId": sid, "update": run}),
            )];
        }
        let compaction_fenced = self.compaction_metadata_fenced.load(Ordering::SeqCst);
        if main_line && kind == "system" && sub == "status" {
            if line.get("status").and_then(Value::as_str) == Some("compacting") {
                // A new prompt has begun its own compaction. The stopped one may
                // never emit a boundary or result; its marker must not consume this
                // compaction's answer. Prompt text is not attribution evidence.
                if !self.cancelled.load(Ordering::SeqCst) && self.prompt_echo.lock().await.is_none()
                {
                    self.cancelled_compaction.store(false, Ordering::SeqCst);
                    self.cancelled_compaction_boundary.store(false, Ordering::SeqCst);
                }
                self.compacting.store(true, Ordering::SeqCst);
            } else if line.get("compact_result").is_some() {
                // A successful compaction still has its boundary and summary
                // to deliver; the boundary below is the point at which Claude
                // can take another prompt. Failed compactions end at result.
                if line.get("compact_result").and_then(Value::as_str) != Some("success") {
                    // Failed compaction has no boundary. Attribute its terminal
                    // result separately from the fence on untagged GUI metadata.
                    if self.cancelled_compaction.load(Ordering::SeqCst) {
                        self.cancelled_compaction_boundary.store(true, Ordering::SeqCst);
                    }
                    if !compaction_fenced {
                        self.compacting.store(false, Ordering::SeqCst);
                    }
                }
            }
        } else if main_line && ((kind == "system" && sub == "compact_boundary") || kind == "result")
        {
            if kind == "system"
                && sub == "compact_boundary"
                && self.cancelled_compaction.load(Ordering::SeqCst)
            {
                self.cancelled_compaction_boundary.store(true, Ordering::SeqCst);
            }
            if kind == "result" || !compaction_fenced {
                self.compacting.store(false, Ordering::SeqCst);
            }
        }
        // A subagent's lines stream under its own session, ended or not (`subagent_route`).
        let parent = line.get("parent_tool_use_id").and_then(Value::as_str);
        let sid = self.line_session(parent);
        let upd = |u: Value| {
            Message::notification(method::SESSION_UPDATE, json!({"sessionId": sid, "update": u}))
        };
        let mut out = Vec::new();
        // A subagent line of a resume this harness never started: it runs again (`place_resume`).
        if parent.is_some()
            && let Some(running) = self.place_resume(line).await
        {
            out.push(Message::notification(
                method::SESSION_UPDATE,
                json!({"sessionId": self.acp_session_id, "update": running}),
            ));
        }
        // A local slash command answers with a synthetic assistant line, or
        // `/clear` with its reset, before its result (Claude Code 2.1.299);
        // `/compact` with its boundary, and nothing else (2.1.303).
        // The summary is the line right after the boundary; any other line of
        // the chat's own (not the summary) means this compaction wrote none.
        if parent.is_none()
            && (kind == "assistant"
                || (kind == "user"
                    && line.get("isSynthetic").and_then(Value::as_bool) != Some(true)))
        {
            self.awaiting_summary.store(false, Ordering::SeqCst);
        }
        // A failed compaction writes no boundary: its status line is the
        // turn's output, so the zero-turn result after it ends the prompt.
        let compaction_failed = parent.is_none()
            && kind == "system"
            && sub == "status"
            && line.get("status").and_then(Value::as_str).is_none()
            && line
                .get("compact_result")
                .and_then(Value::as_str)
                .is_some_and(|result| result != "success");
        // A user line of the chat's own (the prompt's echo, a steer, tool results, a hook's
        // feedback) goes out as its next model call's request (`model_calls.rs`).
        if kind == "user" && parent.is_none() {
            self.model_clock.requested(super::prompt_cache::now_ms());
        }
        // The turn's last assistant line on the main loop: Claude Code's own API error or not.
        if kind == "assistant" && parent.is_none() {
            *self.api_error.lock().await = super::api_error::text(line);
        }
        if kind == "assistant"
            || (kind == "system" && (sub == "conversation_reset" || sub == "compact_boundary"))
            || compaction_failed
        {
            self.turn_output.store(true, Ordering::SeqCst);
        }
        match kind {
            "system" if sub == "init" => {
                if let Some(s) = line.get("session_id").and_then(Value::as_str) {
                    *self.session_id.lock().await = Some(s.to_owned());
                }
                // A durable cron this conversation made in an earlier process (`loops.rs`).
                if let (Some(cwd), Some(s)) = (
                    line.get("cwd").and_then(Value::as_str),
                    line.get("session_id").and_then(Value::as_str),
                ) && let Some(goal) = self.durable_loops(cwd, s).await
                {
                    out.push(upd(goal));
                }
                if let Some(m) = line.get("model").and_then(Value::as_str) {
                    super::model_ids::apply_init(&self.model, m).await;
                }
                if let Some(m) = line.get("permissionMode").and_then(Value::as_str) {
                    *self.mode.lock().await = m.to_owned();
                }
                // Answer a pending session/new or session/load now that we have the id.
                let waiting: Vec<String> = self
                    .pending
                    .lock()
                    .await
                    .iter()
                    .filter(|(_, p)| matches!(p, Pending::NewOrLoad))
                    .map(|(k, _)| k.clone())
                    .collect();
                for k in waiting {
                    self.pending.lock().await.remove(&k);
                    let id: Id = serde_json::from_str(&k).unwrap_or(Value::String(k.clone()));
                    out.push(Message::ok(
                        id,
                        json!({
                            "sessionId": self.session_id.lock().await.clone(),
                            "modes": self.modes_value().await,
                            "configOptions": self.config_options_value().await,
                        }),
                    ));
                }
                out.push(upd(json!({"sessionUpdate": "session_info_update", "title": Value::Null, "_meta": {"claude": {"tools": line.get("tools"), "mcp_servers": line.get("mcp_servers"), "plugins": line.get("plugins"), "skills": line.get("skills"), "model": line.get("model"), "version": line.get("claude_code_version")}}})));
                out.push(upd(json!({"sessionUpdate": "config_option_update", "configOptions": self.config_options_value().await})));
                // Claude Code names its skills only here (every turn): their
                // commands are sent again, tagged, when that changes the list.
                if let Some(skills) = line.get("skills").and_then(Value::as_array) {
                    *self.skills.lock().await =
                        Some(skills.iter().filter_map(Value::as_str).map(str::to_owned).collect());
                    if let Some(u) = self.commands_update(false).await {
                        out.push(upd(u));
                    }
                }
            }
            // Claude Code's whole command list after a change mid-session
            // (skills found in a subdirectory, a reload): it replaces ours.
            "system" if sub == "commands_changed" => {
                if let Some(cmds) = line.get("commands").and_then(Value::as_array) {
                    *self.slash_commands.lock().await = cmds.clone();
                    if let Some(u) = self.commands_update(false).await {
                        out.push(upd(u));
                    }
                }
            }
            "stream_event" => {
                let ev = line.get("event").cloned().unwrap_or(Value::Null);
                match ev.get("type").and_then(Value::as_str) {
                    Some("message_start") => {
                        if let Some(id) = ev.pointer("/message/id").and_then(Value::as_str) {
                            self.message_ids
                                .lock()
                                .await
                                .insert(parent.unwrap_or("").to_owned(), id.to_owned());
                        }
                        if parent.is_none() {
                            let model = ev.pointer("/message/model").and_then(Value::as_str);
                            self.call_started(ev.pointer("/message/usage"), model).await;
                            // The call's first byte (`model_calls.rs`).
                            self.model_clock.started(super::prompt_cache::now_ms());
                        }
                        if parent.is_none()
                            && let Some(m) = ev.pointer("/message/model").and_then(Value::as_str)
                        {
                            *self.loop_model.lock().await = m.to_owned();
                        }
                    }
                    // A tool call is named as its block starts (early_calls.rs).
                    Some("content_block_start") => {
                        if let Some(call) = self.announce_tool(&ev, &sid, parent).await {
                            out.push(upd(call));
                        }
                    }
                    Some("content_block_delta") => {
                        let d = ev.get("delta").cloned().unwrap_or(Value::Null);
                        match d.get("type").and_then(Value::as_str) {
                            Some("text_delta") => {
                                // Claude Code emits the chat's text as stream events (rather than
                                // a whole `assistant` line). Mark real streamed output before the
                                // result arrives, so a text-only turn whose result reports zero
                                // API turns is not mistaken for resumed-process startup noise.
                                if parent.is_none()
                                    && d.get("text")
                                        .and_then(Value::as_str)
                                        .is_some_and(|text| !text.is_empty())
                                {
                                    self.turn_output.store(true, Ordering::SeqCst);
                                }
                                if let Some(p) = parent {
                                    self.streamed_subagents.lock().await.insert(p.to_owned());
                                }
                                let mut chunk = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": d.get("text").and_then(Value::as_str).unwrap_or("")}});
                                if let Some(id) =
                                    self.message_ids.lock().await.get(parent.unwrap_or(""))
                                {
                                    chunk.set("messageId", json!(id));
                                }
                                out.push(upd(chunk));
                            }
                            Some("thinking_delta") => {
                                if let Some(p) = parent {
                                    self.streamed_subagents.lock().await.insert(p.to_owned());
                                } else {
                                    self.model_clock.thought();
                                }
                                let t = d.get("thinking").and_then(Value::as_str).unwrap_or("");
                                if !t.is_empty() {
                                    out.push(upd(json!({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": t}})));
                                }
                            }
                            _ => {}
                        }
                    }
                    Some("message_delta") => {
                        if let Some(u) = ev.get("usage") {
                            out.push(upd(self.call_usage(u, parent.is_some())));
                        }
                    }
                    _ => {}
                }
            }
            "assistant" => {
                // A subagent's text and thinking, which Claude Code sends only
                // in its whole lines (Leo: "why subagents have so little
                // talking?"), go to its session before the line's tool calls.
                // The chat's own, and a subagent's that streams, came as
                // stream events already.
                if let Some(p) = parent
                    && !self.streamed_subagents.lock().await.contains(p)
                {
                    let id = line.pointer("/message/id").and_then(Value::as_str);
                    for c in line
                        .pointer("/message/content")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                    {
                        let (kind, key) = match c.get("type").and_then(Value::as_str) {
                            Some("text") => ("agent_message_chunk", "text"),
                            Some("thinking") => ("agent_thought_chunk", "thinking"),
                            _ => continue,
                        };
                        let text = c.get(key).and_then(Value::as_str).unwrap_or("");
                        if text.is_empty() {
                            continue;
                        }
                        let mut chunk = json!({"sessionUpdate": kind, "content": {"type": "text", "text": text}});
                        if let (Some(id), "agent_message_chunk") = (id, kind) {
                            chunk.set("messageId", json!(id));
                        }
                        out.push(upd(chunk));
                    }
                }
                for c in line
                    .pointer("/message/content")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default()
                {
                    if c.get("type").and_then(Value::as_str) == Some("tool_use") {
                        let name = c.get("name").and_then(Value::as_str).unwrap_or("tool");
                        let input = c.get("input").cloned().unwrap_or(Value::Null);
                        // A subagent comes before its Agent tool call, so a client
                        // that draws subagents can leave the call out.
                        if let ("Task" | "Agent" | "Workflow", Some(id)) =
                            (name, c.get("id").and_then(Value::as_str))
                        {
                            out.push(upd(self.spawn_subagent(id, name, &input).await));
                        }
                        // A call of the chat's own that blocks its turn (`foreground_work.rs`).
                        if main_line && let Some(id) = c.get("id").and_then(Value::as_str) {
                            self.foreground_call(name, id, &input).await;
                        }
                        // Every shell, so one moved to the background later
                        // keeps its command (cx-ncc.84). A Monitor runs its
                        // command in the background too, and Claude's task
                        // events for it carry only its description: without
                        // its call the tray read the description ("hold") as
                        // the command.
                        let monitor = name == "Monitor";
                        if (name == "Bash" || monitor)
                            && let Some(id) = c.get("id").and_then(Value::as_str)
                        {
                            let background = monitor
                                || input.get("run_in_background") == Some(&Value::Bool(true));
                            let mut shells = self.background_shells.lock().await;
                            let shell =
                                shells.entry(id.to_owned()).or_insert_with(|| BackgroundShell {
                                    sid: sid.clone(),
                                    command: String::new(),
                                    description: None,
                                    task: None,
                                    background,
                                    launched: background,
                                    asked: false,
                                    announced: false,
                                    output: None,
                                    workflow_owned: false,
                                    workflow_agent: None,
                                    owner_tries: 0,
                                });
                            // A task event may already have supplied the task id and description.
                            let late_command = shell.announced && shell.command.is_empty();
                            if let Some(command) = input.get("command").and_then(Value::as_str) {
                                shell.command = command.to_owned();
                                // task_started sometimes uses the command itself as its description.
                                if shell.description.as_deref() == Some(command.trim()) {
                                    shell.description = None;
                                }
                            }
                            if let Some(description) = input
                                .get("description")
                                .and_then(Value::as_str)
                                .map(str::trim)
                                .filter(|d| !d.is_empty())
                            {
                                shell.description = Some(description.to_owned());
                            }
                            shell.background |= background;
                            shell.launched |= background;
                            if late_command && !shell.command.is_empty() {
                                let mut update = background_task_update(id, shell, "running");
                                update.set("origin", json!(origin(shell)));
                                out.push(shell_update(shell, update));
                            }
                        }
                        // Claude's /loop tools, the chat's goal from their results (`loops.rs`).
                        if parent.is_none()
                            && let Some(id) = c.get("id").and_then(Value::as_str)
                        {
                            self.note_loop_call(id, name, &input).await;
                        }
                        let mut call = tool_call_fields(name, &input);
                        call.set("sessionUpdate", json!("tool_call"));
                        call.set("toolCallId", c.get("id").cloned().unwrap_or(Value::Null));
                        call.set("status", json!("in_progress"));
                        if let (Some(diffs), Some(id)) =
                            (call.get("content"), c.get("id").and_then(Value::as_str))
                        {
                            self.edits.lock().await.insert(id.to_owned(), diffs.clone());
                        }
                        // Named early (early_calls.rs): the whole call is that call's update.
                        if let Some(id) = c.get("id").and_then(Value::as_str)
                            && self.take_announced(id).await
                        {
                            call.set("sessionUpdate", json!("tool_call_update"));
                        }
                        out.push(upd(call));
                    }
                }
            }
            // Claude Code's queue of the lines it was given: the turn's prompt waits behind a
            // turn of Claude Code's own (`queued`) until it starts. Only the prompt's own uuid
            // counts; a steered line's never holds a result.
            "command_lifecycle" => {
                let command = line.get("command_uuid").and_then(Value::as_str).unwrap_or("");
                let prompt = self.prompt_echo.lock().await;
                if !command.is_empty() && prompt.as_deref() == Some(command) {
                    let state = line.get("state").and_then(Value::as_str).unwrap_or("");
                    self.prompt_queued.store(state == "queued", Ordering::SeqCst);
                }
            }
            // Claude Code's echo of a user line it read (`--replay-user-messages`):
            // first the turn's prompt, then each steered line in order.
            // Matched by the line's uuid; an echo of anything else is ignored.
            "user" if line.get("isReplay").and_then(Value::as_bool) == Some(true) => {
                let uuid = line.get("uuid").and_then(Value::as_str).unwrap_or("");
                let mut prompt = self.prompt_echo.lock().await;
                if !uuid.is_empty() && prompt.as_deref() == Some(uuid) {
                    *prompt = None;
                    self.prompt_queued.store(false, Ordering::SeqCst);
                    // What follows is this prompt's output, not a stopped turn's tail.
                    self.turn_output.store(false, Ordering::SeqCst);
                    return out;
                }
                drop(prompt);
                let mut steers = self.steers.lock().await;
                // A line of several sessions' messages answers each (`steer_batch.rs`).
                let read: Vec<String> = steers
                    .iter()
                    .filter(|(u, _)| !uuid.is_empty() && u == uuid)
                    .map(|(_, k)| k.clone())
                    .collect();
                if !read.is_empty() {
                    steers.retain(|(u, _)| u != uuid);
                    drop(steers);
                    self.forget_batch(uuid).await;
                    for k in read {
                        let mut steered = json!({"stopReason": "steered"});
                        // Read after the turn it was steered into ended: the next one's (`carry.rs`).
                        if let Some(seq) = self.carried_steer(&k).await {
                            steered.set("_meta", json!({"claude": {"carried": seq}}));
                        }
                        let id: Id = serde_json::from_str(&k).unwrap_or(Value::String(k));
                        out.push(Message::ok(id, steered));
                    }
                    // A turn the client stopped: Claude Code runs a line it
                    // read after the stop as one more turn, so that turn is
                    // stopped too, and the prompt ends cancelled.
                    if self.cancelled.load(Ordering::SeqCst) {
                        let n = self.next_control.fetch_add(1, Ordering::SeqCst);
                        self.stdin_replies.lock().await.push(json!({"type": "control_request", "request_id": format!("int-{n}"), "request": {"subtype": "interrupt"}}));
                    }
                }
            }
            // The summary a compaction leaves: the synthetic user line after
            // its boundary. It is not a prompt; acpmux keeps it as the context
            // a handoff or fallback carries.
            "user"
                if parent.is_none()
                    && line.get("isSynthetic").and_then(Value::as_bool) == Some(true)
                    && compaction_summary_text(line).is_some()
                    && self.awaiting_summary.swap(false, Ordering::SeqCst) =>
            {
                if !compaction_fenced && let Some(text) = compaction_summary_text(line) {
                    out.push(upd(json!({"sessionUpdate": "compaction_summary", "text": text})));
                }
            }
            // A Stop hook that blocked the stop: Claude Code writes its reason as a synthetic user
            // line, `Stop hook feedback:\n<reason>`, and the agent goes on. The chat draws it as one
            // quiet line, so what the agent writes next reads as the hook's doing, not the agent
            // saying it again (Leo, 2026-11-22: "i assume you got re-prompted here. i thought we
            // removed those. you also basically said the same thing, so there didnt seem to be a
            // point to that. if you did get hooked, i think it should get displayed better.").
            "user"
                if parent.is_none()
                    && line.get("isSynthetic").and_then(Value::as_bool) == Some(true)
                    && stop_hook_feedback(line).is_some() =>
            {
                if let Some(reason) = stop_hook_feedback(line) {
                    out.push(upd(json!({"sessionUpdate": "stop_hook_feedback", "text": reason})));
                }
            }
            "user" => {
                for c in line
                    .pointer("/message/content")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default()
                {
                    if c.get("type").and_then(Value::as_str) == Some("tool_result") {
                        let text = match c.get("content") {
                            Some(Value::String(s)) => s.clone(),
                            Some(Value::Array(a)) => a
                                .iter()
                                .filter_map(|x| x.get("text").and_then(Value::as_str))
                                .collect::<Vec<_>>()
                                .join("\n"),
                            _ => String::new(),
                        };
                        let is_err = c.get("is_error").and_then(Value::as_bool).unwrap_or(false);
                        let tool = c.get("tool_use_id").and_then(Value::as_str).unwrap_or("");
                        // Claude Code words every move through Ctrl-B as the person's; one
                        // acpmux made itself (`hub/auto_background.rs`) is not.
                        let text = match self.background_shells.lock().await.get(tool) {
                            Some(s) if !s.asked && !s.launched => relabel_auto_background(&text),
                            _ => text,
                        };
                        self.foreground_done(tool).await;
                        // A clean result is what a later identical call is stubbed from (dedupe.rs).
                        self.dedupe_result(tool, is_err, &text).await;
                        // A failed launch never ran; a foreground shell no task
                        // named is done.
                        {
                            let mut shells = self.background_shells.lock().await;
                            if shells
                                .get(tool)
                                .is_some_and(|s| is_err || (!s.background && s.task.is_none()))
                            {
                                shells.remove(tool);
                            }
                            // The launch's result names the output file while
                            // the shell runs; the task notification names it
                            // only at its end. A shell announced already is
                            // announced again with it, once.
                            if let Some(shell) = shells.get_mut(tool).filter(|s| s.output.is_none())
                                && let Some(file) = launch_output_file(&text)
                            {
                                shell.output = Some(file);
                                if shell.announced && shell.background {
                                    let mut update = background_task_update(tool, shell, "running");
                                    update.set("origin", json!(origin(shell)));
                                    out.push(shell_update(shell, update));
                                }
                            }
                        }
                        // ACP content replaces the call's content: a finished edit
                        // keeps its diff, and a failed one says why.
                        let content = match self.edits.lock().await.remove(tool) {
                            Some(diffs) if !is_err => {
                                settle_write(diffs, &text, line.get("tool_use_result"))
                            }
                            // The text, then any images it returned (a Read of a PNG, an MCP
                            // screenshot), so a chat on another machine shows them inline.
                            _ => {
                                let mut blocks = vec![
                                    json!({"type": "content", "content": {"type": "text", "text": text}}),
                                ];
                                blocks.extend(result_images(c.get("content")));
                                Value::Array(blocks)
                            }
                        };
                        out.push(upd(json!({
                            "sessionUpdate": "tool_call_update",
                            "toolCallId": c.get("tool_use_id"),
                            "status": if is_err { "failed" } else { "completed" },
                            "content": content,
                        })));
                        if let Some(update) = self.workflow_launched(tool, is_err, line).await {
                            out.push(upd(update));
                        }
                        if let Some(update) =
                            self.loop_result(tool, is_err, line.get("tool_use_result")).await
                        {
                            out.push(upd(update));
                        }
                        // A background subagent's result is only its launch, unless the launch
                        // failed: then it never ran, and ends here (manaflow-ai/cmux#25230: else
                        // the chat reads working forever).
                        {
                            let mut background = self.background_subagents.lock().await;
                            if background.contains(tool) && !is_err {
                                continue;
                            }
                            background.remove(tool);
                        }
                        if let Some(child) = self.subagents.lock().await.remove(tool) {
                            let mut tasks = self.subagent_tasks.lock().await;
                            let agent =
                                tasks.iter().find(|(_, t)| *t == tool).map(|(a, _)| a.clone());
                            tasks.retain(|_, t| *t != tool);
                            drop(tasks);
                            let mut update = json!({
                                "sessionUpdate": "subagent_state_update",
                                "subagentSessionId": child,
                                "state": if is_err { "failed" } else { "completed" },
                            });
                            if is_err {
                                self.failed_with(&mut update, tool, &child, agent, &text).await;
                            } else if let Some(agent) = agent {
                                update.set("agentId", json!(agent));
                            }
                            out.push(upd(update));
                        }
                    }
                }
            }
            "control_request" => {
                let req = line.get("request").unwrap_or(&Value::Null);
                let rid = line.get("request_id").and_then(Value::as_str).unwrap_or("").to_owned();
                match req.get("subtype").and_then(Value::as_str) {
                    Some("can_use_tool") => {
                        let name = req.get("tool_name").and_then(Value::as_str).unwrap_or("tool");
                        let input = req.get("input").cloned().unwrap_or(Value::Null);
                        let n = self.next_control.fetch_add(1, Ordering::SeqCst);
                        let acp_id = Value::from(1_000_000 + n);
                        self.control_out.lock().await.insert(rid.clone(), acp_id.clone());
                        self.inputs.lock().await.insert(rid.clone(), input.clone());
                        // "Allow for this session" is offered only with a
                        // rule Claude can keep (with #20407): without one it
                        // would be Allow once under another name.
                        let lasting = req.get("permission_suggestions").and_then(session_rules);
                        let interactive = req
                            .get("requires_user_interaction")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        let mut options = vec![
                            json!({"optionId": "allow_once", "name": if interactive { "Answer" } else { "Allow" }, "kind": "allow_once"}),
                        ];
                        if !interactive && let Some(rules) = lasting {
                            self.suggestions.lock().await.insert(rid.clone(), rules);
                            options.push(json!({"optionId": "allow_always", "name": "Allow for this session", "kind": "allow_always"}));
                        }
                        options.push(json!({"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}));
                        let mut call = json!({
                            "toolCallId": req.get("tool_use_id"),
                            "title": tool_title(name, &input),
                            "kind": tool_kind(name),
                            "status": "pending",
                            "rawInput": input,
                            "_meta": {"claude": {"tool": name, "interactive": interactive, "suggestions": req.get("permission_suggestions"), "description": ask_description(req)}}
                        });
                        with_edit(&mut call, name, &input);
                        out.push(Message::request(
                            acp_id,
                            method::SESSION_REQUEST_PERMISSION,
                            json!({
                                "sessionId": sid,
                                "toolCall": call,
                                "options": options,
                            }),
                        ));
                    }
                    // An MCP server's form, asked as a question (elicitation.rs).
                    Some("elicitation") => out.extend(self.elicit(&sid, &rid, req).await),
                    // The policy gate's hook asks the hub, or answers at once (policy_gate.rs).
                    Some("hook_callback")
                        if req.get("callback_id").and_then(Value::as_str)
                            == Some(policy_gate::GATE_CALLBACK) =>
                    {
                        out.extend(self.gate_hook(&sid, &rid, req).await);
                    }
                    // Harness magic: a call whose answer is in the context already (dedupe.rs).
                    Some("hook_callback")
                        if req.get("callback_id").and_then(Value::as_str)
                            == Some(dedupe::DEDUPE_CALLBACK) =>
                    {
                        self.dedupe_hook(&rid, req).await;
                    }
                    // Harness magic: a repo's rule for a path the call touched (path_rules.rs).
                    Some("hook_callback")
                        if req.get("callback_id").and_then(Value::as_str)
                            == Some(path_rules::PATH_RULES_CALLBACK) =>
                    {
                        self.path_rules_hook(&rid, req).await;
                    }
                    // Harness magic: a directory's rules, the first time it is touched
                    // (dir_rules.rs).
                    Some("hook_callback")
                        if req.get("callback_id").and_then(Value::as_str)
                            == Some(dir_rules::DIR_RULES_CALLBACK) =>
                    {
                        self.dir_rules_hook(&rid, req).await;
                    }
                    // One of the person's hook providers (hook_providers.rs): answered off
                    // the reader, by its deadline.
                    Some("hook_callback")
                        if req.get("callback_id").and_then(Value::as_str).is_some_and(|id| {
                            id.starts_with(
                                crate::runtime::runtime().hook_provider_callback_prefix(),
                            )
                        }) =>
                    {
                        self.provider_hook(&rid, req);
                    }
                    // A registered hook fired: answered with no decision (hook_callback.rs).
                    Some("hook_callback") => self.answer_hook_callback(&rid, req).await,
                    // Anything else (mcp_message) is declined with an error
                    // response, so claude does not wait on it.
                    other => self.decline_control(&rid, other.unwrap_or("?")).await,
                }
            }
            // Claude Code no longer needs the answer to one of its requests.
            "control_cancel_request" => {
                let rid = line.get("request_id").and_then(Value::as_str).unwrap_or("");
                // A gate hook Claude Code stopped waiting on: its late answer is dropped.
                self.forget_gate(rid).await;
                if let Some(id) = self.cancel_control_request(rid).await {
                    out.push(Message::notification(
                        method::CANCEL_REQUEST,
                        json!({"requestId": id}),
                    ));
                }
            }
            "control_response" => {
                let resp = line.get("response").cloned().unwrap_or(Value::Null);
                let rid = resp.get("request_id").and_then(Value::as_str).unwrap_or("");
                let ok = resp.get("subtype").and_then(Value::as_str) == Some("success");
                let inner = resp.get("response").cloned().unwrap_or(Value::Null);
                if rid.starts_with("init-") {
                    // The hub's `initialize` was answered when it was written
                    // (`outbound.rs`); Claude Code's own answer brings its commands.
                    if !ok {
                        let why = resp.get("error").and_then(Value::as_str).unwrap_or("no reason");
                        tracing::warn!(session = %self.acp_session_id, "claude initialize failed: {why}");
                        return out;
                    }
                    if let Some(cmds) = inner.get("commands").and_then(Value::as_array) {
                        *self.slash_commands.lock().await = cmds.clone();
                    }
                    if inner.get("commands").is_some_and(Value::is_array)
                        && let Some(u) = self.commands_update(true).await
                    {
                        out.push(upd(u));
                    }
                } else if let Some(acp) = rid.strip_prefix("ctl-") {
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    let change = self.pending.lock().await.remove(&id.to_string());
                    if ok {
                        // The cached value changes only once claude accepted it.
                        if let Some(Pending::Control(setting, value)) = change {
                            match setting {
                                Setting::Mode => *self.mode.lock().await = value,
                                Setting::Model => *self.model.lock().await = value,
                                Setting::Effort => *self.effort.lock().await = value,
                                Setting::Fast => *self.fast.lock().await = value == "on",
                            }
                        }
                        let mode = self.mode.lock().await.clone();
                        out.push(upd(
                            json!({"sessionUpdate": "current_mode_update", "currentModeId": mode}),
                        ));
                        out.push(Message::ok(id, json!({"configOptions": self.config_options_value().await, "currentModeId": mode})));
                    } else {
                        out.push(Message::err(
                            id,
                            RpcError::internal(
                                resp.get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("control request failed"),
                            ),
                        ));
                    }
                } else if let Some(acp) = rid.strip_prefix("psp-") {
                    out.extend(self.suggestions_set(acp, &sid).await);
                } else if let Some(acp) = rid.strip_prefix("stop-") {
                    // A stop_task's answer (`subagent_stop`, `STOP_TASK`); the
                    // task's end is its own event.
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    self.pending.lock().await.remove(&id.to_string());
                    out.push(super::workflows::stop_reply(acp, ok, &resp));
                } else if let Some(acp) = rid.strip_prefix("bg-") {
                    // A background_tasks answer (`BACKGROUND_TASKS`, Ctrl-B). Claude Code's
                    // SDK reads a missing `backgrounded` as true.
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    let moved =
                        ok && inner.get("backgrounded").and_then(Value::as_bool).unwrap_or(true);
                    // Nothing moved: a shell Claude Code moves later on its own is not the
                    // person's, unless another Ctrl-B moved it or still waits.
                    let key = id.to_string();
                    self.end_background_asks(moved, |k, _| k == key).await;
                    out.push(if ok {
                        Message::ok(id, json!({"backgrounded": moved}))
                    } else {
                        let why = resp.get("error").and_then(Value::as_str);
                        let why =
                            why.unwrap_or("Claude Code did not move its work to the background");
                        Message::err(id, RpcError::internal(why))
                    });
                } else if let Some(uuid) = rid.strip_prefix("rebatch-") {
                    // A line dropped to be written again with more messages (`steer_batch.rs`).
                    out.extend(self.rebatched(uuid, ok, &inner).await);
                } else if let Some(acp) = rid.strip_prefix("side-") {
                    // Claude Code's native `/btw` callback answers once with its result payload.
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    self.pending.lock().await.remove(&id.to_string());
                    out.push(if ok {
                        Message::ok(id, inner)
                    } else {
                        Message::err(
                            id,
                            RpcError::internal(
                                resp.get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("Claude Code side question failed"),
                            ),
                        )
                    });
                } else if let Some(rest) = rid.strip_prefix("unsteer-") {
                    // A steer taken back, or read first (`steer_withdraw.rs`).
                    out.extend(self.steer_withdrawn(rest, ok, &inner).await);
                } else if let Some(acp) = rid.strip_prefix("now-") {
                    // A step stopped for a steer sent now (`MUX_STEP_NOW`).
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    out.push(Message::ok(id, json!({"interrupted": ok})));
                } else if let Some(acp) =
                    rid.strip_prefix("mst-").or_else(|| rid.strip_prefix("mset-"))
                {
                    // An mcp_status or mcp_set_servers answer (`MCP_STATUS`, `MCP_SET_SERVERS`):
                    // Claude Code's own, whole.
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    out.push(if ok {
                        Message::ok(id, inner)
                    } else {
                        let why = resp.get("error").and_then(Value::as_str);
                        Message::err(
                            id,
                            RpcError::internal(why.unwrap_or("Claude Code refused it")),
                        )
                    });
                } else if let Some(acp) = rid.strip_prefix("mcp-") {
                    // An mcp_reconnect's answer (`MCP_RECONNECT`).
                    let id: Id = serde_json::from_str(acp).unwrap_or(Value::String(acp.to_owned()));
                    out.push(if ok {
                        Message::ok(id, json!({}))
                    } else {
                        let why = resp.get("error").and_then(Value::as_str);
                        let why = why.unwrap_or("Claude Code did not reconnect the MCP server");
                        Message::err(id, RpcError::internal(why))
                    });
                } else if rid.starts_with("ctx-")
                    && let Some(breakdown) = ok.then(|| context_breakdown(&inner)).flatten()
                {
                    // The turn's context breakdown (`get_context_usage`, asked at its result). A
                    // Claude Code that cannot answer leaves the last one, or none.
                    out.push(upd(json!({
                        "sessionUpdate": "session_info_update",
                        "_meta": {"acpmux": {"contextBreakdown": breakdown}},
                    })));
                }
                // "int-*" acks need no reply; the result message ends the turn.
            }
            _ => {
                self.inbound_tail(
                    kind,
                    sub,
                    parent,
                    main_line,
                    compaction_fenced,
                    &sid,
                    line,
                    &mut out,
                )
                .await
            }
        }
        out
    }
}
