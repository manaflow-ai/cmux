use super::*;

pub(super) async fn try_dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &mut Value,
    resolved: Option<&Arc<crate::hub::Session>>,
) -> Result<Option<Value>, RpcError> {
    let reply: Result<Value, RpcError> = match m {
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
                    // The params carry the key: parsed here, never logged or echoed.
                    method::MUX_TAILNET_JOIN => {
                        let plan = crate::tailnet::embedded_join::JoinParams::from_value(&params)
                            .and_then(crate::tailnet::embedded_join::JoinParams::plan)
                            .map_err(RpcError::invalid_params)?;
                        controller.join(plan).await
                    }
                    method::MUX_TAILNET_START => controller.start().await,
                    method::MUX_TAILNET_LOGIN => controller.login().await,
                    method::MUX_TAILNET_LOGOUT => controller.logout().await,
                    // MUX_TAILNET_STATE, the one method left from the arm above.
                    _ => Ok(controller.snapshot()),
                }
                .map_err(RpcError::internal)?;
                let mut reply = snapshot.to_json(true);
                // Which tailnet the node joined (`join`, no secret); absent for the default sign-in.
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
        // The stable tailnet node's placements: the local app (or CLI) says where each
        // workspace runs; the front reads the table at each new connection.
        method::MUX_TAILNET_PLACEMENT => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may move tailnet placements",
                ));
            }
            let message: cmux_tailnet_front::PlacementMessage =
                serde_json::from_value(params.take())
                    .map_err(|e| RpcError::invalid_params(format!("placement: {e}")))?;
            let applied = hub.tailnet_placements.apply(&message);
            let reply = cmux_tailnet_front::PlacementReply::from(&applied);
            serde_json::to_value(reply).map_err(|e| RpcError::internal(e.to_string()))
        }
        // `listCounts`: only what `acpmux ls --json` reads (`Hub::list_counts`), skipping the full
        // status's budgeted host, disk and agent reads; an older daemon sends the full status.
        method::MUX_STATUS if params.get(crate::rpc::LIST_COUNTS) == Some(&Value::Bool(true)) => {
            Ok(hub.list_counts())
        }
        method::MUX_STATUS => Ok(super::shutdown_drain::status(hub).await),
        // A heap profile (`heap_profile.rs`); the local socket only.
        method::MUX_HEAP_PROFILE => {
            if conn.origin != Origin::Local {
                return Err(RpcError::method_not_found(m));
            }
            crate::heap_profile::serve(params.clone()).await
        }
        // The felt-latency histograms (`cmux-felt`): names and numbers only, but this machine's
        // own clients only, like the perf watch beside it.
        // The pause's hold of systemd's watchdog (`daemon/watchdog.rs`): this machine's own unix
        // socket only, as the daemon's user runs it on the guest just before the pause.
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
        // Each caller's requests and bytes over a recent window (`caller_stats.rs`): this
        // machine's own clients only. It names local pids and sessions.
        method::MUX_CALLERS => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read the caller stats",
                ));
            }
            Ok(crate::caller_stats::global().report(&params))
        }
        // The live perf commentator (`perf_watch.rs`): this machine's own clients only. It names
        // chats and clients, and `on` writes its tail file.
        method::MUX_PERF => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may use the perf watch",
                ));
            }
            crate::perf_watch::handle(&params).await
        }
        method::MUX_SESSIONS => {
            // `usage: true` (`ls --wide`, `--json`): each chat's usage as its harness recorded it
            // (`hub/usage_view.rs` `read_usage_for_list`); else rows carry the last pass's.
            if params.get("usage") == Some(&Value::Bool(true)) {
                hub.read_usage_for_list().await;
            }
            super::list_reply::sessions(hub, conn, &params).await
        }
        method::MUX_USAGE => {
            // The same usage read `_acpmux/sessions {usage: true}` makes (the cached stats at once,
            // a pass behind them), then only the stats (`hub/usage_answer.rs`).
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
            // Only the person's own clients start a session at the VM boundary (`hub/vm_boundary.rs`).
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
                return heap(|| hub.reserve_home_from_params(&params, local, caller))
                    .await
                    .map(Some);
            }
            let s = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
            // A Cloud chat's coming start (cmux#45953): its owner credential, from this machine's
            // own socket only, as `session/new` takes one; never from an agent's connection.
            let credential = crate::agent_credentials::requested(Some(&params))?;
            // Its explicit Claude auth choice, as its `session/new` will name it (cmux-tui-core
            // `agent_session_prewarm.rs`), so the entry keys as that start.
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
                // LocalApp = same-user secret, equal to the unix socket for STARTING presets; writes stay unix-socket only.
                remote: conn.origin.web_class(),
                trust_gate: super::trust_gate::gated(conn.origin, &params),
                trust_web: super::trust_gate::for_web(conn.origin, &params),
                shape,
            };
            heap(|| hub.prewarm(request)).await
        }
        // Read only. A connection asks for its own context: a remote-origin
        // one (Web, Peer) gets the answer its own session/new would get,
        // which sets no start mode.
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
            // deny-all and review are lockdowns: every chat without a policy of its own follows
            // them (`hub/policy_mode.rs`).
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
        // This daemon's copy of a peer session's events (`hub/peer_snapshot.rs`): transcripts
        // this machine's clients read, so for the app and the unix socket only.
        "_acpmux/peer_snapshot" if conn.origin.web_class() => Err(RpcError::invalid_params(
            "_acpmux/peer_snapshot answers this machine's app and unix socket only",
        )),
        "_acpmux/peer_snapshot" => {
            let (hub, params) = (hub.clone(), params.clone());
            tokio::task::spawn_blocking(move || hub.peer_snapshot(&params))
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        }
        // A machine started from an older disk takes back what its owner's daemon kept of a
        // chat (`hub/journal_restore.rs`): that daemon's peer link, proven by this launch's peer
        // token, or this machine's socket. A paired client device is served as Peer too, with
        // its own credential: it may drive chats, never write their history.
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
        // Names every machine and its numbers: this machine's own clients only, its unix socket
        // and the app's own pane (the composer's Auto row and busy chip), never the Web or a peer.
        "_acpmux/place" if !matches!(conn.origin, Origin::Local | Origin::LocalApp) => {
            Err(RpcError::invalid_params(
                "_acpmux/place answers on this machine's unix socket and the app's own pane only",
            ))
        }
        "_acpmux/place" => Ok(super::place::place(hub, &params).await),
        // Moves a chat from the place menu (`place_set.rs`): this machine's own clients only.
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
        // Where a new Auto chat runs, from this machine's budget: the same clients as
        // `_acpmux/place` (its reason names this machine's numbers).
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
            // A starting daemon answers once its disk lists are served (`wait_model_caches`).
            hub.wait_model_caches().await;
            // `probe`: harnesses a client now uses (the Chief's engine set),
            // probed now even when the start-time list left them out.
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
                // Old or changed-binary/auth lists are probed again behind this answer.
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
        // A peer that lasts as long as this connection (`hub/peer_lease.rs`):
        // the unix socket only (`remote_guard.rs`).
        "_acpmux/peer_lease" => {
            let text = |k: &str| str_param(&params, k).filter(|v| !v.is_empty()).map(str::to_owned);
            let required = |k: &str| {
                text(k).ok_or_else(|| RpcError::invalid_params(format!("{k} is required")))
            };
            let (name, url, token) = (required("name")?, required("url")?, required("token")?);
            let wait = params.get("wait").and_then(Value::as_bool).unwrap_or(false);
            // Only `true` opts this caller's remote chains there out of the sandbox
            // (`hub/vm_boundary.rs`); anything else leaves them in it.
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
            // A link that is open stays up unless the caller forces it (`host reconnect`).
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
        // Read or change family defaults: {family?, set?: {...}, clear?: bool}.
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
                    // A JSON null clears one field.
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
        // Read or change presets (`requests/presets.rs`).
        method::MUX_PRESETS => presets::handle(hub, conn, &params).await,
        method::MUX_MACHINE_INFO => {
            let s = hub.resolve(session_key(&params)?)?;
            if conn.caller() != Some(s.id.as_str()) && !conn.is_person() {
                return Err(RpcError::invalid_params(
                    "machine_info is available only to the calling agent",
                ));
            }
            // The capability snapshot reads the session's event log for secret status. Keep
            // that potentially whole-log scan off the async request dispatcher.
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
            let s = resolved_session(hub, resolved, &params)?;
            let prompt_id = str_param(&params, "promptId")
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("promptId is required"))?;
            tokio::select! {
                result = hub.prompt_outcome(&s, prompt_id) => result,
                () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
            }
        }
        // A caller that left (its CLI was killed) waits no more: its wait would mark the turn it
        // waited for read (`lane_report_reads.rs`), and nobody reads its answer.
        method::MUX_WAIT => tokio::select! {
            result = wait::wait(hub, &params, conn.caller()) => result,
            () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
        },
        _ => return Ok(None),
    };
    reply.map(Some)
}
