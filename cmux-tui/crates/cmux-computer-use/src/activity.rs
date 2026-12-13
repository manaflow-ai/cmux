//! Which agent sessions act, for the host: the worker's `activity` control
//! lines (`worker.rs`), the same lines cmux Remote's Swift worker sends
//! (`ComputerUseActivityReporter.swift`), so a Release or NIGHTLY build's
//! menu bar lists who acts in which app, with Stop, Resume, Show Cursor and
//! Show Window, as classic cmux's menu bar item did.
//!
//! - Every cursor event but a hide is an action of its session; a hide ends
//!   it (`{"type":"activity","session":S,"ended":true}`). A stopped session's
//!   refused calls are no action.
//! - A call that passed the policy on a window names the session's app and
//!   window ([`ActivityReporter::note_target`]); an approval question names
//!   its app.
//! - One line per session at most every [`MIN_INTERVAL_MS`] while what it
//!   shows (label, app, stopped) stays the same; at once when it changes:
//!   `{"type":"activity","session","label","app":{"id","name","pid"},"at_ms","stopped"?}`.
//! - It also keeps, per session, the window it worked in last (Show Window)
//!   and where its cursor was last (Show Cursor).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::{Value, json};

use crate::cursor::{CursorEvent, CursorSink};
use crate::desktop::Point;

/// A session's line goes at most this often while nothing it shows changes.
pub const MIN_INTERVAL_MS: i64 = 500;
/// The most sessions kept (the oldest action goes first).
pub const MAX_SESSIONS: usize = 64;

/// Where the lines go (the worker's stdout); must not block.
pub type Emit = Arc<dyn Fn(&Value) + Send + Sync>;
/// Now, in milliseconds since 1970 (a test passes its own).
pub type Clock = Arc<dyn Fn() -> i64 + Send + Sync>;

/// The app a session acted on last.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct App {
    pub id: String,
    pub name: String,
    pub pid: Option<u32>,
}

impl App {
    fn fields(&self) -> Value {
        let mut fields = serde_json::Map::new();
        fields.insert("id".into(), json!(self.id));
        fields.insert("name".into(), json!(self.name));
        if let Some(pid) = self.pid {
            fields.insert("pid".into(), json!(pid));
        }
        Value::Object(fields)
    }
}

#[derive(Clone, Debug, Default)]
struct Session {
    label: String,
    app: Option<App>,
    window: Option<String>,
    point: Option<Point>,
    acted_ms: Option<i64>,
    stopped: bool,
    sent_ms: Option<i64>,
    sent_label: String,
    sent_app: Option<App>,
    sent_stopped: bool,
}

#[derive(Default)]
struct State {
    sessions: HashMap<String, Session>,
    /// The sessions the person stopped, kept when a session's cursor hides,
    /// so its next line says stopped again.
    stopped: HashSet<String>,
}

/// Turns the engine's callbacks into `activity` lines (see the module docs).
pub struct ActivityReporter {
    state: Mutex<State>,
    emit: Emit,
    clock: Clock,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// One line of at most 80 characters, no control characters: the label and
/// app name reach the person.
fn bounded(text: &str) -> String {
    text.chars().filter(|c| !c.is_control()).take(80).collect()
}

impl ActivityReporter {
    pub fn new(emit: Emit) -> Self {
        Self::with_clock(emit, Arc::new(now_ms))
    }

    pub fn with_clock(emit: Emit, clock: Clock) -> Self {
        Self { state: Mutex::new(State::default()), emit, clock }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn entry<'a>(state: &'a mut State, session: &str) -> &'a mut Session {
        if !state.sessions.contains_key(session) && state.sessions.len() >= MAX_SESSIONS {
            let oldest = state
                .sessions
                .iter()
                .min_by_key(|(_, s)| s.acted_ms.unwrap_or(i64::MIN))
                .map(|(k, _)| k.clone());
            if let Some(oldest) = oldest {
                state.sessions.remove(&oldest);
            }
        }
        let stopped = state.stopped.contains(session);
        state
            .sessions
            .entry(session.to_string())
            .or_insert_with(|| Session { stopped, ..Session::default() })
    }

    /// The session's line when it is due: what it shows changed, or the
    /// interval passed (`force`: always).
    fn due(state: &mut State, session: &str, now: i64, force: bool) -> Option<Value> {
        let entry = state.sessions.get_mut(session)?;
        let changed = entry.label != entry.sent_label
            || entry.app != entry.sent_app
            || entry.stopped != entry.sent_stopped;
        if !force && !changed && entry.sent_ms.is_some_and(|sent| now - sent < MIN_INTERVAL_MS) {
            return None;
        }
        entry.sent_ms = Some(now);
        entry.sent_label.clone_from(&entry.label);
        entry.sent_app.clone_from(&entry.app);
        entry.sent_stopped = entry.stopped;
        let mut line = serde_json::Map::new();
        line.insert("type".into(), json!("activity"));
        line.insert("session".into(), json!(session));
        line.insert("label".into(), json!(entry.label));
        line.insert("at_ms".into(), json!(entry.acted_ms.unwrap_or(now)));
        if let Some(app) = &entry.app {
            line.insert("app".into(), app.fields());
        }
        if entry.stopped {
            line.insert("stopped".into(), json!(true));
        }
        Some(Value::Object(line))
    }

    fn send(&self, line: Option<Value>) {
        if let Some(line) = line {
            (self.emit)(&line);
        }
    }

    /// A cursor event of the engine (any thread).
    pub fn note_cursor(&self, event: &CursorEvent) {
        let session = event.session();
        if session.is_empty() {
            return;
        }
        if let CursorEvent::Hide { .. } = event {
            let ended = self.state().sessions.remove(session).is_some();
            if ended {
                (self.emit)(&json!({"type": "activity", "session": session, "ended": true}));
            }
            return;
        }
        let now = (self.clock)();
        let line = {
            let mut state = self.state();
            let entry = Self::entry(&mut state, session);
            if let Some(label) = label_of(event).filter(|l| !l.is_empty()) {
                entry.label = bounded(label);
            }
            if let Some(at) = crate::cursor_draw::target(event) {
                entry.point = Some(at);
            }
            // A stopped session's calls are refused: they are no action.
            if entry.stopped {
                return;
            }
            entry.acted_ms = Some(now);
            Self::due(&mut state, session, now, false)
        };
        self.send(line);
    }

    /// A call of `session` passed the policy on `window` of `app`.
    pub fn note_target(&self, session: &str, label: &str, window: &str, app: App) {
        if session.is_empty() {
            return;
        }
        let now = (self.clock)();
        let line = {
            let mut state = self.state();
            let entry = Self::entry(&mut state, session);
            if !label.is_empty() {
                entry.label = bounded(label);
            }
            entry.window = Some(window.to_string());
            let app = App { id: bounded(&app.id), name: bounded(&app.name), pid: app.pid };
            let changed = entry.app.as_ref() != Some(&app);
            entry.app = Some(app);
            if !entry.stopped {
                entry.acted_ms = Some(now);
            }
            if !changed {
                return;
            }
            Self::due(&mut state, session, now, true)
        };
        self.send(line);
    }

    /// The engine asks the person about `app` for `session`.
    pub fn note_question(&self, session: &str, agent: &str, app_id: &str, app_name: &str) {
        if session.is_empty() {
            return;
        }
        let now = (self.clock)();
        let line = {
            let mut state = self.state();
            let entry = Self::entry(&mut state, session);
            let pid = entry.app.as_ref().filter(|a| a.id == app_id).and_then(|a| a.pid);
            entry.app = Some(App { id: bounded(app_id), name: bounded(app_name), pid });
            if !agent.is_empty() {
                entry.label = bounded(agent);
            }
            if !entry.stopped {
                entry.acted_ms = Some(now);
            }
            Self::due(&mut state, session, now, true)
        };
        self.send(line);
    }

    /// The person stopped (`true`) or resumed `session`: its line says so
    /// at once. Call it before the engine stops the session (its Stopped
    /// cursor event is then no action) and after it resumes it.
    pub fn note_stopped(&self, session: &str, stopped: bool) {
        let now = (self.clock)();
        let line = {
            let mut state = self.state();
            if stopped {
                state.stopped.insert(session.to_string());
            } else {
                state.stopped.remove(session);
            }
            let Some(entry) = state.sessions.get_mut(session) else { return };
            entry.stopped = stopped;
            Self::due(&mut state, session, now, true)
        };
        self.send(line);
    }

    /// Ends every tracked session (e.g. `revoke_sessions` / Stop Computer Use),
    /// emitting an `ended: true` line for each.
    pub fn clear(&self) {
        let ended: Vec<String> = {
            let mut state = self.state();
            state.sessions.drain().map(|(session, _)| session).collect()
        };
        for session in ended {
            (self.emit)(&json!({"type": "activity", "session": session, "ended": true}));
        }
    }

    /// The window `session` worked in last and its app's process (Show Window).
    pub fn window_of(&self, session: &str) -> Option<(String, Option<u32>)> {
        let state = self.state();
        let entry = state.sessions.get(session)?;
        Some((entry.window.clone()?, entry.app.as_ref().and_then(|a| a.pid)))
    }

    /// Where `session`'s cursor was last, and its label (Show Cursor).
    pub fn point_of(&self, session: &str) -> Option<(Point, String)> {
        let state = self.state();
        let entry = state.sessions.get(session)?;
        Some((entry.point?, entry.label.clone()))
    }
}

fn label_of(event: &CursorEvent) -> Option<&str> {
    match event {
        CursorEvent::Move { label, .. }
        | CursorEvent::Click { label, .. }
        | CursorEvent::Typing { label, .. }
        | CursorEvent::Keys { label, .. }
        | CursorEvent::Scroll { label, .. }
        | CursorEvent::Drag { label, .. }
        | CursorEvent::Look { label, .. }
        | CursorEvent::Paused { label, .. }
        | CursorEvent::Refused { label, .. } => Some(label),
        CursorEvent::Hide { .. } => None,
    }
}

/// The cursor sink in front of the overlay that also tells the reporter.
pub struct ActivityCursor {
    pub reporter: Arc<ActivityReporter>,
    pub inner: Arc<dyn CursorSink>,
}

impl CursorSink for ActivityCursor {
    fn show(&self, event: CursorEvent) {
        self.reporter.note_cursor(&event);
        self.inner.show(event);
    }

    fn set_target_window(&self, session: &str, window_id: Option<&str>) {
        self.inner.set_target_window(session, window_id);
    }
}

#[cfg(test)]
#[path = "activity_tests.rs"]
mod tests;
