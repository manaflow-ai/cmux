//! The TUI event loop: terminal setup, input, drawing, teardown.

use super::*;

pub async fn run(client: Arc<Client>, initial: Option<String>) -> Result<()> {
    let mut client = client;
    // Read UI preferences without probing or changing harness configuration.
    let path = acpmux::config::Config::path();
    let cfg: acpmux::config::Config = if path.exists() {
        serde_json::from_str(&std::fs::read_to_string(&path)?)?
    } else {
        Default::default()
    };
    let mut notes = client
        .notifications()
        .await
        .ok_or_else(|| anyhow::anyhow!("notifications already taken"))?;
    let (tx, mut rx) = mpsc::unbounded_channel::<AppMsg>();
    let watch = client.whole_list(method::MUX_WATCH, json!({"enabled": true})).await?;
    let mut app = make_app(
        client.clone(),
        tx.clone(),
        watch.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default(),
        cfg,
    )?;
    app.sort_sessions();
    {
        let c = client.clone();
        let tx = tx.clone();
        tokio::spawn(async move {
            if let Ok(v) = c.request(method::MUX_HARNESSES, json!({})).await {
                let names: Vec<String> = v
                    .get("harnesses")
                    .and_then(Value::as_object)
                    .map(|o| o.keys().cloned().collect())
                    .unwrap_or_default();
                let _ = tx.send(AppMsg::Agents(
                    names,
                    v.get("defaultHarness").and_then(Value::as_str).map(str::to_owned),
                ));
            }
            if let Ok(v) = c.request(method::MUX_STATUS, json!({})).await {
                let _ = tx.send(AppMsg::Status(v));
            }
        });
    }
    if let Some(id) = initial {
        if let Some(i) = app.sessions.iter().position(|s| initial_session_matches(s, &id)) {
            app.select(i);
        }
    } else if !app.sessions.is_empty() {
        app.select(0);
    }

    let mut terminal = terminal::TerminalOutput::init()?;
    let _ = crossterm::execute!(
        std::io::stdout(),
        crossterm::event::EnableMouseCapture,
        crossterm::event::EnableBracketedPaste,
        crossterm::event::EnableFocusChange,
        crossterm::event::PushKeyboardEnhancementFlags(
            crossterm::event::KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES
        )
    );
    let mut events = EventStream::new();
    let start = Instant::now();
    let mut frames = scheduler::FrameSchedule::new(start);
    let mut wakes = scheduler::WakeSchedule::new(start);
    let mut focused = true;
    let result: Result<()> = loop {
        // First paint with no sessions: open the form so the empty screen is not a dead end.
        if !app.initial_empty_checked && !app.harnesses.is_empty() {
            app.initial_empty_checked = true;
            if app.sessions.is_empty() && matches!(app.overlay, Overlay::None) {
                app.open_new_session();
                frames.request();
            }
        }
        if frames.ready(Instant::now()) {
            if let Err(e) = terminal.draw(&mut app) {
                break Err(e.into());
            }
            frames.presented(Instant::now());
        }
        let next_wake = wakes.next_deadline(Instant::now(), wake_inputs(&app, focused));
        tokio::select! {
            biased;
            ev = events.next() => {
                match ev {
                    // `as_key_event` also unwraps the cmux crossterm patch's
                    // `EnhancedKey`, which carries Alt+letter and layout keys.
                    Some(Ok(e)) if e.as_key_event().is_some_and(|k| k.kind != crossterm::event::KeyEventKind::Release) => {
                        if let Some(k) = e.as_key_event() { app.on_key(k); }
                        frames.request();
                    }
                    Some(Ok(Event::Mouse(m))) => { app.on_mouse(m); frames.request(); }
                    Some(Ok(Event::Resize(..))) => frames.request(),
                    Some(Ok(Event::FocusGained)) => {
                        focused = true;
                        frames.request();
                        if wakes.on_focus_gained(Instant::now()) {
                            spawn_status_refresh(&client, &tx);
                        }
                    }
                    // The terminal went to the background (another tab, a suspend): the draft is written now.
                    Some(Ok(Event::FocusLost)) => {
                        focused = false;
                        app.flush_draft();
                    }
                    Some(Ok(Event::Paste(s))) => {
                        frames.request();
                        if matches!(app.overlay, Overlay::None) && app.paste_images(&s) {
                            // The terminal pasted an image path from a file
                            // drag; it is an attachment, not editor text.
                        } else { match &mut app.overlay {
                            Overlay::NewSession(f) => match f.field {
                                2 => f.cwd.insert_str(s.trim()),
                                4 => f.prompt.insert_paste(&s),
                                1 => f.name.insert_str(s.trim()),
                                _ => {}
                            },
                            Overlay::Picker(p) => {
                                p.filter.insert_str(s.trim());
                                p.refilter();
                            }
                            Overlay::AddHost { text } | Overlay::Directory { text } => text.insert_str(s.trim()),
                            _ => app.editor_mut().insert_paste(&s),
                        }}
                    }
                    Some(Err(e)) => break Err(e.into()),
                    None => break Ok(()),
                    _ => {}
                }
            }
            // This deadline cannot be starved by a continuous daemon stream.
            _ = tokio::time::sleep_until(frames.deadline.into()), if frames.dirty => {}
            _ = async {
                if let Some(at) = next_wake {
                    tokio::time::sleep_until(at.into()).await;
                }
            }, if next_wake.is_some() => {
                let now = Instant::now();
                let actions = wakes.fire(now, wake_inputs(&app, focused));
                if actions.expire_chord
                    && app.keymap.expire_at(now)
                    && app.status.starts_with("chord · ")
                {
                    app.status = DEFAULT_STATUS.into();
                    frames.request();
                }
                if actions.animate_tick {
                    app.tick = app.tick.wrapping_add(1);
                    if actions.autoscroll {
                        app.autoscroll_step();
                    }
                    frames.request();
                } else if actions.capacity_redraw {
                    frames.request();
                }
                if actions.refresh_status {
                    spawn_status_refresh(&client, &tx);
                }
                if actions.expire_toast {
                    app.toast = None;
                    frames.request();
                }
            }
            m = rx.recv() => {
                if let Some(m) = m {
                    let status_only = matches!(m, AppMsg::Status(_));
                    let before = status_only.then(|| (app.web_url.clone(), app.hosts.clone()));
                    app.on_msg(m);
                    if before.as_ref().map(|(url, hosts)| url != &app.web_url || hosts != &app.hosts).unwrap_or(true) {
                        frames.request();
                    }
                }
            }
            n = notes.recv() => {
                match n {
                    Some(Message::Notification { method: m, params }) if m != method::MUX_DISCONNECTED => {
                        let p = params.unwrap_or(Value::Null);
                        let selected = session_route_id(&p) == app.selected_id();
                        let visible = match m.as_str() {
                            method::SESSION_UPDATE => selected,
                            method::MUX_EVENT => selected || matches!(p.get("kind").and_then(Value::as_str), Some("turn_end" | "turn_error")),
                            method::MUX_SESSION_CHANGED | method::MUX_PERMISSION_PENDING | "_acpmux/lagged" => true,
                            _ => false,
                        };
                        app.on_notification(&m, p);
                        if visible { frames.request(); }
                    }
                    Some(Message::Request { .. }) | Some(Message::Response { .. }) => {}
                    Some(Message::Notification { .. }) | None => {
                        // The daemon went away (restart, update, crash). Come
                        // back on the new one instead of dying with a bare
                        // "connection closed".
                        // Quiet for `CONNECTION_QUIET` (10 s), as the GUI chat's Reconnecting is
                        // (cmux#43290, #43291, #43349): a daemon restart or update that is back
                        // within it shows no error row and no "reconnecting…", only "reconnected".
                        let reason = client.closed("attached to the daemon").to_string();
                        let back = crate::reconnect_wait::quietly(
                            redial_daemon(),
                            crate::reconnect_wait::QUIET,
                            || {
                                app.report_error(reason.clone());
                                app.status = "daemon connection closed; reconnecting…".into();
                                terminal.draw(&mut app).map(drop).map_err(Into::into)
                            },
                        )
                        .await;
                        match back {
                            Ok(back) => {
                                notes = reconnected(&mut app, back);
                                client = app.client.clone();
                                frames.request();
                            }
                            Err(e) => break Err(e),
                        }
                    }
                }
            }
        }
        if let Some(id) = app.pending_select.take() {
            if let Some(i) =
                app.sessions.iter().position(|s| session_route_id(s).as_ref() == Some(&id))
            {
                app.drafts.retain(|d| !d.creating);
                app.select(i + app.drafts.len());
                app.focus = Focus::Input;
                frames.request();
            } else {
                app.pending_select = Some(id);
            }
        }
        // A chat switch, an edit, a draft write whose pause or bound came (`composer_draft.rs`).
        app.draft_tick(Instant::now());
        if app.quit {
            break Ok(());
        }
    };
    // The composer's last keystrokes reach acpmux before the TUI goes (an error exit too).
    app.flush_draft();
    let settle = tokio::time::Instant::now() + composer_draft::SETTLE;
    while app.draft_sync.unsettled() && !app.draft_sync.failing() {
        tokio::select! {
            m = rx.recv() => match m {
                Some(m) => {
                    app.on_msg(m);
                    app.draft_tick(Instant::now());
                }
                None => break,
            },
            _ = tokio::time::sleep_until(settle) => break,
        }
    }
    let report = app.scope.close(std::time::Duration::from_secs(1)).await;
    app.set_pointer(false);
    let _ = crossterm::execute!(
        std::io::stdout(),
        crossterm::event::PopKeyboardEnhancementFlags,
        crossterm::event::DisableFocusChange,
        crossterm::event::DisableBracketedPaste,
        crossterm::event::DisableMouseCapture
    );
    ratatui::restore();
    if !report.joined() {
        eprintln!("acpmux: {report}");
    }
    if let Some(u) = &app.web_url {
        println!("acpmux: agents keep running. Web dashboard: {u}");
    }
    result
}

fn wake_inputs(app: &App, focused: bool) -> scheduler::WakeInputs {
    let selected_transcript = app.selected_id().and_then(|id| app.transcripts.get(&id));
    let animated = app.draft().is_some_and(|d| d.creating)
        || selected_transcript.is_some_and(|t| t.status == "running");
    let capacity_wait = selected_transcript.is_some_and(|t| t.capacity_wait.is_some());
    scheduler::WakeInputs {
        animated,
        drag_autoscroll: app.drag_autoscroll.is_some(),
        capacity_wait,
        focused,
        has_peers_or_missing_url: !app.hosts.is_empty() || app.web_url.is_none(),
        chord_deadline: app.keymap.expiry_deadline(),
        toast_since: app.toast.as_ref().map(|(_, at)| *at),
        draft_deadline: app.draft_sync.next_deadline(),
    }
}

fn spawn_status_refresh(client: &Arc<Client>, tx: &mpsc::UnboundedSender<AppMsg>) {
    let c = client.clone();
    let tx = tx.clone();
    tokio::spawn(async move {
        if let Ok(v) = c.request(method::MUX_STATUS, json!({})).await {
            let _ = tx.send(AppMsg::Status(v));
        }
    });
}

fn initial_session_matches(session: &Value, id: &str) -> bool {
    session_route_id(session).as_deref() == Some(id)
}

pub(super) fn make_app(
    client: Arc<Client>,
    tx: mpsc::UnboundedSender<AppMsg>,
    sessions: Vec<Value>,
    cfg: acpmux::config::Config,
) -> Result<App> {
    let tui = cfg.tui.clone();
    for p in std::iter::once(&tui.palette_prefix)
        .chain(tui.palette_aliases.iter())
        .chain(std::iter::once(&tui.skill_prefix))
    {
        let Some(first) = p.chars().next() else {
            anyhow::bail!("TUI prefixes must each be one non-space character");
        };
        anyhow::ensure!(
            p.chars().count() == 1 && !first.is_whitespace(),
            "TUI prefixes must each be one non-space character"
        );
    }
    anyhow::ensure!(
        tui.palette_prefix != tui.skill_prefix && !tui.palette_aliases.contains(&tui.skill_prefix),
        "Skill and palette prefixes must differ"
    );
    let keymap = keymap::Keymap::new(&tui)?;
    let palette_aliases = tui.palette_aliases.clone();
    Ok(App {
        scope: cmux_scope::Scope::new("acpmux terminal UI"),
        client: client.clone(),
        tx: tx.clone(),
        sessions: sessions.into(),
        selected: 0,
        transcripts: HashMap::new(),
        details: HashMap::new(),
        attached: HashSet::new(),
        recovery_in_flight: HashSet::new(),
        recovery_pages: HashMap::new(),
        recovery_replayed: HashMap::new(),
        recovery_start: HashMap::new(),
        history_in_flight: HashSet::new(),
        history_more: HashMap::new(),
        input: Editor::default(),
        draft_sync: Default::default(),
        input_images: Vec::new(),
        command: Editor::default(),
        drafts: Vec::new(),
        next_draft_id: 1,
        focus: Focus::Input,
        overlay: Overlay::None,
        parked_form: None,
        status: DEFAULT_STATUS.into(),
        web_url: None,
        hosts: Vec::new(),
        host_filter: None,
        host_chips: Vec::new(),
        harnesses: Vec::new(),
        default_harness: None,
        model_picker_current_only: false,
        skills: Vec::new(),
        palette_prefix: tui
            .palette_prefix
            .chars()
            .next()
            .map(|c| c.to_string())
            .unwrap_or_else(|| "/".into()),
        palette_aliases,
        skill_prefix: tui
            .skill_prefix
            .chars()
            .next()
            .map(|c| c.to_string())
            .unwrap_or_else(|| "$".into()),
        keymap,
        skill_paths: tui.skill_paths,
        show_thoughts: false,
        show_system: false,
        quit: false,
        pending_select: None,
        start_after_reconnect: None,
        initial_empty_checked: false,
        tick: 0,
        chrome: Chrome::detect(),
        areas: Areas::default(),
        viewport: HashMap::new(),
        dialog: dialog::DialogState::default(),
        sidebar_width: None,
        sidebar_hidden: false,
        attention: HashMap::new(),
        sidebar_drag: None,
        last_overlay: 0,
        hover: None,
        menu_pressed: false,
        selection: None,
        rows_cache: Vec::new(),
        transcript_cache: render::TranscriptCache::default(),
        row_meta: Vec::new(),
        transcript_hitboxes: Vec::new(),
        transcript_anchor: None,
        toggled: HashMap::new(),
        composer_sel: None,
        link_cells: Vec::new(),
        cursor_pos: None,
        drag_autoscroll: None,
        composer_max_rows: std::env::var("ACPMUX_COMPOSER_ROWS")
            .ok()
            .and_then(|v| v.parse().ok())
            .or(cfg.composer_max_rows)
            .unwrap_or(12)
            .clamp(1, 40),
        sidebar_rows: Vec::new(),
        expanded_groups: std::collections::HashSet::new(),
        sidebar_order: Vec::new(),
        sidebar_nav: Vec::new(),
        sidebar_nav_pos: 0,
        sidebar_offset: 0,
        sidebar_layout: render::SidebarLayout::default(),
        toast: None,
        last_click: None,
        pointer_shape: false,
        buttons: Vec::new(),
        perm_rows: Vec::new(),
        dialog_rect: Rect::default(),
        answering: None,
        find: None,
        seen_items: HashMap::new(),
        new_line: None,
    })
}

/// Wait for a daemon to come back (starting one if none does), then rebuild
/// the client side: watch, session list, harness list, and the attachment
/// of the selected session with its transcript replayed.
/// A reconnect's connect, watch and list, before any of it reaches the app.
type Redialed =
    (std::sync::Arc<acpmux::client::Client>, Value, tokio::sync::mpsc::Receiver<Message>);

async fn redial_daemon() -> Result<Redialed> {
    // Each attempt is bounded (`reconnect_wait.rs`): a daemon that accepts and never answers
    // ends that attempt, not the pane.
    crate::reconnect_wait::redial(|| async {
        let c = acpmux::daemon::connect(true).await?;
        // Only the watch turns on here: the list is read whole just below, so its reply is one
        // row, not a copy of that list read to be dropped.
        c.request(method::MUX_WATCH, json!({"enabled": true, "limit": 1})).await?;
        let sessions = c.whole_list(method::MUX_SESSIONS, json!({})).await?;
        let notes = c
            .notifications()
            .await
            .ok_or_else(|| anyhow::anyhow!("notifications already taken"))?;
        Ok((c, sessions, notes))
    })
    .await
}

fn reconnected(
    app: &mut App,
    (c, sessions, notes): Redialed,
) -> tokio::sync::mpsc::Receiver<Message> {
    let build = c.daemon_build().unwrap_or_else(|| "?".into());
    app.client = c;
    app.sessions =
        sessions.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default().into();
    app.sort_sessions();
    app.refresh_harnesses();
    if let Some(id) = app.selected_id() {
        app.attach(&id);
    }
    // Another pane may have written the draft meanwhile; a failed write goes again.
    app.reread_draft();
    app.status = format!("reconnected to the daemon (build {build})");
    app.start_lost_draft_again();
    notes
}

#[cfg(test)]
#[path = "run_tests.rs"]
mod tests;
