//! The JSON ops the app calls over the app FFI (`app_feed_*`). Each takes one JSON object and
//! returns one; a rule's refusal is a value (`{"error": {code, message}}` or a `reason`), and only
//! a malformed request is an [`OpError`].

use crate::bridge::{self, AnswerFacts, Posted, Presence, Strings};
use crate::control::{self, OwnerFailure};
use crate::desk::{self, Pending, Question};
use crate::json::{arr_at, sha256_hex, str_at};
use crate::proof::{self, Context, Decision};
use crate::{github, needs_you, prompt, text, update};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};

/// The prefix every op of this crate has.
pub const PREFIX: &str = "app_feed_";

#[derive(Debug, PartialEq, Eq)]
pub enum OpError {
    UnknownOp(String),
    Invalid(String),
}

impl std::fmt::Display for OpError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnknownOp(op) => write!(formatter, "unknown op {op}"),
            Self::Invalid(why) => write!(formatter, "invalid request: {why}"),
        }
    }
}

impl std::error::Error for OpError {}

/// The Feed's rules behind the app FFI. Stateless: the app keeps what it posted and answered.
#[derive(Debug, Default)]
pub struct AppFeed;

fn parse<T: DeserializeOwned>(request: Value) -> Result<T, OpError> {
    serde_json::from_value(request).map_err(|error| OpError::Invalid(error.to_string()))
}

fn text_at<'a>(request: &'a Value, key: &str) -> Result<&'a str, OpError> {
    str_at(request, key).ok_or_else(|| OpError::Invalid(format!("`{key}` must be a string")))
}

fn items_slice<'a>(request: &'a Value, key: &str) -> &'a [Value] {
    arr_at(request, key).map_or(&[], Vec::as_slice)
}

fn to_value<T: serde::Serialize>(value: T) -> Result<Value, OpError> {
    serde_json::to_value(value).map_err(|error| OpError::Invalid(error.to_string()))
}

fn error_value<T: serde::Serialize>(error: T) -> Result<Value, OpError> {
    Ok(json!({"error": to_value(error)?}))
}

#[derive(Deserialize)]
struct PostRequest {
    session: String,
    permission: String,
    #[serde(default)]
    request: Value,
    host: String,
    #[serde(default)]
    strings: Strings,
}

#[derive(Deserialize)]
struct PostedRequest {
    session: String,
    permission: String,
    #[serde(default)]
    request: Value,
    #[serde(default)]
    body: Value,
}

#[derive(Deserialize)]
struct PresenceRequest {
    context: Context,
    /// `user.presence_key.list`'s value (`{"keys": [...]}`).
    #[serde(default)]
    keys: Value,
}

#[derive(Deserialize)]
struct AnswerRequest {
    item: String,
    entry: Posted,
    decision: Decision,
    by: String,
    #[serde(default)]
    own_install: Option<String>,
    #[serde(default)]
    pending: Option<Value>,
    #[serde(default)]
    presence: Option<PresenceRequest>,
    now_ms: f64,
}

#[derive(Deserialize)]
struct CheckRequest {
    decision: Decision,
    by: String,
    item: String,
    shown_sha256: String,
    context: Context,
    #[serde(default)]
    keys: Value,
    now_ms: f64,
}

#[derive(Deserialize)]
struct DeskItemRequest {
    prompt: Pending,
    #[serde(default)]
    question: Option<Question>,
    #[serde(default)]
    tab_id: Option<String>,
    #[serde(default)]
    status: Option<String>,
}

#[derive(Deserialize)]
struct DeskDenyRequest {
    #[serde(default)]
    mode: String,
    prompt: Pending,
    #[serde(default)]
    question: Option<Question>,
}

#[derive(Deserialize)]
struct DeskAnswerRequest {
    #[serde(default)]
    selections: Vec<Value>,
    question: Question,
}

fn presence(request: Option<PresenceRequest>) -> Option<Presence> {
    request.map(|request| Presence { context: request.context, keys: proof::keys(&request.keys) })
}

fn selections(values: &[Value]) -> Vec<String> {
    values.iter().filter_map(Value::as_str).map(str::to_owned).collect()
}

impl AppFeed {
    pub fn new() -> Self {
        Self
    }

    /// Whether `op` is one of this crate's.
    pub fn serves(op: &str) -> bool {
        op.starts_with(PREFIX)
    }

    /// Runs `op` on `request` (a JSON object; `null` reads as `{}`).
    pub fn call(&mut self, op: &str, request: Value) -> Result<Value, OpError> {
        let request = if request.is_null() { crate::json::empty() } else { request };
        let Some(name) = op.strip_prefix(PREFIX) else {
            return Err(OpError::UnknownOp(op.to_owned()));
        };
        match name {
            "scrub" => {
                let source = text_at(&request, "text")?;
                let out = if request.get("prefix") == Some(&Value::Bool(true)) {
                    text::scrub_prefix(source)
                } else {
                    text::scrub(source)
                };
                Ok(json!({"text": out}))
            }
            "visible" => {
                let source = text_at(&request, "text")?;
                let vis = text::visible_cow(source);
                let out = match request.get("cut").and_then(Value::as_u64) {
                    Some(limit) => {
                        text::cut_cow(&vis, usize::try_from(limit).unwrap_or(usize::MAX))
                            .0
                            .into_owned()
                    }
                    None => vis.into_owned(),
                };
                Ok(json!({"text": out}))
            }
            "prompt" => {
                let source = request.get("request").unwrap_or(&Value::Null);
                let call = source.get("toolCall");
                let input = call.and_then(|call| call.get("rawInput"));
                let offered = prompt::offered_slice(source);
                let command = prompt::shown_command(input.and_then(|input| input.get("command")));
                let summary = prompt::summary_with_command(source, command.as_deref());
                let is_question = prompt::is_question(source);
                let allow_option = prompt::option(true, offered);
                let deny_option = prompt::option(false, offered);
                let is_tool_permission =
                    !is_question && allow_option.is_some() && deny_option.is_some();
                Ok(json!({
                    "digest": prompt::digest(source),
                    "summary": summary,
                    "command": command,
                    "input": input.and_then(Value::as_object).and_then(prompt::input_summary),
                    "is_question": is_question,
                    "is_tool_permission": is_tool_permission,
                    "question": prompt::question(source),
                    "allow_option": allow_option,
                    "deny_option": deny_option,
                    "once_allow_option": prompt::once_option(true, offered),
                    "once_deny_option": prompt::once_option(false, offered),
                    "always_option": prompt::always_option(offered),
                }))
            }
            "shown_command" => Ok(json!({"command": prompt::shown_command(request.get("value"))})),
            "input_summary" => {
                let empty_map = Map::new();
                let map = request.get("input").and_then(Value::as_object).unwrap_or(&empty_map);
                Ok(json!({"summary": prompt::input_summary(map)}))
            }
            "proof_keys" => {
                Ok(json!({"keys": proof::keys(request.get("value").unwrap_or(&Value::Null))}))
            }
            "token" => {
                let token = text_at(&request, "token")?;
                let (context, install) = proof::context_and_install_of_token(token);
                Ok(json!({"context": context, "install": install}))
            }
            "shown_sha256" => {
                let action = request.get("action").unwrap_or(&Value::Null);
                let canonical = proof::action_canonical(action);
                let sha256 = sha256_hex(canonical.as_bytes());
                Ok(json!({"sha256": sha256, "canonical": canonical}))
            }
            "approve_decision" => Ok(
                json!({"decision": proof::approve_decision(request.get("item").unwrap_or(&Value::Null))}),
            ),
            "proof_check" => {
                let check: CheckRequest = parse(request)?;
                let keys = proof::keys(&check.keys);
                let result = proof::check(
                    &check.decision,
                    &check.by,
                    &check.item,
                    &check.shown_sha256,
                    &check.context,
                    &keys,
                    check.now_ms,
                );
                Ok(match result {
                    Ok(()) => json!({"ok": true}),
                    Err(failure) => json!({"ok": false, "failure": to_value(failure)?}),
                })
            }
            "bridge_post_body" => {
                let post: PostRequest = parse(request)?;
                Ok(bridge::post_body(
                    &post.session,
                    &post.permission,
                    &post.request,
                    &post.host,
                    &post.strings,
                ))
            }
            "bridge_posted" => {
                let posted: PostedRequest = parse(request)?;
                to_value(bridge::posted(
                    &posted.session,
                    &posted.permission,
                    &posted.request,
                    &posted.body,
                ))
            }
            "bridge_withdraw" => Ok(bridge::withdraw_body(text_at(&request, "item")?)),
            "bridge_admits" => {
                let by = text_at(&request, "by")?;
                Ok(match bridge::admits(by, str_at(&request, "own_install")) {
                    Ok(()) => json!({"ok": true}),
                    Err(reason) => json!({"ok": false, "reason": to_value(reason)?}),
                })
            }
            "bridge_option" => {
                let decision: Decision =
                    parse(request.get("decision").cloned().unwrap_or(Value::Null))?;
                Ok(match bridge::option_for(&decision, items_slice(&request, "offered")) {
                    Ok(option) => json!({"option": option}),
                    Err(reason) => json!({"reason": to_value(reason)?}),
                })
            }
            "bridge_answer" => {
                let answer: AnswerRequest = parse(request)?;
                let presence = presence(answer.presence);
                let facts = AnswerFacts {
                    item: &answer.item,
                    entry: &answer.entry,
                    decision: &answer.decision,
                    by: &answer.by,
                    own_install: answer.own_install.as_deref(),
                    pending: answer.pending.as_ref().filter(|pending| !pending.is_null()),
                    presence: presence.as_ref(),
                    now_ms: answer.now_ms,
                };
                to_value(bridge::answer(&facts))
            }
            "desk_item" => {
                let item: DeskItemRequest = parse(request)?;
                Ok(desk::item(
                    &item.prompt,
                    item.question.as_ref(),
                    item.tab_id.as_deref(),
                    item.status.as_deref().unwrap_or("pending"),
                ))
            }
            "desk_deny" => {
                let deny: DeskDenyRequest = parse(request)?;
                match desk::deny_reply(&deny.mode, &deny.prompt, deny.question.as_ref()) {
                    Ok(reply) => Ok(json!({"reply": reply})),
                    Err(error) => error_value(error),
                }
            }
            "desk_answer" => {
                let answer: DeskAnswerRequest = parse(request)?;
                match desk::answer(&selections(&answer.selections), &answer.question) {
                    Ok(chosen) => Ok(json!({"selections": to_value(chosen)?})),
                    Err(error) => error_value(error),
                }
            }
            "desk_app_choice" => {
                let mut iter = items_slice(&request, "selections").iter().filter_map(Value::as_str);
                let choice = match (iter.next(), iter.next()) {
                    (Some(only), None) => only
                        .splitn(2, '=')
                        .filter(|part| !part.is_empty())
                        .last()
                        .unwrap_or_default()
                        .to_owned(),
                    _ => String::new(),
                };
                Ok(json!({"choice": choice}))
            }
            "desk_remember" => {
                let (answered, entry) = match request {
                    Value::Object(mut map) => {
                        let answered = match map.remove("answered") {
                            Some(Value::Array(items)) => items,
                            _ => Vec::new(),
                        };
                        let entry = map.remove("entry").unwrap_or(Value::Null);
                        (answered, entry)
                    }
                    _ => (Vec::new(), Value::Null),
                };
                let mut out = Map::new();
                out.insert("answered".to_owned(), Value::Array(desk::remember(answered, entry)));
                Ok(Value::Object(out))
            }
            "desk_app_answered" => {
                let id = text_at(&request, "id")?;
                Ok(desk::app_ask_answered(id, request.get("reply").unwrap_or(&Value::Null)))
            }
            "control_request" => {
                match control::request(request.get("params").unwrap_or(&Value::Null)) {
                    Ok(plan) => to_value(plan),
                    Err(error) => error_value(error),
                }
            }
            "control_posted_id" => {
                match control::posted_id(request.get("reply").unwrap_or(&Value::Null)) {
                    Ok(id) => Ok(json!({"id": id, "read": control::read_body(&id)})),
                    Err(error) => error_value(error),
                }
            }
            "control_result" => {
                let (wait, item) = match request {
                    Value::Object(mut map) => {
                        let wait = map.get("wait").and_then(Value::as_i64).unwrap_or(0);
                        let item = match map.remove("read") {
                            Some(Value::Object(mut read)) => match read.remove("value") {
                                Some(Value::Object(mut val)) => {
                                    val.remove("item").unwrap_or_else(crate::json::empty)
                                }
                                _ => crate::json::empty(),
                            },
                            _ => crate::json::empty(),
                        };
                        (wait, item)
                    }
                    _ => (0, crate::json::empty()),
                };
                let open = str_at(&item, "state") == Some("open");
                let mut out = Map::new();
                out.insert("item".to_owned(), item);
                out.insert("timed_out".to_owned(), Value::Bool(wait > 0 && open));
                Ok(Value::Object(out))
            }
            "control_cancel" => {
                match control::cancel(request.get("params").unwrap_or(&Value::Null)) {
                    Ok(body) => Ok(json!({"body": body})),
                    Err(error) => error_value(error),
                }
            }
            "owner_reply" => Ok(
                json!({"error": control::reply_error(request.get("reply").unwrap_or(&Value::Null))}),
            ),
            "owner_error" => {
                let failure = match text_at(&request, "failure")? {
                    "signed_out" => OwnerFailure::SignedOut,
                    "owner" => OwnerFailure::Owner {
                        code: str_at(&request, "code").unwrap_or("error").to_owned(),
                        message: str_at(&request, "message").unwrap_or_default().to_owned(),
                    },
                    _ => OwnerFailure::Other(
                        str_at(&request, "message").unwrap_or_default().to_owned(),
                    ),
                };
                error_value(control::owner_error(&failure))
            }
            "control_debug" => {
                let matches = str_at(&request, "match")
                    .map(|text| control::debug_matches(items_slice(&request, "items"), text));
                Ok(
                    json!({"matches": matches, "connection": control::connection_line(request.get("connection"))}),
                )
            }
            "github_plan" => {
                let action = text_at(&request, "action")?;
                let item = request.get("item").unwrap_or(&Value::Null);
                to_value(github::plan(
                    action,
                    item,
                    str_at(&request, "text"),
                    str_at(&request, "root").unwrap_or_default(),
                ))
            }
            "open_target" => {
                to_value(github::open_target(request.get("item").unwrap_or(&Value::Null)))
            }
            "needs_you" => {
                let view = request.get("view").unwrap_or(&Value::Null);
                Ok(json!({
                    "requests": needs_you::current(view),
                    "settled": needs_you::is_settled(view),
                    "owner": needs_you::owner(view),
                }))
            }
            "needs_you_requests" => {
                Ok(json!({"requests": needs_you::requests(items_slice(&request, "items"))}))
            }
            "update_step" => {
                let highlights =
                    request.get("highlights").filter(|highlights| !highlights.is_null());
                // `enabled` left out means enabled; `null` means not known yet.
                let enabled = match request.get("enabled") {
                    None => Some(true),
                    Some(value) => value.as_bool(),
                };
                let at = request.get("at").and_then(Value::as_f64).unwrap_or(0.0);
                to_value(update::step(highlights, str_at(&request, "posted"), enabled, at))
            }
            "update_card" => {
                let at = request.get("at").and_then(Value::as_f64).unwrap_or(0.0);
                Ok(
                    json!({"card": update::card(request.get("highlights").unwrap_or(&Value::Null), at)}),
                )
            }
            _ => Err(OpError::UnknownOp(op.to_owned())),
        }
    }
}
