//! Fast-path start model and effort application for `Hub::new_session_with_id`.
//!
//! Skips redundant `session/set_model` and effort `session/set_config_option` RPC round trips when
//! a freshly started or warm-pooled harness already reports the requested model and effort in its
//! `session/new` response, while preserving lockdown checks, `applied` state tracking, and effort
//! re-assertion whenever `session/set_model` actually runs.

use super::*;

/// Whether a freshly started (or warm-pooled) session already reports `model_id` as its active
/// model, so `new_session` does not need a redundant `session/set_model` / `"model"` config RPC.
/// Uses the harness's reported state (`configOptions` / `models`), never `model_request`.
pub(super) fn already_on_start_model(meta: &SessionMeta, model_id: &str) -> bool {
    let reported_legacy =
        meta.models.as_ref().and_then(|m| m.get("currentModelId")).and_then(Value::as_str);
    if let Some(option) =
        super::super::model_options::model_config_option(meta.config_options.as_deref())
    {
        let Ok(resolved) = crate::model_catalog::resolve(option, model_id) else {
            return false;
        };
        let option_matches =
            option.get("currentValue").and_then(Value::as_str) == Some(resolved.as_str());
        let legacy_consistent = reported_legacy.is_none_or(|cur| cur == resolved);
        return option_matches && legacy_consistent;
    }
    reported_legacy == Some(model_id)
}

/// Whether a freshly started (or warm-pooled) session already reports `effort` as its active
/// reasoning/thinking level and no model switch just happened (a `session/set_model` call can
/// reset the harness's effort, so effort must be re-asserted after a model switch).
pub(super) fn already_on_start_effort(
    meta: &SessionMeta,
    effort: &str,
    model_changed: bool,
) -> bool {
    !model_changed && current_effort(meta).as_deref() == Some(effort)
}

/// A new session may already know levels that the cached catalog lacks. Only trust the
/// option for the model now running, after any model change has completed.
fn session_offers(meta: &SessionMeta, model: &str, level: &str) -> bool {
    meta.config_options
        .as_deref()
        .and_then(Value::as_array)
        .and_then(|options| crate::model_catalog::option_efforts(options, meta.models.as_ref()))
        .is_some_and(|(id, choices)| id == model && choices.iter().any(|e| e == level))
}

pub(super) struct StartConfig<'a> {
    pub agent: &'a str,
    pub head: &'a str,
    pub profile: &'a HarnessProfile,
    pub model: Option<&'a str>,
    pub spawn_model: bool,
    pub model_from_catalog: bool,
    pub model_soft: bool,
    pub effort: Option<&'a str>,
    pub effort_soft: bool,
    pub retry_effort: Option<&'a str>,
}

fn advertises(options: Option<&Value>, id: &str) -> bool {
    super::super::model_options::model_config_option(options).is_some_and(|option| {
        crate::model_catalog::choices(option).iter().any(|(key, _)| key == id)
    })
}

impl Hub {
    /// OpenCode can advertise a custom provider *after* session/new
    /// and even just after refusing a model. Retry only the selector,
    /// before the first prompt, on evidence from this same session.
    async fn select_start_model(
        self: &Arc<Self>,
        session: &Arc<Session>,
        model: &str,
        opencode: bool,
    ) -> Result<(), RpcError> {
        // Listen before sampling an incomplete catalog. A provider
        // update can be on the wire before set_model returns its error.
        let events = (opencode && model.contains('/'))
            .then(|| self.subscribe())
            .filter(|_| !session.read_meta(|m| advertises(m.config_options.as_deref(), model)));
        let error = match self.set_model(session, model).await {
            Ok(_) => return Ok(()),
            Err(error) => error,
        };
        if error.code != -32602
            || error.message != format!("Invalid params: model not found: {model}")
            || error.data.as_ref().is_some_and(|data| {
                data.get("modelId").and_then(Value::as_str) != Some(model)
                    || data.get("providerId").and_then(Value::as_str) != model.split('/').next()
            })
        {
            return Err(error);
        }
        let Some(mut events) = events else { return Err(error) };
        let ready = async {
            loop {
                match events.recv().await {
                    Ok(event) if event.session_id == session.id && event.remote.is_none() => {
                        let msg = &event.record.msg;
                        if event.record.dir == "in"
                            && event.record.kind == "config_option_update"
                            && msg.pointer("/params/update/sessionUpdate").and_then(Value::as_str)
                                == Some("config_option_update")
                            && msg.pointer("/params/sessionId").and_then(Value::as_str).is_some_and(
                                |id| {
                                    session.read_meta(|m| m.agent_session_id.as_deref() == Some(id))
                                },
                            )
                            && advertises(msg.pointer("/params/update/configOptions"), model)
                        {
                            return true;
                        }
                        if matches!(event.record.kind.as_str(), "closed" | "exited") {
                            return false;
                        }
                    }
                    Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(_) => return false,
                }
            }
        };
        // timeout: optional provider discovery must not hang the explicit
        // selection. Keep the original refusal if discovery never arrives.
        if !matches!(tokio::time::timeout(std::time::Duration::from_secs(3), ready).await, Ok(true))
        {
            return Err(error);
        }
        let selected = self.set_model(session, model).await?;
        let confirmed =
            super::super::model_options::model_config_option(selected.get("configOptions"))
                .and_then(|option| option.get("currentValue"))
                .and_then(Value::as_str);
        if confirmed != Some(model) {
            return Err(RpcError::invalid_params(format!("OpenCode did not select {model}")));
        }
        Ok(())
    }

    /// Applies the requested start `model` and `effort` to a newly created session, skipping any
    /// RPC whose target value already matches what the harness reported at `session/new`.
    /// Returns whether the session confirmed a preference the catalog had ruled out.
    pub(super) async fn apply_start_model_and_effort(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cfg: StartConfig<'_>,
    ) -> Result<bool, RpcError> {
        let mut model_changed = false;
        if let Some(m) = cfg.model
            && !cfg.spawn_model
        {
            // `opencode/big-pickle` was written as `-m opencode/big-pickle`:
            // the harness lacks `big-pickle` but lists `opencode/big-pickle`.
            let catalog = self.catalog_ids(cfg.agent).await;
            let full = format!("{}/{m}", cfg.head);
            let m = if !catalog.is_empty()
                && !catalog.iter().any(|id| id == m)
                && catalog.contains(&full)
            {
                full
            } else {
                m.to_owned()
            };
            // A start value this session's harness does not list (its account
            // lacks it): the harness accepts set_model, then fails every prompt.
            if cfg.model_from_catalog && !self.harness_offers(cfg.agent, cfg.profile, &m) {
                tracing::warn!(harness = cfg.agent, model = %m, "start model skipped: not offered by the harness");
                self.append(
                    session,
                    "mux",
                    "start_default_skipped",
                    json!({"modelId": m, "error": "the harness does not offer this model"}),
                );
            } else if already_on_start_model(&session.meta(), &m) {
                // The fresh session/new (or warm pooled entry) already reported this exact
                // model: enforce lockdown and record it without a redundant RPC round trip.
                crate::lockdown::check_model(&m)?;
                super::super::start_defaults::model_applied(session, &m);
            } else {
                let opencode = super::super::policy_mode::is_opencode(&session.meta(), cfg.profile);
                match self.select_start_model(session, &m, opencode).await {
                    Ok(_) => model_changed = true,
                    Err(e) => {
                        // A start value the harness refuses (start_defaults.rs): the
                        // chat runs the harness's own default instead.
                        if cfg.model_soft {
                            tracing::warn!(harness = cfg.agent, model = %m, "start model skipped: {}", e.message);
                            self.append(
                                session,
                                "mux",
                                "start_default_skipped",
                                json!({"modelId": m, "error": e.message}),
                            );
                        } else if e.message.contains("Method not found") {
                            return Err(RpcError::invalid_params(format!(
                                "harness {} takes no model over ACP (no session/set_model); choose it in the harness's own settings, or give its profile a `${{model}}` argv or env entry in config.json",
                                cfg.agent
                            )));
                        } else {
                            let hint = if opencode || catalog.is_empty() {
                                String::new()
                            } else {
                                format!("; models: {}", catalog.join(", "))
                            };
                            return Err(RpcError::invalid_params(format!(
                                "model {m:?} for {}: {}{hint}",
                                cfg.agent, e.message
                            )));
                        }
                    }
                }
            }
        }
        let confirmed = cfg.retry_effort.filter(|level| {
            cfg.model.is_some_and(|id| session.read_meta(|meta| session_offers(meta, id, level)))
        });
        let effort = confirmed.or(cfg.effort);
        // A fresh session whose harness already reported this effort — whether spawned on it
        // (`--effort`), claimed from the warm pool, or started on a matching default — skips
        // a redundant `session/set_config_option` round trip unless `session/set_model` just
        // ran (switching models can reset the harness's effort).
        if let Some(e) =
            effort.filter(|e| already_on_start_effort(&session.meta(), e, model_changed))
        {
            session.applied.lock().unwrap_or_else(std::sync::PoisonError::into_inner).effort =
                Some(e.to_owned());
        } else if let Some(e) = effort {
            match self.set_config(session, "effort", json!(e)).await {
                Ok(_) => {}
                Err(err) if cfg.effort_soft || confirmed.is_some() => {
                    tracing::warn!(harness = cfg.agent, effort = %e, "start effort skipped: {}", err.message);
                    self.append(
                        session,
                        "mux",
                        "start_default_skipped",
                        json!({"effort": e, "error": err.message}),
                    );
                }
                Err(err) => {
                    return Err(RpcError::invalid_params(format!(
                        "effort {e:?} for {}: {}",
                        cfg.agent, err.message
                    )));
                }
            }
        }
        Ok(confirmed.is_some())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "start_config_fast_path_tests.rs"]
mod tests;
