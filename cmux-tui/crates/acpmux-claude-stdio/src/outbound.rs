//! ACP → claude stdin: requests from the hub become stream-json lines.

use super::*;
use cmux_json::JsonSet as JsonExt;

impl Translator {
    /// Translate one ACP request from the hub into zero or more lines for
    /// claude's stdin, and optionally an immediate ACP response.
    pub async fn outbound(&self, msg: &Message) -> Outbound {
        match msg {
            Message::Request { id, method: m, params } => {
                let p = params.as_ref().unwrap_or(&Value::Null);
                match m.as_str() {
                    method::INITIALIZE => {
                        // None for a process no person started (`hub/host_level.rs`).
                        let for_agent = p
                            .get("_meta")
                            .and_then(|m| m.get("acpmux"))
                            .and_then(|a| a.get(prompt_suggestions::NO_SUGGESTIONS))
                            .and_then(Value::as_bool)
                            == Some(true);
                        let suggestions = prompt_suggestions::enabled_in_settings() && !for_agent;
                        let mut request = initialize_request(suggestions);
                        if self.stop_condition.load(std::sync::atomic::Ordering::Relaxed) {
                            request.set_path(&["hooks", "Stop"], json!([{"hookCallbackIds": [super::hook_callback::STOP_CALLBACK], "timeout": super::hook_callback::STOP_TIMEOUT_S}]));
                        }
                        if self.plugin_hook_home.get().is_some() {
                            super::hook_callback::add_tool_hooks(&mut request);
                        }
                        // The person's hook providers, after the daemon's own entries.
                        self.providers().add_to_initialize(&mut request);
                        let mut lines = vec![json!({
                            "type": "control_request",
                            "request_id": format!("init-{}", id),
                            "request": request
                        })];
                        lines.extend(self.suggestion_init(id, suggestions));
                        // Ultracode and fast mode survive a respawn on the live channel
                        // (no CLI flag); the answer ("boot-*") needs no reply.
                        let effort = self.effort.lock().await.clone();
                        if let Some(settings) = startup_settings(&effort, *self.fast.lock().await) {
                            lines.push(json!({"type": "control_request", "request_id": format!("boot-{}", id), "request": {"subtype": "apply_flag_settings", "settings": settings}}));
                        }
                        // Answered now, not when Claude Code answers its `init-*`: that answer
                        // comes only once Claude Code booted (0.7 to 6.5 s, its own startup and
                        // network calls), and every start waited it out in `session/new` (a
                        // production Cloud start's session_new was always a cold boot: 533 ms at
                        // best, 4 to 6.5 s in its tail). The answer is the same for every Claude
                        // Code; its slash commands follow as an update when it boots, and the
                        // prompt the start sends next waits in its stdin until then.
                        Outbound::LinesThenReply(
                            lines,
                            Message::ok(id.clone(), initialize_answer()),
                        )
                    }
                    method::SESSION_NEW | method::SESSION_LOAD => {
                        // The claude process already carries the session.
                        // Its id arrives in system/init on the first turn; for
                        // a resumed process we already know it.
                        let sid = self.session_id.lock().await.clone();
                        match sid {
                            Some(sid) => Outbound::Reply(Message::ok(
                                id.clone(),
                                json!({
                                    "sessionId": sid,
                                    "modes": self.modes_value().await,
                                    "configOptions": self.config_options_value().await,
                                }),
                            )),
                            None => {
                                // Ask claude for its init by sending initialize; system/init
                                // only appears on first prompt, so we synthesize the id
                                // lazily: reply with a placeholder that is corrected on init.
                                self.pending
                                    .lock()
                                    .await
                                    .insert(id.to_string(), Pending::NewOrLoad);
                                Outbound::Lines(vec![])
                            }
                        }
                    }
                    method::SESSION_PROMPT => {
                        let steer =
                            p.pointer("/_meta/steer").and_then(Value::as_bool) == Some(true);
                        if steer && !self.in_turn.load(Ordering::SeqCst) {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params(super::STEER_NO_TURN),
                            ));
                        }
                        // `/clear` empties the context: nothing read before it is in it (dedupe.rs).
                        if p.pointer("/prompt/0/text")
                            .and_then(Value::as_str)
                            .is_some_and(|t| t.trim_start().starts_with("/clear"))
                        {
                            self.dedupe.reset();
                            self.path_rules.reset();
                            self.dir_rules.reset();
                        }
                        // The hub's prompt for the turn Claude Code runs on steers it read after
                        // its turn ended: nothing to write (`carry.rs`).
                        if p.pointer("/_meta/carried").and_then(Value::as_bool) == Some(true) {
                            return self.adopt_carried(id).await;
                        }
                        let blocks = p
                            .get("prompt")
                            .and_then(Value::as_array)
                            .map_or(&[][..], Vec::as_slice);
                        // The files the hub's prefetch attached are in the context from now
                        // on: a later Read of them is stubbed (dedupe.rs, RFD 0160).
                        self.dedupe_prefetch(blocks).await;
                        let content: Vec<Value> = blocks
                            .iter()
                            .map(|b| match b.get("type").and_then(Value::as_str) {
                                // `cache_control` passes through unchanged: Claude
                                // Code copies user blocks into the API request, so
                                // a client can place its own cache breakpoint.
                                Some("text") => {
                                    let mut text = json!({"type": "text", "text": b.get("text").and_then(Value::as_str).unwrap_or("")});
                                    if let Some(marker) = b.get("cache_control").filter(|m| !m.is_null()) {
                                        text.set("cache_control", marker.clone());
                                    }
                                    text
                                }
                                Some("image") => json!({"type": "image", "source": {"type": "base64", "media_type": b.get("mimeType").and_then(Value::as_str).unwrap_or("image/png"), "data": b.get("data").and_then(Value::as_str).unwrap_or("")}}),
                                Some("document") => {
                                    let mut document = json!({"type": "document", "source": {"type": "base64", "media_type": b.get("mimeType").and_then(Value::as_str).unwrap_or("application/pdf"), "data": b.get("data").and_then(Value::as_str).unwrap_or("")}});
                                    if let Some(name) = b.get("name").and_then(Value::as_str).filter(|name| !name.is_empty()) {
                                        document.set("title", json!(name));
                                    }
                                    document
                                }
                                Some("resource") => {
                                    let resource = b.get("resource").unwrap_or(b);
                                    let mime = resource.get("mimeType").and_then(Value::as_str).unwrap_or("");
                                    if mime == "application/pdf" {
                                        let mut document = json!({"type": "document", "source": {"type": "base64", "media_type": mime, "data": resource.get("blob").and_then(Value::as_str).unwrap_or("")}});
                                        if let Some(uri) = resource.get("uri").and_then(Value::as_str).filter(|uri| !uri.is_empty()) {
                                            document.set("title", json!(uri.strip_prefix("attachment://").unwrap_or(uri)));
                                        }
                                        document
                                    } else {
                                        json!({"type": "text", "text": resource_text(b)})
                                    }
                                }
                                Some("resource_link") => json!({"type": "text", "text": resource_text(b)}),
                                _ => json!({"type": "text", "text": b.get("text").and_then(Value::as_str).unwrap_or("")}),
                            })
                            .collect();
                        if steer {
                            // Claude Code reads it at its next tool boundary and echoes it; the
                            // echo answers this request. Another session's message may join the
                            // waiting line of others' (`steer_batch.rs`).
                            return self.write_steer(id, p, content).await;
                        }
                        // Claude Code echoes the line with this uuid when it reads it.
                        let uuid = uuid::Uuid::now_v7().to_string();
                        let line = json!({"type": "user", "uuid": uuid, "message": {"role": "user", "content": content}});
                        // Suggestions only after a person's own turn (`prompt_suggestions.rs`):
                        // the pause line goes ahead of the prompt.
                        let pause = self.suggestion_turn(p, &uuid);
                        // A new prompt of the hub's: no carried turn waits for one any more.
                        self.clear_carry().await;
                        self.in_turn.store(true, Ordering::SeqCst);
                        // The turn's first request goes out with this line (`model_calls.rs`).
                        self.model_clock.requested(super::prompt_cache::now_ms());
                        // A new prompt starts a fresh logical turn. A cancelled compaction may
                        // never emit its boundary/result, so clear its live compaction state here
                        // while retaining the separate late-result attribution marker.
                        self.compacting.store(false, Ordering::SeqCst);
                        self.turn_output.store(false, Ordering::SeqCst);
                        *self.prompt_echo.lock().await = Some(uuid);
                        self.prompt_queued.store(false, Ordering::SeqCst);
                        self.cancelled.store(false, Ordering::SeqCst);
                        self.step_stopped.store(false, Ordering::SeqCst);
                        *self.step_by.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                            None;
                        let mut pending = self.pending.lock().await;
                        *self.abandoned.lock().await = pending
                            .iter()
                            .filter(|(_, p)| matches!(p, Pending::Prompt))
                            .map(|(k, _)| k.clone())
                            .collect();
                        pending.insert(id.to_string(), Pending::Prompt);
                        Outbound::Lines(pause.into_iter().chain([line]).collect())
                    }
                    method::SESSION_SET_MODE => {
                        let mode =
                            p.get("modeId").and_then(Value::as_str).unwrap_or("default").to_owned();
                        self.pending
                            .lock()
                            .await
                            .insert(id.to_string(), Pending::Control(Setting::Mode, mode.clone()));
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "set_permission_mode", "mode": mode}}),
                        ])
                    }
                    method::SESSION_SET_CONFIG_OPTION => {
                        let cid = p.get("configId").and_then(Value::as_str).unwrap_or("");
                        let val = p.get("value").and_then(Value::as_str).unwrap_or("").to_owned();
                        match cid {
                            "model" => {
                                let val = super::model_id(&val);
                                self.pending.lock().await.insert(
                                    id.to_string(),
                                    Pending::Control(Setting::Model, val.clone()),
                                );
                                Outbound::Lines(vec![
                                    json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "set_model", "model": val}}),
                                ])
                            }
                            "mode" => {
                                self.pending.lock().await.insert(
                                    id.to_string(),
                                    Pending::Control(Setting::Mode, val.clone()),
                                );
                                Outbound::Lines(vec![
                                    json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "set_permission_mode", "mode": val}}),
                                ])
                            }
                            "fast-mode" => {
                                let on = match val.as_str() {
                                    "on" => true,
                                    "off" => false,
                                    _ => {
                                        return Outbound::Reply(Message::err(
                                            id.clone(),
                                            RpcError::invalid_params("fast-mode must be on or off"),
                                        ));
                                    }
                                };
                                self.pending.lock().await.insert(
                                    id.to_string(),
                                    Pending::Control(Setting::Fast, val.clone()),
                                );
                                Outbound::Lines(vec![
                                    json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "apply_flag_settings", "settings": {"fastMode": on}}}),
                                ])
                            }
                            "effort" => {
                                // Ultracode and Ultrathink were Reasoning choices once; a
                                // remembered pick of either still applies.
                                let legacy = matches!(val.as_str(), "ultracode" | "ultrathink");
                                if !legacy && !EFFORTS.iter().any(|(v, _)| *v == val) {
                                    return Outbound::Reply(Message::err(
                                        id.clone(),
                                        RpcError::invalid_params(format!(
                                            "effort must be one of {}",
                                            EFFORTS
                                                .iter()
                                                .map(|(v, _)| *v)
                                                .collect::<Vec<_>>()
                                                .join(", ")
                                        )),
                                    ));
                                }
                                let effort = effort_value(&val).to_owned();
                                let settings = effort_settings(&effort);
                                self.pending.lock().await.insert(
                                    id.to_string(),
                                    Pending::Control(Setting::Effort, effort),
                                );
                                // Claude Code's live effort switch is the flag-settings channel.
                                Outbound::Lines(vec![
                                    json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "apply_flag_settings", "settings": settings}}),
                                ])
                            }
                            prompt_suggestions::OPTION => self.set_suggestions(id, &val).await,
                            ULTRACODE_OPTION => {
                                // On runs Ultracode (xhigh plus the setting); Off keeps xhigh.
                                let effort = match val.as_str() {
                                    "on" => ULTRACODE,
                                    "off" => "xhigh",
                                    _ => {
                                        return Outbound::Reply(Message::err(
                                            id.clone(),
                                            RpcError::invalid_params("ultracode must be on or off"),
                                        ));
                                    }
                                };
                                self.pending.lock().await.insert(
                                    id.to_string(),
                                    Pending::Control(Setting::Effort, effort.to_owned()),
                                );
                                Outbound::Lines(vec![
                                    json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "apply_flag_settings", "settings": effort_settings(effort)}}),
                                ])
                            }
                            super::RECAP_OPTION => {
                                let Some(choice) =
                                    ["default", "on", "off"].into_iter().find(|c| *c == val)
                                else {
                                    return Outbound::Reply(Message::err(
                                        id.clone(),
                                        RpcError::invalid_params(
                                            "session-recap must be default, on or off",
                                        ),
                                    ));
                                };
                                // acpmux's own switch: answered here, Claude Code is not asked.
                                *self.recap.lock().await = choice;
                                Outbound::Reply(Message::ok(
                                    id.clone(),
                                    json!({"configOptions": self.config_options_value().await}),
                                ))
                            }
                            other => Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params(format!("unknown config option {other}")),
                            )),
                        }
                    }
                    method::SESSION_SET_MODEL => {
                        let val = p.get("modelId").and_then(Value::as_str).unwrap_or("default");
                        let val = super::model_id(val);
                        self.pending
                            .lock()
                            .await
                            .insert(id.to_string(), Pending::Control(Setting::Model, val.clone()));
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("ctl-{}", id), "request": {"subtype": "set_model", "model": val}}),
                        ])
                    }
                    STOP_TASK => {
                        let task = p.get("taskId").and_then(Value::as_str).unwrap_or("");
                        if task.is_empty() {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("taskId is required"),
                            ));
                        }
                        self.pending.lock().await.insert(id.to_string(), Pending::StopTask);
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("stop-{}", id), "request": {"subtype": "stop_task", "task_id": task}}),
                        ])
                    }
                    BACKGROUND_TASKS => {
                        let tool = p.get("toolCallId").and_then(Value::as_str);
                        let tool = tool.filter(|t| !t.is_empty());
                        // The foreground shells it may move are the person's once they
                        // move (`inbound.rs` `origin`), unless acpmux moves them on its own
                        // (`auto`, `hub/auto_background.rs`): those stay `auto_backgrounded`.
                        let auto = p.get("auto") == Some(&Value::Bool(true));
                        let mut asked = Vec::new();
                        for (call, shell) in self.background_shells.lock().await.iter_mut() {
                            if !auto && !shell.background && tool.is_none_or(|t| t == call) {
                                shell.asked = true;
                                asked.push(call.clone());
                            }
                        }
                        // The hub stops waiting after `timeoutMs`, and the marks go then
                        // (`end_background_asks`); without one, at the turn's end.
                        let wait = p.get("timeoutMs").and_then(Value::as_u64);
                        let deadline = wait.and_then(|ms| {
                            std::time::Instant::now()
                                .checked_add(std::time::Duration::from_millis(ms))
                        });
                        {
                            let mut pending = self.pending.lock().await;
                            pending.insert(id.to_string(), Pending::Background(asked, deadline));
                            self.has_background_asks.store(true, Ordering::Release);
                        }
                        let mut request = json!({"subtype": "background_tasks"});
                        if let Some(tool) = tool {
                            request.set("tool_use_id", json!(tool));
                        }
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("bg-{}", id), "request": request}),
                        ])
                    }
                    FOREGROUND_WORK => {
                        Outbound::Reply(Message::ok(id.clone(), self.foreground_work().await))
                    }
                    MCP_RECONNECT => {
                        let server = p.get("server").and_then(Value::as_str).unwrap_or("");
                        if server.is_empty() {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("server is required"),
                            ));
                        }
                        // Nothing kept here: its answer carries the ACP id (`mcp-<id>`), so an
                        // answer that never comes leaves nothing behind (the hub gives up on it).
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("mcp-{}", id), "request": {"subtype": "mcp_reconnect", "serverName": server}}),
                        ])
                    }
                    MCP_STATUS => Outbound::Lines(vec![
                        json!({"type": "control_request", "request_id": format!("mst-{}", id), "request": {"subtype": "mcp_status"}}),
                    ]),
                    MCP_SET_SERVERS => {
                        let Some(servers) = p.get("servers").filter(|s| s.is_object()) else {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("servers (an object) is required"),
                            ));
                        };
                        if self.in_turn.load(Ordering::SeqCst) {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::new(-32000, "a turn is running")
                                    .with_data(json!({"reason": MCP_SWAP_BUSY})),
                            ));
                        }
                        // As `MCP_RECONNECT`: the answer carries the ACP id (`mset-<id>`).
                        Outbound::Lines(vec![
                            json!({"type": "control_request", "request_id": format!("mset-{}", id), "request": {"subtype": "mcp_set_servers", "servers": servers}}),
                        ])
                    }
                    SIDE_QUESTION => {
                        // Check at the writer as well as the hub: the main turn
                        // may have ended after the hub selected the native path.
                        if !self.in_turn.load(Ordering::SeqCst) {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::method_not_found(SIDE_QUESTION),
                            ));
                        }
                        let Some(question) = p
                            .get("question")
                            .and_then(Value::as_str)
                            .filter(|q| !q.trim().is_empty())
                        else {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("question is required"),
                            ));
                        };
                        let history = match p.get("history") {
                            None | Some(Value::Null) => Value::Null,
                            Some(Value::Array(history)) => Value::Array(history.clone()),
                            Some(_) => {
                                return Outbound::Reply(Message::err(
                                    id.clone(),
                                    RpcError::invalid_params("history must be an array"),
                                ));
                            }
                        };
                        self.pending.lock().await.insert(id.to_string(), Pending::SideQuestion);
                        let mut request = json!({"subtype": "side_question", "question": question});
                        if !history.is_null() {
                            request.set("history", history);
                        }
                        Outbound::Lines(vec![json!({
                            "type": "control_request",
                            "request_id": format!("side-{}", id),
                            "request": request,
                        })])
                    }
                    RECAP => {
                        // Only between turns: a recap asked while a turn runs would describe
                        // work still under way, and the hub asks only an idle chat.
                        if self.in_turn.load(Ordering::SeqCst) {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("a turn is running"),
                            ));
                        }
                        // Answered like a side question (`side-` in `inbound.rs`).
                        self.pending.lock().await.insert(id.to_string(), Pending::SideQuestion);
                        Outbound::Lines(vec![json!({
                            "type": "control_request",
                            "request_id": format!("side-{}", id),
                            "request": {"subtype": "side_question", "question": RECAP_PROMPT},
                        })])
                    }
                    WARM => {
                        // Only on an idle process: a pooled agent no chat has taken yet.
                        if self.in_turn.load(Ordering::SeqCst) {
                            return Outbound::Reply(Message::err(
                                id.clone(),
                                RpcError::invalid_params("a turn is running"),
                            ));
                        }
                        self.pending.lock().await.insert(id.to_string(), Pending::SideQuestion);
                        Outbound::Lines(vec![json!({
                            "type": "control_request",
                            "request_id": format!("side-{}", id),
                            "request": {"subtype": "side_question", "question": WARM_QUESTION},
                        })])
                    }
                    RENAME => self.rename(id, p).await,
                    method::MUX_SUBAGENT_STOP => self.subagent_stop(id, p).await,
                    method::MUX_STEER_WITHDRAW => self.withdraw_steer(id, p).await,
                    // Send now on a steer Claude Code has not read: its step stops, so it
                    // reads the steer; with none waiting, or while a foreground subagent runs
                    // (`interrupt_ends_work`), nothing stops.
                    //
                    // acpmux's own watchdog (`by: STEP_BY_WATCHDOG`; the urgent-steer watcher,
                    // removed by #75529) stops only a step waiting on the model: Claude Code answers
                    // an interrupt during a tool call with "The user doesn't want to proceed ...
                    // STOP", the person's refusal, for a stop no person made (2026-12-01 06:20Z: a Bash
                    // call cut 2 minutes in, then "You stopped after 4m 39s"). That steer waits for
                    // the call's result, where Claude Code reads it anyway.
                    method::MUX_STEP_NOW => {
                        let by = (p.get("by").and_then(Value::as_str) == Some(STEP_BY_WATCHDOG))
                            .then_some(STEP_BY_WATCHDOG);
                        if !self.in_turn.load(Ordering::SeqCst)
                            || self.steers.lock().await.is_empty()
                        {
                            return Outbound::Reply(Message::ok(
                                id.clone(),
                                json!({"interrupted": false}),
                            ));
                        }
                        // A foreground subagent would die with the step: nothing stops, and the
                        // answer says why (`held: "foreground_work"`), so the hub moves that work to
                        // the background instead and the steer is read at once (`hub/queue_edit.rs`
                        // `step_now`).
                        if self.interrupt_ends_work().await {
                            return Outbound::Reply(Message::ok(
                                id.clone(),
                                json!({"interrupted": false, "held": "foreground_work"}),
                            ));
                        }
                        if by.is_some() && self.open_call().await {
                            return Outbound::Reply(Message::ok(
                                id.clone(),
                                json!({"interrupted": false, "held": "tool_running"}),
                            ));
                        }
                        // An agent's or acpmux's steer (a blocker's notice unread past
                        // the urgent-steer watcher #75529 removed, or Send now on another session's
                        // message): Claude Code answers the stopped step as a person's "STOP ...
                        // wait for the user", so a line after it says no one asked for the stop.
                        // Only the person's own words go without it (`PERSON_STEER_NOW`). Leo,
                        // 2026-12-01: "this is false stop attribution".
                        let persons = p
                            .pointer(&format!("/_meta/{}", super::PERSON_STEER_NOW))
                            .and_then(Value::as_bool)
                            == Some(true);
                        let mut lines = Vec::new();
                        if !persons {
                            lines.push(super::steer_batch::step_stopped_line());
                        }
                        lines.push(self.step_interrupt(Some(id)));
                        *self.step_by.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                            by;
                        Outbound::Lines(lines)
                    }
                    method::SESSION_FORK => {
                        // Forking needs a new process (--fork-session); the hub does that.
                        Outbound::Reply(Message::err(
                            id.clone(),
                            RpcError::new(-32002, "fork is handled by respawn"),
                        ))
                    }
                    other => {
                        Outbound::Reply(Message::err(id.clone(), RpcError::method_not_found(other)))
                    }
                }
            }
            Message::Notification { method: m, params, .. } => {
                if m == method::SESSION_CANCEL {
                    self.cancelled.store(true, Ordering::SeqCst);
                    if self.is_compacting()
                        || params
                            .as_ref()
                            .and_then(|p| p.pointer("/_meta/acpmux/compactionCancelled"))
                            == Some(&Value::Bool(true))
                    {
                        self.cancelled_compaction.store(true, Ordering::SeqCst);
                        self.fence_compaction_metadata();
                    }
                    let n = self.next_control.fetch_add(1, Ordering::SeqCst);
                    Outbound::Lines(vec![
                        json!({"type": "control_request", "request_id": format!("int-{n}"), "request": {"subtype": "interrupt"}}),
                    ])
                } else {
                    Outbound::Lines(vec![])
                }
            }
            Message::Response { id, result, error } => {
                // The hub answered the policy gate about a tool call (`policy_gate.rs`).
                if let Some(reply) = self.gate_answer(id, result.as_ref(), error.is_some()).await {
                    return Outbound::Lines(vec![reply]);
                }
                // The hub answered a permission request we raised.
                // The request and its form (an elicitation's) are taken under
                // the request map's lock, as a withdrawal takes them
                // (`elicitation.rs` cancel_control_request): one of the two wins,
                // and a withdrawn form never falls through to a tool reply.
                let (ctl_id, form) = {
                    let mut out = self.control_out.lock().await;
                    let ctl = out.iter().find(|(_, v)| **v == *id).map(|(k, _)| k.clone());
                    let Some(ctl_id) = ctl else { return Outbound::Lines(vec![]) };
                    out.remove(&ctl_id);
                    let form = self.elicitations.lock().await.remove(&ctl_id);
                    (ctl_id, form)
                };
                if let Some(form) = form {
                    let reply =
                        super::elicitation::reply(&ctl_id, &form, result.as_ref(), error.is_some());
                    return Outbound::Lines(vec![reply]);
                }
                let suggested = self.suggestions.lock().await.remove(&ctl_id);
                let asked = self.inputs.lock().await.remove(&ctl_id);
                let outcome =
                    result.as_ref().and_then(|r| r.get("outcome")).cloned().unwrap_or(Value::Null);
                let selected = outcome.get("optionId").and_then(Value::as_str).unwrap_or("");
                // Only the allow options we advertised grant the tool; a
                // missing, rejected, or unknown option denies it.
                let allowed = error.is_none()
                    && outcome.get("outcome").and_then(Value::as_str) != Some("cancelled")
                    && matches!(selected, "allow_once" | "allow_always");
                let response = if !allowed {
                    json!({"behavior": "deny", "message": "The user rejected this action."})
                } else {
                    // allow / allow_always: pass the input back, as the hub
                    // answered it (AskUserQuestion) or else as Claude sent it.
                    // Claude Code refuses an allow without `updatedInput`
                    // (its reply schema: allow + updatedInput, or deny +
                    // message), so it is always there.
                    let updated = result
                        .as_ref()
                        .and_then(|r| r.pointer("/_meta/updatedInput"))
                        .filter(|v| v.is_object())
                        .cloned()
                        .or(asked.filter(Value::is_object))
                        .unwrap_or_else(|| json!({}));
                    let mut allow = json!({"behavior": "allow", "updatedInput": updated});
                    // "Allow for this session": Claude keeps the rules it
                    // suggested, for this session only (a suggestion may
                    // name a settings file; the option promises no more
                    // than the session), so it stops asking for the same
                    // call. Without this it asked again, like Allow once.
                    if selected == "allow_always"
                        && let Some(rules) = suggested
                    {
                        allow.set("updatedPermissions", rules);
                    }
                    allow
                };
                Outbound::Lines(vec![
                    json!({"type": "control_response", "response": {"subtype": "success", "request_id": ctl_id, "response": response}}),
                ])
            }
        }
    }

    /// Whether Claude Code's `interrupt` would end more than the current step: a foreground
    /// subagent (an Agent call the step waits on) dies with it, so Send now never writes it while
    /// one runs, and the steer is read at the next tool boundary instead. Background subagents
    /// and background shells do not count: `initialize` declares `perTaskStopAffordance`
    /// (`initialize_request`), with which Claude Code's interrupt "spares running background
    /// agents/workflows (Stop only aborts the turn)". Counting them (cosmic-gray, 2026-10-21, before
    /// that declaration) made Send now stop nothing in a coordinator whose helpers always run, and
    /// the person's message sat unread behind its tool steps (Leo, 2026-11-21: "They have tons of
    /// helpers and they're not really responding to my messages").
    pub(super) async fn interrupt_ends_work(&self) -> bool {
        let background: HashSet<String> = self.background_subagents.lock().await.clone();
        self.subagents.lock().await.keys().any(|tool| !background.contains(tool))
    }

    /// Yield a single live step for a correction. Stop's sticky
    /// cancellation would also withdraw a steer already sent to Claude.
    pub async fn yield_text_step(&self, write: impl FnOnce(&Value) -> bool) -> Option<Value> {
        if !self.in_turn.load(Ordering::SeqCst)
            || self.prompt_echo.lock().await.is_some()
            || self.prompt_queued.load(Ordering::SeqCst)
            || self.unread_carry().await
            || self.holding().is_some()
            || self.cancelled.load(Ordering::SeqCst)
            || self.step_stopped.load(Ordering::SeqCst)
            || self.is_compacting()
            || self.interrupt_ends_work().await
            || self.open_call().await
        {
            return None;
        }
        let line = self.interrupt_line(None);
        if !write(&line) {
            return None;
        }
        self.note_step_interrupt();
        Some(line)
    }

    /// The interrupt that stops Claude Code's current step for a steer sent now: unlike a Stop
    /// it leaves `cancelled` unset, and the stopped step's result ends the turn and carries the
    /// steer, which runs as a turn of its own (`carry.rs`). Its ack answers `answer`
    /// (`MUX_STEP_NOW`), when one waits for it.
    pub(super) fn step_interrupt(&self, answer: Option<&Id>) -> Value {
        self.note_step_interrupt();
        self.interrupt_line(answer)
    }

    fn note_step_interrupt(&self) {
        self.step_stopped.store(true, Ordering::SeqCst);
        // A person's stop unless the caller names acpmux after this (`MUX_STEP_NOW`'s `by`).
        *self.step_by.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }

    fn interrupt_line(&self, answer: Option<&Id>) -> Value {
        let request_id = match answer {
            Some(id) => format!("now-{id}"),
            None => format!("int-{}", self.next_control.fetch_add(1, Ordering::SeqCst)),
        };
        json!({"type": "control_request", "request_id": request_id, "request": {"subtype": "interrupt"}})
    }
}

/// An ACP `resource` or `resource_link` block as prompt text, so embedded
/// context reaches Claude instead of an empty string. A `file://` URI also
/// names its decoded path: the URI is percent-encoded (`Application%20Support`),
/// and Claude's tools open paths.
fn resource_text(b: &Value) -> String {
    let r = b.get("resource").unwrap_or(b);
    let uri = r.get("uri").and_then(Value::as_str).unwrap_or("");
    let path = url::Url::parse(uri)
        .ok()
        .filter(|url| url.scheme() == "file")
        .and_then(|url| url.to_file_path().ok())
        .map(|path| format!(" path=\"{}\"", path.display().to_string().replace('"', "&quot;")))
        .unwrap_or_default();
    match r.get("text").and_then(Value::as_str) {
        Some(text) => format!("<resource uri=\"{uri}\"{path}>\n{text}\n</resource>"),
        None => format!("<resource uri=\"{uri}\"{path} />"),
    }
}

/// Claude Code's `initialize` control request.
///
/// `perTaskStopAffordance` says this client stops background tasks one by one (a background
/// process's kill, `_acpmux/process/kill`, and a subagent's stop, `_acpmux/subagent_stop`, both
/// Claude Code's `stop_task`). Without it Claude Code's headless `interrupt` (what Stop sends)
/// also kills every running background shell and background subagent, and marks each subagent
/// stopped by the user so it is never resumed. With it the interrupt stops only the turn, as Esc
/// does in the CLI, and background work runs on and reports when it ends (Leo, 2026-10-31:
/// "WELL THAT STOP BUTTON STOPPED LITERALLY EVERYTHING").
///
/// `promptSuggestions` asks for a predicted next prompt after each turn (`prompt_suggestions.rs`).
/// The ACP `initialize` answer, the same for every Claude Code and given before
/// it boots: its version is unknown then (nothing reads it), and its commands
/// come as an update once it answers `init-*`.
pub(super) fn initialize_answer() -> Value {
    json!({
        "protocolVersion": 1,
        "agentInfo": {"name": AGENT_NAME, "title": "Claude Code", "version": null, "_meta": {"acpmux": {"toolGate": cfg!(unix)}}},
        "agentCapabilities": {"loadSession": true, "promptCapabilities": {"image": true, "embeddedContext": true}, "sessionCapabilities": {"fork": {}, "list": {}, "close": {}}},
        "authMethods": [],
        "_meta": {"steering": {"supported": true}}
    })
}

pub fn initialize_request(suggestions: bool) -> Value {
    let mut request = json!({
        "subtype": "initialize",
        "hooks": {},
        "supportedDialogKinds": ["ask_user_question", "exit_plan_mode", "permission"],
        "perTaskStopAffordance": true,
    });
    // The policy gate is its own matcher: its own timeout, and a failure blocks the call
    // (`policy_gate.rs`).
    #[cfg(unix)]
    request.set(
        "hooks",
        json!({"PreToolUse": [{
            "matcher": "*", "hookCallbackIds": [super::hook_callback::SYNC_CALLBACK],
            "timeout": super::hook_callback::SYNC_TIMEOUT_S
        }, {
            "matcher": "*", "hookCallbackIds": [super::policy_gate::GATE_CALLBACK],
            "timeout": super::policy_gate::GATE_TIMEOUT_S, "onFailure": "block"
        }]}),
    );
    // Harness magic `dedupe` (`dedupe.rs`): no `onFailure`, so a callback that fails lets the call
    // run.
    #[cfg(unix)]
    if super::dedupe::enabled()
        && let Some(hooks) = request.pointer_mut("/hooks/PreToolUse").and_then(Value::as_array_mut)
    {
        hooks.push(json!({
            "matcher": super::dedupe::DEDUPE_MATCHER,
            "hookCallbackIds": [super::dedupe::DEDUPE_CALLBACK],
            "timeout": super::dedupe::DEDUPE_TIMEOUT_S,
        }));
    }
    // Harness magic `pathRules` (`path_rules.rs`): after the call, so it never holds one up.
    if super::path_rules::enabled() {
        let entry = json!({
            "matcher": super::path_rules::PATH_RULES_MATCHER,
            "hookCallbackIds": [super::path_rules::PATH_RULES_CALLBACK],
            "timeout": super::path_rules::PATH_RULES_TIMEOUT_S,
        });
        match request.pointer_mut("/hooks/PostToolUse").and_then(Value::as_array_mut) {
            Some(hooks) => hooks.push(entry),
            None => request.set_path(&["hooks", "PostToolUse"], json!([entry])),
        }
    }
    // Harness magic `dirRules` (`dir_rules.rs`): a directory's rules after the first call that
    // touches it.
    if super::dir_rules::enabled() {
        let entry = json!({
            "matcher": super::dir_rules::DIR_RULES_MATCHER,
            "hookCallbackIds": [super::dir_rules::DIR_RULES_CALLBACK],
            "timeout": super::dir_rules::DIR_RULES_TIMEOUT_S,
        });
        if let Some(hooks) = request.pointer_mut("/hooks/PostToolUse").and_then(Value::as_array_mut)
        {
            hooks.push(entry);
        } else {
            request.set_path(&["hooks", "PostToolUse"], json!([entry]));
        }
    }
    if suggestions {
        request.set("promptSuggestions", json!(true));
    }
    request
}
