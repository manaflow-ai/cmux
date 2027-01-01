//! Structured failure cleanup and cancellation guard for `Hub::cold_start` (`lifecycle_cold_start.rs`).

use super::*;

/// A cold start that failed, with the harness state sampled before `end_cold_start` detached it
/// so `reach_or_start` can still retry a failure that ran at background CPU class (`cpu_class.rs`).
pub(in crate::hub::lifecycle) struct ColdStartFailure {
    pub(in crate::hub::lifecycle) error: RpcError,
    pub(in crate::hub::lifecycle) harness: crate::cpu_class::HarnessSeen,
}

impl ColdStartFailure {
    pub(super) fn before_child(error: RpcError) -> Self {
        Self { error, harness: crate::cpu_class::HarnessSeen::NotStarted }
    }
}

/// Owns a cold start (or pooled cap check) while its future runs under `spawn_lock`. If the
/// enclosing future is cancelled or panics before finishing, `Drop` immediately detaches any
/// child this start installed (while `spawn_lock` is still held) and spawns generation-fenced
/// teardown so no half-initialized child can ever remain in `session.child`.
pub(in crate::hub::lifecycle) struct ColdStartGuard {
    hub: Arc<Hub>,
    session: Arc<Session>,
    before_gen: u64,
    armed: bool,
}

impl ColdStartGuard {
    pub(in crate::hub::lifecycle) fn new(hub: Arc<Hub>, session: Arc<Session>) -> Self {
        let before_gen = session.floor.installed_child_generation.load(Ordering::SeqCst);
        Self { hub, session, before_gen, armed: true }
    }

    pub(in crate::hub::lifecycle) fn disarm(mut self) {
        self.armed = false;
    }
}

impl Drop for ColdStartGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.session.loading.store(false, Ordering::SeqCst);
        let cancel_gen = self.session.floor.installed_child_generation.load(Ordering::SeqCst);
        let detached = if cancel_gen > self.before_gen {
            self.session.child.try_lock().ok().and_then(|mut slot| {
                slot.as_ref()
                    .is_some_and(|c| c.generation == cancel_gen)
                    .then(|| slot.take())
                    .flatten()
            })
        } else {
            None
        };
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let hub = self.hub.clone();
        let session = self.session.clone();
        let before_gen = self.before_gen;
        handle.spawn(async move {
            let child = match detached {
                Some(child) => Some(child),
                None if cancel_gen > before_gen => {
                    let mut slot = session.child.lock().await;
                    if slot.as_ref().is_some_and(|c| c.generation == cancel_gen) {
                        slot.take()
                    } else {
                        None
                    }
                }
                None => None,
            };
            if let Some(child) = child {
                child.terminate(crate::hub::shutdown::SHUTDOWN_GRACE).await;
            }
            if session.floor.installed_child_generation.load(Ordering::SeqCst) == cancel_gen
                && session.child.lock().await.is_none()
            {
                if Hub::host_record_live(&session.id) {
                    hub.end_unadopted_host(&session).await;
                }
                if cancel_gen > before_gen && session.status() != SessionStatus::Closed {
                    hub.set_status(&session, NotWaiting::Idle);
                }
            }
        });
    }
}

impl Hub {
    /// End what a failed cold start left before it is retried: as `abandon_cold_start`, with no
    /// event of its own (the retry logs one).
    pub(in crate::hub::lifecycle) async fn end_cold_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        let started = session.child.lock().await.take();
        if let Some(child) = &started {
            child.terminate(crate::hub::shutdown::SHUTDOWN_GRACE).await;
        }
        if Self::host_record_live(&session.id) {
            self.end_unadopted_host(session).await;
        }
        session.loading.store(false, Ordering::SeqCst);
        if session.status() != SessionStatus::Closed {
            self.set_status(session, NotWaiting::Idle);
        }
    }

    /// End what a cold start that missed its budget left: the agent it
    /// spawned (in `session.child` or only as a live host record) and its
    /// half-way flags. The session stays open and idle; a later request
    /// starts the agent again.
    pub(in crate::hub::lifecycle) async fn abandon_cold_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        budget: std::time::Duration,
    ) {
        self.end_cold_start(session).await;
        self.append(
            session,
            "mux",
            "agent_start_timed_out",
            json!({"timeoutMs": u64::try_from(budget.as_millis()).unwrap_or(u64::MAX)}),
        );
    }

    /// Finalizes `cold_start` after `child` was installed in `session.child`: on error, samples
    /// `harness_seen` and deterministically cleans up `session.child` via `end_cold_start`.
    pub(super) async fn finish_cold_start_init(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: Arc<ChildAgent>,
        init_result: Result<(), RpcError>,
    ) -> Result<Arc<ChildAgent>, ColdStartFailure> {
        match init_result {
            Ok(()) => {
                // From here this child can take a prompt. A failed start keeps its marker
                // until replacement so even an exit received after teardown is recognized.
                let _ = session.starting_generation.compare_exchange(
                    child.generation,
                    0,
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                );
                Ok(child)
            }
            Err(error) => {
                let still_installed = session
                    .child
                    .lock()
                    .await
                    .as_ref()
                    .is_some_and(|current| Arc::ptr_eq(current, &child));
                let harness = if still_installed {
                    child.harness_seen().await
                } else {
                    crate::cpu_class::HarnessSeen::NotStarted
                };
                if still_installed
                    || Self::host_record_live(&session.id)
                    || session.loading.load(Ordering::SeqCst)
                {
                    self.end_cold_start(session).await;
                }
                Err(ColdStartFailure { error, harness })
            }
        }
    }

    /// Explains a cold-start RPC error (`initialize`, `session/resume`, `session/load`, or
    /// `session/new`) and types it as a refused connection key, missing/expired sign-in, or
    /// ended macOS login session when applicable (hq#11225).
    ///
    /// Also checks nested `data.details` / `data.message` (where adapters such as `codex-acp`
    /// place provider auth errors under `"Internal error"`). Returns `(error, is_auth_failure)`.
    pub(super) async fn classify_start_auth_failure(
        &self,
        session: &Session,
        harness: &str,
        error: RpcError,
    ) -> (RpcError, bool) {
        let mut e = Self::explain_start_failure(session, error).await;
        let key_provider = session
            .credential
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .and_then(crate::agent_credentials::AgentCredential::key_provider);
        let try_type = |err: &mut RpcError| -> (bool, bool) {
            if key_provider.is_some_and(|p| crate::recovery::start_connection_key(err, p)) {
                return (true, false);
            }
            if crate::recovery::start_sign_in(err, harness) {
                return (false, true);
            }
            (false, false)
        };
        let (mut key_refused, mut typed_sign_in) = try_type(&mut e);
        if !key_refused
            && !typed_sign_in
            && let Some(cause) = nested_error_cause(&e)
        {
            let mut probe = e.clone();
            probe.message = cause;
            let (probe_key, probe_sign_in) = try_type(&mut probe);
            if probe_key || probe_sign_in {
                e = probe;
                key_refused = probe_key;
                typed_sign_in = probe_sign_in;
            }
        }
        if key_refused {
            return (e, true);
        }
        let login_ended = Self::retype_if_login_ended(session, &mut e, typed_sign_in).await;
        if typed_sign_in && !login_ended {
            self.record_start_refusal(harness, e.message.clone()).await;
        }
        (e, typed_sign_in || login_ended)
    }
}

fn nested_error_cause(error: &RpcError) -> Option<String> {
    let detail = error
        .data
        .as_ref()
        .and_then(|data| data.get("details").or_else(|| data.get("message")))
        .and_then(Value::as_str)
        .filter(|detail| !detail.is_empty())?;
    if error.message.contains(detail) { None } else { Some(format!("{}: {detail}", error.message)) }
}

/// Whether `replay_config` should skip replaying `id` because the fresh harness intentionally
/// omitted a settings-gated option (`prompt-suggestions` is omitted from `configOptions` when
/// `agents.claudeCode.promptSuggestions` is off in settings, and every `set_config_option` call
/// for it is refused).
pub(super) fn should_skip_unoffered_replay(live_config_options: Option<&Value>, id: &str) -> bool {
    if id != "prompt-suggestions" {
        return false;
    }
    let Some(arr) = live_config_options.and_then(Value::as_array) else {
        return false;
    };
    !arr.iter().any(|o| o.get("id").and_then(Value::as_str) == Some(id))
}
