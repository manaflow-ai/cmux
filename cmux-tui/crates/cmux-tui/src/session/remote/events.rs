//! Server events: subscriptions, surface event scopes, and the line handler.

use super::*;

/// Why the connection closed after a stream event this client could not apply.
const UNREADABLE_STREAM_EVENT: &str = "the daemon sent a terminal event this client cannot apply";

impl RemoteSession {
    pub(super) fn emit(&self, event: MuxEvent) {
        self.subscribers.emit(event);
    }

    fn invalidate_tree_once(&self) -> bool {
        self.held_trees().invalidate();
        !self.tree_stale.swap(true, Ordering::AcqRel)
    }

    pub fn subscribe(&self) -> MuxEventReceiver {
        self.primed_subscription
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
            .unwrap_or_else(|| self.subscribers.subscribe())
    }

    pub(super) fn prime_local_subscription(&self) {
        let receiver = self.subscribers.subscribe();
        let previous = self
            .primed_subscription
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(receiver);
        debug_assert!(previous.is_none(), "event receiver must be consumed before re-priming");
    }

    /// Limit this connection to events that can affect one attached terminal.
    /// Surface IDs are allocated from one, so zero is the unscoped sentinel.
    pub fn scope_events_to_surface(&self, surface: SurfaceId) -> anyhow::Result<()> {
        debug_assert_ne!(surface, 0);
        if !self.supports_surface_subscription_filter() {
            anyhow::bail!("remote server does not support filtered surface subscriptions");
        }
        if self
            .subscription_started
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            anyhow::bail!("event subscription already started");
        }
        self.event_surface_filter.store(surface, Ordering::Release);
        self.prime_local_subscription();
        if let Err(error) = self.request(self.subscription_request()) {
            self.primed_subscription
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            self.event_surface_filter.store(0, Ordering::Release);
            self.subscription_started.store(false, Ordering::Release);
            return Err(error);
        }
        Ok(())
    }

    pub(super) fn subscription_request(&self) -> Value {
        let surface = self.event_surface_filter.load(Ordering::Acquire);
        if surface == 0 {
            json!({"cmd": "subscribe"})
        } else {
            json!({"cmd": "subscribe", "surface": surface})
        }
    }

    fn accepts_event_in_surface_scope(&self, event: &str, value: &Value) -> bool {
        let target = self.event_surface_filter.load(Ordering::Acquire);
        if target == 0 {
            return true;
        }
        let surface = value.get("surface").and_then(Value::as_u64);
        match event {
            "client-disconnected-by" => true,
            "client-attached"
            | "client-changed"
            | "client-detached"
            | "client-list-invalidated" => false,
            "notification" => surface.is_none_or(|surface| surface == target),
            "overflow" if value.get("scope").and_then(Value::as_str) == Some("surface") => {
                surface == Some(target)
            }
            "vt-state"
            | "surface-output"
            | "surface-resized"
            | "surface-resize-failed"
            | "output"
            | "resized"
            | "colors-changed"
            | "browser-state"
            | "frame"
            | "surface-exited"
            | "agent-changed"
            | "agent-presence-changed"
            | "title-changed"
            | "bell"
            | "program-status-changed"
            | "size-state"
            | "scroll-changed" => surface == Some(target),
            "detached" => surface == Some(target),
            _ => true,
        }
    }

    pub(super) fn report_read_progress(&self, partial: &[u8]) {
        let Some(target) = remote_progress_target(partial) else { return };
        let pending = self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let attach_progressed = match target {
            RemoteProgressTarget::Request(id) => {
                if let Some(request) = pending.get(&id) {
                    request.progress.fetch_add(1, Ordering::Release);
                    request.attach_surface.is_some()
                } else {
                    false
                }
            }
            RemoteProgressTarget::AttachSurface(surface) => {
                pending.progress_for_attach_surface(surface)
            }
        };
        drop(pending);
        if attach_progressed {
            // A JSON-lines transport serializes complete messages. An attach
            // queued behind this progressing snapshot cannot receive its own
            // bytes yet, so its pre-response idle window follows this epoch.
            self.attach_progress.fetch_add(1, Ordering::Release);
        }
    }

    pub(super) fn handle_line(self: &Arc<Self>, value: Value) {
        if value.get("protocol").is_some() {
            self.handle_protocol2_line(value);
            return;
        }
        let surface_id = || value.get("surface").and_then(|v| v.as_u64());
        let event = value.get("event").and_then(Value::as_str);
        if event.is_some_and(|event| !self.accepts_event_in_surface_scope(event, &value)) {
            return;
        }
        match event {
            None => {
                // Response: route to the waiting request.
                let Some(id) = value.get("id").and_then(|v| v.as_u64()) else { return };
                if let Some(request) = self
                    .pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .remove(&id)
                {
                    let _ = request.response.send(value);
                }
            }
            Some("vt-state") => {
                let Some(id) = surface_id() else { return };
                let Some((cols, rows)) = remote_terminal_size(&value) else { return };
                let Some(data) = value.get("data").and_then(|v| v.as_str()) else { return };
                let Ok(replay) = base64::engine::general_purpose::STANDARD.decode(data) else {
                    return;
                };
                let colors = value.get("colors").and_then(parse_terminal_colors);
                let Ok(pending_sequence) = parse_pending_sequence(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                self.log_frame(
                    id,
                    format_args!("vt-state cols={cols} rows={rows} bytes={}", replay.len()),
                );
                let Ok(kitty_image_aliases) = parse_kitty_image_aliases(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                let Ok(kitty_state) = parse_kitty_replay_state(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    if surface
                        .apply_stream_resize_with_colors(
                            cols,
                            rows,
                            Some(&replay),
                            &kitty_image_aliases,
                            Some(kitty_state),
                            colors.as_ref(),
                            &pending_sequence,
                        )
                        .is_err()
                    {
                        self.fail_transport(UNREADABLE_STREAM_EVENT);
                        return;
                    }
                    surface.dirty.store(true, Ordering::Release);
                }
                self.emit(MuxEvent::SurfaceOutput(id));
            }
            Some("surface-resized") => {
                let Some(id) = surface_id() else { return };
                let Some((cols, rows)) = remote_terminal_size(&value) else { return };
                self.emit(MuxEvent::SurfaceResized {
                    surface: id,
                    cols,
                    rows,
                    reservation_id: value.get("reservation_id").and_then(Value::as_u64),
                });
            }
            Some("surface-resize-failed") => {
                let Some(id) = surface_id() else { return };
                let Some((cols, rows)) = remote_terminal_size(&value) else { return };
                let error =
                    value.get("error").and_then(Value::as_str).unwrap_or("browser resize failed");
                let retry_after_ms = value.get("retry_after_ms").and_then(Value::as_u64);
                let reservation_id = value.get("reservation_id").and_then(Value::as_u64);
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    surface.clear_reported_size_if((cols.max(1), rows.max(1)));
                }
                self.emit(MuxEvent::SurfaceResizeFailed {
                    surface: id,
                    cols,
                    rows,
                    error: Arc::<str>::from(error),
                    retry_after_ms,
                    reservation_id,
                });
            }
            Some("output") => {
                let Some(id) = surface_id() else { return };
                let Some(data) = value.get("data").and_then(|v| v.as_str()) else { return };
                let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
                    return;
                };
                let colors = value.get("colors").and_then(parse_terminal_colors);
                self.log_frame(id, format_args!("output bytes={}", bytes.len()));
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    surface.scan_cursor_provenance(&bytes);
                    let mut term =
                        surface.term.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    term.vt_write(&bytes);
                    if let Some(colors) = colors.as_ref() {
                        apply_terminal_colors(&mut term, colors);
                    }
                    surface.sync_mouse_encoders(&term);
                    surface.content_generation.fetch_add(1, Ordering::AcqRel);
                    drop(term);
                    if !surface.dirty.swap(true, Ordering::AcqRel) {
                        self.emit(MuxEvent::SurfaceOutput(id));
                    }
                }
            }
            Some("resized") => {
                let Some(id) = surface_id() else { return };
                let Some((cols, rows)) = remote_terminal_size(&value) else { return };
                let replay = match value.get("replay").or_else(|| value.get("data")) {
                    Some(data) => {
                        let Some(data) = data.as_str() else {
                            self.fail_transport(UNREADABLE_STREAM_EVENT);
                            return;
                        };
                        let Ok(replay) = base64::engine::general_purpose::STANDARD.decode(data)
                        else {
                            self.fail_transport(UNREADABLE_STREAM_EVENT);
                            return;
                        };
                        Some(replay)
                    }
                    None => None,
                };
                let Ok(kitty_image_aliases) = parse_kitty_image_aliases(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                let Ok(kitty_state) = parse_kitty_replay_state(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                let colors = value.get("colors").and_then(parse_terminal_colors);
                let Ok(pending_sequence) = parse_pending_sequence(&value) else {
                    self.fail_transport(UNREADABLE_STREAM_EVENT);
                    return;
                };
                self.log_frame(
                    id,
                    format_args!(
                        "resized cols={cols} rows={rows} bytes={}",
                        replay.as_ref().map(|bytes| bytes.len()).unwrap_or(0)
                    ),
                );
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    if surface
                        .apply_stream_resize_with_colors(
                            cols,
                            rows,
                            replay.as_deref(),
                            &kitty_image_aliases,
                            Some(kitty_state),
                            colors.as_ref(),
                            &pending_sequence,
                        )
                        .is_err()
                    {
                        self.fail_transport(UNREADABLE_STREAM_EVENT);
                        return;
                    }
                    surface.dirty.store(true, Ordering::Release);
                    self.emit(MuxEvent::SurfaceResized {
                        surface: id,
                        cols,
                        rows,
                        reservation_id: None,
                    });
                    self.emit(MuxEvent::SurfaceOutput(id));
                }
            }
            Some("colors-changed") => {
                let Some(id) = surface_id() else { return };
                let Some(colors) = parse_terminal_colors(&value) else { return };
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    let mut term =
                        surface.term.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    apply_terminal_colors(&mut term, &colors);
                    surface.sync_mouse_encoders(&term);
                    surface.content_generation.fetch_add(1, Ordering::AcqRel);
                    drop(term);
                    if !surface.dirty.swap(true, Ordering::AcqRel) {
                        self.emit(MuxEvent::SurfaceOutput(id));
                    }
                }
            }
            Some("browser-state") => {
                let Some(id) = surface_id() else { return };
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    let Some((cols, rows)) = remote_terminal_size(&value) else { return };
                    if surface.apply_stream_resize(cols, rows, None, &[]).is_err() {
                        self.fail_transport(UNREADABLE_STREAM_EVENT);
                        return;
                    }
                    surface.update_browser_state(&value);
                    surface.dirty.store(true, Ordering::Release);
                }
                if let Some(title) = value.get("title").and_then(Value::as_str) {
                    self.emit(MuxEvent::page_title(id, Arc::<str>::from(title)));
                }
                self.emit(MuxEvent::SurfaceOutput(id));
            }
            Some("frame") => {
                let Some(id) = surface_id() else { return };
                if let Some(surface) = self
                    .surfaces
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&id)
                    .cloned()
                {
                    surface.update_browser_frame(&value);
                    if !surface.dirty.swap(true, Ordering::AcqRel) {
                        self.emit(MuxEvent::SurfaceOutput(id));
                    }
                }
            }
            Some("client-disconnected-by") => {
                // A whole-client kick can arrive before any surface attach.
                self.disconnect_state.record_disconnected_by_peer();
            }
            Some("detached") => {
                // cmux-terminal-sizing's detach_reason::DISCONNECTED_BY: a
                // kick, after which the client must not reconnect by itself.
                if value.get("reason").and_then(Value::as_str) == Some("disconnected-by")
                    && value.get("scope").and_then(Value::as_str) != Some("view")
                    && value.get("view").is_none()
                {
                    self.disconnect_state.record_disconnected_by_peer();
                }
                if let Some(id) = surface_id() {
                    self.surfaces
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .remove(&id);
                    self.size_states
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .remove(&id);
                    self.emit(MuxEvent::SurfaceOutput(id));
                }
            }
            Some(cmux_tui_core::server::DAEMON_SHUTDOWN_EVENT) => {
                self.disconnect_state.record_shutdown_notice(
                    crate::session::DaemonShutdownNotice::from_event(&value),
                );
                let mut state =
                    self.disconnect_state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if matches!(&*state, DisconnectState::Active) {
                    *state = DisconnectState::ExpectedRemoteShutdown;
                }
                drop(state);
                self.disconnect_state.notify();
                // Wake every request that was already admitted before the
                // daemon announced its shutdown. The synthetic response is
                // classified with the expected-remote state, so callers get
                // DaemonShutdown instead of a timeout when EOF follows.
                self.begin_shutdown();
                self.emit(MuxEvent::Empty);
            }
            Some("tree-changed") => {
                self.mark_tree_stale();
                self.emit(MuxEvent::TreeChanged);
            }
            Some("size-state") => {
                let Some(surface) = surface_id() else { return };
                let Some(state) = value
                    .get("state")
                    .cloned()
                    .and_then(|state| serde_json::from_value::<TerminalSizingState>(state).ok())
                else {
                    return;
                };
                let self_participant =
                    value.get("self_participant").and_then(Value::as_str).map(str::to_string);
                if !self.store_size_state(surface, state.clone(), self_participant) {
                    return;
                }
                self.emit(MuxEvent::SizeStateChanged {
                    surface,
                    runtime: surface,
                    state: Arc::new(state),
                });
            }
            Some("agent-changed") => {
                let Some(surface) = surface_id() else { return };
                let Some(state) = value.get("state").and_then(Value::as_str) else { return };
                let Some(source) = value.get("source").and_then(Value::as_str) else { return };
                let Some(updated_at_ms) = value.get("updated_at_ms").and_then(Value::as_u64) else {
                    return;
                };
                let session = value.get("session").and_then(Value::as_str).map(str::to_string);
                let agent_adapter = value.get("agent").and_then(Value::as_str).map(str::to_string);
                let agent = AgentInfo {
                    surface,
                    state: state.to_string(),
                    source: source.to_string(),
                    session,
                    agent: agent_adapter,
                    updated_at_ms,
                };
                let event = MuxEvent::AgentChanged {
                    surface,
                    terminal_id: value.get("terminal_id").and_then(Value::as_str).map(Arc::from),
                    state: Arc::from(agent.state.as_str()),
                    source: Arc::from(agent.source.as_str()),
                    session: agent.session.as_deref().map(Arc::from),
                    agent: agent.agent.as_deref().map(Arc::from),
                    agent_session_id: value
                        .get("agent_session_id")
                        .and_then(Value::as_str)
                        .map(Arc::from),
                    updated_at_ms,
                    // An older daemon sends no state start: count from the last report.
                    since_ms: value
                        .get("since_ms")
                        .and_then(Value::as_u64)
                        .unwrap_or(updated_at_ms),
                    last_prompt: value.get("last_prompt").and_then(Value::as_str).map(Arc::from),
                };
                {
                    let retired_surfaces = self
                        .retired_surfaces
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if retired_surfaces.contains(&surface) {
                        return;
                    }
                    self.tree
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .update_agent(agent, &retired_surfaces);
                }
                self.emit(event);
            }
            Some("layout-changed") => {
                self.mark_tree_stale();
                if let Some(screen) = value.get("screen").and_then(|v| v.as_u64()) {
                    self.emit(MuxEvent::LayoutChanged(screen, None));
                } else {
                    self.emit(MuxEvent::TreeChanged);
                }
            }
            Some("surface-exited") => {
                if let Some(id) = surface_id() {
                    // Retire the mirror immediately. The authoritative tree
                    // refresh may lag this event, but input and reattach must
                    // already fail closed for a known-exited surface.
                    self.drop_surface(id);
                    self.mark_tree_stale();
                    let end = value.get("end").filter(|end| !end.is_null()).cloned();
                    self.emit(MuxEvent::SurfaceExited(id, end.map(Arc::new)));
                }
            }
            Some("title-changed") => {
                if let Some(id) = surface_id() {
                    if let Some(title) = value.get("title").and_then(Value::as_str) {
                        // The cache keeps what the tab shows (D2): a raw title
                        // would bring back a spinner frame on the next tree read.
                        let (shown, updated) = {
                            let mut tree =
                                self.tree.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                            let kind = tree.view.surface(id).map(|tab| tab.kind);
                            let shown = remote_shown_title(title, &value, kind);
                            let updated = tree.update_title(id, shown.text.to_string());
                            (shown, updated)
                        };
                        if !updated && self.invalidate_tree_once() {
                            self.emit(MuxEvent::TreeChanged);
                        }
                        self.emit(MuxEvent::TitleChanged {
                            surface: id,
                            title: title.into(),
                            shown,
                        });
                    } else if self.invalidate_tree_once() {
                        self.emit(MuxEvent::TreeChanged);
                    }
                }
            }
            Some("bell") => {
                if let Some(id) = surface_id() {
                    self.emit(MuxEvent::Bell(id));
                }
            }
            // OSC 7501: patch the tab's shown status in place, as titles are,
            // so a program's progress never holds input behind a refresh.
            Some("program-status-changed") => {
                if let Some(id) = surface_id() {
                    let status = crate::session::tree::parse_program_status(&value);
                    let updated = self
                        .tree
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .update_program_status(id, status);
                    if !updated && self.invalidate_tree_once() {
                        self.emit(MuxEvent::TreeChanged);
                    }
                    self.emit(MuxEvent::ProgramStatusChanged { surface: id, status });
                }
            }
            Some("notification") => {
                let Some(notification) = value.get("notification").and_then(Value::as_u64) else {
                    return;
                };
                let level = match value.get("level").and_then(Value::as_str) {
                    Some("warning") => NotificationLevel::Warning,
                    Some("error") => NotificationLevel::Error,
                    _ => NotificationLevel::Info,
                };
                let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
                self.emit(MuxEvent::Notification(NotificationEvent {
                    id: text("id"),
                    message: text("message"),
                    prompt: text("prompt"),
                    session: text("session"),
                    notification,
                    title: value
                        .get("title")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                    subtitle: value.get("subtitle").and_then(Value::as_str).map(str::to_string),
                    body: value.get("body").and_then(Value::as_str).unwrap_or_default().to_string(),
                    preview: value.get("preview").and_then(Value::as_str).map(str::to_string),
                    question: value
                        .get("question")
                        .filter(|question| question.is_object())
                        .cloned()
                        .map(Arc::new),
                    level,
                    surface: surface_id(),
                    workspace_id: value
                        .get("workspace_id")
                        .and_then(Value::as_str)
                        .and_then(|id| cmux_tui_core::resource::WorkspacePublicId::parse(id).ok()),
                    source: value
                        .get("source")
                        .and_then(Value::as_str)
                        .and_then(NotificationSource::parse)
                        .unwrap_or(NotificationSource::Daemon),
                    desktop: value.get("desktop").and_then(Value::as_bool).unwrap_or(true),
                    reply: value.get("reply").and_then(Value::as_bool).unwrap_or(false),
                }));
            }
            Some("overflow") => {
                if value.get("scope").and_then(Value::as_str) == Some("surface") {
                    let surface_id = surface_id().filter(|surface_id| *surface_id != 0);
                    if let Some(surface_id) = surface_id {
                        let was_attached = self
                            .surfaces
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .remove(&surface_id)
                            .is_some();
                        if !was_attached {
                            return;
                        }
                        let reconnect_was_required =
                            self.surface_overflow_reconnect_required.load(Ordering::Acquire);
                        let (delay, stopped) = self.record_surface_overflow(surface_id);
                        self.emit(MuxEvent::SurfaceOutput(surface_id));
                        let reconnect_required =
                            self.surface_overflow_reconnect_required.load(Ordering::Acquire);
                        if !reconnect_required || !reconnect_was_required {
                            self.emit(MuxEvent::Status(if reconnect_required {
                                "surface overflow recovery capacity was exhausted; output resumes once this session is attached again"
                                    .to_string()
                            } else if stopped {
                                format!(
                                    "surface {surface_id} event stream repeatedly overflowed; its output resumes once this session is attached again"
                                )
                            } else {
                                format!(
                                    "surface {surface_id} event stream overflowed; retrying in {} ms",
                                    delay.unwrap_or_default().as_millis()
                                )
                            }));
                        }
                    }
                    return;
                }
                self.mark_tree_stale();
                self.start_subscription_recovery();
            }
            Some("status") => {
                if let Some(message) = value.get("message").and_then(|v| v.as_str()) {
                    self.emit(MuxEvent::Status(message.to_string()));
                }
            }
            Some("graphics-status") => {
                if let Some(status) = parse_graphics_status(&value) {
                    self.emit(MuxEvent::GraphicsStatus(status));
                }
            }
            Some("machine-usage-changed") => {
                self.emit(MuxEvent::MachineUsageChanged(super::super::parse_machine_usage(&value)));
            }
            Some("config-reload-requested") => self.emit(MuxEvent::ConfigReloadRequested),
            Some("window-title-requested") => {
                if let Some(title) = value.get("title").and_then(|v| v.as_str()) {
                    self.emit(MuxEvent::WindowTitleRequested(title.to_string()));
                }
            }
            Some("scroll-changed") => {
                if let (Some(surface), Some(offset), Some(at_bottom)) = (
                    surface_id(),
                    value.get("offset").and_then(|v| v.as_u64()),
                    value.get("at_bottom").and_then(|v| v.as_bool()),
                ) {
                    self.emit(MuxEvent::ScrollChanged { surface, offset, at_bottom });
                }
            }
            Some("client-attached") => {
                let Some(client) = value.get("client").and_then(Value::as_u64) else {
                    return;
                };
                self.emit(MuxEvent::ClientAttached {
                    client,
                    transport: value
                        .get("transport")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                    name: value.get("name").and_then(Value::as_str).map(str::to_string),
                    kind: value.get("kind").and_then(Value::as_str).map(str::to_string),
                });
            }
            Some("client-changed") => {
                let Some(client) = value.get("client").and_then(Value::as_u64) else {
                    return;
                };
                self.emit(MuxEvent::ClientChanged {
                    client,
                    name: value.get("name").and_then(Value::as_str).map(str::to_string),
                    kind: value.get("kind").and_then(Value::as_str).map(str::to_string),
                });
            }
            Some("client-detached") => {
                if let Some(client) = value.get("client").and_then(Value::as_u64) {
                    self.emit(MuxEvent::ClientDetached(client));
                }
            }
            Some("client-list-invalidated") => self.emit(MuxEvent::ClientListInvalidated),
            Some("pairing-requested") => {
                let challenge = PairingChallenge {
                    id: value.get("request").and_then(Value::as_u64).unwrap_or_default(),
                    code: value.get("code").and_then(Value::as_str).unwrap_or_default().to_string(),
                    peer: value.get("peer").and_then(Value::as_str).unwrap_or_default().to_string(),
                    expires_in: value.get("expires_in").and_then(Value::as_u64).unwrap_or_default(),
                };
                if challenge.id != 0 && !challenge.code.is_empty() {
                    self.emit(MuxEvent::PairingRequested(challenge));
                }
            }
            Some("pairing-resolved") => {
                if let Some(request) = value.get("request").and_then(Value::as_u64) {
                    self.emit(MuxEvent::PairingResolved { request });
                }
            }
            Some("empty") => self.emit(MuxEvent::Empty),
            Some(_) => {}
        }
    }

    fn start_subscription_recovery(self: &Arc<Self>) {
        {
            let mut recovery = self
                .subscription_recovery
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            recovery.generation = recovery.generation.wrapping_add(1).max(1);
            if recovery.in_flight {
                return;
            }
            recovery.in_flight = true;
        }
        self.emit(MuxEvent::Status("event subscription overflowed; resubscribing".to_string()));
        let session = self.clone();
        let spawn =
            std::thread::Builder::new().name("remote-resubscribe".into()).spawn(move || {
                loop {
                    let recovery_generation = session
                        .subscription_recovery
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .generation;
                    let first = session.request(session.subscription_request());
                    let result = match first {
                        Err(error) if Self::subscription_recovery_is_retryable(&error) => {
                            session.request(session.subscription_request())
                        }
                        result => result,
                    };
                    let mut recovery = session
                        .subscription_recovery
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if recovery.generation != recovery_generation {
                        drop(recovery);
                        continue;
                    }
                    match result {
                        Ok(_) => {
                            session.emit(MuxEvent::Status(
                                "event subscription overflowed; resubscribed".to_string(),
                            ));
                            session.emit(MuxEvent::TreeChanged);
                            session.emit(MuxEvent::ClientListInvalidated);
                        }
                        Err(error) => {
                            session.emit(MuxEvent::Status(format!(
                                "event subscription overflowed; resubscribe failed: {error}"
                            )));
                            session.emit(MuxEvent::Empty);
                        }
                    }
                    recovery.in_flight = false;
                    return;
                }
            });
        if let Err(error) = spawn {
            let mut recovery = self
                .subscription_recovery
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            self.emit(MuxEvent::Status(format!(
                "event subscription overflowed; resubscribe failed: {error}"
            )));
            self.emit(MuxEvent::Empty);
            recovery.in_flight = false;
        }
    }

    pub(super) fn subscription_recovery_is_retryable(error: &anyhow::Error) -> bool {
        matches!(
            error.downcast_ref::<RemoteRequestError>(),
            Some(RemoteRequestError::Rejected { .. })
        )
    }

    pub(super) fn log_frame(&self, surface: SurfaceId, line: std::fmt::Arguments<'_>) {
        if self.frame_dump_dir.is_none() {
            return;
        }
        self.frame_logs
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(surface, line.to_string());
    }
}

/// What a remote daemon's `title-changed` shows: its `text` and `activity`
/// when it sends them (D2). A daemon from before them sends only `title`:
/// the rule of the tab's `kind` then applies, as for a tree tab, so a page's
/// title keeps its own leading mark. A tab the tree does not hold yet reads
/// as a terminal; the tree refresh that follows applies its kind.
fn remote_shown_title(
    title: &str,
    value: &Value,
    kind: Option<SurfaceKind>,
) -> cmux_tui_core::TabTitle {
    let Some(text) = value.get("text").and_then(Value::as_str) else {
        return match kind {
            Some(SurfaceKind::Browser) => cmux_tui_core::TabTitle::page(title),
            Some(SurfaceKind::Pty) | None => cmux_tui_core::TabTitle::terminal(title),
        };
    };
    let activity = value
        .get("activity")
        .and_then(Value::as_str)
        .and_then(cmux_tui_core::TitleActivity::from_wire);
    cmux_tui_core::TabTitle { text: Arc::from(text), activity }
}
