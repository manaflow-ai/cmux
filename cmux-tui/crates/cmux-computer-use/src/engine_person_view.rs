//! What the person sees of an agent's Computer Use outside the tool calls:
//! the live preview's frames ([`crate::preview_poll`]), the host's activity
//! ([`crate::activity`], through [`super::EngineParts::targets`]) and Show
//! Window, from the cmux menu bar.

use super::*;

impl Engine {
    /// The window of a call that passed the policy, for its session's
    /// preview card (also before anyone watches: the daemon's watch starts
    /// with the session's first action); nothing while the preview is off.
    pub(super) fn note_preview_window(
        &self,
        ctx: &CallContext,
        window_id: &str,
        app: Option<&TargetApp>,
    ) {
        let previews = self.preview.enabled();
        if !previews && self.targets.is_none() {
            return;
        }
        let Ok(Some(window)) = self.desktop.window(window_id) else { return };
        if let (Some(targets), Some(app)) = (&self.targets, app) {
            targets(ctx, &window, app);
        }
        if previews {
            let name = app.map(|a| a.name.as_str()).unwrap_or_default();
            self.preview.note_window(&ctx.session, &ctx.label, &window.id, window.frame, name);
        }
    }

    /// Pins the agent cursor to the resolved numeric window id and emits a Look
    /// cursor event (or clears the target window for display-level captures).
    pub(super) fn show_look(&self, ctx: &CallContext, window_id: Option<&str>, rect: Option<Rect>) {
        self.cursor.set_target_window(&ctx.session, window_id);
        self.cursor.show(CursorEvent::Look {
            session: ctx.session.clone(),
            label: ctx.label.clone(),
            at: rect.as_ref().map(center),
            rect,
        });
    }

    /// Pins the agent cursor to the resolved numeric window id and refreshes the
    /// session's preview window frame before pointer events emit, after policy
    /// authorization has succeeded.
    pub(super) fn sync_preview_window(&self, ctx: &CallContext, window: &Window, app: &TargetApp) {
        self.cursor.set_target_window(&ctx.session, Some(&window.id));
        if self.preview.enabled() {
            self.preview.sync_window(&ctx.session, &ctx.label, &window.id, window.frame, &app.name);
        }
    }

    /// One live preview frame of `window_id` ([`crate::preview_poll`]):
    /// its own pixels only, and only while its app is still allowed now
    /// (the deny list, protected apps, Never, mode off) and the screen is
    /// not locked, so the preview never shows what an agent's screenshot
    /// could not.
    pub fn preview_capture(&self, window_id: &str) -> crate::preview_poll::Capture {
        use crate::preview_poll::Capture;
        if !self.desktop.window_capture_isolated() || self.desktop.screen_locked() {
            return Capture::Skip;
        }
        let window = match self.desktop.window(window_id) {
            Ok(Some(window)) => window,
            Ok(None) | Err(DesktopError::TargetNotFound(_)) => {
                return Capture::Closed;
            }
            Err(_) => return Capture::Skip,
        };
        let config = self.config();
        let app = self.app_of(&window);
        if config.mode == policy::Mode::Off
            || self.blocked(&config, &self.sessions.saved(), &app).is_some()
        {
            return Capture::Skip;
        }
        match self.desktop.capture(&CaptureTarget::Window(window_id.to_string())) {
            Ok(frame) => Capture::Frame(frame),
            Err(DesktopError::TargetNotFound(_)) => Capture::Closed,
            Err(_) => Capture::Skip,
        }
    }

    /// Whether `window_id` is still open (a done preview card's window).
    pub fn preview_window_open(&self, window_id: &str) -> bool {
        !matches!(self.desktop.window(window_id), Ok(None) | Err(DesktopError::TargetNotFound(_)))
    }

    /// Show Window (the person's menu bar row): raises `window_id` within
    /// its app, never activating it (the cmux app brings the app forward,
    /// since the person asked). The window's process.
    pub fn raise_window(&self, window_id: &str) -> Result<u32, DesktopError> {
        self.desktop.raise_window(window_id)
    }

    /// The agent's turn ended (`session/idle`): its Computer Use is no
    /// longer active, so its cursor hides and its preview turns done; its
    /// approvals stay for its next turn. `session` names one session, or
    /// with `prefix` every session whose key starts with it (a terminal's
    /// agents, `terminal:<id>:`). The sessions it ended.
    pub fn idle(&self, session: &str, prefix: bool) -> Vec<String> {
        if session.is_empty() {
            return Vec::new();
        }
        // The model thinks now: the agent's own app copies pause until its
        // next call (app_copy.rs).
        if let Some(copies) = &self.copies {
            copies.turn_ended(session, prefix);
        }
        let ended =
            self.cursor.end_where(|s| if prefix { s.starts_with(session) } else { s == session });
        // Always deliver a Hide for a named session even if its cursor was already ended
        // (e.g. by a stop or an observation target without an active cursor), so ActivityReporter
        // removes any lingering row for the finished turn.
        if !prefix && !ended.iter().any(|s| s == session) {
            self.cursor.show(CursorEvent::Hide { session: session.to_string() });
        }
        ended
    }
}
