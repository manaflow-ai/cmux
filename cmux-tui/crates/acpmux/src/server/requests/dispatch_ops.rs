use super::*;

pub(super) async fn try_dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &mut Value,
    resolved: Option<&Arc<crate::hub::Session>>,
) -> Result<Option<Value>, RpcError> {
    let reply: Result<Value, RpcError> = match m {
        method::MUX_DETACH => {
            view::detach(hub, conn, &*hub.resolve(session_key(&params)?)?);
            Ok(json!({}))
        }
        method::MUX_VIEW => {
            let done = view::view(hub, conn, &params)?;
            // Showing a hibernated chat wakes its agent, unless an earlier daemon hibernated it
            // (`hub/idle.rs` `wake_for`).
            // The person's own view only: an authored one is a collaborator's presence.
            if params.get("visible").and_then(Value::as_bool) == Some(true)
                && crate::author::author(&params).ok().flatten().is_none()
                && let Ok(session) = hub.resolve(session_key(&params)?)
            {
                hub.wake_for(&session, super::trust_gate::for_web(conn.origin, &params), "click");
                if person_asks(conn) {
                    hub.release_for_view(&session);
                }
            }
            Ok(done)
        }
        method::MUX_ROOMS => view::rooms(hub, conn, &params),
        method::MUX_FOLLOW => view::follow(hub, conn, &params),
        method::MUX_TYPING => {
            let done = view::typing(hub, conn, &params)?;
            // A person typing into a hibernated chat wakes its agent now (`hub/idle.rs`).
            if params.get("on").and_then(Value::as_bool) == Some(true)
                && let Ok(session) = hub.resolve(session_key(&params)?)
            {
                hub.wake_for(&session, super::trust_gate::for_web(conn.origin, &params), "typing");
            }
            Ok(done)
        }
        method::MUX_LIVE => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            match params.get("live") {
                None | Some(Value::Null) => {}
                Some(Value::Bool(live)) => {
                    hub.presence.set_live(*live);
                }
                Some(_) => return Err(RpcError::invalid_params("live must be a boolean")),
            }
            Ok(json!({"live": hub.presence.is_live()}))
        }
        method::MUX_LIVE_LIST => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            let people = serde_json::to_value(hub.presence.live_list()).unwrap_or_default();
            Ok(json!({"live": hub.presence.is_live(), "people": people}))
        }
        method::MUX_HERE_BEAT => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.here_beat(&params)?).unwrap_or_default())
        }
        method::MUX_HERE => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.here_now(&params)?).unwrap_or_default())
        }
        method::MUX_SYNC_PULL => {
            Ok(serde_json::to_value(hub.sync_pull(&params)?).unwrap_or_default())
        }
        method::MUX_SYNC_PUSH => {
            // A mesh link renames only through `mesh_read.rs`'s checked path, not a merge; the
            // person's own peer daemon (its peer token) pushes their offline edits on connect.
            if view::a_link(conn) && !(conn.origin == Origin::Peer && conn.auth.peer_daemon()) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.sync_push(&params).await?).unwrap_or_default())
        }
        method::MUX_MARK_UNREAD => {
            let done = view::mark_unread(hub, &params)?;
            synced_mark(hub, &params, false);
            Ok(done)
        }
        method::MUX_MARK_READ => {
            let done = view::mark_read(hub, &params)?;
            synced_mark(hub, &params, true);
            Ok(done)
        }
        method::MUX_SEEN => view::seen(hub, &params),
        method::MUX_PIN => {
            let p: crate::protocol::events::PinParams = serde_json::from_value(params.clone())
                .map_err(|e| RpcError::invalid_params(format!("_acpmux/pin: {e}")))?;
            let s = hub.resolve(&p.session_id)?;
            hub.set_pinned(&s, p.pinned)?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_APP_REPLY => super::app_reply::check(hub, conn, &params),
        method::MUX_HARNESS_INVENTORY_WATCH => super::inventory_watch::handle(hub, conn, &params),
        // A lending Mac counts once this answer is queued (`server/mod.rs`, `github_owner.rs`).
        super::controls::METHOD => super::controls::handle(hub, conn, &params),
        method::MUX_WATCH => super::list_reply::watch(hub, conn, &params).await,
        method::MUX_EVENTS | method::MUX_ATTACHMENT => {
            // A client reading a chat's records again lost some of its stream (a host left frames
            // out): its next chunk goes whole, a template it can rebuild from (`chunk_deltas.rs`).
            if m == method::MUX_EVENTS
                && conn.chunk_deltas.enabled()
                && let Ok(key) = session_key(&params)
                && let Ok(s) = hub.resolve(key)
            {
                conn.chunk_deltas.forget(&s.id);
            }
            events::dispatch(hub, m, &params, conn.caller()).await
        }
        // A read, for whoever may read the log, as `_acpmux/attachment`.
        method::MUX_TURN_SHOTS => {
            let s = hub.resolve(session_key(&params)?)?;
            let turn = str_param(&params, "turnId")
                .ok_or_else(|| RpcError::invalid_params("turnId is required"))?;
            Ok(crate::hub::turn_shots::turn_shots(&s.id, turn).await)
        }
        // A read, for whoever may read the log; `look` captures the page now (the `look` tool).
        method::MUX_TURN_FRAMES => {
            // A `cmux live` loop's build is in place (`acpmux frame @ --built SOURCE --tree PATH`):
            // a frame in the loop's chat and each chat that worked in its tree. A loop started from
            // a plain terminal names no chat, only its tree.
            if let Some(source) = str_param(&params, "built") {
                if conn.origin != Origin::Local {
                    return Err(RpcError::new(-32003, "a build frame requires the local socket"));
                }
                let tree = str_param(&params, "tree").map(std::path::Path::new);
                let s = match str_param(&params, "sessionId").filter(|k| !k.is_empty()) {
                    Some(key) => Some(hub.resolve(key)?),
                    None if tree.is_some() => None,
                    None => Some(hub.resolve(session_key(&params)?)?),
                };
                let id = s.as_ref().map(|s| s.id.as_str());
                return Ok(Some(crate::hub::turn_frames::built(id, source, tree)));
            }
            let s = hub.resolve(session_key(&params)?)?;
            if params.get("look").and_then(Value::as_bool) == Some(true) {
                return Ok(Some(crate::hub::turn_frames::look(&s.id).await));
            }
            Ok(crate::hub::turn_frames::turn_frames(&s.id, &params).await)
        }
        // The person's own click on a wrap-up card (`customize_run.rs`): an allowlisted
        // `cmux customize` argv, no shell. Never offered to a read-only connection. Only the
        // person runs it: a connection that proved it is the person, or this host's app pane,
        // whose host admits it only with a click's gesture ticket (`gesture_rules`, policy.json).
        // An agent, a peer or a remote writable client never starts a build here.
        method::MUX_CUSTOMIZE_RUN => {
            if !person_asks(conn) {
                return Err(conn.person_only("running cmux customize"));
            }
            crate::customize_run::run(&params).await.map_err(RpcError::invalid_params)
        }
        // `acpmux last`'s pages in one reply, or the chat's reply slot (`requests/last.rs`).
        method::MUX_LAST | method::MUX_LAST_REPLIES => last::handle(hub, m, &params, conn.caller()),
        // A read, for whoever may read the log, as `_acpmux/events` (`hub/queue_text.rs`).
        method::MUX_QUEUE_TEXT => Box::pin(queue_text(hub, &params)).await,
        method::MUX_ROWS => Box::pin(rows(hub, conn, &params)).await,
        method::MUX_MAIL_SEND
        | method::MUX_MAIL_READ
        | method::MUX_MAIL_WAIT
        | method::MUX_MAIL_ACK => mailbox::handle(hub, conn, m, &params).await,
        method::MUX_TEAM_SEND
        | method::MUX_TEAM_INBOX
        | method::MUX_TEAM_READ
        | method::MUX_TEAM_ACK
        | method::MUX_TEAM_LISTEN
        | method::MUX_TEAM_NAVIGATOR
        | method::MUX_TEAM_PICK
        | method::MUX_TEAM_SESSION_INFO
        | method::MUX_TEAM_CUSTOMIZATION
        | method::MUX_TEAM_CUSTOMIZE
        | method::MUX_TEAM_HANDOFF => super::team::handle(hub, conn, m, &params).await,
        method::MUX_REGISTER => {
            // Only a process of this machine, by the pid the kernel gave at accept: the session
            // registered is the one that process runs under, never one it names.
            let pid = match (conn.origin, conn.socket_peer) {
                (super::Origin::Local, crate::sender_harness::SocketPeer::Pid(pid)) => pid,
                _ => {
                    return Err(RpcError::invalid_params(
                        "register is taken only from this machine's unix socket",
                    )
                    .with_data(json!({"reason": "register.origin_refused"})));
                }
            };
            hub.register_request(pid, &params).await
        }
        method::MUX_INBOX_RELAY => {
            // As register: the session served is the one the kernel's pid runs under.
            let pid = match (conn.origin, conn.socket_peer) {
                (super::Origin::Local, crate::sender_harness::SocketPeer::Pid(pid)) => pid,
                _ => {
                    return Err(RpcError::invalid_params(
                        "an inbox relay is taken only from this machine's unix socket",
                    )
                    .with_data(json!({"reason": "inbox_relay.origin_refused"})));
                }
            };
            let home = hub.harness_homes().claude;
            crate::claude_inbox_relay::poll(pid, home, &params, conn.ended.subscribe()).await
        }
        method::MUX_SUCCEED => {
            let s = hub.resolve(session_key(&params)?)?;
            let names: Vec<String> = params
                .get("names")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            hub.succeed(&s, &names)
        }
        method::MUX_ROLE => {
            let op = params.get("op").and_then(Value::as_str).unwrap_or("ls");
            if op == "ls" {
                return Ok(Some(hub.roles_list()));
            }
            let s = hub.resolve(session_key(&params)?)?;
            let address = params.get("address").and_then(Value::as_str).unwrap_or_default();
            match op {
                "claim" => hub.claim_role(&s, address),
                "release" => hub.release_role(&s, address),
                other => Err(RpcError::invalid_params(format!(
                    "op {other:?}: give claim, release or ls"
                ))),
            }
        }
        // An `opId` runs it once, as `_acpmux/archive` (`hub/op_once.rs`).
        method::MUX_RENAME => hub.op_once.run(m, &params, || rename(hub, &params)).await,
        method::MUX_KEEP => {
            let id = str_param(&params, "sessionId")
                .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
            super::ephemeral::keep(conn, id)?;
            Ok(json!({"sessionId": id, "ephemeral": false}))
        }
        method::MUX_KILL => {
            // Cancel on a fork still being made, or made and not yet answered: its request's
            // token names it (`hub/fork_cancel.rs`).
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true)
                && let Some(token) = params.get("cancelToken").and_then(Value::as_str)
            {
                return Ok(Some(json!({"cancelled": hub.cancel_pending_fork(token).await?})));
            }
            let s = hub.resolve(session_key(&params)?)?;
            // A Fork Conversation the person cancelled before using it (`hub/fork_cancel.rs`).
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true) {
                heap(|| hub.cancel_fork(&s)).await?;
                return Ok(Some(json!({"sessionId": s.id, "purged": true})));
            }
            let purge = params.get("purge").and_then(Value::as_bool).unwrap_or(false);
            // `ifIdle`: refused unless idle, checked under the turn lock (`stop_if_idle.rs`).
            let condition = crate::hub::stop_if_idle::StopCondition::from_params(&params)?;
            // Who asked, and the `reason`/`outcome` it gave (`close_why.rs`): recorded, never
            // refused.
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            // A delete that asks for the grace keeps the chat 7 days, restorable
            // (`hub/soft_delete.rs`); one that does not is gone now, as before.
            if purge && crate::hub::soft_delete::asks_grace(&params) {
                return heap(|| hub.soft_delete(&s, condition, why)).await.map(Some);
            }
            heap(|| hub.stop_then_hold(&s, purge, condition, why, &params)).await?;
            Ok(json!({"sessionId": s.id, "purged": purge}))
        }
        // Hibernate an idle session now, or start a hibernated one's agent now (`hub/pause.rs`).
        method::MUX_PAUSE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.pause(&s)).await
        }
        method::MUX_WAKE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.wake(&s)).await
        }
        // Hold a chat, or release it; set or read the fleet hold (`hub/session_hold.rs`).
        method::MUX_SESSION_HOLD => {
            let s = hub.resolve(session_key(&params)?)?;
            let held = params.get("held").and_then(Value::as_bool).unwrap_or(true);
            heap(|| hub.set_session_hold(&s, held)).await
        }
        method::MUX_FLEET_HOLD => hub.set_fleet_hold(&params),
        method::MUX_WATCH_TAKE_OVER => {
            super::chats::watch_take_over(hub, &params, conn.app_origin(hub)).await
        }
        method::MUX_RELEASE_TO_WATCH => {
            super::chats::release_to_watch(hub, &params, conn.origin, conn.socket_peer).await
        }
        method::MUX_QUEUE_EDIT => {
            let s = hub.resolve(session_key(&params)?)?;
            // The queue a restart rebuilds from the logs.
            hub.session_log(&s).await;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            // A peer read the prompt masked (`peer_text.rs`): it may move or send one
            // with a secret, not rewrite it.
            if super::peer_text::masks(conn.origin)
                && str_param(&params, "op") == Some("update")
                && hub.queued_holds_secret(&s, str_param(&params, "promptId").unwrap_or_default())
            {
                return Err(RpcError::invalid_params(
                    "this queued prompt holds a masked secret: edit it on the machine that runs the session",
                ));
            }
            let device = super::remote_guard::sending_device(conn, &params);
            let gated = super::trust_gate::gated(conn.origin, &params);
            hub.queue_edit(&s, &params, control, gated, device.as_deref()).await
        }
        m if queued::handles(m) => queued::handle(hub, conn, m, &params).await,
        method::MUX_SEND_HOP => heap(|| super::send_hop::serve(hub, conn, &params)).await,
        method::MUX_SEND_QUEUE | method::MUX_SEND_STATUS => {
            heap(|| super::outbox::handle(hub, conn, m, &params)).await
        }
        method::MUX_SESSION_AUTH => {
            heap(|| super::session_auth::handle(hub, conn, params.take())).await
        }
        method::MUX_PROMPT_WITHDRAW
        | method::MUX_AGENT_PAIR_RESUME
        | method::MUX_AGENT_HOLD
        | method::MUX_RETRY
        | method::MUX_INBOX_DIGEST => super::agent_messages::handle(hub, conn, m, &params).await,
        method::MUX_PERMISSION_GROUPS => {
            let s = hub.resolve(session_key(&params)?)?;
            let mut list = hub.permission_groups(&s, &params)?;
            // Only the person allows a group (`hub/person.rs`): a reader that
            // is not one is told so, and draws no Allow it cannot give. An enrolled Mac's
            // signed one-time allow still counts here (`macAllowOnce`), which a peer
            // forwarding for its own person may draw (`peer_forward.rs`).
            if !conn.is_person() {
                list["allowRefused"] = json!(crate::hub::person::REASON);
                list["macAllowOnce"] = json!(true);
            }
            Ok(list)
        }
        method::MUX_PERMISSION_GROUP_RESPOND => {
            let s = hub.resolve(session_key(&params)?)?;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            let device = super::remote_guard::sending_device(conn, &params);
            hub.respond_permission_group(
                &s,
                params.take(),
                control,
                conn.is_person(),
                device.as_deref(),
            )
            .await
        }
        method::MUX_PERMISSION_CHAT_REVOKE => {
            let s = hub.resolve(session_key(&params)?)?;
            Ok(hub.revoke_permission_chat(&s))
        }
        method::MUX_PERMISSION_RESPOND => permission_respond::handle(hub, conn, &params).await,
        method::MUX_SET_POLICY => {
            // The chat a proved raise was checked for (`hub/person/policy_grant.rs`).
            let s = resolved_session(hub, resolved, &params)?;
            let policy: PermissionPolicy = str_param(&params, "policy")
                .ok_or_else(|| RpcError::invalid_params("policy is required"))?
                .parse()
                .map_err(RpcError::invalid_params)?;
            refuse_full_access_policy(hub, Some(policy))?;
            crate::hub::restricted::refuse_widening(&s.meta(), policy)?;
            heap(|| hub.set_policy_unless_moving(&s, policy)).await?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_EXPORT => {
            let s = hub.resolve(session_key(&params)?)?;
            let dest = str_param(&params, "dest")
                .map(PathBuf::from)
                .unwrap_or_else(|| crate::config::home().join("bundles"));
            let path = hub.export(&s, &dest).map_err(|e| RpcError::internal(e.to_string()))?;
            Ok(json!({"path": path}))
        }
        method::MUX_IMPORT => {
            let path = str_param(&params, "path")
                .map(PathBuf::from)
                .ok_or_else(|| RpcError::invalid_params("path is required"))?;
            let name = str_param(&params, "name").map(str::to_owned);
            let s = heap(|| hub.import(&path, name)).await?;
            attach(hub, conn, &s.id);
            Ok(hub.session_summary(&s))
        }
        // A file dropped into one of this daemon's chats; a peer's went there (`peer_forward.rs`).
        method::MUX_FILE_PUT => crate::hub::file_uploads::handle(hub, params.take()).await,
        method::MUX_FILE_PUT_BEGIN => {
            crate::hub::file_uploads::handle_begin(hub, params.take()).await
        }
        method::MUX_FILE_PUT_CHUNK => {
            crate::hub::file_uploads::handle_chunk(hub, params.take()).await
        }
        method::MUX_FILE_PUT_FINISH => {
            crate::hub::file_uploads::handle_finish(hub, params.take()).await
        }
        method::MUX_FILE_PUT_CANCEL => {
            crate::hub::file_uploads::handle_cancel(hub, params.take()).await
        }
        method::MUX_FILE_PUT_STATUS => {
            crate::hub::file_uploads::handle_status(hub, params.take()).await
        }
        method::MUX_UPLOADS_KEEP => crate::hub::file_uploads::handle_keep(hub, params.take()).await,
        // Every Claude workflow of this daemon's chats.
        method::MUX_WORKFLOWS => crate::hub::workflow_index::handle(hub, &params),
        // A chat's media, from this connection's handles; a peer's chat went there.
        method::MUX_MEDIA_OPEN | method::MUX_MEDIA_RANGE => {
            crate::hub::media_read::handle(hub, &conn.media, m, &params).await
        }
        // A chat's subagents, running and lately ended, from its subagent tree.
        method::MUX_SUBAGENT_LIST => crate::hub::subagent_list::handle(hub, &params),
        // A subagent's transcript, read from the files Claude Code writes for the chat.
        method::MUX_SUBAGENT_TRANSCRIPT => {
            heap(|| crate::hub::subagent_transcript::handle(hub, &params)).await
        }
        // A chat's older turns, read from its Claude Code transcript (`hub/native_history.rs`).
        method::MUX_NATIVE_HISTORY => crate::hub::native_history::handle(hub, &params).await,
        method::MUX_HANDOFF_PREPARE => {
            heap(|| hub.handoff_prepare(&params, conn.origin.web_class())).await
        }
        method::MUX_HANDOFF_GET => hub.handoff_get(&params),
        method::MUX_HANDOFF_DRAFT => hub.handoff_draft(&params).await,
        method::MUX_HANDOFF_START => handoff_start::handle(hub, conn, &params).await,
        method::MUX_HANDOFF_DISCARD => heap(|| hub.handoff_discard(&params)).await,
        // A session move's wait handoff (`bg_rearm.rs`): the person's, here or from a peer.
        method::MUX_BG_REARM => super::bg_rearm::handle(hub, conn, &params).await,
        // Anything else that names a session goes to the agent untouched, from the unix
        _ => return Ok(None),
    };
    reply.map(Some)
}
