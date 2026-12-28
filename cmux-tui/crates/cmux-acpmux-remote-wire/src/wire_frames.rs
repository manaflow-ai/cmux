//! Incoming JSON-RPC page frame dispatch (`Wire::dispatch_raw`) for the remote chat wire.

use crate::json_emit;
use crate::json_fast::{self, JsonKind};
use crate::parse;
use crate::wire::{
    BTW_REFUSED, Effect, FORK_METHOD, HOME_CHOSEN_PARAM, Id, Kind, LOGIN_REFUSED, SIDE_CHAT_METHOD,
    Wire, initialized,
};
use serde_json::{Map, Value, json};
use std::borrow::Cow;

impl Wire {
    // MARK: Frames

    pub(crate) fn dispatch_raw(
        &mut self,
        fx: &mut Vec<Effect>,
        id: Id,
        method: &str,
        params_raw: Option<&str>,
    ) {
        match method {
            "initialize" => self.initialize(fx, id),
            "_acpmux/status" => self.reply_raw(fx, &id, r#"{"peers":[]}"#),
            "session/cancel" => {
                if self.read_only {
                    return self.refuse_read_only(fx, &id, method);
                }
                self.call(fx, Kind::Unit(id), "cancel", Value::Object(Map::new()), false);
            }
            "_acpmux/detach" => {
                self.call(fx, Kind::Unit(id), "detach", Value::Object(Map::new()), false);
            }
            "_acpmux/typing" => self.handle_typing(fx, id, params_raw),
            "_acpmux/view" => self.handle_view(fx, id, params_raw),
            "_acpmux/watch" if !self.has_client => self.reply_raw(fx, &id, r#"{"sessions":[]}"#),
            "_acpmux/watch" | "_acpmux/attach" | "_acpmux/events" => {
                let watch = method == "_acpmux/watch";
                let (sid, page_val) = parse::page_and_session_from_raw(params_raw, watch);
                if !watch && !sid.as_deref().is_some_and(|s| self.names_str(s)) {
                    return self.refuse(fx, &id, method);
                }
                let mut args = Map::new();
                args.insert("page".to_owned(), page_val);
                let page = Value::Object(args);
                match method {
                    "_acpmux/events" => self.call(fx, Kind::Events(id), "events", page, false),
                    _ => self.call(fx, Kind::Attach { id, watch }, "attach", page, false),
                }
            }
            "link.inspect" => self.handle_link_inspect(fx, &id, params_raw),
            "_acpmux/queue_approve" | "_acpmux/queue_decline" => {
                self.handle_queue_action(fx, id, method, params_raw);
            }
            "image.load" => {
                let src = params_raw.and_then(|r| json_fast::extract_string_field(r, "src"));
                let Some(path) = src.as_deref().and_then(parse::remote_image_path) else {
                    return self.refuse(fx, &id, method);
                };
                // The bytes are read by the daemon attached to the chat's host, never from this Mac.
                let mut args = Map::new();
                args.insert("path".to_owned(), Value::String(path));
                self.call(fx, Kind::Image(id), "media", Value::Object(args), false);
            }
            "session/set_model" | "session/set_mode" | "session/set_config_option" => {
                self.handle_setting(fx, id, method, params_raw);
            }
            "_acpmux/context" => {
                if self.read_only {
                    return self.refuse_read_only(fx, &id, method);
                }
                let sid = params_raw.and_then(|r| json_fast::extract_string_field(r, "sessionId"));
                if !sid.as_deref().is_some_and(|s| self.names_str(s)) {
                    return self.refuse(fx, &id, method);
                }
                self.call(fx, Kind::Plain(id), "context", Value::Object(Map::new()), false);
            }
            "_acpmux/context_override" => self.handle_context_override(fx, id, params_raw),
            "_acpmux/btw" => self.handle_btw(fx, id, params_raw),
            "session/prompt" => {
                if self.read_only {
                    return self.refuse_read_only(fx, &id, "session/prompt");
                }
                let params = parse_params_map(params_raw);
                self.prompt(fx, id, params);
            }
            "session/new" => {
                let params = parse_params_map(params_raw);
                self.start_chat(fx, id, &params);
            }
            "acp.trust.get" | "acp.trust.set" => {
                let params = parse_params_map(params_raw);
                let sid = params.get("sessionId");
                let level = params.get("level").and_then(Value::as_str);
                let cwd = params.get("cwd").and_then(Value::as_str).filter(|c| c.starts_with('/'));
                let (true, Some(cwd)) = (self.cfg.trust && (sid.is_none() || self.names(sid)), cwd)
                else {
                    return self.refuse(fx, &id, method);
                };
                if (method == "acp.trust.get") != level.is_none() {
                    return self.refuse(fx, &id, method);
                }
                let home_chosen =
                    params.get(HOME_CHOSEN_PARAM).and_then(Value::as_str) == Some("true");
                let task = self.task(Kind::Plain(id), false);
                fx.push(Effect::Trust {
                    task,
                    cwd: cwd.to_owned(),
                    level: level.map(str::to_owned),
                    home_chosen,
                });
            }
            "_acpmux/agent_login/start"
            | "_acpmux/agent_login/finish"
            | "_acpmux/agent_login/api_key"
            | "_acpmux/agent_login/cancel" => {
                let params = parse_params_map(params_raw);
                self.agent_login(fx, id, method, &params);
            }
            SIDE_CHAT_METHOD => {
                let params = parse_params_map(params_raw);
                self.side_chat(fx, id, &params);
            }
            FORK_METHOD => {
                let params = parse_params_map(params_raw);
                self.fork(fx, id, &params);
            }
            "_acpmux/permission_respond" => {
                if self.read_only {
                    return self.refuse_read_only(fx, &id, method);
                }
                let params = parse_params_map(params_raw);
                let sid = params.get("sessionId");
                let permission = params.get("permissionId").and_then(Value::as_str);
                let option = params.get("optionId").and_then(Value::as_str);
                let (Some(permission), Some(option)) = (permission, option) else {
                    return self.refuse(fx, &id, method);
                };
                if !self.names(sid) {
                    return self.refuse(fx, &id, method);
                }
                // The decision proof the host added (never the page): acpmux on that machine decides.
                let decision = params.get("_meta").and_then(|m| m.get("acpmux"));
                let proof = |key: &str| decision.and_then(|d| d.get(key)).and_then(Value::as_str);
                // A question's answers and annotations go along unchanged: that machine's acpmux
                // checks them and the proof over them.
                let raw =
                    |key: &str| params.get(key).filter(|v| !v.is_null()).map(Value::to_string);
                let args = json!({
                    "id": permission, "option": option, "answers": raw("answers"), "annotations": raw("annotations"),
                    "decision_nonce": proof("decisionNonce"), "person_decision": proof("personDecision"),
                });
                self.call(fx, Kind::Unit(id), "permission", args, false);
            }
            _ => self.refuse(fx, &id, method),
        }
    }

    fn handle_typing(&mut self, fx: &mut Vec<Effect>, id: Id, params_raw: Option<&str>) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, "_acpmux/typing");
        }
        let mut sid: Option<Cow<'_, str>> = None;
        let mut on: Option<bool> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "on" => {
                    on = match field.kind {
                        JsonKind::Bool(b) => Some(b),
                        _ => None,
                    };
                }
                _ => {}
            });
        }
        let Some(on) = on.filter(|_| sid.as_deref().is_some_and(|s| self.names_str(s))) else {
            return self.refuse(fx, &id, "_acpmux/typing");
        };
        let mut args = Map::new();
        args.insert("on".to_owned(), Value::Bool(on));
        self.call(fx, Kind::Unit(id), "typing", Value::Object(args), false);
    }

    fn handle_view(&mut self, fx: &mut Vec<Effect>, id: Id, params_raw: Option<&str>) {
        let mut sid: Option<Cow<'_, str>> = None;
        let mut visible: Option<bool> = None;
        let mut attending: Option<bool> = None;
        let mut seen_seq: Option<u64> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "visible" => {
                    visible = match field.kind {
                        JsonKind::Bool(b) => Some(b),
                        _ => None,
                    };
                }
                "attending" => {
                    attending = match field.kind {
                        JsonKind::Bool(b) => Some(b),
                        _ => None,
                    };
                }
                "seenSeq" => {
                    seen_seq = (field.kind == JsonKind::Number)
                        .then(|| json_fast::parse_uint_raw(field.raw))
                        .flatten();
                }
                _ => {}
            });
        }
        let Some(visible) = visible.filter(|_| sid.as_deref().is_some_and(|s| self.names_str(s)))
        else {
            return self.refuse(fx, &id, "_acpmux/view");
        };
        let mut args = Map::new();
        args.insert("attending".to_owned(), attending.map_or(Value::Null, Value::Bool));
        args.insert("seen_seq".to_owned(), seen_seq.map_or(Value::Null, Value::from));
        args.insert("visible".to_owned(), Value::Bool(visible));
        self.call(fx, Kind::Unit(id), "view", Value::Object(args), false);
    }

    fn handle_queue_action(
        &mut self,
        fx: &mut Vec<Effect>,
        id: Id,
        method: &str,
        params_raw: Option<&str>,
    ) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, method);
        }
        let mut sid: Option<Cow<'_, str>> = None;
        let mut prompt_id: Option<Cow<'_, str>> = None;
        let mut turn_id: Option<Cow<'_, str>> = None;
        let mut revision: Option<u64> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "promptId" => {
                    prompt_id = json_fast::decode_field_string(field).filter(|p| !p.is_empty());
                }
                "turnId" => turn_id = json_fast::decode_field_string(field),
                "revision" => {
                    revision = (field.kind == JsonKind::Number)
                        .then(|| json_fast::parse_uint_raw(field.raw))
                        .flatten();
                }
                _ => {}
            });
        }
        let Some(prompt_id) =
            prompt_id.filter(|_| sid.as_deref().is_some_and(|s| self.names_str(s)))
        else {
            return self.refuse(fx, &id, method);
        };
        if method == "_acpmux/queue_decline" {
            let mut args = Map::new();
            args.insert("prompt_id".to_owned(), Value::String(prompt_id.into_owned()));
            return self.call(fx, Kind::Plain(id), "queue_decline", Value::Object(args), false);
        }
        let (Some(turn), Some(revision)) = (turn_id, revision) else {
            return self.refuse(fx, &id, method);
        };
        let mut args = Map::new();
        args.insert("prompt_id".to_owned(), Value::String(prompt_id.into_owned()));
        args.insert("revision".to_owned(), Value::from(revision));
        args.insert("turn_id".to_owned(), Value::String(turn.into_owned()));
        self.call(fx, Kind::Plain(id), "queue_approve", Value::Object(args), false);
    }

    fn handle_setting(
        &mut self,
        fx: &mut Vec<Effect>,
        id: Id,
        method: &str,
        params_raw: Option<&str>,
    ) {
        // The person's pick (the host checked its gesture and full-access rule): that
        // machine's daemon sends it to acpmux on this chat's session only.
        if self.read_only {
            return self.refuse_read_only(fx, &id, method);
        }
        let mut sid: Option<Cow<'_, str>> = None;
        let mut model_id: Option<Cow<'_, str>> = None;
        let mut mode_id: Option<Cow<'_, str>> = None;
        let mut config_id: Option<Cow<'_, str>> = None;
        let mut value: Option<Cow<'_, str>> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "modelId" => {
                    model_id = json_fast::decode_field_string(field).filter(|s| !s.is_empty());
                }
                "modeId" => {
                    mode_id = json_fast::decode_field_string(field).filter(|s| !s.is_empty());
                }
                "configId" => {
                    config_id = json_fast::decode_field_string(field).filter(|s| !s.is_empty());
                }
                "value" => {
                    value = json_fast::decode_field_string(field).filter(|s| !s.is_empty());
                }
                _ => {}
            });
        }
        if !sid.as_deref().is_some_and(|s| self.names_str(s)) {
            return self.refuse(fx, &id, method);
        }
        let (verb, args) = match method {
            "session/set_model" => {
                let Some(m) = model_id else { return self.refuse(fx, &id, method) };
                let mut map = Map::new();
                map.insert("model_id".to_owned(), Value::String(m.into_owned()));
                ("set_model", Value::Object(map))
            }
            "session/set_mode" => {
                let Some(m) = mode_id else { return self.refuse(fx, &id, method) };
                let mut map = Map::new();
                map.insert("mode_id".to_owned(), Value::String(m.into_owned()));
                ("set_mode", Value::Object(map))
            }
            _ => {
                let (Some(c), Some(v)) = (config_id, value) else {
                    return self.refuse(fx, &id, method);
                };
                let mut map = Map::new();
                map.insert("id".to_owned(), Value::String(c.into_owned()));
                map.insert("value".to_owned(), Value::String(v.into_owned()));
                ("set_config", Value::Object(map))
            }
        };
        self.call(fx, Kind::Plain(id), verb, args, true);
    }

    fn handle_context_override(&mut self, fx: &mut Vec<Effect>, id: Id, params_raw: Option<&str>) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, "_acpmux/context_override");
        }
        let mut sid: Option<Cow<'_, str>> = None;
        let mut scope: Option<Cow<'_, str>> = None;
        let mut text_ok = true;
        let mut text_val: Option<Cow<'_, str>> = None;
        let mut part_ok = true;
        let mut part_val: Option<Cow<'_, str>> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "scope" => scope = json_fast::decode_field_string(field),
                "text" => match field.kind {
                    JsonKind::Null => {
                        text_ok = true;
                        text_val = None;
                    }
                    JsonKind::String { has_escape } => {
                        text_ok = true;
                        text_val = json_fast::decode_json_string(field.raw, has_escape);
                    }
                    _ => {
                        text_ok = false;
                        text_val = None;
                    }
                },
                "partId" => match field.kind {
                    JsonKind::Null => {
                        part_ok = true;
                        part_val = None;
                    }
                    JsonKind::String { has_escape } => {
                        part_ok = true;
                        part_val = json_fast::decode_json_string(field.raw, has_escape);
                    }
                    _ => {
                        part_ok = false;
                        part_val = None;
                    }
                },
                _ => {}
            });
        }
        let Some(scope) = scope
            .filter(|_| sid.as_deref().is_some_and(|s| self.names_str(s)) && text_ok && part_ok)
        else {
            return self.refuse(fx, &id, "_acpmux/context_override");
        };
        // The daemon pins the project directory from the attached session, never the page.
        let mut args = Map::new();
        args.insert(
            "part_id".to_owned(),
            part_val.map_or(Value::Null, |v| Value::String(v.into_owned())),
        );
        args.insert("scope".to_owned(), Value::String(scope.into_owned()));
        args.insert(
            "text".to_owned(),
            text_val.map_or(Value::Null, |v| Value::String(v.into_owned())),
        );
        self.call(fx, Kind::Plain(id), "context_override", Value::Object(args), true);
    }

    fn handle_btw(&mut self, fx: &mut Vec<Effect>, id: Id, params_raw: Option<&str>) {
        // `/btw <question>` on this chat, answered inline on its machine; a side session to
        // open beside the chat (no `inline`) has no pane here, so only the inline form is served.
        if self.read_only {
            return self.refuse_read_only(fx, &id, "_acpmux/btw");
        }
        let mut sid: Option<Cow<'_, str>> = None;
        let mut question: Option<Cow<'_, str>> = None;
        let mut inline = false;
        let mut model_absent = true;
        let mut target_absent = true;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
                "sessionId" => sid = json_fast::decode_field_string(field),
                "question" => {
                    question =
                        json_fast::decode_field_string(field).filter(|q| !q.trim().is_empty());
                }
                "inline" => inline = field.kind == JsonKind::Bool(true),
                "model" => model_absent = field.kind == JsonKind::Null,
                "targetHarness" => target_absent = field.kind == JsonKind::Null,
                _ => {}
            });
        }
        // A guest's second opinion (`targetHarness`) needs another harness the daemon's
        // verb never starts: refused, not answered by this chat's own harness.
        let served = sid.as_deref().is_some_and(|s| self.names_str(s))
            && inline
            && model_absent
            && target_absent
            && self.has_client;
        let Some(question) = question.filter(|_| served) else {
            return self.refuse(fx, &id, "_acpmux/btw");
        };
        let kind = Kind::Login { id, code: BTW_REFUSED, what: "side question", finish: false };
        let mut args = Map::new();
        args.insert("question".to_owned(), Value::String(question.into_owned()));
        self.call(fx, kind, "btw", Value::Object(args), false);
    }

    fn handle_link_inspect(&mut self, fx: &mut Vec<Effect>, id: &Id, params_raw: Option<&str>) {
        // Remote paths are classified by the host that owns the chat. Image paths are
        // deliberately marked readable so the reply starts `image.load`; ordinary path
        // chips stay outside this machine's roots.
        if id.is_none() {
            return;
        }
        let mut paths_arr_raw: Option<&str> = None;
        if let Some(raw) = params_raw {
            let _ = json_fast::visit_top_level_object(raw, |key, field| {
                if key == "paths" {
                    paths_arr_raw = (field.kind == JsonKind::Array).then_some(field.raw);
                }
            });
        }
        let mut items = paths_arr_raw.and_then(json_fast::parse_string_array).unwrap_or_default();
        if items.len() > 1 {
            items.sort_unstable();
            items.dedup();
        }
        const TAIL: &str = r#"},"policy":{"clickFreeImageHosts":[],"outsideRoots":"text","remoteImages":"always"},"sites":{}}}"#;
        let est = 40usize
            .saturating_add(id.approx_len())
            .saturating_add(TAIL.len())
            .saturating_add(items.len().saturating_mul(56));
        let mut frame = String::with_capacity(est);
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(r#","result":{"paths":{"#);
        for (idx, path) in items.iter().enumerate() {
            if idx > 0 {
                frame.push(',');
            }
            json_emit::push_json_str(&mut frame, path);
            if parse::is_remote_image_path(path) {
                frame.push_str(r#":{"folder":false,"place":"root"}"#);
            } else {
                frame.push_str(r#":{"folder":false,"place":"outside"}"#);
            }
        }
        frame.push_str(TAIL);
        self.emit(fx, frame);
    }

    fn initialize(&mut self, fx: &mut Vec<Effect>, id: Id) {
        // `acp.trust.set` listed: the person answers the folder question here (acpmux never
        // lists it, so a remote browser's page still cannot).
        let extensions = if self.cfg.trust { vec!["acp.trust.set"] } else { Vec::new() };
        // A new chat has no client yet: its machine's daemon read stands in (`serves_login`).
        if !self.cfg.owner_cloud && !self.has_client {
            let result = initialized(
                &extensions,
                false,
                self.cfg.serves_login,
                self.cfg.serves_side,
                self.cfg.serves_fork,
                self.cfg.machine_login,
            );
            return self.reply(fx, &id, &result);
        }
        // `agent_login_machine`: a chat with no session yet signs its agent in on its machine.
        let sessionless = !self.has_client && self.cfg.machine_login;
        let task = self.task(Kind::Init { id, extensions, sessionless }, false);
        fx.push(Effect::Probe {
            task,
            owner_cloud: self.cfg.owner_cloud,
            login: self.has_client && self.cfg.machine_sign_in,
            side: self.has_client,
            fork: self.has_client,
        });
    }

    fn prompt(&mut self, fx: &mut Vec<Effect>, id: Id, mut params: Map<String, Value>) {
        self.tell(fx, "prompt");
        if !self.names(params.get("sessionId")) {
            return self.refuse(fx, &id, "session/prompt");
        }
        let Some(Value::Array(blocks)) = params.remove("prompt") else {
            return self.refuse(fx, &id, "session/prompt");
        };
        if blocks.is_empty() {
            return self.refuse(fx, &id, "session/prompt");
        }
        let meta = params.get("_meta").and_then(|m| m.get("acpmux"));
        let prompt = match meta.and_then(|m| m.get("promptId")).and_then(Value::as_str) {
            Some(p) => p.to_owned(),
            None => self.fresh_id(),
        };
        // The page's steer into the running turn: the owner's or a Cloud team member's.
        let steer = meta.and_then(|m| m.get("steer")).and_then(Value::as_bool) == Some(true);
        let text = parse::text_blocks(&blocks);
        let content = Value::Array(blocks).to_string();
        let session = self.session.clone().unwrap_or_default();
        let args = json!({"id": prompt, "text": text, "content": content, "steer": steer});
        self.call(fx, Kind::Prompt { id, session, prompt }, "prompt", args, false);
    }

    fn agent_login(
        &mut self,
        fx: &mut Vec<Effect>,
        id: Id,
        method: &str,
        params: &Map<String, Value>,
    ) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, method);
        }
        let sessionless =
            !self.has_client && !params.contains_key("sessionId") && self.cfg.machine_login;
        let parsed = if sessionless {
            parse::login(method, params, |v| v.is_none())
        } else {
            parse::login(method, params, |v| self.names(v))
        };
        let Some((op, fields)) = parsed else { return self.refuse(fx, &id, method) };
        let kind = Kind::Login { id, code: LOGIN_REFUSED, what: "sign-in", finish: op == "finish" };
        if self.has_client {
            self.call(fx, kind, "login", json!({"op": op, "fields": fields}), false);
        } else if sessionless {
            let task = self.task(kind, false);
            fx.push(Effect::MachineLogin { task, op: op.to_owned(), fields });
        } else if let Kind::Login { id, .. } = kind {
            self.refuse(fx, &id, method);
        }
    }

    fn side_chat(&mut self, fx: &mut Vec<Effect>, id: Id, params: &Map<String, Value>) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, SIDE_CHAT_METHOD);
        }
        let request = parse::side_request(params)
            .filter(|_| self.names(params.get("sessionId")) && self.has_client);
        let Some((through_seq, prompt)) = request else {
            return self.refuse(fx, &id, SIDE_CHAT_METHOD);
        };
        let parent = self.resolved.clone().or_else(|| self.session.clone()).unwrap_or_default();
        let prompted = prompt.is_some();
        let prompt_id = self.fresh_id();
        let args = json!({"through_seq": through_seq, "prompt": prompt, "prompt_id": prompt_id});
        self.call(fx, Kind::Side { id, parent, prompted }, "side", args, false);
    }

    fn fork(&mut self, fx: &mut Vec<Effect>, id: Id, params: &Map<String, Value>) {
        if self.read_only {
            return self.refuse_read_only(fx, &id, FORK_METHOD);
        }
        let boundary = parse::fork_boundary(params)
            .filter(|_| self.names(params.get("sessionId")) && self.has_client);
        let Some(through_seq) = boundary else { return self.refuse(fx, &id, FORK_METHOD) };
        let parent = self.resolved.clone().or_else(|| self.session.clone()).unwrap_or_default();
        self.call(
            fx,
            Kind::Fork { id, parent },
            "fork",
            json!({"through_seq": through_seq}),
            false,
        );
    }

    fn start_chat(&mut self, fx: &mut Vec<Effect>, id: Id, params: &Map<String, Value>) {
        let acpmux = params.get("_meta").and_then(|m| m.get("acpmux"));
        let adopt = acpmux.and_then(|m| m.get("adopt")).is_some();
        if !self.cfg.start || adopt || self.closed || self.has_client || self.starting {
            return self.refuse(fx, &id, "session/new");
        }
        self.starting = true;
        let cwd = params
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|c| c.starts_with('/'))
            .map(str::to_owned);
        let pick = |key: &str| {
            acpmux
                .and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        };
        let (harness, model) = (pick("harness"), pick("model"));
        let task = self.task(Kind::Start { id, cwd: cwd.clone() }, false);
        fx.push(Effect::Start { task, cwd, harness, model });
    }
}

#[inline]
fn parse_params_map(params_raw: Option<&str>) -> Map<String, Value> {
    params_raw
        .and_then(|raw| serde_json::from_str::<Map<String, Value>>(raw).ok())
        .unwrap_or_default()
}
