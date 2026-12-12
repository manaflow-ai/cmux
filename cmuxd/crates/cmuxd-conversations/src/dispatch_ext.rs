//! Extended v12 conversation commands (`conversation-draft`, `conversation-inbox-op`, `home-inbox`,
//! `conversation-agent-token`, `conversation-bind`, `conversation-import`).

use crate::dispatch::{decode_field, req_str};
use crate::manager::{
    ConversationCommandContext, ConversationManager, DRAFT_BURST, DRAFT_REFILL_MS,
    MAX_HOME_CHANGE_LOGS, MAX_INBOX_ONCE_ENTRIES,
};
use crate::now_unix_ms;
use crate::queries::build_home_inbox;
use crate::types::{
    ConversationError, ConversationWireEvent, DraftParams, HomeInboxParams, INBOX_OP_ID_MAX,
    ImportedMessage, InboxOp, LOCAL_USER, credentialed,
};
use cmux_conversation::{Change, HomeChangeLog};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

pub(crate) fn cmd_draft(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let params: DraftParams = serde_json::from_value(msg.clone())
        .map_err(|e| ConversationError::BadRequest(format!("bad request: {e}")))?;
    if params.turn.is_empty() || params.turn.len() > 128 {
        return Err(ConversationError::BadRequest("bad request: turn".into()));
    }
    if params.text.len() > 65_536 {
        return Err(ConversationError::BadRequest("bad request: text".into()));
    }
    if !matches!(params.kind.as_str(), "talk" | "thought") {
        return Err(ConversationError::BadRequest("bad request: kind".into()));
    }
    if params.harness.as_ref().is_some_and(|h| h.len() > 64) {
        return Err(ConversationError::BadRequest("bad request: harness".into()));
    }
    {
        let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.check_agent_participant(&params.conversation, ctx.principal)?;
    }
    let published = {
        let mut guard = mgr.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        let eph = &mut *guard;
        let rate_key = (params.conversation.clone(), ctx.principal.to_string());
        let now = Instant::now();
        let (tokens, last) = eph.draft_rate.entry(rate_key).or_insert((DRAFT_BURST, now));
        let elapsed_ms = now.duration_since(*last).as_millis() as u64;
        let refill = u32::try_from(elapsed_ms / DRAFT_REFILL_MS).unwrap_or(DRAFT_BURST);
        if refill > 0 {
            *tokens = (*tokens + refill).min(DRAFT_BURST);
            *last = now
                .checked_sub(Duration::from_millis(elapsed_ms % DRAFT_REFILL_MS))
                .unwrap_or(now);
        }
        let seq_key = (
            params.conversation.clone(),
            ctx.principal.to_string(),
            params.turn.clone(),
        );
        if eph
            .draft_seqs
            .get(&seq_key)
            .is_some_and(|last_seq| params.seq <= *last_seq)
        {
            false
        } else if *tokens == 0 && !params.done {
            return Err(ConversationError::BadRequest(
                "draft refused: rate_limited".into(),
            ));
        } else {
            if *tokens > 0 {
                *tokens -= 1;
            }
            if params.done {
                eph.draft_seqs.remove(&seq_key);
            } else {
                eph.draft_seqs.insert(seq_key, params.seq);
            }
            true
        }
    };
    if published {
        let mut item = json!({
            "type": "draft",
            "conversation": params.conversation,
            "participant": ctx.principal,
            "turn": params.turn,
            "segment": params.segment,
            "seq": params.seq,
            "kind": params.kind,
            "text": params.text,
            "fresh": params.fresh,
            "done": params.done,
        });
        if let Some(map) = item.as_object_mut() {
            if let Some(t) = params.truncated {
                map.insert("truncated".into(), json!(t));
            }
            if let Some(h) = params.harness {
                map.insert("harness".into(), json!(h));
            }
        }
        let _ = mgr.events.send(ConversationWireEvent::Draft {
            conversation: params.conversation,
            participant: ctx.principal.to_string(),
            item,
        });
    }
    Ok(json!({ "published": published }))
}

pub(crate) fn cmd_inbox_op(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let conv_id = req_str(msg, "conversation")?;
    let op_val = msg
        .get("op")
        .cloned()
        .ok_or_else(|| ConversationError::BadRequest("bad request: op".into()))?;
    let dedup_key = match msg.get("op_id").and_then(Value::as_str) {
        None => None,
        Some(id) if !id.is_empty() && id.len() <= INBOX_OP_ID_MAX => {
            Some(format!("{}\0{id}", ctx.principal))
        }
        Some(_) => {
            return Err(ConversationError::BadRequest(format!(
                "bad request: op_id must be a non-empty string of at most {INBOX_OP_ID_MAX} bytes"
            )));
        }
    };
    let req_sig = format!("{conv_id}\0{op_val}");
    if let Some(ref k) = dedup_key {
        let eph = mgr.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((sig, cached)) = eph.inbox_once.get(k) {
            if sig == &req_sig {
                return Ok(cached.clone());
            }
            return Err(ConversationError::IdempotencyConflict { conversation: None });
        }
    }
    let op: InboxOp = serde_json::from_value(op_val)
        .map_err(|e| ConversationError::BadRequest(format!("bad request: op: {e}")))?;
    let state = {
        let mut guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.apply_inbox_op(conv_id, ctx.principal, &op)?
    };
    let _ = mgr.events.send(ConversationWireEvent::Inbox {
        conversation: conv_id.to_string(),
        participant: ctx.principal.to_string(),
        state,
    });
    let mut reply = json!({ "conversation": conv_id, "participant": ctx.principal });
    let st_val =
        serde_json::to_value(state).map_err(|e| ConversationError::Internal(e.to_string()))?;
    if let (Value::Object(dst), Value::Object(src)) = (&mut reply, st_val) {
        dst.extend(src);
    }
    if let Some(k) = dedup_key {
        let mut eph = mgr.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        if eph.inbox_once_order.len() >= MAX_INBOX_ONCE_ENTRIES
            && let Some(old) = eph.inbox_once_order.pop_front()
        {
            eph.inbox_once.remove(&old);
        }
        eph.inbox_once.insert(k.clone(), (req_sig, reply.clone()));
        eph.inbox_once_order.push_back(k);
    }
    Ok(reply)
}

pub(crate) fn cmd_home_inbox(
    mgr: &ConversationManager,
    principal: &str,
    msg: &Value,
) -> Result<Value, ConversationError> {
    let params: HomeInboxParams = serde_json::from_value(msg.clone())
        .map_err(|e| ConversationError::BadRequest(format!("bad request: {e}")))?;
    let typing = mgr.all_typing_map();
    let store = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
    if params.since.is_some() {
        let mut eph = mgr.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        if !eph.home_logs.contains_key(principal) {
            if eph.home_log_order.len() >= MAX_HOME_CHANGE_LOGS
                && let Some(old) = eph.home_log_order.pop_front()
            {
                eph.home_logs.remove(&old);
            }
            eph.home_logs
                .insert(principal.to_string(), HomeChangeLog::new(now_unix_ms()));
            eph.home_log_order.push_back(principal.to_string());
        }
        build_home_inbox(
            &store,
            principal,
            typing,
            &params,
            eph.home_logs.get_mut(principal),
        )
    } else {
        build_home_inbox(&store, principal, typing, &params, None)
    }
}

pub(crate) fn cmd_agent_token(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    if !ctx.is_unix {
        return Err(ConversationError::Forbidden(
            "this conversation command requires a local Unix socket connection".into(),
        ));
    }
    if ctx.principal != LOCAL_USER {
        return Err(ConversationError::Forbidden(
            "only the local user mints agent tokens".into(),
        ));
    }
    let participant = req_str(msg, "participant")?;
    if !credentialed(participant) {
        return Err(ConversationError::BadRequest(
            "participant tokens are only for agents and other people".into(),
        ));
    }
    let token = {
        let mut guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.mint_token(participant)
    };
    let _ = mgr.events.send(ConversationWireEvent::UnbindParticipant {
        participant: participant.to_string(),
    });
    Ok(json!({ "participant": participant, "token": token }))
}

pub(crate) fn cmd_bind(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<(Value, String), ConversationError> {
    if !ctx.is_unix {
        return Err(ConversationError::Forbidden(
            "this conversation command requires a local Unix socket connection".into(),
        ));
    }
    let participant = req_str(msg, "participant")?;
    let token = req_str(msg, "token")?;
    if !credentialed(participant) {
        return Err(ConversationError::BadRequest(
            "only agent participants and other people bind with a token".into(),
        ));
    }
    let valid = {
        let guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.verify_token(participant, token)
    };
    if !valid {
        return Err(ConversationError::Forbidden(format!(
            "conversation agent token is not valid for {participant}"
        )));
    }
    Ok((
        json!({ "participant": participant }),
        participant.to_string(),
    ))
}

pub(crate) fn cmd_import(
    mgr: &ConversationManager,
    ctx: &ConversationCommandContext<'_>,
    msg: &Value,
) -> Result<Value, ConversationError> {
    if !ctx.is_unix {
        return Err(ConversationError::Forbidden(
            "this conversation command requires a local Unix socket connection".into(),
        ));
    }
    if ctx.principal != LOCAL_USER {
        return Err(ConversationError::Forbidden(
            "only the local user imports conversation history".into(),
        ));
    }
    let conv_id = req_str(msg, "conversation")?;
    let messages: Vec<ImportedMessage> = decode_field(msg, "messages")?;
    let outcome = {
        let mut guard = mgr.store.lock().unwrap_or_else(|e| e.into_inner());
        guard.import(conv_id, &messages)?
    };
    if !outcome.imported.is_empty() {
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
        "imported": outcome.imported,
        "skipped": outcome.skipped,
    }))
}
