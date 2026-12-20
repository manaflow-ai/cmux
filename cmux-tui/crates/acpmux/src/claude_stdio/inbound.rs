//! claude stdout → ACP: stream-json lines become session updates and replies.

use super::*;
use crate::no_panic::JsonExt;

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
                        if parent.is_none() {
                            self.reply_streaming.store(false, Ordering::SeqCst);
                        }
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
                                    self.reply_streaming.store(true, Ordering::SeqCst);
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
                    // The model call ended: what it wrote is whole, and a steer read from here on
                    // is read after that reply, not under it.
                    Some("message_stop") if parent.is_none() => {
                        self.reply_streaming.store(false, Ordering::SeqCst);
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
                        let mut claude = serde_json::Map::new();
                        // Read after the turn it was steered into ended: the next one's (`carry.rs`).
                        if let Some(seq) = self.carried_steer(&k).await {
                            claude.insert("carried".into(), json!(seq));
                        }
                        // Read while the model call was still writing its reply: the rest of that
                        // reply is not an answer to the steer (Leo, 2026-11-25, chat-sim
                        // `late-steer`); read after it, what comes next is (Leo, 2026-11-17,
                        // carriedSteerOrder.test.ts).
                        if self.reply_streaming.load(Ordering::SeqCst) {
                            claude.insert("midReply".into(), json!(true));
                        }
                        if !claude.is_empty() {
                            steered.set("_meta", json!({"claude": claude}));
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
                            id.starts_with(crate::hook_providers::CALLBACK_PREFIX)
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
                    return out;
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
                    return out;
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
                    return out;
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
                        return out;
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
                            && crate::stop_continue::continue_enabled()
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
                        hm.insert(crate::stop_continue::CONTINUE_FEATURE.into(), counts.to_json());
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
                    return out;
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
                    "sessionUpdate": crate::claude_stdio::native_messaging::HOLD_UPDATE,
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
                if let Some(update) = self.background_shell_task(sub, line, &sid).await {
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
        out
    }

    /// Claude's task events for a subagent: `task_started` or `task_updated`
    /// moves it to the background, and `task_notification` ends a background
    /// one (its Agent tool call returned at launch). Returns the subagent's
    /// `subagent_progress` marking it background when it moved there, and its
    /// `subagent_state_update` with its tool id when it ended.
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
    async fn failed_with(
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
    async fn spawn_subagent(&self, tool_use_id: &str, tool: &str, input: &Value) -> Value {
        let child = self.line_session(Some(tool_use_id));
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
fn compaction_summary_text(line: &Value) -> Option<String> {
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
pub(super) fn stop_hook_feedback(line: &Value) -> Option<String> {
    const HEAD: &str = "Stop hook feedback:";
    let text = compaction_summary_text(line)?;
    let reason = text.trim_start().strip_prefix(HEAD)?.trim();
    (!reason.is_empty()).then(|| reason.to_owned())
}

/// The output file a background Bash launch's result names ("… Output is
/// being written to: PATH"), as Claude Code words it; None for any other text.
fn launch_output_file(text: &str) -> Option<String> {
    const MARK: &str = "Output is being written to: ";
    let (_, rest) = text.split_once(MARK)?;
    let path = rest.lines().next()?.trim();
    (path.starts_with('/') && path.ends_with(".output")).then(|| path.to_owned())
}

/// The exit code a Claude Code task summary ends with: the number after its
/// last "exit code " ("… completed (exit code 0)", "… failed with exit code 1").
/// The last, so a command's description that says those words is not read.
pub(super) fn summary_exit_code(summary: &str) -> Option<i64> {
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
fn ask_description(req: &Value) -> Option<&str> {
    req.get("description")
        .and_then(Value::as_str)
        .filter(|d| !crate::bg_hook::starts_with_subagent_mark(d))
}

/// Claude Code's result for a shell it moved to the background says "manually backgrounded by
/// user" whenever the move came through Ctrl-B's request, which acpmux also sends on its own
/// (`hub/auto_background.rs`). For a move the person did not ask for, the chat says it was moved.
pub(super) fn relabel_auto_background(text: &str) -> String {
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "inbound_relabel_tests.rs"]
mod relabel_tests;
