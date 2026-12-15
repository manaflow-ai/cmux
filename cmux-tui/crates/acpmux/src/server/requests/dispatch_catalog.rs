use super::*;

pub(super) async fn try_dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &mut Value,
) -> Result<Option<Value>, RpcError> {
    let reply: Result<Value, RpcError> = match m {
        method::MUX_WATCH_ADD | method::MUX_WATCH_LS | method::MUX_WATCH_RM => {
            watches::handle(hub, conn, m, &params).await
        }
        method::MUX_SCHEMA => {
            Ok(serde_json::from_str(&crate::schema::SCHEMA.inflate()).unwrap_or(Value::Null))
        }
        // Read-only and the same for every origin, like `_acpmux/schema`.
        method::MUX_PROTOCOL => Ok(crate::protocol::served().clone()),
        // A pure function of the ids asked, the same for every origin (`requests/signature.rs`).
        method::SESSION_SIGNATURE => signature::handle(params.take()),
        // Read on request from the OS, nothing kept (`requests/session_resources.rs`).
        method::MUX_SESSION_RESOURCES => session_resources::handle(hub, &params).await,
        method::MUX_HISTORY => super::history::handle_turns(hub, conn, &params).await,
        method::MUX_SESSION_SEARCH => {
            let s = hub.resolve(session_key(&params)?)?;
            let query = crate::session_search::Query::from_params(&params)
                .map_err(RpcError::invalid_params)?;
            // A first search of a long log reads it whole: off the runtime.
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.session_search(&s.id, &query))
                .await
                .map_err(|e| RpcError::internal(format!("session search stopped: {e}")))?
        }
        // Only the person writes the library: an agent's or a remote client's save could
        // replace a prompt the person types, or shadow one from `agentPane.savedPrompts`.
        method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE if !conn.is_person() => {
            Err(crate::hub::person::person_required("changing saved prompts"))
        }
        method::MUX_STASH_LIST
        | method::MUX_STASH_PUSH
        | method::MUX_STASH_GET
        | method::MUX_STASH_DROP
        | method::MUX_STASH_MOVE => {
            // A stashed draft is the person's unsent text and chips: the person's composer only.
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("the composer's stashed drafts"));
            }
            let (m, params) = (m.to_owned(), params.clone());
            tokio::task::spawn_blocking(move || crate::stash::handle(&m, &params))
                .await
                .map_err(|e| RpcError::internal(format!("the stash stopped: {e}")))?
        }
        method::MUX_PROMPTS_LIST | method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE => {
            let (m, params) = (m.to_owned(), params.clone());
            tokio::task::spawn_blocking(move || crate::prompts::handle(&m, &params))
                .await
                .map_err(|e| RpcError::internal(format!("saved prompts stopped: {e}")))?
        }
        method::MUX_TAG => {
            let s = hub.resolve(session_key(&params)?)?;
            let remove: Vec<String> = params
                .get("remove")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            // Only `acpmux register` marks a chat registered (`hub/register.rs`), and the daemon's
            // own record decides it; the tag shows it, so no client sets or removes it.
            let set = params.get("set").and_then(Value::as_object);
            if set.is_some_and(|m| m.contains_key(crate::hub::register::REGISTERED_TAG))
                || remove.iter().any(|k| k == crate::hub::register::REGISTERED_TAG)
            {
                return Err(RpcError::invalid_params(format!(
                    "{} is set only by `acpmux register`",
                    crate::hub::register::REGISTERED_TAG
                ))
                .with_data(json!({"reason": "tag.reserved"})));
            }
            hub.set_tags_answered(
                &s,
                set,
                &remove,
                params.get("ttlSeconds").and_then(Value::as_u64),
            )?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_DETACH_PARENT => super::lane_parent::detach(hub, &params),
        // One tag with one value, so a page relay can allow it without
        // reading tag names (`_acpmux/tag` may set any tag).
        // An `opId` runs it once (`hub/op_once.rs`): a resend after a lost reply answers the
        // first result and writes nothing, so a late resend never undoes a later unarchive.
        method::MUX_ARCHIVE => {
            hub.op_once
                .run(m, &params, || async {
                    let s = hub.resolve(session_key(&params)?)?;
                    let archived =
                        params.get("archived").and_then(Value::as_bool).ok_or_else(|| {
                            RpcError::invalid_params("archived must be true or false")
                        })?;
                    // `hub/inactive_archive.rs`: nothing logged when nothing changes (an unarchive of a
                    // chat that is not archived); `changed` says which.
                    // An unarchive also takes a settled chat's reason (`hub/auto_settle.rs`).
                    let changed = if archived {
                        hub.set_archived(&s, true, false)?
                    } else {
                        hub.unarchive(&s)?
                    };
                    let mut summary = hub.session_summary(&s);
                    if let Some(obj) = summary.as_object_mut() {
                        obj.insert("changed".into(), Value::Bool(changed));
                    }
                    Ok(summary)
                })
                .await
        }
        // A deleted chat back inside its grace, and the deleted chats (`hub/soft_delete.rs`).
        method::MUX_UNDELETE => hub.undelete(session_key(&params)?),
        method::MUX_DELETED => Ok(hub.deleted_chats()),
        // A true archive: the chat's log goes into one compressed file (`hub/cold_archive.rs`).
        method::MUX_COLD_ARCHIVE => {
            // Local only, as `_acpmux/retention` (`server/worktrees.rs`): it rewrites the disk.
            if conn.origin.web_class() {
                return Err(RpcError::method_not_found(&format!(
                    "{} (not served to a remote WebSocket connection or a peer)",
                    method::MUX_COLD_ARCHIVE
                )));
            }
            let s = hub.resolve(session_key(&params)?)?;
            let archived = params
                .get("archived")
                .and_then(Value::as_bool)
                .ok_or_else(|| RpcError::invalid_params("archived must be true or false"))?;
            hub.cold_archive_request(s, archived).await
        }
        method::MUX_AUTO_SESSION_SET
        | method::MUX_AUTO_SESSION_MOVE
        | method::MUX_CHAT_MOVE
        | method::MUX_AUTO_SESSION_LEFTOVER
        | method::MUX_AUTO_SESSION_WAKE
        | method::MUX_AUTO_SESSION_TRANSCRIPT => Err(RpcError::method_not_found(m)),
        // One tag with a session as its value: never another tag (`_acpmux/tag`).
        method::MUX_SIDE => {
            let s = hub.resolve(session_key(&params)?)?;
            let chat = params.get("chat").and_then(Value::as_str).ok_or_else(|| {
                RpcError::invalid_params("chat (the side chat's chat) is required")
            })?;
            // The exact session id, never a name or a prefix.
            let chat = hub.resolve(chat).ok().filter(|c| c.id == chat).ok_or_else(|| {
                RpcError::not_found(format!("no chat with the session id {chat:?}"))
            })?;
            // A fork of the chat, or a session this same connection just made with `session/new`
            // (the repo tour's task, which has no parent): never a session someone else made.
            hub.mark_side(&s, &chat, conn.created_here(&s.id))?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_HARNESS_ENABLE => {
            super::harness_enable::handle(hub, conn.origin, &params).await
        }
        method::MUX_HARNESS_DISABLE => {
            super::harness_enable::disable(hub, conn.origin, &params).await
        }
        name if super::agent_login::METHODS.contains(&name) => {
            super::agent_login::handle(hub, name, &params).await
        }
        name if super::harness_admin::METHODS.contains(&name) => {
            heap(|| super::harness_admin::handle(hub, conn.origin, name, &params)).await
        }
        method::MUX_ROUTE_LIST
        | method::MUX_ROUTE_SHOW
        | method::MUX_ROUTE_ADD
        | method::MUX_ROUTE_EDIT
        | method::MUX_ROUTE_REMOVE
        | method::MUX_ROUTE_RESTORE
        | method::MUX_ROUTE_TEST
        | method::MUX_ROUTE_DEFAULT_SET
        | method::MUX_CHAT_ROUTE_SET => {
            if m == method::MUX_ROUTE_TEST && params["listModels"] == true && !conn.is_person() {
                return Err(conn.person_only("checking a model connection"));
            }
            let reply = heap(|| super::routes::handle(hub, conn.origin, m, &params)).await;
            if reply.is_ok() && super::connections::changes_connections(m) {
                super::connections::announce_later(hub);
            }
            reply
        }
        // Recorded in the account lifecycle around the sign-in itself (`account_lifecycle.rs`).
        name if super::account_sign_in::lifecycle::handles(name) => {
            heap(|| super::account_sign_in::lifecycle::handle(hub, conn, name, &params)).await
        }
        method::MUX_ACCOUNTS | method::MUX_ACCOUNT_SET | method::MUX_ACCOUNT_USAGE => {
            let reply = heap(|| super::accounts::handle(hub, conn.origin, m, &params)).await;
            if reply.is_ok() && super::connections::changes_connections(m) {
                super::connections::announce_later(hub);
            }
            reply
        }
        method::MUX_CONNECTIONS_GROK_HOOK => Err(RpcError::method_not_found(m)),
        name if super::connections::METHODS.contains(&name) => {
            // A connection's token goes to the person's app, never to an agent acpmux runs: only a
            // connection that proved the person reads one (`connections::reads_token`).
            if super::connections::reads_token(name) && !conn.is_person() {
                return Err(conn.person_only("reading a connection's token"));
            }
            heap(|| super::connections::handle(hub, conn.origin, name, &params)).await
        }
        method::ACP_TRUST_GET | method::ACP_TRUST_SET => {
            // Recorded here, not on a peer: only a folder that exists here (`remote_guard.rs`).
            if m == method::ACP_TRUST_SET && conn.origin != Origin::Local {
                let origin = conn.app_origin(hub);
                super::remote_guard::local_trust_folder(hub, origin, conn.auth, &params).await?;
            }
            super::trust_gate::answer(hub, m, &params).await
        }
        method::MUX_SET_RULES => {
            let s = hub.resolve(session_key(&params)?)?;
            let rules = params.get("rules").cloned().filter(|r| !r.is_null());
            if let Some(r) = &rules {
                crate::hub::rules::validate(r).map_err(RpcError::invalid_params)?;
            }
            hub.set_rules_answered(&s, rules)?;
            Ok(hub.session_summary(&s))
        }
        method::AGENT_SESSION_TURN_PREPARE => {
            let s = hub.resolve(session_key(&params)?)?;
            let prompt_id = params
                .get("prompt_id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("prompt_id is required"))?;
            let expected_workspace = std::env::var("CMUX_PLATFORM_WORKSPACE_ID")
                .map_err(|_| RpcError::invalid_params("Cloud workspace is not configured"))?;
            let expected_machine = std::env::var("CMUX_PLATFORM_MACHINE_ID")
                .map_err(|_| RpcError::invalid_params("Cloud machine is not configured"))?;
            if let Some(workspace) = params.get("workspace").and_then(Value::as_str)
                && expected_workspace != workspace
            {
                return Err(RpcError::invalid_params("workspace does not match session"));
            }
            if let Some(machine) = params.get("machine").and_then(Value::as_str)
                && expected_machine != machine
            {
                return Err(RpcError::invalid_params("machine does not match daemon"));
            }
            if params.get("generation").is_some_and(|v| v.as_u64().is_none()) {
                return Err(RpcError::invalid_params("generation must be a number"));
            }
            let generation = params.get("generation").and_then(Value::as_u64);
            let attempt_id = params.get("attempt_id").and_then(Value::as_str).unwrap_or(prompt_id);
            let budget = preparation_budget(params.get("deadline_ms"), crate::store::now_ms())?;
            let expires = tokio::time::Instant::now() + budget;
            let cancellation = conn.preparation_cancel(&s.id);
            let ended = conn.ended.subscribe();
            let workspace = params
                .get("workspace")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("workspace is required"))?;
            let machine = params
                .get("machine")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("machine is required"))?;
            let generation =
                generation.ok_or_else(|| RpcError::invalid_params("generation is required"))?;
            let _ = (
                s,
                prompt_id,
                workspace,
                machine,
                generation,
                attempt_id,
                budget,
                expires,
                cancellation,
                ended,
            );
            Err(RpcError::invalid_params("cloud turn preparation is retired"))
        }
        method::AGENT_SESSION_TURN_ABANDON => {
            let s = hub.resolve(session_key(&params)?)?;
            let prompt_id = params
                .get("prompt_id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("prompt_id is required"))?;
            let generation = params
                .get("generation")
                .and_then(Value::as_u64)
                .ok_or_else(|| RpcError::invalid_params("generation is required"))?;
            params
                .get("attempt_id")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("attempt_id is required"))?;
            // Cloud turn preparation is retired (above), so no prepared turn exists to abandon.
            let _ = (s, prompt_id, generation);
            Ok(json!({"abandoned": false}))
        }
        method::MUX_INBOX_SUBSCRIPTION_SET
        | method::MUX_INBOX_SUBSCRIPTION_REMOVE
        | method::MUX_INBOX_SUBSCRIPTIONS => {
            let s = hub.resolve(session_key(&params)?)?;
            // A binding belongs to the resolved recipient.  The person's connection may manage
            // it, or the recipient's own agent may manage its own threads; no other session may
            // claim an owner by putting a different id in the request.
            // The app's own pane (`person_asks`) is the person too: it never sends
            // `_acpmux/person_prove`, so a gate on `is_person` alone refused the pane's held
            // messages panel ("Couldn't read the held messages", Leo 2026-11-22).
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
                    "inbox_subscription.other_session: only the person or the chat's own agent manages its bindings",
                )
                .with_data(json!({"reason": "inbox_subscription.other_session"}));
                return Err(conn.refusal("managing another chat's inbox subscription", other));
            }
            // Include records still held during a deferred append and journal records after a
            // restart, using the same session-scoped load path as the inbox itself.
            hub.session_log(&s).await;
            let thread = || {
                params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .filter(|v| !v.is_empty())
                    .ok_or_else(|| RpcError::invalid_params("threadId is required"))
            };
            match m {
                method::MUX_INBOX_SUBSCRIPTION_SET => hub.set_inbox_subscription(&s, thread()?),
                method::MUX_INBOX_SUBSCRIPTION_REMOVE => {
                    hub.remove_inbox_subscription(&s, thread()?)
                }
                _ => hub.inbox_subscriptions(&s),
            }
        }
        method::MUX_INBOX_THREADS | method::MUX_INBOX_THREAD | method::MUX_INBOX_REPLY => {
            let s = hub.resolve(session_key(&params)?)?;
            // The person's, or the chat's own agent's: no other session reads or answers for it.
            // An old acpmux CLI or an agent's shell that declared no terminal is an agent's too
            // (`cli_caller.rs`).
            // The app's own pane (`person_asks`) is the person too: it never sends
            // `_acpmux/person_prove`, so a gate on `is_person` alone refused the pane's held
            // messages panel ("Couldn't read the held messages", Leo 2026-11-22).
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
                    "inbox.other_session: only the person or the chat's own agent reads its inbox",
                )
                .with_data(json!({"reason": "inbox.other_session"}));
                return Err(conn.refusal("reading another chat's inbox", other));
            }
            // Its inbox is restored from its log (`restore_queue`): read once that load is done.
            hub.session_log(&s).await;
            let text_of = |k: &str| params.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
            let thread = || {
                text_of("threadId").ok_or_else(|| RpcError::invalid_params("threadId is required"))
            };
            match m {
                method::MUX_INBOX_THREADS if params.get("search").is_some() => {
                    let query = text_of("search")
                        .ok_or_else(|| RpcError::invalid_params("search needs text"))?;
                    let needle = crate::chats::search::Needle::parse(query)
                        .map_err(RpcError::invalid_params)?;
                    let before = params.get("before").and_then(Value::as_u64);
                    let hub = Arc::clone(hub);
                    tokio::task::spawn_blocking(move || hub.search_held_inbox(&s, &needle, before))
                        .await
                        .map_err(|e| RpcError::internal(format!("inbox search stopped: {e}")))?
                }
                method::MUX_INBOX_THREADS => {
                    // Its held count reads the surge journal's tail from the log: read here, off
                    // the worker, not queued on the blocking pool. Under load the pool's queue
                    // held this read behind every other blocking job (2026-11-27:
                    // `acpmux session inbox` 60 s+); the read itself takes no hub-wide lock.
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let before = params.get("before").and_then(Value::as_u64);
                    Ok(crate::qos::off_worker(|| hub.inbox_threads_page(&s, limit, before)))
                }
                method::MUX_INBOX_THREAD => {
                    let mark = params.get("markRead").and_then(Value::as_bool).unwrap_or(false);
                    let thread = thread()?;
                    // Held messages that left memory are read from the log (`inbox_surge.rs`),
                    // off the worker and not behind the blocking pool's queue, as above.
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let mut reply =
                        crate::qos::off_worker(|| hub.inbox_thread_whole(&s, thread, mark))?;
                    // A page of the newest `limit` messages; `more` says the rest are there.
                    if let (Some(limit), Some(list)) =
                        (limit, reply.get_mut("messages").and_then(Value::as_array_mut))
                    {
                        let total = list.len();
                        list.truncate(limit.max(1));
                        if let Some(map) = reply.as_object_mut() {
                            map.insert("total".into(), json!(total));
                            map.insert("more".into(), json!(total > limit.max(1)));
                        }
                    }
                    Ok(reply)
                }
                _ => {
                    let text = text_of("text")
                        .ok_or_else(|| RpcError::invalid_params("text is required"))?;
                    hub.inbox_reply(&s, thread()?, text).await
                }
            }
        }
        method::MUX_SET_TURN_CAP => {
            let s = hub.resolve(session_key(&params)?)?;
            if let Some(value) = params.get("turnCapMs") {
                // The person's: the app, or the local socket with no agent behind it. A
                // session's agent never lifts a cap, its own or another's.
                // A caller token this daemon does not know is an agent's all the same.
                // So is an old acpmux CLI or a shell that declared no terminal (`cli_caller.rs`).
                if !conn.is_person() && (conn.origin != Origin::Local || conn.agent_side()) {
                    return Err(conn.person_only("changing a session's turn cap"));
                }
                let cap = match value {
                    Value::Null => None,
                    v => Some(v.as_u64().ok_or_else(|| {
                        RpcError::invalid_params("turnCapMs must be a whole number of ms or null")
                    })?),
                };
                hub.set_turn_cap_answered(&s, cap)?;
            }
            let meta = s.meta();
            Ok(json!({
                "sessionId": s.id,
                "turnCapMs": meta.turn_cap_ms,
                "effectiveTurnCapMs": crate::hub::turn_cap::turn_cap_ms(&meta),
            }))
        }
        _ => return Ok(None),
    };
    reply.map(Some)
}
