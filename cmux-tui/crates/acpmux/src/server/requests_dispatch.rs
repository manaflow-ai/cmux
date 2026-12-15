async fn dispatch_method(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
    received: tokio::time::Instant,
) -> Result<Value, RpcError> {
    match m {
        method::MUX_MESH_CONTROL => super::mesh_control_send::handle(hub, conn, &params).await,
        method::MUX_BRIEFS => briefs::list(hub, conn, params).await,
        method::MUX_REPORT => briefs::report(hub, conn, params).await,
        method::MUX_TASK_NEW => briefs::task_new(hub, conn, params).await,
        method::MUX_TASKS => briefs::tasks(hub, conn, params).await,
        method::MUX_WHO_ELSE => {
            hub.who_else(&params, conn.origin == Origin::Local, conn.origin == Origin::Peer).await
        }
        method::MUX_WORKSPACE_ROSTER if conn.origin == Origin::Local => {
            hub.workspace_roster(&params)
        }
        method::MUX_SEND_FANOUT if conn.origin == Origin::Local => {
            Ok(crate::send_fanout::handle(conn.caller(), &params, crate::store::now_ms()))
        }
        method::MUX_SEND_FANOUT => Ok(serde_json::json!({"fanout": null})),
        method::MUX_RESOLVE => {
            let names_hosts = conn.auth != ConnAuth::ReadOnlyDevice && conn.origin != Origin::Peer;
            let exact = params.get("exactSessionId").and_then(Value::as_bool) == Some(true);
            let query = if exact {
                str_param(&params, "sessionId")
                    .or_else(|| str_param(&params, "query"))
                    .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?
            } else {
                str_param(&params, "query")
                    .ok_or_else(|| RpcError::invalid_params("query is required"))?
            };
            let bead_only = params.get("bead").and_then(Value::as_bool) == Some(true);
            if conn.origin == Origin::Peer {
                let query = Hub::validate_owner_selector(query)?;
                hub.locate_owner(query, bead_only, exact, names_hosts)
            } else {
                if exact {
                    hub.locate_exact(query, names_hosts)
                } else {
                    hub.locate(query, bead_only, names_hosts)
                }
            }
        }
        method::INITIALIZE => initialize::initialize(hub, conn, &params),
        method::AUTHENTICATE => Ok(json!({})),
        method::MUX_GITHUB_APP_LEASE => {
            if conn.origin != Origin::Local {
                return Err(RpcError::new(
                    -32040,
                    "the app lends its sign-in over the unix socket only",
                ));
            }
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("lending the cmux sign-in"));
            }
            hub.github_app.set(&params)
        }
        method::MUX_GITHUB_REST => {
            if conn.origin != Origin::Local {
                return Err(RpcError::new(
                    -32040,
                    "the app's GitHub calls come over the unix socket only",
                ));
            }
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("the app's GitHub calls"));
            }
            crate::github_rest_op::serve(params, &hub.github_app).await
        }
        method::MUX_GITHUB_ACTION => super::github_lane::handle(hub, conn, params).await,
        method::MUX_PERSON_PROVE => {
            if conn.settle_prove(hub, &params).await {
                Ok(json!({"person": true}))
            } else {
                Err(RpcError::new(
-32000,
"the person proof does not answer this connection's challenge under this daemon's key (it comes after initialize)",
)
.with_data(json!({"reason": crate::hub::person::PROOF_REFUSED})))
            }
        }
        method::MUX_APPROVERS_SET if conn.is_person() => hub.person.approvers.set(&params),
        method::MUX_APPROVERS if conn.is_person() => Ok(hub.person.approvers.list()),
        method::MUX_APPROVERS_SET | method::MUX_APPROVERS => {
            Err(crate::hub::person::person_required("changing or reading trusted approvers"))
        }
        method::MUX_MAC_APPROVER_SET if conn.is_person() => {
            let set = hub.person.macs.set_own(&params);
            #[cfg(all(feature = "hub-carrier", not(test)))]
            if set.is_ok() {
                crate::consent_grant_service::collect_if_open(hub);
            }
            set
        }
        method::MUX_MAC_APPROVER_SET => {
            Err(crate::hub::person::person_required("setting this Mac's approver key"))
        }
        method::MUX_MAC_APPROVERS if conn.origin.web_class() => Err(RpcError::invalid_params(
            "the enrolled Macs are read only on this machine, over its unix socket or app",
        )),
        method::MUX_MAC_APPROVERS => {
            let mut view = hub.person.macs.view(&params);
            if let Some(fields) = view.as_object_mut() {
                fields.insert("thisMacPhones".into(), json!(hub.person.approvers.peer_entries()));
                fields
                    .insert("thisMacPhonePrefix".into(), json!(hub.person.approvers.peer_prefix()));
            }
            Ok(view)
        }
        super::browser_workspaces::SET => hub.person.browser_workspaces.set(conn, &params),
        super::browser_workspaces::READ => hub.person.browser_workspaces.read(conn).await,
        method::MUX_WORKSPACE_ROOTS_SET if conn.is_person() => {
            hub.person.set_workspace_roots(&params)
        }
        method::MUX_WORKSPACE_ROOTS_SET => {
            Err(crate::hub::person::person_required("changing the workspace folders"))
        }
        method::MUX_NEW_CHAT_PICKS_SET if conn.is_person() => {
            hub.person.set_new_chat_picks(&params)
        }
        method::MUX_NEW_CHAT_PICKS_SET => {
            Err(crate::hub::person::person_required("changing the new chat picks"))
        }
        method::MUX_PERSON_HOLDS => {
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "_acpmux/person_holds is accepted only over the local unix socket",
                ));
            }
            let calls = conn.holds_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if calls >= crate::hub::person::HOLDS_PER_CONNECTION {
                return Err(RpcError::new(
                    -32000,
                    "this connection asked _acpmux/person_holds too often: open a new connection",
                )
                .with_data(json!({"reason": crate::hub::person::HOLDS_LIMIT})));
            }
            let nonce = str_param(&params, "nonce")
                .filter(|n| crate::hub::person::valid_key(n))
                .ok_or_else(|| {
                    RpcError::invalid_params("nonce must be 64 lowercase hex characters")
                })?;
            match hub.person.holds(nonce) {
                Some(proof) => Ok(json!({"instance": hub.person.instance(), "proof": proof})),
                None => Err(RpcError::new(-32000, "this daemon holds no person key")
                    .with_data(json!({"reason": crate::hub::person::NO_KEY}))),
            }
        }
        method::MUX_PERSON_ENROLL => {
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "_acpmux/person_enroll is accepted only over the local unix socket",
                )
                .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
            }
            let key = str_param(&params, "key")
                .ok_or_else(|| RpcError::invalid_params("key is required"))?;
            let signed = cmux_link::app_caller::signed_app_build();
            let verified = match (signed, conn.peer.as_ref()) {
                (true, Some(token)) => match cmux_link::app_caller::verify_containing_app(token) {
                    Ok(()) => true,
                    Err(why) => {
                        tracing::warn!("person_enroll refused: {why}");
                        return Err(RpcError::new(
                            -32000,
                            "only the cmux app that contains this daemon may enroll a person key",
                        )
                        .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
                    }
                },
                (true, None) => {
                    return Err(RpcError::new(-32000, "the peer's audit token is unknown")
                        .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
                }
                (false, _) if conn.transport.provisioner() => {
                    return hub.person.provision(key);
                }
                (false, _) => false,
            };
            hub.person.enroll(key, verified)
        }
        m if super::machine_relays::handles(m) => {
            super::machine_relays::dispatch(hub, conn, m, &params).await
        }
        method::MUX_KEYS_MINT => super::keys_relay::mint(hub, conn, &params).await,
        method::SESSION_LOAD => session_open::load(hub, conn, resolved.as_ref(), &params),
        method::SESSION_RESUME => session_open::resume(hub, conn, resolved.as_ref(), &params),
        method::SESSION_LIST => super::list_reply::acp_list(hub, conn, &params).await,
        method::SESSION_PROMPT => {
            let felt_started = std::time::Instant::now();
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            if let Some(generation) =
                mux_meta(&params).and_then(|m| m.get("sessionCreatedAt")).and_then(Value::as_u64)
                && s.meta().created_at != generation
            {
                return Err(RpcError::invalid_params(
                    "this prompt was sent to an earlier session of this id; it is not run",
                )
                .with_data(json!({"reason": "stale_generation", "retryable": false})));
            }
            let admission = crate::hub::prompt_admission::admit(&s, &hub.scope, received).await;
            let answer_due = admission.answer_due();
            attach(hub, conn, &s.id);
            if person_asks(conn) {
                super::lane_parent::person_wrote(hub, &s);
            }
            let mut blocks = params
                .get("prompt")
                .and_then(Value::as_array)
                .cloned()
                .or_else(|| {
                    params
                        .get("text")
                        .and_then(Value::as_str)
                        .map(|t| vec![json!({"type": "text", "text": t})])
                })
                .ok_or_else(|| {
                    RpcError::invalid_params("prompt must be an array of content blocks")
                })?;
            let sent_text = crate::suggestion_gate::prompt_text(&blocks);
            let web = super::remote_guard::control_of(conn.origin, conn.auth, &params)
                == crate::hub::Control::Web;
            let mut owned = if web {
                crate::attach::OwnedUploads(Vec::new())
            } else {
                prompt_preparation(
                    answer_due,
                    "prompt_uploads::owned",
                    crate::prompt_uploads::owned_paths(&s.id, &blocks),
                )
                .await
                .map(crate::attach::OwnedUploads)?
            };
            crate::prompt_context::apply(mux_meta(&params), web, &mut blocks)?;
            crate::tool_mentions::add_note(&mut blocks);
            let provenance =
                crate::hub::Hub::prompt_provenance(&params, conn.origin, conn.is_trigger())?;
            let given_provenance = provenance.is_some();
            let author = crate::author::of_person_prompt(&params)?;
            let notice = crate::prompt_provenance::notice_checked(&params)?;
            if notice.is_some() && web {
                return Err(crate::prompt_provenance::notice_origin_refused());
            }
            let notice_sender = notice
                .as_ref()
                .and_then(|n| n.get("sender"))
                .and_then(Value::as_str)
                .map(str::to_owned);
            let provenance = match &notice {
                Some(n) => Some(crate::prompt_provenance::notice(n, &s.id)),
                None => provenance.or_else(|| author.as_ref().map(|a| a.provenance())),
            };
            let person_message = crate::author::of_provenance(provenance.as_ref()).is_some();
            let bridged = crate::hub::desktop_bridge::bridged_sender(&params).map(str::to_owned);
            let caller = conn.caller().map(str::to_owned).or(bridged);
            let provenance = match (provenance, caller.as_deref()) {
                (None, Some(caller)) if !conn.is_person() && caller != s.id => {
                    hub.resolve(caller).ok().map(|from| {
                        let name = from.meta().name;
                        crate::prompt_provenance::with_subagent(
                            crate::prompt_provenance::session_message(&from.id, &name, &s.id),
                            &params,
                        )
                    })
                }
                (provenance, _) => provenance,
            };
            let relayed = (conn.origin == super::Origin::Local && conn.caller().is_none())
                .then(|| crate::prompt_provenance::relay_sender(&params))
                .flatten()
                .and_then(|sender| sender.relay)
                .map(|relay| relay.name());
            let declared = crate::hub::declared_sender(&params)?.or(relayed);
            let peer_host = (conn.origin == super::Origin::Peer && conn.auth.peer_daemon() && !web)
                .then(|| mux_meta(&params).and_then(|m| m.pointer("/messageSender/host")))
                .flatten()
                .and_then(Value::as_str);
            let declared = declared.map(|name| crate::hub::on_peer_host(name, peer_host));
            let provenance = provenance.map(|provenance| {
                crate::prompt_provenance::stamp_declared(provenance, declared.as_deref())
            });
            let class = crate::prompt_class::declared(&params)?;
            let thread = crate::hub::inbox::explicit_thread(mux_meta(&params))?;
            let provenance = provenance.or_else(|| {
                let own = s.meta().name;
                let name = declared
                    .as_deref()
                    .filter(|name| conn.origin == super::Origin::Peer || *name != own)?;
                let named = crate::prompt_provenance::named_sender(name, &s.id);
                let harness = (conn.origin == super::Origin::Local)
                    .then(|| crate::prompt_provenance::declared_harness(&params))
                    .flatten()
                    .and_then(|declared| declared.harness);
                Some(match harness {
                    Some(harness) => crate::prompt_provenance::with_claimed(
                        named,
                        [(crate::prompt_provenance::FROM_HARNESS, harness)],
                    ),
                    None => named,
                })
            });
            let provenance =
                stamp_bound_sender(hub, conn, &s.id, &params, provenance, person_message);
            let provenance = provenance.map(|p| {
                crate::prompt_provenance::stamp_chief(p, |id| {
                    hub.resolve(id).ok().filter(|from| from.id == id).map(|from| from.meta())
                })
            });
            let transport = transport_of(conn);
            let unproven_owner = provenance.is_none()
                && !person_admitted(conn, &params)
                && declared.is_none()
                && (owner_terminal(conn, &params) || app_pane_unproven(conn, &params));
            let provenance = match provenance {
                Some(p) => Some(crate::prompt_provenance::observed(p, transport)),
                None if unproven_owner || person_admitted(conn, &params) => None,
                None if conn.caller() == Some(s.id.as_str()) => {
                    let name = hub.session_name(&s.id);
                    let note = crate::prompt_provenance::with_subagent(
                        crate::prompt_provenance::session_message(&s.id, &name, &s.id),
                        &params,
                    );
                    Some(crate::prompt_provenance::observed(note, transport))
                }
                None => Some(crate::sender_program::on_unverified(
                    crate::prompt_provenance::unverified(
                        &s.id,
                        transport,
                        claimed_labels(conn, &params),
                    ),
                    &params,
                )),
            };
            let provenance = crate::hub::cold_wake::stamp_due(provenance, &params);
            let token = crate::sender_token::matched(&params);
            let provenance = provenance.map(|p| crate::sender_token::label(p, token));
            let provenance = provenance.map(|p| match conn.origin {
                super::Origin::Peer => {
                    let via = mux_meta(&params).and_then(|m| m.get("via")).and_then(Value::as_str);
                    let p = crate::prompt_provenance::forwarded_by_peer(p, via);
                    if conn.auth.peer_daemon()
                        && crate::prompt_provenance::resend_waited(mux_meta(&params))
                    {
                        crate::prompt_provenance::mark_waited(p)
                    } else {
                        p
                    }
                }
                _ => p,
            });
            let within = crate::prompt_class::within(&params);
            let provenance = provenance.map(|p| crate::prompt_provenance::mark_within(p, within));
            let agent = notice_sender
                .or(declared)
                .or_else(|| conn.caller().map(|id| hub.session_name(id)))
                .filter(|_| !person_message);
            let flag = |k| mux_meta(&params).and_then(|m| m.get(k)).and_then(Value::as_bool);
            let steer = flag("steer").or_else(|| params.get("steer").and_then(Value::as_bool));
            let steer = steer.unwrap_or(false);
            let gather = flag(crate::hub::cold_wake::GATHER_META) == Some(true);
            if gather {
                let fire = mux_meta(&params)
                    .and_then(|m| m.pointer("/notice/severity"))
                    .and_then(Value::as_str)
                    == Some("fire");
                let wakes_now = flag("interrupt") == Some(true)
                    || flag("steerNow") == Some(true)
                    || flag("wakeOrFail") == Some(true);
                if let Some(refused) =
                    crate::hub::cold_wake::gather_refusal(agent.is_some(), class, fire, wakes_now)
                {
                    return Err(refused);
                }
            }
            let provenance = provenance.map(|mut p| {
                if gather {
                    p.set(crate::hub::cold_wake::GATHER_META, json!(true));
                }
                p
            });
            let provenance = provenance.map(|p| {
                let lane_of_caller = conn.caller().is_some_and(|c| {
                    c != s.id && hub.lane_report_parent(&s.id).as_deref() == Some(c)
                });
                let steers_in = steer && s.turn().is_some();
                if steers_in || !lane_of_caller {
                    return p;
                }
                crate::prompt_provenance::subagent_gets_reply(p)
            });
            let prompt_id = mux_meta(&params)
                .and_then(|m| m.get("promptId"))
                .and_then(Value::as_str)
                .filter(|p| !p.is_empty())
                .map(str::to_owned);
            let message_id = mux_meta(&params)
                .and_then(|m| m.get("messageId"))
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .map(str::to_owned);
            let from_peer = conn.origin == super::Origin::Peer && conn.auth.peer_daemon() && !web;
            let message_sender = from_peer
                .then(|| mux_meta(&params).and_then(|m| m.get("messageSender")))
                .flatten()
                .and_then(|raw| crate::prompt_provenance::links::peer(raw, provenance.as_ref()));
            let mut on_accepted = Some(composer::on_accepted(hub, conn, &s, &params)?);
            let supersede = crate::hub::supersede_key(&params)?.filter(|_| !person_message);
            let supersede_set = supersede.is_some();
            let inbox_on =
                match prompt_preparation(answer_due, "hub.config.read", hub.config.read()).await {
                    Ok(config) => config.agent_inbox(),
                    Err(error) => {
                        preserve_owned_uploads_for_retry(&mut owned);
                        return Err(error);
                    }
                };
            if crate::prompt_uploads::any(&blocks) {
                let (hub, s, id) = (hub.clone(), s.clone(), prompt_id.clone());
                let resend = flag("resend") == Some(true);
                let resolved = tokio::task::spawn_blocking(move || {
                    match crate::prompt_uploads::resolve(&s.id, web, &mut blocks) {
                        Err(_)
                            if id.as_deref().is_some_and(|id| hub.knows_prompt(&s, id, resend)) =>
                        {
                            Ok(blocks)
                        }
                        result => result.map(|()| blocks),
                    }
                });
                blocks = match prompt_preparation(answer_due, "prompt_uploads::resolve", resolved)
                    .await
                {
                    Ok(result) => result.map_err(|e| RpcError::internal(e.to_string()))??,
                    Err(error) => {
                        preserve_owned_uploads_for_retry(&mut owned);
                        return Err(error);
                    }
                };
            }
            let mut saved = None;
            if crate::attach::any(&blocks) {
                crate::attach::check_wire(&params)?;
                let id = s.id.clone();
                let received = tokio::task::spawn_blocking(move || {
                    crate::attach::receive(&id, web, &mut blocks).map(|saved| (blocks, saved))
                });
                (blocks, saved) =
                    match prompt_preparation(answer_due, "attach::receive", received).await {
                        Ok(result) => result.map_err(|e| RpcError::internal(e.to_string()))??,
                        Err(error) => {
                            preserve_owned_uploads_for_retry(&mut owned);
                            return Err(error);
                        }
                    };
            }
            if matches!(conn.origin, super::Origin::Local | super::Origin::Peer)
                && let Some(claim) = crate::sender_harness::recorded(&params, prompt_id.as_deref())
            {
                let (hub, s) = (hub.clone(), s.clone());
                let write = move |claim: Value| {
                    hub.append(&s, "mux", crate::sender_harness::RECORD_KIND, claim);
                };
                on_accepted = crate::sender_harness::on_kept(claim, write, on_accepted);
            }
            let reads_reply = flag(crate::rpc::READS_REPLY_META) == Some(true);
            let reader = (reads_reply || flag("wakeOrFail") == Some(true))
                .then(|| super::prompt_cancel::ReaderGone::new(hub, conn.ended.subscribe()));
            let reply_reader = reader
                .as_ref()
                .filter(|_| reads_reply)
                .and_then(|r| hub.lane_report_reply_reader(conn.caller(), &s.id, r.subscribe()));
            if let Some(reader) = &reply_reader {
                on_accepted = Some(reader.watch(on_accepted));
            }
            let on_accepted = super::felt::time_ack(felt_started, on_accepted);
            let mut opts = crate::hub::PromptOptions {
                race_guard: None,
                admission: Some(admission),
                prompt_id,
                message_id,
                message_sender,
                on_accepted,
                resend: flag("resend") == Some(true),
                control: super::remote_guard::control_of(conn.origin, conn.auth, &params),
                cloud_mobile: params.pointer("/_meta/acpmux/via").and_then(Value::as_str)
                    == Some("cloud-mobile"),
                trust_gate: super::trust_gate::gated(conn.origin, &params),
                steer_only: flag("steerOnly") == Some(true),
                interrupt: steer && flag("interrupt") == Some(true),
                steer_now: steer && flag("steerNow") == Some(true),
                interrupt_turn: None,
                provenance,
                human_authenticated: person_message
                    && (conn.is_person()
                        || (conn.origin == super::Origin::Peer && person_admitted(conn, &params))),
                unproven_owner,
                agent,
                class,
                after_turn: None,
                fired: None,
                supersede,
                display_parts: {
                    let parts = crate::hub::prompt_images::validated_display_parts(
                        mux_meta(&params).and_then(|meta| meta.get("inlineParts")),
                        &blocks,
                    );
                    (!parts.is_empty()).then(|| {
                        let mut parts: Vec<_> = parts.into_iter().collect();
                        parts.sort_by_key(|(index, _)| *index);
                        Value::Array(
                            parts
                                .into_iter()
                                .map(|(index, mut part)| {
                                    part["blockIndex"] = Value::Number((index as u64).into());
                                    part
                                })
                                .collect(),
                        )
                    })
                },
                full_access_device: super::remote_guard::sending_device(conn, &params),
                no_queue: false,
                admitted: false,
                send_now: false,
                thread,
                wake_or_fail: flag("wakeOrFail") == Some(true),
                reply_reader: reader.as_ref().map(super::prompt_cancel::ReaderGone::subscribe),
                inbox: inbox_on
                    && crate::hub::inbox::plain_send(
                        flag("teamMessage") == Some(true),
                        supersede_set,
                        flag("steerOnly") == Some(true),
                        given_provenance,
                        notice.is_some(),
                    )
                    && !crate::hub::inbox::watch_wake(&params),
            };
            let agent_message = opts.provenance.is_some()
                && !crate::prompt_provenance::is_unverified(opts.provenance.as_ref())
                && !person_message;
            super::agent_messages::person_prompt(hub, conn, &s, agent_message);
            let saved = crate::attach::Saved::with_owned(saved, &s.id, owned.take());
            opts.on_accepted = match &saved {
                Some(saved) => saved.watch(opts.on_accepted.take()),
                None => opts.on_accepted.take(),
            };
            let host = crate::prompt_provenance::cli_host(&params)
                .filter(|_| !agent_message && opts.agent.is_none());
            let client = match host {
                Some(host) => format!("{}@{host}", conn.label()),
                None => conn.label(),
            };
            if !agent_message && person_asks(conn) {
                crate::suggestion_gate::note_prompt(
                    &hub.suggestion_gate,
                    &s.id,
                    &sent_text,
                    crate::suggestion_gate::marked_taken(&params),
                );
                crate::memory_inbox::note_prompt(&s.id, &sent_text);
            } else {
                crate::suggestion_gate::withdraw(&hub.suggestion_gate, &s.id);
            }
            let stop = super::prompt_cancel::PromptStop::new(hub, conn, &params, &s, reader);
            opts.on_accepted = stop.watch(opts.on_accepted.take());
            let hub = hub.clone();
            let run = async move {
                let answer = heap(|| hub.prompt_with(&s, blocks, &client, steer, opts)).await;
                drop(reply_reader);
                if let Some(saved) = saved {
                    saved.settle(&hub, &answer).await;
                }
                answer
            };
            super::prompt_cancel::finish_on_cancel(run, stop).await
        }
        method::SESSION_CANCEL => {
            let s = hub.resolve(session_key(&params)?)?;
            conn.cancel_preparation(&s.id);
            if let Err(e) = person_stop::stop(hub, conn, &params, &s).await {
                tracing::debug!(conn = %conn.id, "cancel: {e}");
            }
            Ok(json!({}))
        }
        method::SESSION_SET_MODE => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let mode = str_param(&params, "modeId")
                .ok_or_else(|| RpcError::invalid_params("modeId is required"))?;
            if let Some(policy) = opencode_access::pick(mode) {
                return heap(|| opencode_access::apply(hub, conn, &s, policy)).await;
            }
            if conn.picks_as_person(hub) {
                heap(|| hub.person_widens_policy_for(&s, method::SESSION_SET_MODE, &params)).await;
            }
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Mode(mode.to_owned());
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            heap(|| hub.set_mode(&s, mode)).await
        }
        method::SESSION_SET_CONFIG_OPTION => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let id = str_param(&params, "configId")
                .ok_or_else(|| RpcError::invalid_params("configId is required"))?;
            let value = params
                .get("value")
                .cloned()
                .ok_or_else(|| RpcError::invalid_params("value is required"))?;
            if conn.picks_as_person(hub) {
                let m = method::SESSION_SET_CONFIG_OPTION;
                heap(|| hub.person_widens_policy_for(&s, m, &params)).await;
            }
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Config(id.to_owned(), value);
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            heap(|| hub.client_set_config(&s, id, value, conn.origin == Origin::LocalApp)).await
        }
        method::SESSION_SET_MODEL => {
            let s = hub.resolve(session_key(&params)?)?;
            let model = str_param(&params, "modelId")
                .ok_or_else(|| RpcError::invalid_params("modelId is required"))?;
            heap(|| hub.client_set_model(&s, model, conn.origin == Origin::LocalApp)).await
        }
        method::MUX_SET_TOOLS => hub.set_tools(&hub.resolve(session_key(&params)?)?, &params).await,
        method::MUX_PROJECT_NEW => super::project_new::handle(hub, conn.origin, &params).await,
        method::MUX_SET_DIRECTORIES => {
            hub.set_directories(&hub.resolve(session_key(&params)?)?, &params).await
        }
        method::MUX_MCP_RECONNECT => {
            hub.reconnect_mcp(&hub.resolve(session_key(&params)?)?, &params).await
        }
        method::SESSION_CLOSE => {
            let s = hub.resolve(session_key(&params)?)?;
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            heap(|| hub.kill_why(&s, false, why)).await?;
            Ok(json!({}))
        }
        method::SESSION_DELETE => {
            let s = hub.resolve(session_key(&params)?)?;
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            if crate::hub::soft_delete::asks_grace(&params) {
                let condition = crate::hub::stop_if_idle::StopCondition::from_params(&params)?;
                return heap(|| hub.soft_delete(&s, condition, why)).await;
            }
            heap(|| hub.kill_why(&s, true, why)).await?;
            Ok(json!({}))
        }
        method::MUX_TAILNET_START
        | method::MUX_TAILNET_LOGIN
        | method::MUX_TAILNET_STATE
        | method::MUX_TAILNET_LOGOUT
        | method::MUX_TAILNET_JOIN => {
            if conn.origin.web_class() || !conn.is_person() {
                return Err(crate::hub::person::person_required(
                    "controlling this daemon's embedded tailnet",
                ));
            }
            #[cfg(all(unix, feature = "tailnet"))]
            {
                let controller = hub.tailnet_controller();
                let snapshot = match m {
                    method::MUX_TAILNET_JOIN => {
                        let plan = crate::tailnet::embedded_join::JoinParams::from_value(&params)
                            .and_then(crate::tailnet::embedded_join::JoinParams::plan)
                            .map_err(RpcError::invalid_params)?;
                        controller.join(plan).await
                    }
                    method::MUX_TAILNET_START => controller.start().await,
                    method::MUX_TAILNET_LOGIN => controller.login().await,
                    method::MUX_TAILNET_LOGOUT => controller.logout().await,
                    _ => Ok(controller.snapshot()),
                }
                .map_err(RpcError::internal)?;
                let mut reply = snapshot.to_json(true);
                if let Some(profile) = controller.join_profile() {
                    reply["join"] = profile.to_json();
                }
                Ok(reply)
            }
            #[cfg(not(all(unix, feature = "tailnet")))]
            {
                Err(RpcError::new(-32000, "tailnet support is not built")
                    .with_data(json!({"reason": "not_built"})))
            }
        }
        method::MUX_TAILNET_PLACEMENT => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may move tailnet placements",
                ));
            }
            let message: cmux_tailnet_front::PlacementMessage = serde_json::from_value(params)
                .map_err(|e| RpcError::invalid_params(format!("placement: {e}")))?;
            let applied = hub.tailnet_placements.apply(&message);
            let reply = cmux_tailnet_front::PlacementReply::from(&applied);
            serde_json::to_value(reply).map_err(|e| RpcError::internal(e.to_string()))
        }
        method::MUX_STATUS if params.get(crate::rpc::LIST_COUNTS) == Some(&Value::Bool(true)) => {
            Ok(hub.list_counts())
        }
        method::MUX_STATUS => Ok(super::shutdown_drain::status(hub).await),
        method::MUX_HEAP_PROFILE => {
            if conn.origin != Origin::Local {
                return Err(RpcError::method_not_found(m));
            }
            crate::heap_profile::serve(params.clone()).await
        }
        method::MUX_WATCHDOG_HOLD => {
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "only this machine's unix socket may hold the daemon's watchdog",
                ));
            }
            Ok(crate::daemon_pause::watchdog_hold_reply().await)
        }
        method::MUX_FELT_SNAPSHOT => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read the felt latency",
                ));
            }
            Ok(cmux_felt::snapshot())
        }
        method::MUX_CALLERS => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read the caller stats",
                ));
            }
            Ok(crate::caller_stats::global().report(&params))
        }
        method::MUX_PERF => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may use the perf watch",
                ));
            }
            crate::perf_watch::handle(&params).await
        }
        method::MUX_SESSIONS => {
            if params.get("usage") == Some(&Value::Bool(true)) {
                hub.read_usage_for_list().await;
            }
            super::list_reply::sessions(hub, conn, &params).await
        }
        method::MUX_USAGE => {
            hub.read_usage_for_list().await;
            let known = match params.get("known") {
                None | Some(Value::Null) => None,
                Some(Value::String(known)) => Some(known.as_str()),
                Some(_) => return Err(RpcError::invalid_params("known must be a string")),
            };
            Ok(hub.usage_answer(known, conn.origin == super::Origin::Peer))
        }
        method::MUX_WEB_MODES => hub.web_modes_view(&params),
        method::MUX_WEB_TOKEN_ROTATE => hub.rotate_web_token().await,
        method::MUX_WARM => {
            let requested: Vec<String> = params
                .get("sessionIds")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            let limit =
                params.get("limit").and_then(Value::as_u64).unwrap_or(3).clamp(1, 8) as usize;
            let web = super::trust_gate::for_web(conn.origin, &params);
            let owner = crate::hub::vm_boundary::owner(
                conn.auth,
                super::remote_guard::control_of(conn.origin, conn.auth, &params),
                &params,
            );
            let warmed = heap(|| hub.warm_sessions(&requested, limit, web, owner)).await;
            Ok(json!({"warmed": warmed}))
        }
        method::MUX_PREWARM => {
            if params.get("reserveHome").and_then(Value::as_bool) == Some(true) {
                let (local, caller) = (conn.origin == Origin::Local, conn.caller());
                return heap(|| hub.reserve_home_from_params(&params, local, caller)).await;
            }
            let s = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
            let credential = crate::agent_credentials::requested(Some(&params))?;
            let claude_auth =
                crate::claude_cloud_auth::requested_env(Some(&params), credential.is_some())?;
            if credential.is_some() || !claude_auth.is_empty() {
                crate::agent_credentials::admit(conn.origin == Origin::Local, conn.caller())?;
            }
            let shape = crate::hub::PrewarmShape {
                model: s("model").filter(|m| (1..=200).contains(&m.len())),
                workspace_id: s("workspaceId").filter(|w| (1..=128).contains(&w.len())),
                credential,
                claude_auth,
            };
            let request = crate::hub::PrewarmRequest {
                harness: s("harness"),
                preset: s("preset"),
                cwd: s("cwd").map(PathBuf::from),
                wait: params.get("wait").and_then(Value::as_bool) == Some(true),
                immediate: params.get("immediate").and_then(Value::as_bool) == Some(true),
                release: params.get("release").and_then(Value::as_bool) == Some(true),
                remote: conn.origin.web_class(),
                trust_gate: super::trust_gate::gated(conn.origin, &params),
                trust_web: super::trust_gate::for_web(conn.origin, &params),
                shape,
            };
            heap(|| hub.prewarm(request)).await
        }
        method::MUX_START_MODE => {
            let s = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
            hub.start_mode_answer(
                s("harness"),
                s("preset"),
                s("cwd").map(PathBuf::from),
                conn.origin.web_class(),
            )
            .await
        }
        "_acpmux/set_default_policy" => {
            let policy: PermissionPolicy = str_param(&params, "policy")
                .ok_or_else(|| RpcError::invalid_params("policy is required"))?
                .parse()
                .map_err(RpcError::invalid_params)?;
            refuse_full_access_policy(hub, Some(policy))?;
            {
                let mut cfg = hub.config.write().await;
                cfg.permission_policy = policy;
                hub.permission_defaults_changed();
                cfg.save()
                    .map_err(|e| RpcError::internal(format!("save permission policy: {e}")))?;
            }
            if matches!(policy, PermissionPolicy::DenyAll | PermissionPolicy::Review) {
                hub.follow_default_policy().await;
            } else if policy == PermissionPolicy::ApproveAll {
                hub.approve_pending_default_tools().await;
            }
            Ok(json!({"policy":policy.to_string()}))
        }
        "_acpmux/peers" => Ok(json!({"peers": hub.peers()})),
        "_acpmux/host_health" => Ok(super::peer_status::host_health(hub, conn.origin).await),
        crate::peer::wg_learn::ADMIT => {
            super::peer_status::wireguard_admit(hub, conn.origin, &params).await
        }
        "_acpmux/peer_status" => super::peer_status::peer_status(hub, conn.origin, &params).await,
        "_acpmux/peer_snapshot" if conn.origin.web_class() => Err(RpcError::invalid_params(
            "_acpmux/peer_snapshot answers this machine's app and unix socket only",
        )),
        "_acpmux/peer_snapshot" => {
            let (hub, params) = (hub.clone(), params.clone());
            tokio::task::spawn_blocking(move || hub.peer_snapshot(&params))
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        }
        "_acpmux/journal_restore" | "_acpmux/attachments_held"
            if !matches!(
                (conn.origin, conn.auth),
                (Origin::Peer, ConnAuth::PeerToken) | (Origin::Local, ConnAuth::LocalSocket)
            ) =>
        {
            Err(RpcError::invalid_params(
                "_acpmux/journal_restore and _acpmux/attachments_held answer the owner's peer link and the unix socket only",
            ))
        }
        "_acpmux/journal_restore" => hub.journal_restore(&params).await,
        "_acpmux/attachments_held" => hub.attachments_held(&params).await,
        "_acpmux/peer_snapshots_clear" if conn.origin != Origin::Local => Err(
            RpcError::invalid_params("peer snapshots clear requires this machine's unix socket"),
        ),
        "_acpmux/peer_snapshots_clear" => {
            let hub = hub.clone();
            tokio::task::spawn_blocking(move || hub.clear_peer_snapshots())
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        }
        "_acpmux/place" if !matches!(conn.origin, Origin::Local | Origin::LocalApp) => {
            Err(RpcError::invalid_params(
                "_acpmux/place answers on this machine's unix socket and the app's own pane only",
            ))
        }
        "_acpmux/place" => Ok(super::place::place(hub, &params).await),
        "_acpmux/place_set"
        | "_acpmux/place_undo"
        | "_acpmux/place_get"
        | "_acpmux/place_cancel"
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) =>
        {
            Err(RpcError::invalid_params(
                "the _acpmux/place_* moves answer on this machine's unix socket and the app's own pane only",
            ))
        }
        m @ ("_acpmux/place_set"
        | "_acpmux/place_undo"
        | "_acpmux/place_get"
        | "_acpmux/place_cancel") => super::place_set::route(hub, m, &params).await,
        method::MUX_PLACE_CHAT if !matches!(conn.origin, Origin::Local | Origin::LocalApp) => {
            Err(RpcError::invalid_params(
                "_acpmux/place_chat answers on this machine's unix socket and the app's own pane only",
            ))
        }
        method::MUX_PLACE_CHAT => Ok(super::place::place_chat(&params).await),
        method::MUX_FORK_MERGE => super::fork_merge::dispatch(hub, conn, &params).await,
        "_acpmux/move_targets" if conn.origin != Origin::Local => Err(RpcError::invalid_params(
            "_acpmux/move_targets answers on this machine's unix socket only",
        )),
        "_acpmux/move_targets" => Ok(super::move_targets::targets(hub, &params)),
        "_acpmux/directories" => {
            let home = dirs::home_dir().unwrap_or_default();
            let base = str_param(&params, "cwd").map(PathBuf::from).unwrap_or_else(|| home.clone());
            let value = str_param(&params, "path").unwrap_or("");
            let path = crate::directory_input::resolve(&base, value, &home, None)
                .map_err(|e| RpcError::invalid_params(e.to_string()))?;
            let result = tokio::task::spawn_blocking(move || -> Result<Value, std::io::Error> {
let path = std::fs::canonicalize(path)?;
if !path.is_dir() { return Err(std::io::Error::other("not a directory")); }
let children = crate::directory_input::children(&path);
Ok(json!({"path": path, "parent": path.parent(), "home": home, "directories": children}))
}).await.map_err(|e| RpcError::internal(e.to_string()))?.map_err(|e| RpcError::invalid_params(e.to_string()))?;
            Ok(result)
        }
        "_acpmux/models" => {
            hub.wait_model_caches().await;
            if let Some(names) = params.get("probe").and_then(Value::as_array) {
                let names: std::collections::BTreeSet<String> =
                    names.iter().filter_map(Value::as_str).map(str::to_owned).collect();
                if !names.is_empty() {
                    hub.allow_probes(names).await;
                }
            }
            if params.get("refresh").and_then(Value::as_bool).unwrap_or(false) {
                hub.refresh_models().await;
            } else {
                hub.revalidate_live_models().await;
                hub.revalidate_acp_models().await;
            }
            let mut cat = hub.models_catalog().await;
            super::models_fanout::add_peer_harnesses(hub, conn.origin, &params, &mut cat).await;
            Ok(cat)
        }
        crate::catalog::RPC_GET => Ok(hub.catalog.get()),
        crate::catalog::RPC_REFRESH => Ok(hub.catalog.refresh(false).await),
        "_acpmux/peer_add" => {
            let waited = hub.add_peer_from(&params).await?;
            Ok(with_wait(json!({"peers": hub.peers()}), waited))
        }
        "_acpmux/peer_lease" => {
            let text = |k: &str| str_param(&params, k).filter(|v| !v.is_empty()).map(str::to_owned);
            let required = |k: &str| {
                text(k).ok_or_else(|| RpcError::invalid_params(format!("{k} is required")))
            };
            let (name, url, token) = (required("name")?, required("url")?, required("token")?);
            let wait = params.get("wait").and_then(Value::as_bool).unwrap_or(false);
            let vm_boundary = params.get("vmBoundary") == Some(&Value::Bool(true));
            let (lease, mut settled) = {
                let cfg = hub.config.read().await;
                let registry = text("cloudRegistryId").filter(|id| id.len() <= 128);
                hub.lease_peer(&name, &url, token, text("peerToken"), vm_boundary, registry, &cfg)?
            };
            conn.hold_peer_lease(hub, lease);
            let waited = if wait {
                hub.wait_for_peer(&name, &mut settled, crate::hub::PEER_SETTLE_BUDGET).await
            } else {
                Value::Null
            };
            Ok(with_wait(json!({"lease": name, "peers": hub.peers()}), waited))
        }
        "_acpmux/peer_reconnect" => {
            let name = str_param(&params, "name")
                .ok_or_else(|| RpcError::invalid_params("name is required"))?;
            let wait = params.get("wait").and_then(Value::as_bool).unwrap_or(false);
            let force = params.get("force").and_then(Value::as_bool).unwrap_or(false);
            let waited = hub.reconnect_peer_with(name, wait, force).await?;
            Ok(with_wait(json!({"peers": hub.peers()}), waited))
        }
        "_acpmux/peer_remove" => {
            let name = str_param(&params, "name")
                .ok_or_else(|| RpcError::invalid_params("name is required"))?;
            hub.remove_peer(name).await?;
            Ok(json!({"peers": hub.peers()}))
        }
        method::MUX_HARNESSES => hub.harnesses_reply(&params, conn.origin.web_class()).await,
        method::MUX_RELOAD_CONFIG => hub.reload_catalog().await,
        method::MUX_DEFAULTS => {
            let family = str_param(&params, "family").map(str::to_owned);
            let set = params.get("set").filter(|v| v.is_object());
            let clear = params.get("clear").and_then(Value::as_bool).unwrap_or(false);
            if set.is_some() || clear {
                let family = family.clone().ok_or_else(|| {
                    RpcError::invalid_params("family is required to change defaults")
                })?;
                let mut cfg = hub.config.write().await;
                if clear {
                    cfg.defaults.remove(&family);
                } else if let Some(set) = set {
                    let patch: crate::config::SessionDefaults = serde_json::from_value(set.clone())
                        .map_err(|e| RpcError::invalid_params(format!("defaults: {e}")))?;
                    let entry = cfg.defaults.entry(family.clone()).or_default();
                    let mut merged = entry.clone();
                    let Some(fields) = set.as_object() else {
                        return Err(RpcError::invalid_params("defaults: set must be an object"));
                    };
                    for (k, v) in fields {
                        if v.is_null() {
                            match k.as_str() {
                                "model" => merged.model = None,
                                "effort" => merged.effort = None,
                                "policy" => merged.policy = None,
                                "prefer" => merged.prefer.clear(),
                                "env" => merged.env.clear(),
                                _ => {}
                            }
                        }
                    }
                    if patch.model.is_some() {
                        merged.model = patch.model;
                    }
                    if patch.effort.is_some() {
                        merged.effort = patch.effort;
                    }
                    if patch.policy.is_some() {
                        merged.policy = patch.policy;
                    }
                    if !patch.prefer.is_empty() {
                        merged.prefer = patch.prefer;
                    }
                    for (k, v) in patch.env {
                        merged.env.insert(k, v);
                    }
                    if merged.is_empty() {
                        cfg.defaults.remove(&family);
                    } else {
                        *entry = merged;
                    }
                }
                if let Err(e) = cfg.save() {
                    return Err(RpcError::internal(format!("save config: {e}")));
                }
            }
            let cfg = hub.config.read().await;
            let mut resolved = serde_json::Map::new();
            let fams = cfg.families();
            for f in fams.keys().chain(cfg.defaults.keys()) {
                if resolved.contains_key(f) {
                    continue;
                }
                let (profile, error) = match cfg.resolve_harness(f) {
                    Ok(p) => (Some(p), None),
                    Err(e) => (None, Some(e)),
                };
                let d = profile.as_deref().map(|p| cfg.defaults_for(p)).unwrap_or_default();
                let kind = if fams.contains_key(f) {
                    "family"
                } else if cfg.harnesses.contains_key(f) {
                    "profile"
                } else {
                    "unused"
                };
                resolved.insert(f.clone(), json!({"kind": kind, "profile": profile, "error": error, "profiles": fams.get(f).cloned().unwrap_or_default(), "model": d.model, "effort": d.effort, "policy": d.policy, "prefer": d.prefer, "env": d.env}));
            }
            match family {
                Some(f) => Ok(resolved
                    .get(&f)
                    .cloned()
                    .unwrap_or(json!({"profile": null, "profiles": []}))),
                None => Ok(json!({"families": resolved, "defaults": cfg.defaults})),
            }
        }
        method::MUX_PRESETS => presets::handle(hub, conn, &params).await,
        method::MUX_MACHINE_INFO => {
            let s = hub.resolve(session_key(&params)?)?;
            if conn.caller() != Some(s.id.as_str()) && !conn.is_person() {
                return Err(RpcError::invalid_params(
                    "machine_info is available only to the calling agent",
                ));
            }
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.machine_info(&s))
                .await
                .map_err(|e| RpcError::internal(format!("machine info stopped: {e}")))
        }
        method::MUX_CONTEXT | method::MUX_CONTEXT_OVERRIDE => {
            context::handle(hub, conn, m, &params).await
        }
        method::MUX_INFO => info::info(hub, conn, &params).await,
        method::MUX_SESSION_RESYNC => super::session_patch::resync(hub, conn, &params),
        method::MUX_PAUSED_FILES => super::paused_files::handle(hub, conn, &params).await,
        method::MUX_SESSION_FILES => {
            super::session_files::require_local(conn.origin)?;
            let s = hub.resolve(session_key(&params)?)?;
            Ok(super::session_files::describe(hub, &s))
        }
        method::MUX_WAIT if params.get("until") == Some(&json!(["promptOutcome"])) => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let prompt_id = str_param(&params, "promptId")
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("promptId is required"))?;
            tokio::select! {
            result = hub.prompt_outcome(&s, prompt_id) => result,
            () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
            }
        }
        method::MUX_WAIT => tokio::select! {
        result = wait::wait(hub, &params, conn.caller()) => result,
        () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
        },
        method::MUX_WATCH_ADD | method::MUX_WATCH_LS | method::MUX_WATCH_RM => {
            watches::handle(hub, conn, m, &params).await
        }
        method::MUX_SCHEMA => {
            Ok(serde_json::from_str(&crate::schema::SCHEMA.inflate()).unwrap_or(Value::Null))
        }
        method::MUX_PROTOCOL => Ok(crate::protocol::served().clone()),
        method::SESSION_SIGNATURE => signature::handle(params),
        method::MUX_SESSION_RESOURCES => session_resources::handle(hub, &params).await,
        method::MUX_HISTORY => super::history::handle_turns(hub, conn, &params).await,
        method::MUX_SESSION_SEARCH => {
            let s = hub.resolve(session_key(&params)?)?;
            let query = crate::session_search::Query::from_params(&params)
                .map_err(RpcError::invalid_params)?;
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.session_search(&s.id, &query))
                .await
                .map_err(|e| RpcError::internal(format!("session search stopped: {e}")))?
        }
        method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE if !conn.is_person() => {
            Err(crate::hub::person::person_required("changing saved prompts"))
        }
        method::MUX_STASH_LIST
        | method::MUX_STASH_PUSH
        | method::MUX_STASH_GET
        | method::MUX_STASH_DROP
        | method::MUX_STASH_MOVE => {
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
        method::MUX_ARCHIVE => {
            hub.op_once
                .run(m, &params, || async {
                    let s = hub.resolve(session_key(&params)?)?;
                    let archived =
                        params.get("archived").and_then(Value::as_bool).ok_or_else(|| {
                            RpcError::invalid_params("archived must be true or false")
                        })?;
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
        method::MUX_UNDELETE => hub.undelete(session_key(&params)?),
        method::MUX_DELETED => Ok(hub.deleted_chats()),
        method::MUX_COLD_ARCHIVE => {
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
        method::MUX_SIDE => {
            let s = hub.resolve(session_key(&params)?)?;
            let chat = params.get("chat").and_then(Value::as_str).ok_or_else(|| {
                RpcError::invalid_params("chat (the side chat's chat) is required")
            })?;
            let chat = hub.resolve(chat).ok().filter(|c| c.id == chat).ok_or_else(|| {
                RpcError::not_found(format!("no chat with the session id {chat:?}"))
            })?;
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
            if super::connections::reads_token(name) && !conn.is_person() {
                return Err(conn.person_only("reading a connection's token"));
            }
            heap(|| super::connections::handle(hub, conn.origin, name, &params)).await
        }
        method::ACP_TRUST_GET | method::ACP_TRUST_SET => {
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
            let _ = (s, prompt_id, generation);
            Ok(json!({"abandoned": false}))
        }
        method::MUX_INBOX_SUBSCRIPTION_SET
        | method::MUX_INBOX_SUBSCRIPTION_REMOVE
        | method::MUX_INBOX_SUBSCRIPTIONS => {
            let s = hub.resolve(session_key(&params)?)?;
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
"inbox_subscription.other_session: only the person or the chat's own agent manages its bindings",
)
.with_data(json!({"reason": "inbox_subscription.other_session"}));
                return Err(conn.refusal("managing another chat's inbox subscription", other));
            }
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
        method::MUX_INBOX_THREADS
        | method::MUX_INBOX_THREAD
        | method::MUX_INBOX_REPLY
        | method::MUX_INBOX_ACK => {
            let s = hub.resolve(session_key(&params)?)?;
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
                    "inbox.other_session: only the person or the chat's own agent reads its inbox",
                )
                .with_data(json!({"reason": "inbox.other_session"}));
                return Err(conn.refusal("reading another chat's inbox", other));
            }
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
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let before = params.get("before").and_then(Value::as_u64);
                    Ok(crate::qos::off_worker(|| hub.inbox_threads_page(&s, limit, before)))
                }
                method::MUX_INBOX_THREAD => {
                    let mark = params.get("markRead").and_then(Value::as_bool).unwrap_or(false);
                    let thread = thread()?;
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let mut reply =
                        crate::qos::off_worker(|| hub.inbox_thread_whole(&s, thread, mark))?;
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
                method::MUX_INBOX_ACK => {
                    let why = text_of("why");
                    Ok(hub.inbox_ack(&s, thread()?, why)?)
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
        method::MUX_ATTACH => {
            let s = hub.resolve(session_key(&params)?)?;
            super::fill::follow(
                conn,
                params.get("fill") == Some(&Value::Bool(true)),
                &s.id,
                &s.meta().cwd,
            );
            let hidden = !view::shows_person(conn, params.get("visible"));
            let quiet_hidden = params.get("quietHidden") == Some(&Value::Bool(true))
                && conn.origin != Origin::Peer;
            let subscribe = |event_stream, filter| {
                if attach_shows(conn, &params) {
                    hub.wake_for(&s, super::trust_gate::for_web(conn.origin, &params), "click");
                    if person_asks(conn) {
                        hub.release_for_view(&s);
                    }
                }
                view::attach(
                    hub,
                    conn,
                    &s,
                    SubOpts {
                        event_stream,
                        filter,
                        hidden,
                        idle: !hidden && params.get("attending") == Some(&Value::Bool(false)),
                        omit_time_breakdown: omits_time_breakdown(&params),
                        quiet_hidden,
                        ..SubOpts::default()
                    },
                );
            };
            if params.get("hold") == Some(&Value::Bool(true)) {
                let filter = hold_attach_filter(&params)?;
                subscribe(true, filter);
                let detail = hub.session_detail(&s);
                let last = s.meta().last_seq;
                let presence = if view::a_link(conn) {
                    hub.presence.shared_snapshot(&s.id)
                } else {
                    hub.presence.snapshot(&s.id)
                };
                let reader = crate::author::author(&params).ok().flatten();
                let read_through = hub.read_through(&s, crate::hub::reader_of(reader.as_ref()));
                let mut reply = json!({
                "session": detail,
                "lastSeq": last,
                "presence": presence,
                "readThrough": read_through,
                "hold": true,
                });
                time_breakdown_gate::apply(&mut reply, &params, conn);
                return Ok(reply);
            }
            let settled = settled_attach::saved(hub, &s, &params);
            let answered_settled = settled.as_ref().is_some_and(|(_, view)| view.is_some());
            if !answered_settled && params.get("waitLogs").and_then(Value::as_bool) != Some(false) {
                if hidden {
                    hub.session_log(&s).await;
                } else {
                    hub.session_log_on_screen(&s).await;
                }
            }
            let filter = crate::hub::EventFilter::parse(params.get("kinds"))?;
            let event_stream = params.get("eventStream").and_then(Value::as_bool).unwrap_or(false);
            subscribe(event_stream, filter.clone());
            let settled_key = match settled {
                Some((_, Some(view))) => {
                    let key = view.key.clone();
                    if let Some(mut reply) =
                        crate::qos::off_worker(|| settled_attach::reply(hub, conn, &s, view))?
                    {
                        time_breakdown_gate::apply(&mut reply, &params, conn);
                        return Ok(reply);
                    }
                    Some(key)
                }
                Some((key, None)) => Some(key),
                None => None,
            };
            let after = params.get("afterSeq").and_then(Value::as_u64);
            let before = params.get("beforeSeq").and_then(Value::as_u64);
            let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(2000) as usize;
            let max_bytes = Some(crate::hub::page_bytes(&params));
            let detail = hub.session_detail(&s);
            let newest = after.is_none() || before.is_some();
            let last = s.meta().last_seq;
            let page_filter = filter
                .omitting_superseded(params.get("maxBytes").is_some_and(|b| !b.is_null()))
                .cutting_tool_output(events::tool_output_max(&params))
                .joining_chunks(events::joins_chunks(&params));
            let read = || {
                hub.events_page(
                    &s.id,
                    after.unwrap_or(0),
                    before,
                    limit,
                    max_bytes,
                    newest,
                    &page_filter,
                )
            };
            let (page, opener) = crate::qos::off_worker(|| {
                let page = if hidden { read() } else { crate::qos::on_screen(read) }?;
                let opener = turn_opener::turn_opener(hub, &s.id, &page);
                anyhow::Ok((page, opener))
            })
            .map_err(|e| RpcError::internal(e.to_string()))?;
            let through = if events::reads_to_end(after.is_some(), before, last, page.has_more) {
                last
            } else {
                events::newest_seq(&page.events)
            };
            hub.lane_report_events_read(conn.caller(), &s.id, &page.events);
            let events: Vec<Value> = events::values(&s.id, page.events);
            let presence = if view::a_link(conn) {
                hub.presence.shared_snapshot(&s.id)
            } else {
                hub.presence.snapshot(&s.id)
            };
            let reader = crate::author::author(&params).ok().flatten();
            let read_through = hub.read_through(&s, crate::hub::reader_of(reader.as_ref()));
            let mut reply = json!({"session": detail, "events": events, "hasMore": page.has_more, "lastSeq": last, "pageThrough": through, "presence": presence, "turnOpener": opener, "readThrough": read_through});
            reply["logStamp"] = json!(hub.page_log_stamp(&s.id));
            if let Some(key) = settled_key {
                reply["settled"] = Value::Null;
                hub.settle_view_for_open(&s, key);
            }
            time_breakdown_gate::apply(&mut reply, &params, conn);
            crate::hub::fit_reply(&mut reply);
            Ok(reply)
        }
        method::MUX_DETACH => {
            view::detach(hub, conn, &*hub.resolve(session_key(&params)?)?);
            Ok(json!({}))
        }
        method::MUX_VIEW => {
            let done = view::view(hub, conn, &params)?;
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
        super::controls::METHOD => super::controls::handle(hub, conn, &params),
        method::MUX_WATCH => super::list_reply::watch(hub, conn, &params).await,
        method::MUX_EVENTS | method::MUX_ATTACHMENT => {
            if m == method::MUX_EVENTS
                && conn.chunk_deltas.enabled()
                && let Ok(key) = session_key(&params)
                && let Ok(s) = hub.resolve(key)
            {
                conn.chunk_deltas.forget(&s.id);
            }
            events::dispatch(hub, m, &params, conn.caller()).await
        }
        method::MUX_TURN_SHOTS => {
            let s = hub.resolve(session_key(&params)?)?;
            let turn = str_param(&params, "turnId")
                .ok_or_else(|| RpcError::invalid_params("turnId is required"))?;
            Ok(crate::hub::turn_shots::turn_shots(&s.id, turn).await)
        }
        method::MUX_TURN_FRAMES => {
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
                return Ok(crate::hub::turn_frames::built(id, source, tree));
            }
            let s = hub.resolve(session_key(&params)?)?;
            if params.get("look").and_then(Value::as_bool) == Some(true) {
                return Ok(crate::hub::turn_frames::look(&s.id).await);
            }
            Ok(crate::hub::turn_frames::turn_frames(&s.id, &params).await)
        }
        method::MUX_CUSTOMIZE_RUN => {
            if !person_asks(conn) {
                return Err(conn.person_only("running cmux customize"));
            }
            crate::customize_run::run(&params).await.map_err(RpcError::invalid_params)
        }
        method::MUX_LAST | method::MUX_LAST_REPLIES => last::handle(hub, m, &params, conn.caller()),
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
                return Ok(hub.roles_list());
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
        method::MUX_RENAME => hub.op_once.run(m, &params, || rename(hub, &params)).await,
        method::MUX_KEEP => {
            let id = str_param(&params, "sessionId")
                .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
            super::ephemeral::keep(conn, id)?;
            Ok(json!({"sessionId": id, "ephemeral": false}))
        }
        method::MUX_KILL => {
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true)
                && let Some(token) = params.get("cancelToken").and_then(Value::as_str)
            {
                return Ok(json!({"cancelled": hub.cancel_pending_fork(token).await?}));
            }
            let s = hub.resolve(session_key(&params)?)?;
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true) {
                heap(|| hub.cancel_fork(&s)).await?;
                return Ok(json!({"sessionId": s.id, "purged": true}));
            }
            let purge = params.get("purge").and_then(Value::as_bool).unwrap_or(false);
            let condition = crate::hub::stop_if_idle::StopCondition::from_params(&params)?;
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            if purge && crate::hub::soft_delete::asks_grace(&params) {
                return heap(|| hub.soft_delete(&s, condition, why)).await;
            }
            heap(|| hub.stop_then_hold(&s, purge, condition, why, &params)).await?;
            Ok(json!({"sessionId": s.id, "purged": purge}))
        }
        method::MUX_PAUSE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.pause(&s)).await
        }
        method::MUX_WAKE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.wake(&s)).await
        }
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
            hub.session_log(&s).await;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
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
        method::MUX_SESSION_AUTH => heap(|| super::session_auth::handle(hub, conn, params)).await,
        method::MUX_PROMPT_WITHDRAW
        | method::MUX_AGENT_PAIR_RESUME
        | method::MUX_AGENT_HOLD
        | method::MUX_RETRY
        | method::MUX_INBOX_DIGEST => super::agent_messages::handle(hub, conn, m, &params).await,
        method::MUX_PERMISSION_GROUPS => {
            let s = hub.resolve(session_key(&params)?)?;
            let mut list = hub.permission_groups(&s, &params)?;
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
            hub.respond_permission_group(&s, params, control, conn.is_person(), device.as_deref())
                .await
        }
        method::MUX_PERMISSION_CHAT_REVOKE => {
            let s = hub.resolve(session_key(&params)?)?;
            Ok(hub.revoke_permission_chat(&s))
        }
        method::MUX_PERMISSION_RESPOND => permission_respond::handle(hub, conn, &params).await,
        method::MUX_SET_POLICY => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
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
        method::MUX_FILE_PUT => crate::hub::file_uploads::handle(hub, params).await,
        method::MUX_FILE_PUT_BEGIN => crate::hub::file_uploads::handle_begin(hub, params).await,
        method::MUX_FILE_PUT_CHUNK => crate::hub::file_uploads::handle_chunk(hub, params).await,
        method::MUX_FILE_PUT_FINISH => crate::hub::file_uploads::handle_finish(hub, params).await,
        method::MUX_FILE_PUT_CANCEL => crate::hub::file_uploads::handle_cancel(hub, params).await,
        method::MUX_FILE_PUT_STATUS => crate::hub::file_uploads::handle_status(hub, params).await,
        method::MUX_UPLOADS_KEEP => crate::hub::file_uploads::handle_keep(hub, params).await,
        method::MUX_WORKFLOWS => crate::hub::workflow_index::handle(hub, &params),
        method::MUX_MEDIA_OPEN | method::MUX_MEDIA_RANGE => {
            crate::hub::media_read::handle(hub, &conn.media, m, &params).await
        }
        method::MUX_SUBAGENT_LIST => crate::hub::subagent_list::handle(hub, &params),
        method::MUX_SUBAGENT_TRANSCRIPT => {
            heap(|| crate::hub::subagent_transcript::handle(hub, &params)).await
        }
        method::MUX_NATIVE_HISTORY => crate::hub::native_history::handle(hub, &params).await,
        method::MUX_SHUTDOWN => {
            tracing::debug!(target: crate::daemon::HANDOFF_TIMING, "handoff timing: handler");
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            if !crate::hub::vm_boundary::owner(conn.auth, control, &params)
                && hub.any_at_vm_boundary()
            {
                return Err(RpcError::new(
-32000,
"a chat here runs without the sandbox on its owner's own VM; only the owner's own devices stop this daemon",
)
.with_data(json!({"reason": "remote.unsandboxed_agent"})));
            }
            let allow = crate::daemon::exe_path::allowed_by_env();
            if let Some(why) =
                crate::daemon::exe_path::peer_shutdown_refusal(conn.peer.as_ref(), allow)
            {
                tracing::warn!("{why}");
                return Err(RpcError::new(-32000, why)
                    .with_data(json!({"reason": "shutdown.refused_client"})));
            }
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            if params.get("swapIfReplaced").and_then(Value::as_bool) == Some(true)
                && let Some(why) = crate::daemon::exe_swap::request_swap()
            {
                tracing::warn!(
                reason = %shutdown_reason(&params),
                "a client asked this daemon to stop; {why}: swapping make-before-break instead of stopping"
                );
                return Ok(json!({"swapping": true, "why": why}));
            }
            tracing::warn!(
            client = conn
            .peer
            .as_ref()
            .and_then(cmux_link::app_caller::executable_path)
            .map_or_else(|| "unknown".to_owned(), |exe| exe.display().to_string()),
            origin = ?conn.origin,
            reason = %shutdown_reason(&params),
            "a client asked this daemon to stop"
            );
            let restart = params.get("restart").and_then(Value::as_bool) == Some(true);
            let handoff = if restart {
                tracing::debug!(target: crate::daemon::HANDOFF_TIMING, "handoff timing: prepare");
                let reason = shutdown_reason(&params);
                heap(|| crate::daemon::prepare_handoff(&reason)).await
            } else {
                None
            };
            if let Some(Err(why)) = &handoff {
                tracing::warn!("restart refused, the daemon serves on: {why}");
                return Err(RpcError::new(
                    -32000,
                    format!(
                        "the restart did not start: the installed build failed its check: {why}"
                    ),
                )
                .with_data(json!({"reason": "restart.handoff_check_failed"})));
            }
            let checked = handoff.is_some();
            #[cfg(unix)]
            let handed: Vec<&'static str> = match (
                params.get(crate::daemon::listener_handover::PARAM).and_then(Value::as_str),
                conn.origin,
                conn.socket_peer,
            ) {
                (Some(side), Origin::Local, crate::sender_harness::SocketPeer::Pid(asker)) => {
                    let side = std::path::PathBuf::from(side);
                    let home = crate::config::home();
                    let conns = crate::daemon::listener_handover::asked_conns(&params);
                    match tokio::task::spawn_blocking(move || {
                        crate::daemon::listener_handover::hand(&home, &side, asker, conns)
                    })
                    .await
                    {
                        Ok(Ok(kinds)) => {
                            tracing::info!(
                                asker,
                                ?kinds,
                                "handed the listeners to the take-over start"
                            );
                            kinds
                        }
                        Ok(Err(why)) => {
                            tracing::warn!(asker, "listener handover refused: {why}");
                            Vec::new()
                        }
                        Err(e) => {
                            tracing::warn!("listener handover task: {e}");
                            Vec::new()
                        }
                    }
                }
                _ => Vec::new(),
            };
            #[cfg(not(unix))]
            let handed: Vec<&'static str> = Vec::new();
            super::machine_enroll::begin_carrier_handover_if(hub, !handed.is_empty());
            crate::daemon::supervision::stopping(crate::daemon::supervision::shutdown_cause(
                &shutdown_reason(&params),
                restart,
            ));
            let end_agents = params.get("endAgents").and_then(Value::as_bool) == Some(true);
            let keep: std::collections::HashSet<String> = params
                .get("keepSessions")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            if end_agents {
                hub.end_agents_at_shutdown(keep.clone())?;
            }
            if restart {
                hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
            }
            hub.stop_idle_reaper();
            let handoff = checked && handed.is_empty() && crate::daemon::commit_handoff();
            hub.shutdown.notify_waiters();
            hub.shutdown.notify_one();
            let kept = if end_agents {
                keep.iter().filter(|id| hub.resolve(id).is_ok()).count()
            } else {
                0
            };
            if handoff {
                Ok(json!({
                "endAgents": end_agents,
                "keptSessions": kept,
                "handoff": true,
                "handoffs": crate::daemon::handoffs(),
                "listenersHanded": handed,
                }))
            } else {
                Ok(json!({
                "endAgents": end_agents,
                "keptSessions": kept,
                "listenersHanded": handed,
                }))
            }
        }
        method::MUX_HANDOFF_PREPARE => {
            heap(|| hub.handoff_prepare(&params, conn.origin.web_class())).await
        }
        method::MUX_HANDOFF_GET => hub.handoff_get(&params),
        method::MUX_HANDOFF_DRAFT => hub.handoff_draft(&params).await,
        method::MUX_HANDOFF_START => handoff_start::handle(hub, conn, &params).await,
        method::MUX_HANDOFF_DISCARD => heap(|| hub.handoff_discard(&params)).await,
        method::MUX_BG_REARM => super::bg_rearm::handle(hub, conn, &params).await,
        other => {
            if let Some(reply) = heap(|| super::methods::dispatch(hub, conn, other, &params)).await
            {
                return reply;
            }
            let key = session_key(&params).map_err(|_| match other {
                method::MUX_SUBAGENT_STOP | method::MUX_STEER_WITHDRAW | method::MUX_STEP_NOW => {
                    RpcError::invalid_params("sessionId is required")
                }
                _ => RpcError::method_not_found(other),
            })?;
            if !super::remote_guard::forwards(conn.origin, other) {
                return Err(RpcError::invalid_params(format!(
                    "{other} is passed to the harness only from the local unix socket"
                )));
            }
            let s = hub.resolve(key)?;
            crate::hub::person::harness_forward_check(conn.is_person(), other)?;
            heap(|| hub.forward(&s, other, params)).await
        }
    }
}
