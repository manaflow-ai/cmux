//! Requests to the server, their deadlines, and transport shutdown.

use super::*;
use cmux_json::JsonSet as _;

/// The key of the answer the UI watchdog sends a request it cancels.
const UI_WAIT_CANCELLED: &str = "__ui_wait_cancelled";
/// How long a UI-thread request may hold the loop before the UI watchdog cancels it: half the
/// standard timeout, as a stalled frame costs more than a retried request.
const UI_WAIT_BOUND: Duration = Duration::from_secs(5);

/// Registers a request's wait with the UI watchdog when the UI thread makes it. Attach waits are
/// left alone: their deadline already moves with the daemon's progress.
fn ui_wait_for(
    command: &str,
    deadline: RequestDeadline,
    response: Sender<Value>,
) -> Option<crate::ui_watchdog::UiWaitGuard> {
    let bound = match deadline {
        RequestDeadline::Standard => UI_WAIT_BOUND,
        RequestDeadline::Fixed(timeout) => timeout.min(UI_WAIT_BOUND),
        RequestDeadline::Attach => return None,
    };
    let cancel = Box::new(move || {
        let _ = response.send(json!({ UI_WAIT_CANCELLED: true }));
    });
    Some(crate::ui_watchdog::ui_wait(&format!("daemon request {command}"), bound, cancel))
}

impl RemoteSession {
    pub fn request(&self, cmd: Value) -> anyhow::Result<Value> {
        self.request_with_deadline(cmd, RequestDeadline::Standard)
    }

    /// Fire-and-forget command: enqueued in order with interactive traffic,
    /// never awaited. Used for best-effort reporting such as client focus.
    pub(crate) fn notify(&self, cmd: Value) -> anyhow::Result<()> {
        self.request_no_wait(cmd)
    }

    pub(super) fn request_with_deadline(
        &self,
        mut cmd: Value,
        deadline: RequestDeadline,
    ) -> anyhow::Result<Value> {
        if let Some(error) = self.request_shutdown_error() {
            return Err(error.into());
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let command = cmd.get("cmd").and_then(Value::as_str).unwrap_or("").to_owned();
        let progress = Arc::new(AtomicU64::new(0));
        let attach_progress = matches!(deadline, RequestDeadline::Attach)
            .then(|| self.attach_progress.load(Ordering::Acquire));
        let attach_surface = matches!(deadline, RequestDeadline::Attach)
            .then(|| cmd.get("surface").and_then(Value::as_u64))
            .flatten();
        cmd.set("id", json!(id));
        let mut message = serde_json::to_string(&cmd)
            .map_err(RemoteRequestError::Encode)
            .map_err(anyhow::Error::new)?;
        let translated = self.translate_outgoing_line(id, &command, &message);
        zeroize_string(&mut message);
        if let Some(Value::String(authority)) = cmd.get_mut("authority") {
            zeroize_string(authority);
        }
        let message = translated?;

        let (tx, rx) = channel();
        // A UI-thread wait the UI watchdog may end past its bound (ui_watchdog::waits): its cancel
        // answers this request with a marker that reads as the request's own timeout.
        let _ui_wait = ui_wait_for(&command, deadline, tx.clone());
        self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(
            id,
            PendingRemoteRequest { response: tx, progress: progress.clone(), attach_surface },
        );
        let sequence = match self.interactive_writer.enqueue(message, false) {
            Ok(sequence) => sequence,
            Err(error) => {
                self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&id);
                self.forget_api_request(id);
                return Err(self.classify_transport_error(error).into());
            }
        };
        if let Err(error) = self.wait_for_ordered_write(sequence) {
            self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&id);
            self.forget_api_request(id);
            return Err(self.classify_transport_error(error).into());
        }

        if self.shutdown.load(Ordering::Acquire) {
            self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&id);
            self.forget_api_request(id);
            return Err(self.shutdown_error().into());
        }

        let response = match self
            .wait_for_response(rx, deadline, progress, attach_progress)
            .and_then(|response| match response.get(UI_WAIT_CANCELLED) {
                Some(_) => Err(RemoteRequestError::Timeout),
                None => Ok(response),
            }) {
            Ok(response) => response,
            Err(error) => {
                // Drop the pending entry so a half-open session does not
                // accumulate abandoned senders (and a late response is
                // not delivered to a receiver nobody holds).
                self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&id);
                self.forget_api_request(id);
                return Err(error.into());
            }
        };
        if response.get("shutdown").and_then(Value::as_bool) == Some(true) {
            return Err(self.shutdown_error().into());
        }
        if response.get("ok").and_then(|v| v.as_bool()) == Some(true) {
            Ok(response.get("data").cloned().unwrap_or(Value::Null))
        } else {
            let error = response.get("error").and_then(|v| v.as_str()).unwrap_or("unknown error");
            let code = response.get("error_code").and_then(Value::as_str).map(ToString::to_string);
            let delivery = match response.get("error_delivery").and_then(Value::as_str) {
                Some("known-not-delivered") => Some(ClearHistoryDelivery::KnownNotDelivered),
                Some("ambiguous") => Some(ClearHistoryDelivery::Ambiguous),
                _ => None,
            };
            if disconnect::is_shutdown_pending_refusal(code.as_deref(), error) {
                self.disconnect_state.wait_while_active(disconnect::SHUTDOWN_PENDING_GRACE);
                if let Some(shutdown) = self.request_shutdown_error() {
                    return Err(shutdown.into());
                }
                disconnect::log_missing_shutdown_notice();
            }
            Err(RemoteRequestError::Rejected { error: error.to_string(), code, delivery }.into())
        }
    }

    fn wait_for_response(
        &self,
        rx: Receiver<Value>,
        deadline: RequestDeadline,
        progress: Arc<AtomicU64>,
        attach_progress: Option<u64>,
    ) -> Result<Value, RemoteRequestError> {
        if let RequestDeadline::Standard | RequestDeadline::Fixed(_) = deadline {
            let timeout = match deadline {
                RequestDeadline::Standard => REMOTE_REQUEST_TIMEOUT,
                RequestDeadline::Fixed(timeout) => timeout,
                RequestDeadline::Attach => unreachable!(),
            };
            return match rx.recv_timeout(timeout) {
                Ok(response) => Ok(response),
                Err(RecvTimeoutError::Timeout) => Err(RemoteRequestError::Timeout),
                Err(RecvTimeoutError::Disconnected) if self.shutdown.load(Ordering::Acquire) => {
                    Err(self.shutdown_error())
                }
                Err(RecvTimeoutError::Disconnected) => Err(RemoteRequestError::Timeout),
            };
        }

        let started = Instant::now();
        let mut deadline = AttachResponseDeadline::new(
            started,
            progress.load(Ordering::Acquire),
            attach_progress.expect("attach response wait requires an attach progress epoch"),
            REMOTE_ATTACH_IDLE_TIMEOUT,
            REMOTE_ATTACH_MAX_TIMEOUT,
        );
        loop {
            let request_progress = progress.load(Ordering::Acquire);
            let attach_progress = self.attach_progress.load(Ordering::Acquire);
            // Capture the deadline origin after the progress snapshots so scheduler
            // preemption cannot consume a newly granted idle window.
            let now = Instant::now();
            let Some(wait) = deadline.next_wait(now, request_progress, attach_progress) else {
                return Err(RemoteRequestError::Timeout);
            };
            match rx.recv_timeout(wait) {
                Ok(response) => return Ok(response),
                Err(RecvTimeoutError::Disconnected) if self.shutdown.load(Ordering::Acquire) => {
                    return Err(self.shutdown_error());
                }
                Err(RecvTimeoutError::Disconnected) => return Err(RemoteRequestError::Timeout),
                Err(RecvTimeoutError::Timeout) => {}
            }
            if self.shutdown.load(Ordering::Acquire) {
                return Err(self.shutdown_error());
            }
        }
    }

    /// Write latency-sensitive input in order without waiting for the mux
    /// command acknowledgement. The response reader still drains the reply;
    /// its unknown request id is intentionally ignored. Reliable remote
    /// sessions replay this write after carrier reconnect.
    fn request_no_wait(&self, mut cmd: Value) -> anyhow::Result<()> {
        if let Some(error) = self.request_shutdown_error() {
            return Err(error.into());
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let command = cmd.get("cmd").and_then(Value::as_str).unwrap_or("").to_owned();
        cmd.set("id", json!(id));
        // The local remote bridge replaces eligible sends with compact binary
        // MuxInput packets. Direct/older mux servers ignore this hint and keep
        // the existing JSON response behavior.
        cmd.set("no_reply", json!(true));
        let mut message = serde_json::to_string(&cmd)
            .map_err(RemoteRequestError::Encode)
            .map_err(anyhow::Error::new)?;
        let translated = self.translate_outgoing_no_reply(&command, &message);
        zeroize_string(&mut message);
        if let Some(Value::String(authority)) = cmd.get_mut("authority") {
            zeroize_string(authority);
        }
        let message = translated?;
        let sequence = self
            .interactive_writer
            .enqueue(message, true)
            .map_err(|error| self.classify_transport_error(error))?;
        if self.shutdown.load(Ordering::Acquire) {
            self.wait_for_ordered_write(sequence)
                .map_err(|error| self.classify_transport_error(error))?;
            return Err(self.shutdown_error().into());
        }
        Ok(())
    }

    pub(in crate::session) fn request_guarded_pointer(
        &self,
        cmd: Value,
        lifecycle: GuardedPointerLifecycle,
    ) -> anyhow::Result<Value> {
        let result = self
            .request_with_deadline(cmd, RequestDeadline::Fixed(GUARDED_POINTER_REQUEST_TIMEOUT));
        if lifecycle == GuardedPointerLifecycle::CaptureMutation
            && result
                .as_ref()
                .err()
                .and_then(|error| error.downcast_ref::<RemoteRequestError>())
                .is_some_and(RemoteRequestError::is_timeout)
        {
            // The server may have accepted a press whose reply was lost.
            // Closing the connection removes this client from the server
            // registry and wakes every browser worker to balance its capture.
            self.fail_transport("a pointer press got no answer in time");
        }
        result
    }

    pub fn send_bytes(&self, surface: SurfaceId, bytes: &[u8]) -> anyhow::Result<()> {
        let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
        self.request_no_wait(json!({"cmd": "send", "surface": surface, "bytes": encoded}))
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn interactive_write_metrics(&self) -> InteractiveWriteMetricsSnapshot {
        self.interactive_writer.metrics()
    }

    pub fn clear_history_classified(&self, surface: SurfaceId) -> Result<(), ClearHistoryFailure> {
        self.clear_history_request_classified(surface, None)
    }

    pub fn supports_clear_history_key_fallback(&self, surface: SurfaceId) -> bool {
        let server_supports_fallback = {
            let capabilities =
                self.capabilities.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            capabilities.contains(CLEAR_HISTORY_CAPABILITY)
                && capabilities.contains(CLEAR_HISTORY_KEY_CAPABILITY)
        };
        server_supports_fallback
            && self
                .tree
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .view
                .surface(surface)
                .is_some_and(|tab| tab.supports_clear_history_key_fallback)
    }

    pub fn clear_history_or_send_key_classified(
        &self,
        surface: SurfaceId,
        fallback_key: &KeyInput,
    ) -> Result<(), ClearHistoryFailure> {
        if self.supports_clear_history_key_fallback(surface) {
            let fallback_key = ProtocolKeyInput::try_from(fallback_key)
                .map_err(ClearHistoryFailure::known_not_delivered)?;
            return self.clear_history_request_classified(surface, Some(fallback_key));
        }

        // Plain clear-history remains available as a dedicated request, but
        // only an atomic-capability server can choose the active screen and
        // encode the fallback from authoritative keyboard modes. A mirrored
        // terminal is never safe for correctness-critical input routing.
        Err(ClearHistoryFailure::known_not_delivered(anyhow::anyhow!(
            CLEAR_HISTORY_UNSUPPORTED_ERROR
        )))
    }

    fn clear_history_request_classified(
        &self,
        surface: SurfaceId,
        fallback_key: Option<ProtocolKeyInput>,
    ) -> Result<(), ClearHistoryFailure> {
        require_capability(
            &self.capabilities.lock().unwrap_or_else(std::sync::PoisonError::into_inner),
            CLEAR_HISTORY_CAPABILITY,
            "clear-history",
        )
        .map_err(ClearHistoryFailure::known_not_delivered)?;
        self.request(json!({
            "cmd": "clear-history",
            "surface": surface,
            "fallback_key": fallback_key,
        }))
        .map(|_| ())
        .map_err(|error| {
            let known_not_delivered = matches!(
                error.downcast_ref::<RemoteRequestError>(),
                Some(RemoteRequestError::Encode(_))
                    | Some(RemoteRequestError::Rejected {
                        delivery: Some(ClearHistoryDelivery::KnownNotDelivered),
                        ..
                    })
            );
            if known_not_delivered {
                ClearHistoryFailure::known_not_delivered(error)
            } else {
                ClearHistoryFailure::ambiguous(error)
            }
        })
    }

    pub fn is_shut_down(&self) -> bool {
        self.shutdown.load(Ordering::Acquire)
    }

    pub fn daemon_shutdown_requested(&self) -> bool {
        matches!(
            &*self.disconnect_state.lock().unwrap_or_else(std::sync::PoisonError::into_inner),
            DisconnectState::ExpectedRemoteShutdown
        )
    }

    pub(super) fn request_shutdown_error(&self) -> Option<RemoteRequestError> {
        match &*self.disconnect_state.lock().unwrap_or_else(std::sync::PoisonError::into_inner) {
            DisconnectState::LocalShutdown => Some(RemoteRequestError::Shutdown),
            DisconnectState::ExpectedRemoteShutdown => Some(RemoteRequestError::DaemonShutdown),
            DisconnectState::Active | DisconnectState::Remote(_) => None,
        }
    }

    fn shutdown_error(&self) -> RemoteRequestError {
        self.request_shutdown_error().unwrap_or(RemoteRequestError::Shutdown)
    }

    pub(super) fn classify_transport_error(&self, error: io::Error) -> RemoteRequestError {
        self.request_shutdown_error().unwrap_or(RemoteRequestError::Transport(error))
    }

    pub fn begin_shutdown(&self) {
        self.shutdown.store(true, Ordering::Release);
        self.provider_workspaces_guarded.store(false, Ordering::Release);
        let pending = std::mem::take(
            &mut *self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        for (_, request) in pending {
            let _ = request.response.send(json!({"shutdown": true}));
        }
        self.sidebar_doc.fail_pending();
        if let Ok(Some(sequence)) = self.interactive_writer.last_enqueued_sequence() {
            let _ = self.wait_for_ordered_write(sequence);
        }
    }

    pub(super) fn wait_for_ordered_write(&self, sequence: u64) -> io::Result<()> {
        match self.interactive_writer.wait_until_written(sequence, remote_write_timeout()) {
            Ok(()) => Ok(()),
            Err(error) => {
                if error.kind() == io::ErrorKind::TimedOut {
                    self.interactive_writer.abort(&error);
                }
                Err(error)
            }
        }
    }

    /// Close the connection as a deliberate local end: the app takes the
    /// closed event stream as a clean exit. A close because something failed
    /// is [`Self::fail_transport`].
    pub(super) fn disconnect_transport(&self) {
        self.disconnect_transport_with_reason(None);
    }

    /// Close the connection because something failed. The reason is kept,
    /// so the app reports a lost session instead of exiting as if the
    /// session had ended (`on_mux_empty` reads it).
    pub(super) fn fail_transport(&self, reason: &str) {
        self.disconnect_transport_with_reason(Some(reason.to_owned()));
    }

    pub(in crate::session) fn disconnect_transport_with_reason(&self, reason: Option<String>) {
        let mut state =
            self.disconnect_state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if matches!(&*state, DisconnectState::Active) {
            *state = match reason {
                Some(reason) => DisconnectState::Remote(reason),
                None => DisconnectState::LocalShutdown,
            };
        }
        drop(state);
        self.disconnect_state.notify();
        self.begin_shutdown();
        self.interactive_writer.close();
    }

    /// What the daemon's shutdown notice said, or `None` when none came.
    pub(crate) fn daemon_shutdown_notice(&self) -> Option<crate::session::DaemonShutdownNotice> {
        self.disconnect_state.shutdown_notice()
    }

    /// Whether the daemon detached this client on someone's request (a kick).
    pub(crate) fn disconnected_by_peer(&self) -> bool {
        self.disconnect_state.disconnected_by_peer()
    }

    /// Returns the first reason recorded when the remote reader stopped.
    pub fn transport_disconnect_reason(&self) -> Option<String> {
        match &*self.disconnect_state.lock().unwrap_or_else(std::sync::PoisonError::into_inner) {
            DisconnectState::Remote(reason) => Some(reason.clone()),
            DisconnectState::Active
            | DisconnectState::LocalShutdown
            | DisconnectState::ExpectedRemoteShutdown => None,
        }
    }
}
