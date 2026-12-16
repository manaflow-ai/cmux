//! Replay the saved model and configuration after a cold start.

use super::*;

impl Hub {
    /// Marks `mode` as set by cmux again when it is the mode cmux had put the
    /// last agent in and this agent now reports it (`fresh_agent`).
    pub(super) fn restore_mode_mark(&self, session: &Session, mode: &str) {
        let last = session.applied.lock().unwrap_or_else(|e| e.into_inner()).replay_mark.clone();
        let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        if last.as_deref() == Some(mode) && crate::web_modes::mode_of(&m).as_deref() == Some(mode) {
            m.mode_set_by_cmux = last;
        }
    }

    /// Re-assert the saved mode, then model, then every config option on a
    /// respawned ACP session, in that order. The model is sent even when
    /// unchanged: its acknowledgement reconciles sibling options such as
    /// Codex's reasoning effort. Failures are logged, never fatal; a refused mode is held for
    /// the next start (`held_mode.rs`). True when the agent came up without its models
    /// (`held_mode::started_without_models`).
    pub(super) async fn replay_config(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        saved: &SessionMeta,
        off: &super::full_access_bound::OffLatch,
    ) -> bool {
        let Some(sid) = session.read_meta(|m| m.agent_session_id.clone()) else { return false };
        // The chat's mode from before this start, or the one it holds since a start that did not
        // take it (`held_mode.rs`). A resumed chat saved in a full-access mode does not get it
        // back while the setting is off, nor keeps holding it.
        let last = session.applied.lock().unwrap_or_else(|e| e.into_inner()).replay_mark.clone();
        let replayed_mode = super::held_mode::mode_to_replay(saved, last.as_deref());
        if let Some((mode, by_cmux)) = &replayed_mode {
            if !super::start_mode::is_full_access(mode) || off.allows_full_access() {
                self.replay_mode(session, child, &sid, mode, *by_cmux).await;
            } else {
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_held = None;
            }
        }
        let opts: Vec<(String, Value)> = saved
            .config_options
            .as_deref()
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter(|o| {
                        !super::muse_effort::synthetic(o) && !super::meta_effort::synthetic(o)
                    })
                    .filter_map(|o| {
                        Some((o.get("id")?.as_str()?.to_owned(), o.get("currentValue")?.clone()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        // A legacy ACP model report is the selected model for harnesses such as Codex. It can
        // coexist with a config-option model that only reflects the fresh harness's default, so
        // let the carried report win and skip that stale option.
        let legacy_model = saved
            .models
            .as_ref()
            .and_then(|m| m.get("currentModelId"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        let mut model_refused = false;
        if let Some(model) = legacy_model.as_deref() {
            // A level the model lists on itself goes with it (`meta_effort.rs`).
            let mut params = json!({"sessionId": sid, "modelId": model});
            if let Some(tier) = super::meta_effort::current(saved) {
                if let Some(object) = params.as_object_mut() {
                    object.insert("_meta".into(), json!({"reasoningEffort": tier}));
                }
            }
            let (answer, place) = child.request_in_order(method::SESSION_SET_MODEL, params).await;
            match answer {
                Ok(res) => {
                    child.drain_inbound().await;
                    let mut writes = Vec::new();
                    if let Some(modes) = res.get("modes").filter(|v| !v.is_null()) {
                        writes.push(ModeWrite::Modes(modes.clone()));
                    }
                    if let Some(options) = res.get("configOptions").filter(|v| !v.is_null()) {
                        writes.push(ModeWrite::ConfigOptions(options.clone()));
                    }
                    self.write_answer_mode_state(session, child, place, writes);
                    let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(reported) = res.get("models").filter(|v| !v.is_null()) {
                        meta.models = Some(reported.clone());
                    }
                    if let Some(models) = meta.models.as_mut().and_then(Value::as_object_mut) {
                        models.insert("currentModelId".into(), json!(model));
                    } else {
                        meta.models = Some(json!({"currentModelId": model}));
                    }
                }
                Err(e) => {
                    model_refused = true;
                    tracing::warn!(session = %session.id, "replay model {model}: {}", e.message)
                }
            }
        }
        // The `mode` option is the mode replayed above: the agent's own report of it, which a
        // start that did not take the mode left at its start mode, would undo that replay.
        let ordered: Vec<(String, Value)> = opts
            .iter()
            .filter(|(k, _)| legacy_model.is_none() || k != "model")
            .filter(|(k, _)| replayed_mode.is_none() || k != "mode")
            .cloned()
            .collect();
        for (id, value) in ordered {
            if value.is_null() {
                continue;
            }
            if value.as_str().is_some_and(super::start_mode::is_full_access)
                && !off.allows_full_access()
            {
                tracing::info!(session = %session.id, "replay {id}: full access is off; kept the harness's own mode");
                continue;
            }
            let params = json!({"sessionId": sid, "configId": id, "value": value});
            let asked = super::full_access_bound::asked_option(&params);
            let (answer, place) =
                child.request_in_order(method::SESSION_SET_CONFIG_OPTION, params).await;
            match answer {
                Ok(res) => {
                    child.drain_inbound().await;
                    // A bare answer took the value asked, as a client's does: under an MDM off
                    // pushed while it was asked, `cap_full_access` then counts it (#26340).
                    super::full_access_bound::record_option_answer(session, &res, asked);
                    if let Some(o) = res.get("configOptions") {
                        self.write_answer_mode_state(
                            session,
                            child,
                            place,
                            vec![ModeWrite::ConfigOptions(o.clone())],
                        );
                    }
                    // A mode that is its `mode` option is cmux's again once this agent runs it.
                    if id == "mode"
                        && let Some(mode) = value.as_str()
                    {
                        self.restore_mode_mark(session, mode);
                    }
                }
                Err(e) => tracing::warn!(session = %session.id, "replay {id}: {}", e.message),
            }
        }
        // The harness may announce its defaults on a model set, then only acknowledge
        // the restored options in RPC replies. Send the final options to attached clients.
        if let Some(options) = session.read_meta(|m| m.config_options.clone()) {
            let update = json!({
                "sessionUpdate": "config_option_update",
                "configOptions": options,
            });
            let msg = json!({
                "jsonrpc": "2.0",
                "method": method::SESSION_UPDATE,
                "params": {"sessionId": sid, "update": update},
            });
            self.append(session, "in", "config_option_update", msg);
        }
        self.append(session, "mux", "config", json!({"replayed": true}));
        super::held_mode::started_without_models(saved, &session.meta(), model_refused)
    }
}
