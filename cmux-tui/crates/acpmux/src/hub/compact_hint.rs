//! Part of `Hub`; see `hub/mod.rs`. External, provider-agnostic compaction hook
//! (`_acpmux/compact_hint`).
//!
//! Any external controller — a proxy or gateway, a supervisor, or a user script — can ask acpmux
//! to compact a session at the next clean turn boundary without interrupting an in-flight turn or
//! mid-tool-call exchange:
//!
//! - Lookup works by acpmux `sessionId`, session name, or the underlying harness `agentSessionId`,
//!   so upstream proxies that only observe the provider's session id can deliver hints.
//! - If a turn is running, the hint waits for the turn to finish and runs `/compact` ahead of any
//!   queued user prompts (never mid-turn).
//! - If the session is idle, `/compact` runs immediately.
//! - If a manual `/compact` turn is already running, the hint attaches to it instead of stacking a
//!   second compaction.
//! - Duplicate `hintId`s (pending, in-flight, or among the last 64 settled hints) are idempotently
//!   deduplicated.
//! - When the compaction settles (`completed`, `failed`, or `cancelled`), acpmux appends a durable
//!   `compaction_ack` event to the session log and, if `ackUrl` was provided, fires a non-blocking
//!   HTTP POST callback (restricted to loopback and `*.ts.net` tailnet hosts with redirects off).

use super::*;
use std::collections::VecDeque;
use std::net::IpAddr;
use std::time::Duration;

/// Provenance kind of a compaction turn triggered by `_acpmux/compact_hint`.
pub(crate) const KIND: &str = "compact_hint";

/// Number of recently settled `hintId`s retained per session for idempotent deduplication.
const COMPLETED_HINT_CAP: usize = 64;

/// Timeout for each `ackUrl` callback attempt.
const ACK_HTTP_TIMEOUT: Duration = Duration::from_secs(5);

/// Backoff before a single retry on transient `ackUrl` failures (network error, 429, 5xx).
const ACK_RETRY_BACKOFF: Duration = Duration::from_millis(250);

/// A validated external compaction hint.
#[derive(Debug, Clone)]
pub(crate) struct CompactionHint {
    pub hint_id: String,
    pub reason: String,
    pub headroom_pct: Option<f64>,
    pub ack_url: Option<String>,
    pub prompt: Option<String>,
}

/// Per-session state for external compaction hints (`Session::compact_hint`).
#[derive(Debug, Default)]
pub(super) struct CompactionHintState {
    /// Hint armed to run at the next turn boundary (ahead of queued prompts).
    pending: Option<CompactionHint>,
    /// Hint currently executing (either its own `/compact` turn or attached to a manual `/compact`).
    in_flight: Option<CompactionHint>,
    /// True from when the runner claims `pending` until its `prompt_with` finishes, keeping
    /// queued prompts from jumping ahead across the brief window before `turn_lock` is taken.
    claiming: bool,
    /// True while a manual (non-hint) `/compact` turn is running on this session.
    manual_in_flight: bool,
    /// True while a runner task is active for this session.
    runner_active: bool,
    /// Compaction boundary id observed from the harness during the current in-flight compaction.
    observed_compaction_id: Option<String>,
    /// Ring buffer of the last [`COMPLETED_HINT_CAP`] settled hint ids for idempotency.
    completed_hint_ids: VecDeque<String>,
}

impl CompactionHintState {
    fn is_duplicate(&self, hint_id: &str) -> bool {
        self.pending.as_ref().is_some_and(|h| h.hint_id == hint_id)
            || self.in_flight.as_ref().is_some_and(|h| h.hint_id == hint_id)
            || self.completed_hint_ids.iter().any(|id| id == hint_id)
    }

    fn record_completed(&mut self, hint_id: String) {
        if self.completed_hint_ids.iter().any(|id| id == &hint_id) {
            return;
        }
        if self.completed_hint_ids.len() >= COMPLETED_HINT_CAP {
            self.completed_hint_ids.pop_front();
        }
        self.completed_hint_ids.push_back(hint_id);
    }
}

/// Whether `provenance` belongs to a compaction turn started by `_acpmux/compact_hint`.
pub(crate) fn is_own(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str) == Some(KIND)
}

/// Whether `provenance` is an `auto_resume` continuation (which must not be blocked by a pending
/// compaction hint so a `rate_hold` can still clear).
pub(super) fn is_auto_resume(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str) == Some("auto_resume")
}

/// Whether `prompt_id` is the active hint-driven `/compact` turn for `session`.
pub(super) fn is_hint_prompt(session: &Session, prompt_id: &str) -> bool {
    let state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
    state.claiming
        && state
            .in_flight
            .as_ref()
            .is_some_and(|h| prompt_id == format!("compact-hint-{}", h.hint_id))
}

/// Whether a prompt text is a manual `/compact` turn (not one started by `_acpmux/compact_hint`).
pub(super) fn is_manual_compact(prompt_text: &str, provenance: Option<&Value>) -> bool {
    if is_own(provenance) {
        return false;
    }
    let trimmed = prompt_text.trim();
    trimmed == "/compact"
        || trimmed.strip_prefix("/compact").is_some_and(|rest| rest.starts_with(char::is_whitespace))
}

/// Whether a pending external compaction hint should run before queued/new user prompts.
pub(super) fn blocks_queue(session: &Session) -> bool {
    let state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
    state.pending.is_some() || state.claiming
}

/// Build the `/compact` prompt text sent to the harness for a hint.
pub(crate) fn compact_prompt_text(custom: Option<&str>) -> String {
    match custom.map(str::trim).filter(|s| !s.is_empty()) {
        None => "/compact".to_owned(),
        Some(s) if s == "/compact" || s.starts_with("/compact ") || s.starts_with("/compact\t") => {
            s.to_owned()
        }
        Some(s) => format!("/compact {s}"),
    }
}

/// Validate an optional `ackUrl` callback target against SSRF.
///
/// Only `http://` URLs targeting loopback (`127.0.0.1`, `::1`, `localhost`) or a strict ASCII
/// `*.ts.net` tailnet host are permitted. Userinfo (`user:pass@`), control characters, non-HTTP
/// schemes, and external or link-local/metadata hosts (e.g. `169.254.169.254`) are rejected.
pub(crate) fn validate_ack_url(raw: &str) -> Result<String, RpcError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_control()) {
        return Err(RpcError::invalid_params("ackUrl must be a valid http URL without control characters"));
    }
    let url = reqwest::Url::parse(trimmed)
        .map_err(|_| RpcError::invalid_params("ackUrl is not a valid URL"))?;
    if url.scheme() != "http" {
        return Err(RpcError::invalid_params("ackUrl must use the http scheme"));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(RpcError::invalid_params("ackUrl must not contain userinfo"));
    }
    let Some(host) = url.host_str() else {
        return Err(RpcError::invalid_params("ackUrl must include a host"));
    };
    if !is_allowed_ack_host(host) {
        return Err(RpcError::invalid_params(
            "ackUrl host must be loopback (127.0.0.1, [::1], localhost) or a *.ts.net tailnet host",
        ));
    }
    Ok(url.to_string())
}

fn is_allowed_ack_host(host: &str) -> bool {
    let lower = host.to_ascii_lowercase();
    if lower == "localhost" {
        return true;
    }
    // `url::Url::host_str()` wraps IPv6 literals in `[...]`.
    let bare = lower.strip_prefix('[').and_then(|s| s.strip_suffix(']')).unwrap_or(&lower);
    if let Ok(ip) = bare.parse::<IpAddr>() {
        return ip.is_loopback();
    }
    // Strict ASCII `<label>[.<label>]*\.ts\.net` (no empty labels, no trailing dot).
    let Some(prefix) = lower.strip_suffix(".ts.net") else {
        return false;
    };
    if prefix.is_empty() {
        return false;
    }
    prefix.split('.').all(|label| {
        !label.is_empty()
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    })
}

/// RAII guard for a manual `/compact` turn (`turns.rs`).
///
/// Clears `manual_in_flight` on drop and settles any hint that attached to the manual compaction
/// even if the turn exits early via `?` or cancellation.
pub(super) struct ManualCompactGuard<'a> {
    hub: &'a Arc<Hub>,
    session: &'a Arc<Session>,
    settled: bool,
}

impl<'a> ManualCompactGuard<'a> {
    pub(super) fn finish_from_result(mut self, result: &Result<Value, RpcError>) {
        self.settled = true;
        let (status, error) = outcome_from_result(result);
        self.hub.finish_manual_compaction(self.session, status, error);
    }
}

impl Drop for ManualCompactGuard<'_> {
    fn drop(&mut self) {
        if !self.settled {
            let cancelled = self.session.closing.load(Ordering::SeqCst)
                || self.session.stopping.lock().unwrap_or_else(|e| e.into_inner()).is_some();
            if cancelled {
                self.hub.finish_manual_compaction(self.session, "cancelled", None);
            } else {
                self.hub.finish_manual_compaction(
                    self.session,
                    "failed",
                    Some("manual compaction did not complete".to_owned()),
                );
            }
        }
    }
}

fn outcome_from_result(result: &Result<Value, RpcError>) -> (&'static str, Option<String>) {
    match result {
        Ok(val) => {
            if val.get("stopReason").and_then(Value::as_str) == Some("cancelled") {
                ("cancelled", None)
            } else {
                ("completed", None)
            }
        }
        Err(err) => {
            if err.message.contains("cancelled") || err.message.contains("stopped") {
                ("cancelled", Some(err.message.clone()))
            } else {
                ("failed", Some(err.message.clone()))
            }
        }
    }
}

/// Shared HTTP client for `ackUrl` callbacks (no redirects, no proxy, bounded timeout).
fn ack_http_client() -> Result<reqwest::Client, reqwest::Error> {
    // reqwest in this workspace is built with `rustls-no-provider` (see `forum_hosted.rs`).
    let _ = rustls::crypto::ring::default_provider().install_default();
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(ACK_HTTP_TIMEOUT)
        .build()
}

/// POST the `compaction_ack` payload to `ack_url`, retrying once on transient failures.
async fn post_compaction_ack(ack_url: String, payload: Value) {
    let Ok(client) = ack_http_client() else {
        tracing::warn!(url = %ack_url, "compact_hint: failed to build HTTP client for ackUrl");
        return;
    };
    for attempt in 0..2 {
        match client.post(&ack_url).json(&payload).send().await {
            Ok(resp) if resp.status().is_success() => return,
            Ok(resp) => {
                let code = resp.status().as_u16();
                let transient = code == 429 || code >= 500;
                if transient && attempt == 0 {
                    tokio::time::sleep(ACK_RETRY_BACKOFF).await;
                    continue;
                }
                tracing::warn!(url = %ack_url, status = code, "compact_hint: ackUrl returned non-2xx");
                return;
            }
            Err(err) => {
                if attempt == 0 {
                    tokio::time::sleep(ACK_RETRY_BACKOFF).await;
                    continue;
                }
                tracing::warn!(url = %ack_url, error = %err, "compact_hint: ackUrl POST failed");
                return;
            }
        }
    }
}

/// Parse and handle a `_acpmux/compact_hint` RPC request (kept out-of-line from `dispatch_request`
/// so the request router stays within tokio's default 2 MiB worker stack).
pub(crate) fn handle_request(
    hub: &Arc<Hub>,
    web_class: bool,
    params: &Value,
) -> Result<Value, RpcError> {
    if web_class {
        return Err(RpcError::method_not_found(&format!(
            "{} (not served to a remote WebSocket connection or a peer)",
            crate::rpc::method::MUX_COMPACT_HINT
        )));
    }
    let key = params
        .get("sessionId")
        .or_else(|| params.get("session"))
        .or_else(|| params.get("agentSessionId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| RpcError::invalid_params("sessionId (or agentSessionId) is required"))?;
    let s = hub.resolve_by_any_session_id(key)?;
    let hint_id = match params.get("hintId") {
        None | Some(Value::Null) => format!("hint-{}", uuid::Uuid::now_v7()),
        Some(v) => v
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcError::invalid_params("hintId must be a non-empty string"))?
            .to_owned(),
    };
    let reason = params
        .get("reason")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("external_hint")
        .to_owned();
    let headroom_pct = match params.get("headroomPct") {
        None | Some(Value::Null) => None,
        Some(v) => Some(
            v.as_f64()
                .filter(|n| n.is_finite() && (0.0..=100.0).contains(n))
                .ok_or_else(|| {
                    RpcError::invalid_params("headroomPct must be a number in 0..=100")
                })?,
        ),
    };
    let ack_url = match params.get("ackUrl") {
        None | Some(Value::Null) => None,
        Some(v) => {
            let raw =
                v.as_str().ok_or_else(|| RpcError::invalid_params("ackUrl must be a string"))?;
            Some(validate_ack_url(raw)?)
        }
    };
    let prompt = match params.get("prompt") {
        None | Some(Value::Null) => None,
        Some(v) => Some(
            v.as_str()
                .ok_or_else(|| RpcError::invalid_params("prompt must be a string"))?
                .to_owned(),
        ),
    };
    hub.request_compaction_hint(&s, CompactionHint { hint_id, reason, headroom_pct, ack_url, prompt })
}

impl Hub {
    /// Resolve a session by acpmux id/name (via [`Self::resolve`]) or by its harness
    /// `agent_session_id` (e.g. Claude Code / Codex session UUID), preferring active sessions.
    pub fn resolve_by_any_session_id(&self, key: &str) -> Result<Arc<Session>, RpcError> {
        if let Ok(session) = self.resolve(key) {
            return Ok(session);
        }
        let found = {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let matches = |s: &&Arc<Session>| {
                s.read_meta(|m| m.agent_session_id.as_deref() == Some(key))
            };
            let active = |s: &&Arc<Session>| {
                s.status() != SessionStatus::Closed && !s.closing.load(Ordering::SeqCst)
            };
            sessions
                .values()
                .find(|s| matches(s) && active(s))
                .or_else(|| sessions.values().find(matches))
                .cloned()
        };
        found.ok_or_else(|| RpcError::not_found(format!("no session matches {key:?}")))
    }

    /// Mark the start of a manual `/compact` turn so incoming hints attach instead of stacking.
    pub(super) fn begin_manual_compaction<'a>(
        self: &'a Arc<Self>,
        session: &'a Arc<Session>,
    ) -> ManualCompactGuard<'a> {
        {
            let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
            state.manual_in_flight = true;
            state.observed_compaction_id = None;
        }
        ManualCompactGuard { hub: self, session, settled: false }
    }

    /// Settle a manual `/compact` turn and any hint that attached to it.
    fn finish_manual_compaction(
        self: &Arc<Self>,
        session: &Arc<Session>,
        status: &str,
        error: Option<String>,
    ) {
        let attached = {
            let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
            state.manual_in_flight = false;
            if state.claiming {
                // `in_flight` belongs to the hint runner, not this manual compaction.
                None
            } else {
                let compaction_id = state.observed_compaction_id.take();
                let hint = state.in_flight.take();
                if let Some(ref h) = hint {
                    state.record_completed(h.hint_id.clone());
                }
                hint.map(|h| (h, compaction_id))
            }
        };
        if let Some((hint, compaction_id)) = attached {
            self.emit_compaction_ack(session, &hint, status, compaction_id, error);
        }
    }

    /// Record a completed compaction boundary emitted by the harness while a compaction is running.
    pub(in crate::hub) fn on_compaction_hint_boundary(&self, session: &Session, update: &Value) {
        let id = update
            .get("compactionId")
            .or_else(|| update.get("boundaryId"))
            .or_else(|| update.get("id"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
        if (state.in_flight.is_some() || state.manual_in_flight)
            && let Some(id) = id
        {
            state.observed_compaction_id = Some(id);
        }
    }

    /// Accept an external `_acpmux/compact_hint` request for `session`.
    pub(crate) fn request_compaction_hint(
        self: &Arc<Self>,
        session: &Arc<Session>,
        hint: CompactionHint,
    ) -> Result<Value, RpcError> {
        if session.status() == SessionStatus::Closed {
            return Err(RpcError::new(-32000, "session is closed"));
        }
        enum Action {
            Duplicate,
            AlreadyInFlight(String),
            AlreadyPending(String),
            AttachedToManual,
            Scheduled { spawn_runner: bool },
        }
        let action = {
            let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
            if state.is_duplicate(&hint.hint_id) {
                Action::Duplicate
            } else if let Some(active) = state.in_flight.as_ref() {
                Action::AlreadyInFlight(active.hint_id.clone())
            } else if let Some(pending) = state.pending.as_ref() {
                Action::AlreadyPending(pending.hint_id.clone())
            } else if state.manual_in_flight {
                state.in_flight = Some(hint.clone());
                Action::AttachedToManual
            } else {
                state.pending = Some(hint.clone());
                let spawn_runner = !state.runner_active;
                if spawn_runner {
                    state.runner_active = true;
                }
                Action::Scheduled { spawn_runner }
            }
        };

        match action {
            Action::Duplicate => Ok(json!({
                "sessionId": session.id,
                "hintId": hint.hint_id,
                "status": "duplicate",
            })),
            Action::AlreadyInFlight(active_id) => Ok(json!({
                "sessionId": session.id,
                "hintId": hint.hint_id,
                "status": "already_in_flight",
                "activeHintId": active_id,
            })),
            Action::AlreadyPending(active_id) => Ok(json!({
                "sessionId": session.id,
                "hintId": hint.hint_id,
                "status": "already_pending",
                "activeHintId": active_id,
            })),
            Action::AttachedToManual => {
                self.emit_compaction_hint_event(session, &hint, true);
                Ok(json!({
                    "sessionId": session.id,
                    "hintId": hint.hint_id,
                    "status": "attached",
                }))
            }
            Action::Scheduled { spawn_runner } => {
                self.emit_compaction_hint_event(session, &hint, false);
                if spawn_runner {
                    let hub = Arc::clone(self);
                    let sess = Arc::clone(session);
                    self.scope.spawn_until_cancelled("compact-hint", async move {
                        hub.run_pending_compaction_hint(&sess).await;
                    });
                }
                let busy = session.turn().is_some() || session.turn_claimed();
                Ok(json!({
                    "sessionId": session.id,
                    "hintId": hint.hint_id,
                    "status": if busy { "queued_for_turn_boundary" } else { "scheduled" },
                }))
            }
        }
    }

    fn emit_compaction_hint_event(&self, session: &Arc<Session>, hint: &CompactionHint, attached: bool) {
        let mut msg = json!({
            "hintId": hint.hint_id,
            "reason": hint.reason,
            "attachedToManual": attached,
        });
        if let Some(pct) = hint.headroom_pct
            && let Some(obj) = msg.as_object_mut()
        {
            obj.insert("headroomPct".into(), json!(pct));
        }
        self.append(session, "mux", "compaction_hint", msg);
    }

    fn emit_compaction_ack(
        self: &Arc<Self>,
        session: &Arc<Session>,
        hint: &CompactionHint,
        status: &str,
        compaction_id: Option<String>,
        error: Option<String>,
    ) {
        let mut event = json!({
            "hintId": hint.hint_id,
            "status": status,
            "reason": hint.reason,
        });
        if let Some(ref cid) = compaction_id
            && let Some(obj) = event.as_object_mut()
        {
            obj.insert("compactionId".into(), json!(cid));
        }
        if let Some(ref err) = error
            && let Some(obj) = event.as_object_mut()
        {
            obj.insert("error".into(), json!(err));
        }
        self.append(session, "mux", "compaction_ack", event);

        if let Some(ack_url) = hint.ack_url.clone() {
            let agent_session_id = session.read_meta(|m| m.agent_session_id.clone());
            let mut payload = json!({
                "sessionId": session.id,
                "agentSessionId": agent_session_id,
                "hintId": hint.hint_id,
                "status": status,
                "reason": hint.reason,
            });
            if let Some(cid) = compaction_id
                && let Some(obj) = payload.as_object_mut()
            {
                obj.insert("compactionId".into(), json!(cid));
            }
            if let Some(err) = error
                && let Some(obj) = payload.as_object_mut()
            {
                obj.insert("error".into(), json!(err));
            }
            self.scope.spawn_until_cancelled("compact-hint-ack", async move {
                post_compaction_ack(ack_url, payload).await;
            });
        }
    }

    /// Wait for the active turn (if any) to end, then run the pending `/compact` ahead of any
    /// queued prompts and emit `compaction_ack`. Loops until `pending` is empty and clears
    /// `runner_active` atomically in the same lock acquisition so a newly-arriving hint can never
    /// be stranded without a runner.
    async fn run_pending_compaction_hint(self: &Arc<Self>, session: &Arc<Session>) {
        // Fallback guard if this task is cancelled on daemon shutdown or panics.
        struct RunnerCleanup<'a> {
            session: &'a Session,
        }
        impl Drop for RunnerCleanup<'_> {
            fn drop(&mut self) {
                {
                    let mut state =
                        self.session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
                    state.claiming = false;
                    state.runner_active = false;
                }
                self.session.queue_moved.notify_waiters();
            }
        }
        let _cleanup = RunnerCleanup { session };

        loop {
            if session.status() == SessionStatus::Closed
                || session.closing.load(Ordering::SeqCst)
                || self.shutting_down()
            {
                let cancelled = {
                    let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
                    let hint = state.pending.take();
                    if let Some(ref h) = hint {
                        state.record_completed(h.hint_id.clone());
                    }
                    state.claiming = false;
                    state.runner_active = false;
                    hint
                };
                if let Some(hint) = cancelled {
                    self.emit_compaction_ack(session, &hint, "cancelled", None, None);
                }
                session.queue_moved.notify_waiters();
                return;
            }

            let moved = session.queue_moved.notified();
            tokio::pin!(moved);
            moved.as_mut().enable();
            let guard = session.turn_lock.lock().await;
            if session.turn().is_some() {
                drop(guard);
                moved.await;
                continue;
            }
            if session.status() == SessionStatus::Closed
                || session.closing.load(Ordering::SeqCst)
                || self.shutting_down()
            {
                drop(guard);
                continue;
            }

            // Transition `pending` -> `in_flight` while holding `claiming = true` so queued
            // prompts remain blocked across the brief drop of `guard` into `prompt_with`.
            let taken = {
                let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
                match state.pending.take() {
                    Some(hint) => {
                        state.in_flight = Some(hint.clone());
                        state.claiming = true;
                        state.observed_compaction_id = None;
                        Some(hint)
                    }
                    None => {
                        state.claiming = false;
                        state.runner_active = false;
                        None
                    }
                }
            };
            drop(guard);
            let Some(hint) = taken else {
                session.queue_moved.notify_waiters();
                return;
            };

            let text = compact_prompt_text(hint.prompt.as_deref());
            let opts = PromptOptions {
                prompt_id: Some(format!("compact-hint-{}", hint.hint_id)),
                provenance: Some(json!({
                    "kind": KIND,
                    "hintId": hint.hint_id,
                    "reason": hint.reason,
                })),
                // Never enqueue behind queued user prompts (prevents queue/claiming cycles).
                no_queue: true,
                ..PromptOptions::default()
            };
            let blocks = vec![json!({"type": "text", "text": text})];
            let result = self.prompt_with(session, blocks, "acpmux", false, opts).await;

            // If another transient gate (e.g. `rate_hold` or `restore_holds` or a `carried_turn`)
            // rejected `no_queue` as busy, put the hint back in `pending`, release `claiming`, and
            // retry once the gate clears rather than failing or wedging the queue.
            if let Err(ref err) = result
                && err.message == super::auto_resume::retry_turn::busy().message
                && session.status() != SessionStatus::Closed
                && !session.closing.load(Ordering::SeqCst)
                && !self.shutting_down()
            {
                {
                    let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
                    state.claiming = false;
                    state.in_flight = None;
                    if state.pending.is_none() {
                        state.pending = Some(hint);
                    }
                }
                session.queue_moved.notify_waiters();
                tokio::select! {
                    () = session.queue_moved.notified() => {}
                    () = tokio::time::sleep(Duration::from_millis(50)) => {}
                }
                continue;
            }

            let (status, error) = outcome_from_result(&result);
            let (compaction_id, more_pending) = {
                let mut state = session.compact_hint.lock().unwrap_or_else(|e| e.into_inner());
                state.claiming = false;
                state.in_flight = None;
                state.record_completed(hint.hint_id.clone());
                let cid = state.observed_compaction_id.take();
                let more = state.pending.is_some();
                if !more {
                    state.runner_active = false;
                }
                (cid, more)
            };
            self.emit_compaction_ack(session, &hint, status, compaction_id, error);
            session.queue_moved.notify_waiters();
            if !more_pending {
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_ack_url_allows_loopback_and_tailnet() {
        assert!(validate_ack_url("http://127.0.0.1:4016/ack").is_ok());
        assert!(validate_ack_url("http://localhost:8080/hook").is_ok());
        assert!(validate_ack_url("http://[::1]:9000/compaction").is_ok());
        assert!(validate_ack_url("http://sr2-gateway.tail137216.ts.net:4016/ack").is_ok());
    }

    #[test]
    fn validate_ack_url_rejects_ssrf_and_malformed() {
        for bad in [
            "",
            "https://127.0.0.1:4016/ack",
            "http://169.254.169.254/latest/meta-data/",
            "http://example.com/ack",
            "http://evil.ts.net.attacker.com/ack",
            "http://.ts.net/ack",
            "http://-bad.ts.net/ack",
            "http://user:pass@127.0.0.1:4016/ack",
            "http://127.0.0.1:4016/ack\r\nX-Injected: 1",
            "file:///etc/passwd",
        ] {
            assert!(validate_ack_url(bad).is_err(), "expected rejection for {bad:?}");
        }
    }

    #[test]
    fn compact_prompt_text_formats_cleanly() {
        assert_eq!(compact_prompt_text(None), "/compact");
        assert_eq!(compact_prompt_text(Some("   ")), "/compact");
        assert_eq!(compact_prompt_text(Some("keep diff")), "/compact keep diff");
        assert_eq!(compact_prompt_text(Some("/compact keep diff")), "/compact keep diff");
    }

    #[test]
    fn is_manual_compact_distinguishes_manual_from_hint() {
        assert!(is_manual_compact("/compact", None));
        assert!(is_manual_compact("  /compact focus on tests  ", None));
        assert!(!is_manual_compact("/compaction", None));
        assert!(!is_manual_compact("hello", None));
        let hint_prov = json!({"kind": KIND});
        assert!(!is_manual_compact("/compact", Some(&hint_prov)));
    }

    #[test]
    fn completed_hint_ids_ring_buffer_is_bounded() {
        let mut state = CompactionHintState::default();
        for i in 0..(COMPLETED_HINT_CAP + 5) {
            state.record_completed(format!("h-{i}"));
        }
        assert_eq!(state.completed_hint_ids.len(), COMPLETED_HINT_CAP);
        assert!(!state.is_duplicate("h-0"));
        assert!(state.is_duplicate(&format!("h-{}", COMPLETED_HINT_CAP + 4)));
    }
}
