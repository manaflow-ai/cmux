//! Core v12 and `cmux.protocol/2` command handlers for `ConversationManager`.

use crate::dispatch_ext::{
    cmd_agent_token, cmd_bind, cmd_draft, cmd_home_inbox, cmd_import, cmd_inbox_op,
};
use crate::manager::{ConversationCommandContext, ConversationManager, ConversationV12Outcome};
use crate::queries::{resolve_link, search_store, thread_page, thread_summaries};
use crate::types::{
    ConversationError, ConversationWireEvent, DEFAULT_THREAD_PAGE, MAX_PAGE_MESSAGES,
};
use cmux_conversation::{Change, Op, Participant, Reject};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

pub(crate) fn dispatch_v12(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    cmd: &str,
    msg: &Value,
) -> ConversationV12Outcome {
    match dispatch_v12_inner(mgr, ctx, cmd, msg) {
        Ok((data, bound_principal)) => ConversationV12Outcome {
            reply: json!({ "ok": true, "data": data }),
            bound_principal,
        },
        Err(err) => ConversationV12Outcome {
            reply: err.to_v12_error_reply(),
            bound_principal: None,
        },
    }
}

pub(crate) fn dispatch_v2(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    id: Value,
    op: &str,
    params: &Value,
) -> Value {
    match dispatch_v2_inner(mgr, ctx, op, params) {
        Ok(result) => json!({ "id": id, "ok": true, "result": result }),
        Err(err) => err.to_v2_error_reply(id),
    }
}

fn dispatch_v12_inner(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    cmd: &str,
    msg: &Value,
) -> Result<(Value, Option<String>), ConversationError> {
    let mut bound = None;
    let data = match cmd {
        "conversation-list" => cmd_list(mgr, ctx.principal)?,
        "conversation-create" => cmd_create(mgr, ctx, msg)?,
        "conversation-snapshot" => cmd_snapshot(mgr, msg)?,
        "conversation-history" => cmd_history(mgr, msg)?,
        "conversation-op" => cmd_op(mgr, ctx, msg)?,
        "conversation-typing" => cmd_typing(mgr, ctx, msg)?,
        "conversation-thread" => cmd_thread(mgr, msg)?,
        "conversation-link-resolve" => cmd_link_resolve(mgr, msg)?,
        "conversation-search" => cmd_search(mgr, ctx.principal, msg)?,
        "conversation-draft" => cmd_draft(mgr, ctx, msg)?,
        "conversation-inbox-op" => cmd_inbox_op(mgr, ctx, msg)?,
        "home-inbox" => cmd_home_inbox(mgr, ctx.principal, msg)?,
        "conversation-agent-token" => cmd_agent_token(mgr, ctx, msg)?,
        "conversation-bind" => {
            let (val, principal) = cmd_bind(mgr, ctx, msg)?;
            bound = Some(principal);
            val
        }
        "conversation-import" => cmd_import(mgr, ctx, msg)?,
        other => {
            return Err(ConversationError::BadRequest(format!(
                "unsupported conversation command `{other}`"
            )));
        }
    };
    Ok((data, bound))
}

fn dispatch_v2_inner(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    op: &str,
    params: &Value,
) -> Result<Value, ConversationError> {
    match op {
        "conversation.list" => cmd_list_array(mgr, ctx.principal),
        "conversation.get" => {
            let conv_id = req_str(params, "conversation")?;
            let tail = params
                .get("tail")
                .and_then(Value::as_u64)
                .map(|v| u32::try_from(v).unwrap_or(u32::MAX))
                .unwrap_or(50);
            validate_page(tail, "tail")?;
            let (sum, messages, threads) = {
                let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
                let (sum, messages) = guard.snapshot(conv_id, tail)?;
                let threads = guard
                    .data
                    .conversations
                    .get(conv_id)
                    .map(|c| thread_summaries(c, &messages))
                    .unwrap_or_default();
                (sum, messages, threads)
            };
            let typing = mgr.typing_in_conversation(conv_id);
            Ok(json!({
                "conversation": sum,
                "messages": messages,
                "threads": threads,
                "typing": typing,
            }))
        }
        "conversation.history" => cmd_history(mgr, params),
        "conversation.search" => cmd_search(mgr, ctx.principal, params),
        "conversation.send" => cmd_op(mgr, ctx, params),
        "conversation.typing" => cmd_typing(mgr, ctx, params),
        "conversation.draft" => cmd_draft(mgr, ctx, params),
        other => Err(ConversationError::BadRequest(format!(
            "unknown variant `{other}`"
        ))),
    }
}

fn cmd_list_array(mgr: &ConversationManager, principal: &str) -> Result<Value, ConversationError> {
    let list_obj = cmd_list(mgr, principal)?;
    Ok(list_obj
        .get("conversations")
        .cloned()
        .unwrap_or_else(|| json!([])))
}

fn cmd_list(mgr: &ConversationManager, principal: &str) -> Result<Value, ConversationError> {
    let (summaries, states) = {
        let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        (guard.list_summaries(), guard.inbox_states(principal))
    };
    let mut out = Vec::with_capacity(summaries.len());
    for sum in summaries {
        let st = states.get(&sum.id).copied().unwrap_or_default();
        let mut val =
            serde_json::to_value(&sum).map_err(|e| ConversationError::Internal(e.to_string()))?;
        let st_val =
            serde_json::to_value(st).map_err(|e| ConversationError::Internal(e.to_string()))?;
        if let (Value::Object(dst), Value::Object(src)) = (&mut val, st_val) {
            dst.extend(src);
        }
        out.push(val);
    }
    Ok(json!({ "conversations": out }))
}

fn cmd_create(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let idempotency_key = req_str(msg, "idempotency_key")?;
    let actor = resolve_actor(ctx.principal, msg.get("actor").and_then(Value::as_str))?;
    let title = req_str(msg, "title")?;
    let participants: Vec<Participant> = decode_field(msg, "participants")?;
    let outcome = {
        let mut guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.create(idempotency_key, &actor, title, &participants)?
    };
    if !outcome.replayed {
        let change = Change::Conversation {
            conversation: Box::new(outcome.summary.clone()),
        };
        if let Ok(change_val) = serde_json::to_value(change) {
            let _ = mgr.events.send(ConversationWireEvent::Changed {
                conversation: outcome.summary.id.clone(),
                rev: outcome.summary.rev,
                transaction: None,
                change: change_val,
            });
        }
    }
    Ok(json!({
        "conversation": outcome.summary,
        "replayed": outcome.replayed,
    }))
}

fn cmd_snapshot(mgr: &ConversationManager, msg: &Value) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let tail = req_u32(msg, "tail")?;
    validate_page(tail, "tail")?;
    let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    let (sum, messages) = guard.snapshot(conv_id, tail)?;
    let threads = guard
        .data
        .conversations
        .get(conv_id)
        .map(|c| thread_summaries(c, &messages))
        .unwrap_or_default();
    Ok(json!({
        "conversation": sum,
        "messages": messages,
        "threads": threads,
    }))
}

fn cmd_history(mgr: &ConversationManager, msg: &Value) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let before_seq = msg
        .get("before_seq")
        .and_then(Value::as_u64)
        .ok_or_else(|| ConversationError::BadRequest("bad request: before_seq".into()))?;
    let limit = req_u32(msg, "limit")?;
    validate_page(limit, "limit")?;
    let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    let messages = guard.history(conv_id, before_seq, limit)?;
    let threads = guard
        .data
        .conversations
        .get(conv_id)
        .map(|c| thread_summaries(c, &messages))
        .unwrap_or_default();
    Ok(json!({ "messages": messages, "threads": threads }))
}

fn cmd_thread(mgr: &ConversationManager, msg: &Value) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let root = req_str(msg, "root")?;
    let after_seq = msg.get("after_seq").and_then(Value::as_u64).unwrap_or(0);
    let limit = msg
        .get("limit")
        .and_then(Value::as_u64)
        .map(|v| u32::try_from(v).unwrap_or(u32::MAX))
        .unwrap_or(DEFAULT_THREAD_PAGE);
    validate_page(limit, "limit")?;
    let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    let page = thread_page(&guard, conv_id, root, after_seq, limit)?;
    serde_json::to_value(page).map_err(|e| ConversationError::Internal(e.to_string()))
}

fn cmd_link_resolve(mgr: &ConversationManager, msg: &Value) -> Result<Value, ConversationError> {
    let url = req_str(msg, "url")?;
    let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    let resolved = resolve_link(&guard, url)?;
    serde_json::to_value(resolved).map_err(|e| ConversationError::Internal(e.to_string()))
}

fn cmd_search(
    mgr: &ConversationManager,
    principal: &str,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let query = req_str(msg, "query")?.to_string();
    let limit = req_u32(msg, "limit")?;
    let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    let hits = search_store(&guard, principal, query, limit)?;
    Ok(json!({ "hits": hits }))
}

fn cmd_op(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let idempotency_key = req_str(msg, "idempotency_key")?;
    let actor = resolve_actor(ctx.principal, msg.get("actor").and_then(Value::as_str))?;
    let transaction = msg
        .get("transaction")
        .and_then(Value::as_str)
        .map(ToString::to_string);
    let op: Op = decode_field(msg, "op")?;
    let outcome = {
        let mut guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.apply_op(conv_id, idempotency_key, &actor, &op)?
    };
    if !outcome.replayed {
        if outcome.author_posted_message {
            mgr.clear_typing_for_participant(conv_id, &actor);
        }
        let _ = mgr.events.send(ConversationWireEvent::Changed {
            conversation: conv_id.to_string(),
            rev: outcome.result.rev,
            transaction: transaction.clone(),
            change: outcome.result.change.clone(),
        });
    }
    let mut reply = json!({
        "rev": outcome.result.rev,
        "replayed": outcome.replayed,
        "change": outcome.result.change,
    });
    if let Some(map) = reply.as_object_mut() {
        if let Some(seq) = outcome.result.seq {
            map.insert("seq".into(), json!(seq));
        }
        if let Some(tx) = transaction {
            map.insert("transaction".into(), json!(tx));
        }
    }
    Ok(reply)
}

fn cmd_typing(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let actor = resolve_actor(ctx.principal, msg.get("actor").and_then(Value::as_str))?;
    let on = msg
        .get("on")
        .and_then(Value::as_bool)
        .ok_or_else(|| ConversationError::BadRequest("bad request: on".into()))?;
    {
        let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.check_typing(conv_id, &actor)?;
    }
    {
        let mut eph = mgr.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        let key = (conv_id.to_string(), actor.clone());
        if on {
            eph.typing.entry(key).or_default().insert(ctx.client_id);
        } else if let Some(clients) = eph.typing.get_mut(&key) {
            clients.remove(&ctx.client_id);
            if clients.is_empty() {
                eph.typing.remove(&key);
            }
        }
    }
    let _ = mgr.events.send(ConversationWireEvent::Typing {
        conversation: conv_id.to_string(),
        participant: actor,
        on,
    });
    Ok(json!({}))
}

fn resolve_actor(principal: &str, declared: Option<&str>) -> Result<String, ConversationError> {
    if let Some(d) = declared
        && d != principal
    {
        return Err(ConversationError::Rejected(Reject::ActorMismatch));
    }
    Ok(principal.to_string())
}

pub(crate) fn req_str<'a>(msg: &'a Value, field: &str) -> Result<&'a str, ConversationError> {
    msg.get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| ConversationError::BadRequest(format!("bad request: {field}")))
}

fn req_u32(msg: &Value, field: &str) -> Result<u32, ConversationError> {
    let raw = msg
        .get(field)
        .and_then(Value::as_u64)
        .ok_or_else(|| ConversationError::BadRequest(format!("bad request: {field}")))?;
    u32::try_from(raw).map_err(|_| ConversationError::BadRequest(format!("bad request: {field}")))
}

pub(crate) fn decode_field<T: DeserializeOwned>(
    msg: &Value,
    field: &str,
) -> Result<T, ConversationError> {
    let val = msg
        .get(field)
        .cloned()
        .ok_or_else(|| ConversationError::BadRequest(format!("bad request: {field}")))?;
    serde_json::from_value(val)
        .map_err(|e| ConversationError::BadRequest(format!("bad request: {field}: {e}")))
}

fn validate_page(value: u32, field: &str) -> Result<(), ConversationError> {
    if !(1..=MAX_PAGE_MESSAGES).contains(&value) {
        return Err(ConversationError::BadRequest(format!(
            "bad request: {field} must be 1-{MAX_PAGE_MESSAGES}"
        )));
    }
    Ok(())
}
