//! The JSON ops both bindings answer (the Mac's `feed_push_<op>` over
//! cmux-layout-reducer-ffi's `cmux_layout_reducer_json`, the phones' uniffi
//! `feed_push_json`): one op name and one request object in, one reply object
//! out.
//!
//! - `shown_text` `{action}` -> `{canonical, sha256, truncated}`; `action` is
//!   a feed item's `prompt.action`.
//! - `approve_message` `{environment, user, phone_install, mac_install, item,
//!   shown_sha256, decision, scope, timestamp_ms}` -> `{text}`: the bytes the
//!   presence key signs (UTF-8 of `text`).
//! - `categories` `{}` -> `{categories: [{id, actions: [{id, style,
//!   destructive, requires_unlock}]}]}`; `style` is `answer`, `text_input` or
//!   `open_app`.
//! - `answer_for_action` `{action, text?}` -> `{answer: FeedAnswer|null,
//!   value: object|null}`.
//! - `answer_value` `{answer: FeedAnswer}` -> `{value}`: the wire `answer`.
//! - `op_register_push_target` `{token: [u8], topic, environment,
//!   device_name, idempotency_key}`, `op_remove_push_target` `{token,
//!   idempotency_key}`, `op_answer` `{item, answer: FeedAnswer,
//!   idempotency_key}` -> `{body}`: the `POST /v1/ops` body as a JSON string.
//! - `op_reply` `{body: string}` -> `{committed: bool, replayed, code,
//!   retryable}`.
//! - `push_payload` `{user_info}` -> `{payload: {item, kind, type,
//!   category}|null}`.
//! - `push_response` `{action_identifier, user_text?, user_info}` ->
//!   `{response: "send"|"open"|"ignore", item?, answer?, idempotency_key?,
//!   body?}`.
//!
//! `FeedAnswer` is [`crate::FeedAnswer`]'s JSON (`{"kind": ...}`).

use crate::{
    ApnsEnvironment, CloudOp, CloudOpReply, FeedAnswer, FeedPushAction, FeedPushActionStyle,
    FeedPushCategory, FeedPushPayload, FeedPushResponse, ShownText, format_approve_message,
};
use serde::Deserialize;
use serde_json::{Value, json};

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

fn de<'a, T: Deserialize<'a>>(request: &'a Value) -> Result<T, OpError> {
    T::deserialize(request).map_err(|_| OpError::Invalid)
}

#[derive(Deserialize)]
struct ApproveMessageRef<'a> {
    environment: &'a str,
    user: &'a str,
    phone_install: &'a str,
    mac_install: &'a str,
    item: &'a str,
    shown_sha256: &'a str,
    decision: &'a str,
    scope: &'a str,
    timestamp_ms: i64,
}

#[derive(Deserialize)]
struct AnswerForAction<'a> {
    action: &'a str,
    #[serde(default)]
    text: Option<&'a str>,
}

#[derive(Deserialize)]
struct AnswerOnly {
    answer: FeedAnswer,
}

#[derive(Deserialize)]
struct Register<'a> {
    token: Vec<u8>,
    topic: &'a str,
    environment: ApnsEnvironment,
    device_name: &'a str,
    idempotency_key: &'a str,
}

#[derive(Deserialize)]
struct Remove<'a> {
    token: Vec<u8>,
    idempotency_key: &'a str,
}

#[derive(Deserialize)]
struct Answer<'a> {
    item: &'a str,
    answer: FeedAnswer,
    idempotency_key: &'a str,
}

#[derive(Deserialize)]
struct Reply<'a> {
    body: &'a str,
}

fn style(action: FeedPushAction) -> Value {
    match action.style() {
        FeedPushActionStyle::Answer { destructive, requires_unlock } => {
            json!({"id": action.id(), "style": "answer", "destructive": destructive, "requires_unlock": requires_unlock})
        }
        FeedPushActionStyle::TextInput => {
            json!({"id": action.id(), "style": "text_input", "destructive": false, "requires_unlock": false})
        }
        FeedPushActionStyle::OpenApp => {
            json!({"id": action.id(), "style": "open_app", "destructive": false, "requires_unlock": false})
        }
    }
}

fn answer_json(answer: &FeedAnswer) -> Value {
    serde_json::to_value(answer).unwrap_or(Value::Null)
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "shown_text" => {
            let Some(obj) = request.as_object() else { return Err(OpError::Invalid) };
            let action = obj.get("action").unwrap_or(&Value::Null);
            let (canonical, sha256, truncated) =
                ShownText::canonical_sha256_truncated_from_action(action);
            Ok(json!({"canonical": canonical, "sha256": sha256, "truncated": truncated}))
        }
        "approve_message" => {
            let message: ApproveMessageRef<'_> = de(request)?;
            Ok(json!({"text": format_approve_message(
                message.environment,
                message.user,
                message.phone_install,
                message.mac_install,
                message.item,
                message.shown_sha256,
                message.decision,
                message.scope,
                message.timestamp_ms,
            )}))
        }
        "categories" => {
            let categories: Vec<Value> = FeedPushCategory::ALL
                .into_iter()
                .map(|category| {
                    json!({
                        "id": category.id(),
                        "actions": category.actions().iter().map(|action| style(*action)).collect::<Vec<_>>(),
                    })
                })
                .collect();
            Ok(json!({"categories": categories}))
        }
        "answer_for_action" => {
            let AnswerForAction { action, text } = de(request)?;
            let answer = FeedPushAction::from_id(action)
                .and_then(|action| FeedAnswer::for_action(action, text));
            Ok(match answer {
                Some(answer) => json!({"answer": answer_json(&answer), "value": answer.value()}),
                None => json!({"answer": null, "value": null}),
            })
        }
        "answer_value" => {
            let AnswerOnly { answer } = de(request)?;
            Ok(json!({"value": answer.value()}))
        }
        "op_register_push_target" => {
            let Register { token, topic, environment, device_name, idempotency_key } = de(request)?;
            Ok(json!({"body": CloudOp::register_push_target_body(
                &token,
                topic,
                environment,
                device_name,
                idempotency_key,
            )}))
        }
        "op_remove_push_target" => {
            let Remove { token, idempotency_key } = de(request)?;
            Ok(json!({"body": CloudOp::remove_push_target_body(&token, idempotency_key)}))
        }
        "op_answer" => {
            let Answer { item, answer, idempotency_key } = de(request)?;
            Ok(json!({"body": CloudOp::answer_body(item, &answer, idempotency_key)}))
        }
        "op_reply" => {
            let Reply { body } = de(request)?;
            Ok(match CloudOpReply::decode(body.as_bytes()) {
                CloudOpReply::Committed { replayed } => {
                    json!({"committed": true, "replayed": replayed, "code": null, "retryable": false})
                }
                CloudOpReply::Rejected { code, retryable } => {
                    json!({"committed": false, "replayed": false, "code": code, "retryable": retryable})
                }
            })
        }
        "push_payload" => {
            let Some(obj) = request.as_object() else { return Err(OpError::Invalid) };
            let user_info = obj.get("user_info").unwrap_or(&Value::Null);
            Ok(match FeedPushPayload::from_user_info(user_info) {
                Some(payload) => json!({"payload": {
                    "item": payload.item,
                    "kind": payload.kind,
                    "type": payload.r#type,
                    "category": payload.category.map(FeedPushCategory::id),
                }}),
                None => json!({"payload": null}),
            })
        }
        "push_response" => {
            let Some(obj) = request.as_object() else { return Err(OpError::Invalid) };
            let Some(action_identifier) = obj.get("action_identifier").and_then(Value::as_str)
            else {
                return Err(OpError::Invalid);
            };
            let user_text = match obj.get("user_text") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) => Some(s.as_str()),
                Some(_) => return Err(OpError::Invalid),
            };
            let user_info = obj.get("user_info").unwrap_or(&Value::Null);
            let response = FeedPushResponse::new(action_identifier, user_text, user_info);
            let body = response.op_body();
            Ok(match response {
                FeedPushResponse::Send { item, answer, idempotency_key } => json!({
                    "response": "send",
                    "item": item,
                    "answer": answer_json(&answer),
                    "idempotency_key": idempotency_key,
                    "body": body,
                }),
                FeedPushResponse::Open { item } => json!({"response": "open", "item": item}),
                FeedPushResponse::Ignore => json!({"response": "ignore"}),
            })
        }
        _ => Err(OpError::Unknown),
    }
}
