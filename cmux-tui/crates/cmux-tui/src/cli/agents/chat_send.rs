//! `cmux agents chat send` and the `agents_chat_send` tool: one agent prompts another chat with an
//! agent message (agent_message.rs), its files first uploaded to that chat by reference
//! (`acp::upload_references`, #44852), so its agent sees an image as an image. Split from chat.rs.

use std::path::Path;

use serde_json::{Value, json};

use super::super::agent_message::{self, Body, MessagePlan};
use super::super::mcp::{CallFailure, FailureKind};
use super::super::wire;
use super::super::GlobalArgs;
use super::chat::{acp, not_run, own_sender_name, refuse_own_chat, scoped_chat, waiting_in_chat};
use cmux_json::JsonSet as _;

pub(super) fn send(
    global: &GlobalArgs,
    target: &str,
    text: &str,
    attach: &[String],
    idempotency_key: Option<&str>,
    origin: &str,
) -> Result<Value, CallFailure> {
    // Checked first: a file that is missing or unreadable sends nothing.
    let files = super::chat_control::checked_attachments(attach)?;
    let found = scoped_chat(global, target)?;
    refuse_own_chat(&found.id, target)?;
    let socket = found.socket().map(Path::to_path_buf);
    let chat = found.id;
    // The files go to the chat first, as uploads its acpmux holds; the message then carries only
    // their references, under the daemon's policy like any text (#44852).
    let attachments = if files.is_empty() {
        Vec::new()
    } else {
        acp::upload_references(&chat, &files, socket.as_deref()).map_err(|error| {
            not_run(
                "attach.upload_failed",
                format!("cannot send the files to chat {chat}: {error}; nothing was sent"),
                json!({"chat": chat}),
            )
        })?
    };
    let key = match idempotency_key {
        Some(key) => key.to_owned(),
        None => wire::random_idempotency_key()
            .map_err(|error| not_run("usage.invalid", error.0, json!({})))?,
    };
    let recipient = format!("acp:{chat}");
    // The daemon stores the message under its policy and its pump hands it to the chat in the
    // daemon's acpmux, the app's own for a chat found there (`Chat::app`).
    let plan = MessagePlan {
        target: Some(recipient.clone()),
        body: Body::Text(text.to_owned()),
        from: own_sender_name(),
        thread: None,
        reply_to: None,
        idempotency_key: Some(key.clone()),
        target_resolved: true,
        attachments,
    };
    let sent =
        agent_message::send_and_deliver(global, &plan, text.to_owned()).map_err(|failure| {
            let (kind, error) = match failure {
                super::super::resolve::Failure::Resource(error) => (FailureKind::Rejected, error),
                super::super::resolve::Failure::Local { error, .. } => (FailureKind::NotRun, error),
                // The message may be stored: retrying with the key is safe.
                super::super::resolve::Failure::Transport(message) => (
                    FailureKind::InProgress,
                    json!({"code": "transport.failed", "message": message, "details": {},
                           "retryable": true}),
                ),
                super::super::resolve::Failure::Refused => (
                    FailureKind::NotRun,
                    json!({"code": "session.busy", "message": "session is busy", "details": {},
                           "retryable": true}),
                ),
                super::super::resolve::Failure::AppAction { action, .. } => (
                    FailureKind::NotRun,
                    json!({"code": "usage.invalid", "message": format!("{action} is an app action"),
                           "details": {}, "retryable": false}),
                ),
            };
            CallFailure { kind, error, idempotency_key: Some(key.clone()) }
        })?;
    let delivery = sent.message["deliveries"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|delivery| delivery["recipient"] == recipient.as_str());
    let mut result = json!({
        "chat": chat,
        "message_id": sent.message["id"],
        "state": delivery.map_or(Value::Null, |delivery| delivery["state"].clone()),
    });
    if !attach.is_empty() {
        result.set("attachments", json!(attach.len()));
    }
    if let Some(reason) =
        delivery.and_then(|delivery| delivery.get("reason")).filter(|r| !r.is_null())
    {
        result.set("reason", reason.clone());
    }
    // Stored but not handed to the chat: the receipt says so, and the CLI
    // and the tool report it as an error (`delivery_failed`).
    if sent.failed {
        result.set("state", json!("failed"));
    }
    // acpmux took it, but took is not in: a chat still starting its agent, running a turn or
    // holding its queue after a failed turn keeps it in its queue, out of the transcript. The
    // receipt says where it waits and why, never a bare `delivered` (a mid-start send on
    // a Mac, 2026-11-25, said delivered and never showed).
    if result["state"] == "delivered"
        && let Some(prompt_id) = sent.message["id"].as_str()
        && let Ok(in_queue) = acp::in_queue(&chat, prompt_id, socket.as_deref())
        && in_queue
        && let Ok((_, info)) = acp::lookup(&chat, socket.as_deref())
        && let Some(waiting) = waiting_in_chat(&info, in_queue)
    {
        for (key, value) in waiting {
            result.set(&key, value);
        }
    }
    if !sent.problems.is_empty() {
        result.set("problems", json!(sent.problems));
    }
    Ok(json!({
        "schema_version": 1,
        "action": "chat.send",
        "origin": origin,
        "result": result,
        "idempotency_key": key,
    }))
}
