//! Task completion handlers (`Wire::finish`) for the remote chat wire state machine.

use crate::json_emit;
use crate::json_fast::{self, JsonKind, RawField};
use crate::wire::{Effect, Failure, Kind, UNSUPPORTED, Wire, initialized};
use serde_json::{Map, Value, json};
use std::borrow::Cow;

impl Wire {
    pub(crate) fn finish(
        &mut self,
        fx: &mut Vec<Effect>,
        kind: Kind,
        outcome: Result<String, Failure>,
    ) {
        match kind {
            Kind::Plain(id) => self.answer(fx, &id, outcome),
            Kind::Unit(id) => match outcome {
                Ok(_) => self.reply_raw(fx, &id, "{}"),
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
            },
            Kind::Init { id, extensions, sessionless } => {
                let mut owned: Option<bool> = None;
                let mut login: Option<bool> = None;
                let mut side: Option<bool> = None;
                let mut fork: Option<bool> = None;
                if let Ok(raw) = outcome
                    && json_fast::visit_top_level_object(&raw, |key, field| match key.as_ref() {
                        "owned" => {
                            owned = match field.kind {
                                JsonKind::Bool(b) => Some(b),
                                _ => None,
                            };
                        }
                        "login" => {
                            login = match field.kind {
                                JsonKind::Bool(b) => Some(b),
                                _ => None,
                            };
                        }
                        "side" => {
                            side = match field.kind {
                                JsonKind::Bool(b) => Some(b),
                                _ => None,
                            };
                        }
                        "fork" => {
                            fork = match field.kind {
                                JsonKind::Bool(b) => Some(b),
                                _ => None,
                            };
                        }
                        _ => {}
                    })
                    .is_none()
                {
                    owned = None;
                    login = None;
                    side = None;
                    fork = None;
                }
                let result = initialized(
                    &extensions,
                    owned.unwrap_or(false),
                    login.unwrap_or(self.cfg.serves_login),
                    side.unwrap_or(self.cfg.serves_side),
                    fork.unwrap_or(self.cfg.serves_fork),
                    sessionless,
                );
                self.reply(fx, &id, &result);
            }
            Kind::Prompt { id, session, prompt } => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let mut turn_field: Option<RawField<'_>> = None;
                    let mut queued_field: Option<RawField<'_>> = None;
                    let mut state: Option<Cow<'_, str>> = None;
                    let mut awaiting_owner = false;
                    if json_fast::visit_top_level_object(&raw, |key, field| match key.as_ref() {
                        "turn_id" => turn_field = Some(field),
                        "queued" => queued_field = Some(field),
                        "state" => state = json_fast::decode_field_string(field),
                        "awaiting_owner" => {
                            awaiting_owner = field.kind == JsonKind::Bool(true);
                        }
                        _ => {}
                    })
                    .is_none()
                    {
                        turn_field = None;
                        queued_field = None;
                        state = None;
                        awaiting_owner = false;
                    }
                    let turn_json = turn_field
                        .and_then(json_fast::canonical_json_raw)
                        .unwrap_or_else(|| "null".to_owned());
                    let queued_json = queued_field
                        .and_then(json_fast::canonical_json_raw)
                        .unwrap_or_else(|| "false".to_owned());
                    let mut notice = String::with_capacity(
                        96usize
                            .saturating_add(session.len())
                            .saturating_add(prompt.len())
                            .saturating_add(turn_json.len())
                            .saturating_add(queued_json.len()),
                    );
                    notice.push('{');
                    if awaiting_owner {
                        notice.push_str(r#""awaitingOwner":true,"#);
                    }
                    notice.push_str(r#""promptId":"#);
                    json_emit::push_json_str(&mut notice, &prompt);
                    notice.push_str(r#","queued":"#);
                    notice.push_str(&queued_json);
                    notice.push_str(r#","sessionId":"#);
                    json_emit::push_json_str(&mut notice, &session);
                    if let Some(st) = state {
                        notice.push_str(r#","state":"#);
                        json_emit::push_json_str(&mut notice, &st);
                    }
                    notice.push_str(r#","turnId":"#);
                    notice.push_str(&turn_json);
                    notice.push('}');
                    self.notify(fx, "_acpmux/prompt_accepted", &notice);
                    if !id.is_none() {
                        let mut reply = String::with_capacity(
                            64usize
                                .saturating_add(id.approx_len())
                                .saturating_add(prompt.len())
                                .saturating_add(turn_json.len()),
                        );
                        reply.push_str(r#"{"jsonrpc":"2.0","id":"#);
                        id.push_to(&mut reply);
                        reply.push_str(r#","result":{"_meta":{"acpmux":{"promptId":"#);
                        json_emit::push_json_str(&mut reply, &prompt);
                        reply.push_str(r#","turnId":"#);
                        reply.push_str(&turn_json);
                        reply.push_str("}}}}");
                        self.emit(fx, reply);
                    }
                }
            },
            Kind::Attach { id, watch } => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let mut session_raw: Option<&str> = None;
                    if json_fast::visit_top_level_object(&raw, |key, field| {
                        if key == "session" {
                            session_raw = (field.kind == JsonKind::Object).then_some(field.raw);
                        }
                    })
                    .is_none()
                    {
                        session_raw = None;
                    }
                    if !watch {
                        if let Some(sraw) = session_raw {
                            if self.can_note_chat() {
                                if let Some((names, uncapped_id)) =
                                    json_fast::chat_names_from_raw(sraw, None)
                                {
                                    if let Some(resolved) = uncapped_id {
                                        self.resolved = Some(resolved);
                                    }
                                    self.emit_note_chat(fx, names);
                                }
                            } else if let Some(resolved) =
                                json_fast::extract_string_field(sraw, "sessionId")
                            {
                                self.resolved = Some(resolved.into_owned());
                            }
                        }
                        return self.answer(fx, &id, Ok(raw));
                    }
                    let summary = session_raw
                        .and_then(|sraw| serde_json::from_str::<Value>(sraw).ok())
                        .filter(Value::is_object);
                    if let Some(resolved) =
                        summary.as_ref().and_then(|s| s.get("sessionId")).and_then(Value::as_str)
                    {
                        self.resolved = Some(resolved.to_owned());
                    }
                    if let Some(Value::Object(summary)) = &summary {
                        self.note_chat(fx, summary);
                    }
                    let task = self.task(Kind::Children { id, summary }, false);
                    fx.push(Effect::Call {
                        task,
                        verb: "children",
                        args: Value::Object(Map::new()),
                    });
                }
            },
            Kind::Children { id, summary } => {
                let listed = outcome
                    .ok()
                    .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
                    .filter(|v| v.is_object() || v.is_array())
                    .unwrap_or(Value::Null);
                let children: Vec<Value> = listed
                    .get("sessions")
                    .and_then(Value::as_array)
                    .map(|all| {
                        all.iter()
                            .filter(|c| c.is_object())
                            .filter(|c| {
                                c.get("sessionId")
                                    .and_then(Value::as_str)
                                    .is_some_and(|s| !self.names_str(s))
                            })
                            .cloned()
                            .collect()
                    })
                    .unwrap_or_default();
                self.note_links(fx, children.clone());
                let resolved =
                    summary.as_ref().and_then(|s| s.get("sessionId")).and_then(Value::as_str);
                let tab_session = resolved.filter(|r| !r.is_empty()).map(str::to_owned);
                let mut sessions: Vec<Value> = summary.into_iter().collect();
                sessions.extend(children);
                let mut reply = json!({"sessions": sessions});
                if let (Some(tab), Some(object)) = (tab_session, reply.as_object_mut()) {
                    // The session the tab is bound to on that machine now, by acpmux's id: the page
                    // may hold another name for it and opens this one (direct.ts `tabSession`).
                    object.insert("tabSessionId".to_owned(), json!(tab));
                }
                self.reply(fx, &id, &reply);
            }
            Kind::Events(id) => {
                let outcome = outcome.map(|raw| json_fast::with_more_fast(&raw));
                self.answer(fx, &id, outcome);
            }
            Kind::Image(id) => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let mut data: Option<Cow<'_, str>> = None;
                    if json_fast::visit_top_level_object(&raw, |key, field| {
                        if key == "data" {
                            data = json_fast::decode_field_string(field);
                        }
                    })
                    .is_none()
                    {
                        data = None;
                    }
                    let Some(data) = data else {
                        let message = "the remote image could not be decoded";
                        return self.fail_simple(fx, &id, UNSUPPORTED, message);
                    };
                    let task = self.task(Kind::Plain(id), false);
                    fx.push(Effect::DecodeImage { task, data: data.into_owned() });
                }
            },
            Kind::Login { id, code, what, finish } => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let mut refused_raw: Option<&str> = None;
                    let mut agent: Option<Cow<'_, str>> = None;
                    let mut signed_in = false;
                    if json_fast::visit_top_level_object(&raw, |key, field| match key.as_ref() {
                        "refused" => {
                            refused_raw = (field.kind == JsonKind::Object).then_some(field.raw);
                        }
                        "agent" => agent = json_fast::decode_field_string(field),
                        "signedIn" => {
                            signed_in = field.kind == JsonKind::Bool(true);
                        }
                        _ => {}
                    })
                    .is_none()
                    {
                        refused_raw = None;
                        agent = None;
                        signed_in = false;
                    }
                    let Some(refused_raw) = refused_raw else {
                        if finish && agent.as_deref() == Some("claude") && signed_in {
                            fx.push(Effect::ClaudeSignedIn);
                        }
                        return self.answer(fx, &id, Ok(raw));
                    };
                    // acpmux's reason, as a JSON-RPC error the card words (`data.reason`).
                    let reason = json_fast::extract_string_field(refused_raw, "reason")
                        .unwrap_or(Cow::Borrowed("failed"));
                    let mut data = Map::new();
                    data.insert("reason".to_owned(), Value::String(reason.as_ref().to_owned()));
                    self.fail(fx, &id, code, &format!("{what} refused: {reason}"), data);
                }
            },
            Kind::Side { id, parent, prompted } => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let mut side: Option<Cow<'_, str>> = None;
                    let mut was_prompted = false;
                    let mut not_sent: Option<Cow<'_, str>> = None;
                    if json_fast::visit_top_level_object(&raw, |key, field| match key.as_ref() {
                        "sessionId" => {
                            side = json_fast::decode_field_string(field).filter(|s| !s.is_empty());
                        }
                        "prompted" => {
                            was_prompted = field.kind == JsonKind::Bool(true);
                        }
                        "notSent" => not_sent = json_fast::decode_field_string(field),
                        _ => {}
                    })
                    .is_none()
                    {
                        side = None;
                        was_prompted = false;
                        not_sent = None;
                    }
                    let Some(side) = side else {
                        return self.fail_simple(
                            fx,
                            &id,
                            "agent_session.refused",
                            "no side chat opened",
                        );
                    };
                    // The daemon's answer, never the page's: under the tab's host and the daemon's own.
                    let hosts = self.child_hosts();
                    fx.push(Effect::NoteSide { side: side.as_ref().to_owned(), parent, hosts });
                    let mut reply = String::with_capacity(64usize.saturating_add(side.len()));
                    reply.push('{');
                    if prompted && !was_prompted {
                        // acpmux did not take the prompt; the page opens the side chat and keeps it.
                        let code = not_sent.as_deref().unwrap_or("agent_session.refused");
                        reply.push_str(r#""notSent":"#);
                        json_emit::push_json_str(&mut reply, code);
                        reply.push(',');
                    }
                    reply.push_str(r#""sessionId":"#);
                    json_emit::push_json_str(&mut reply, &side);
                    reply.push('}');
                    self.reply_raw(fx, &id, &reply);
                }
            },
            Kind::Fork { id, parent } => match outcome {
                Err(e) => self.fail_simple(fx, &id, &e.code, &e.message),
                Ok(raw) => {
                    let forked = json_fast::extract_string_field(&raw, "sessionId")
                        .filter(|s| !s.is_empty());
                    let Some(forked) = forked else {
                        return self.fail_simple(fx, &id, "agent_session.refused", "no fork made");
                    };
                    // The daemon's answer, never the page's: under the tab's host and the daemon's own.
                    let hosts = self.child_hosts();
                    fx.push(Effect::NoteSide { side: forked.as_ref().to_owned(), parent, hosts });
                    let mut reply = String::with_capacity(24usize.saturating_add(forked.len()));
                    reply.push_str(r#"{"sessionId":"#);
                    json_emit::push_json_str(&mut reply, &forked);
                    reply.push('}');
                    self.reply_raw(fx, &id, &reply);
                }
            },
            Kind::Start { id, cwd } => {
                self.starting = false;
                match outcome {
                    Err(e) => {
                        // An untrusted folder is the page's folder trust question, answered here when
                        // the wire can; a refusal's typed facts (an agent not signed in) go along.
                        let mut data = Map::new();
                        if e.code == "agent_session.untrusted_folder" && self.cfg.trust {
                            data.insert(
                                "reason".to_owned(),
                                Value::String("trust.pending".to_owned()),
                            );
                            data.insert(
                                "cwd".to_owned(),
                                Value::String(e.folder.or(cwd).unwrap_or_default()),
                            );
                        } else {
                            data.extend(
                                e.facts.iter().map(|(k, v)| (k.clone(), Value::String(v.clone()))),
                            );
                        }
                        self.fail(fx, &id, &e.code, &e.message, data);
                    }
                    Ok(raw) => {
                        let mut session: Option<Cow<'_, str>> = None;
                        let mut read_only = false;
                        if json_fast::visit_top_level_object(&raw, |key, field| {
                            match key.as_ref() {
                                "session" => session = json_fast::decode_field_string(field),
                                "read_only" => {
                                    read_only = field.kind == JsonKind::Bool(true);
                                }
                                _ => {}
                            }
                        })
                        .is_none()
                        {
                            session = None;
                            read_only = false;
                        }
                        let session = session.map(Cow::into_owned).unwrap_or_default();
                        // The page reconnects with a new wire, which finds the started chat.
                        if self.closed {
                            return fx.push(Effect::CloseClient);
                        }
                        self.has_client = true;
                        self.read_only = read_only;
                        let mut reply =
                            String::with_capacity(24usize.saturating_add(session.len()));
                        reply.push_str(r#"{"sessionId":"#);
                        json_emit::push_json_str(&mut reply, &session);
                        reply.push('}');
                        self.session = Some(session);
                        self.reply_raw(fx, &id, &reply);
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod ffi_json_tests {
    use crate::wire::{Config, Event, Wire};

    #[test]
    fn event_ffi_json_matches_event_plus_serde_json() {
        let payloads = [
            Event::Record { data: r#"{"seq":1,"text":"a\"b\\c\nd"}"#.into() },
            Event::Record { data: "not json".into() },
            Event::Permission { data: r#"{"id":"p1","kind":"exec"}"#.into() },
            Event::Presence { data: r#"{"sessionId":"s1","users":["u1"]}"#.into() },
            Event::Presence { data: r#"{"sessionId":"other"}"#.into() },
            Event::Changed { data: r#"{"sessionId":"s1","session":{"title":"hi"}}"#.into() },
            Event::HostCall { data: r#"{"callId":4,"operation":"open","params":{"x":1}}"#.into() },
            Event::Unknown,
            Event::Closed { reason: "restart".into() },
        ];
        for milestone in [false, true] {
            let mut w_fast = Wire::new(Config {
                session: (!milestone).then(|| "s1".into()),
                milestone,
                host: Some("h".into()),
                notes_chat: true,
                ..Config::default()
            });
            let mut w_ref = Wire::new(Config {
                session: (!milestone).then(|| "s1".into()),
                milestone,
                host: Some("h".into()),
                notes_chat: true,
                ..Config::default()
            });
            for ev in &payloads {
                let fast =
                    String::from_utf8(w_fast.event_ffi_json(ev.clone()).expect("ffi json bytes"))
                        .expect("utf8");
                let expected = serde_json::to_string(&w_ref.event(ev.clone())).expect("serde");
                assert_eq!(fast, expected, "milestone={milestone} ev={ev:?}");
            }
        }
    }
}
