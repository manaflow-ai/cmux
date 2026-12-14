//! What a desktop overlay does with the engine's cursor events, platform-free
//! so it is tested on every host: which point the cursor glides to, when it
//! hides ([`Track`]: a session's end, or [`LINGER`] with no event), the
//! glide's easing ([`glide`]), and the person's `computerUse.showCursor`
//! setting in front of any overlay ([`ShowCursor`]).
//! The macOS worker's overlay (`platform/macos/overlay.rs`) draws from it.

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use crate::cursor::{CursorEvent, CursorSink};
use crate::desktop::Point;

/// A single-slot mailbox for main-thread presentation state. Publishing
/// returns true only when a callback needs scheduling. Taking the latest
/// value releases that slot before rendering, so a producer can schedule
/// the next callback while the current one applies. No obsolete frame queue.
#[cfg(any(test, target_os = "macos"))]
pub(crate) struct LatestFrame<T> {
    pending: Mutex<Option<T>>,
}

#[cfg(any(test, target_os = "macos"))]
impl<T> LatestFrame<T> {
    pub(crate) const fn new() -> Self {
        Self { pending: Mutex::new(None) }
    }

    pub(crate) fn publish(&self, value: T) -> bool {
        self.pending.lock().unwrap_or_else(PoisonError::into_inner).replace(value).is_none()
    }

    pub(crate) fn take(&self) -> Option<T> {
        self.pending.lock().unwrap_or_else(PoisonError::into_inner).take()
    }
}

/// What the overlay does for one event.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Draw {
    /// Show the cursor (if hidden) and glide its tip to this point.
    Glide(Point),
    /// The session owning the visible cursor ended: hide the cursor.
    Hide,
    /// Nothing changes on screen.
    Nothing,
}

/// The point an event acts at, if it names one.
pub fn target(event: &CursorEvent) -> Option<Point> {
    match event {
        CursorEvent::Move { at, .. }
        | CursorEvent::Click { at, .. }
        | CursorEvent::Scroll { at, .. } => Some(*at),
        CursorEvent::Drag { to, .. } => Some(*to),
        CursorEvent::Typing { at, .. }
        | CursorEvent::Keys { at, .. }
        | CursorEvent::Paused { at, .. }
        | CursorEvent::Refused { at, .. } => *at,
        CursorEvent::Look { at, rect, .. } => {
            at.or_else(|| rect.map(|r| Point { x: r.x + r.width / 2.0, y: r.y + r.height / 2.0 }))
        }
        CursorEvent::Hide { .. } => None,
    }
}

/// The point the agent's pointer really acts at: a move, a click, a scroll,
/// a drag's end. A look, typing, keys, a pause or a refusal names its
/// window's center only as a place for a caption, not a place the agent
/// points at: the cursor stays where it is for those, and never first
/// appears there (#74466: every task's cursor popped up in the middle of
/// the screen before its first real action).
pub fn pointer_point(event: &CursorEvent) -> Option<Point> {
    match event {
        CursorEvent::Move { at, .. }
        | CursorEvent::Click { at, .. }
        | CursorEvent::Scroll { at, .. } => Some(*at),
        CursorEvent::Drag { to, .. } => Some(*to),
        CursorEvent::Typing { .. }
        | CursorEvent::Keys { .. }
        | CursorEvent::Look { .. }
        | CursorEvent::Paused { .. }
        | CursorEvent::Refused { .. }
        | CursorEvent::Hide { .. } => None,
    }
}

/// Where a cursor that is not on screen yet starts for an action at `at`:
/// at the person's real pointer, from where it glides to `at` (as Codex's
/// does), so it shows where a pointer really is and in the layer of the
/// window it acts on, never at a made-up point. With no pointer to read, or
/// the pointer already there, it appears at `at`. The first tip, and the
/// glide's end when it glides.
pub fn first_show(at: Point, pointer: Option<Point>) -> (Point, Option<Point>) {
    match pointer {
        Some(from) if from != at => (from, Some(at)),
        _ => (at, None),
    }
}

/// How long the cursor stays up with no event from its owner, classic
/// cmux's cursor feed freshness (`ComputerUseCursorFeed`): long enough to
/// glide one cursor across the model's thinking between actions, short
/// enough that a cursor whose turn end never arrived (a lost `session/idle`,
/// an agent killed mid-turn whose connection lingers) does not stay on screen.
pub const LINGER: Duration = Duration::from_secs(20);

/// A single drawn cursor belongs to the session that last pointed somewhere.
/// Other active sessions may be reading or typing without having a cursor.
#[derive(Default)]
pub struct Track {
    owner: Option<String>,
}

impl Track {
    /// Whether the cursor is on screen.
    pub fn shown(&self) -> bool {
        self.owner.is_some()
    }

    /// The session whose pointer the overlay currently represents.
    pub fn owner(&self) -> Option<&str> {
        self.owner.as_deref()
    }

    /// The owner's cursor is stale. The next pointer event can show it again.
    pub fn expire(&mut self) -> Draw {
        if self.owner.take().is_some() { Draw::Hide } else { Draw::Nothing }
    }

    pub fn apply(&mut self, event: &CursorEvent) -> Draw {
        let ends =
            matches!(event, CursorEvent::Hide { .. } | CursorEvent::Refused { ends: true, .. });
        if ends {
            return if self.owner() == Some(event.session()) {
                self.expire()
            } else {
                Draw::Nothing
            };
        }
        match pointer_point(event) {
            Some(at) => {
                self.owner = Some(event.session().to_string());
                Draw::Glide(at)
            }
            None => Draw::Nothing,
        }
    }
}

/// The glide from `from` to `to` at `t` (0 to 1): ease-out cubic.
pub fn glide(from: Point, to: Point, t: f64) -> Point {
    let t = t.clamp(0.0, 1.0);
    let e = 1.0 - (1.0 - t).powi(3);
    Point { x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e }
}

/// Codex Computer Use motion (matching `CmuxAgentCursor` `GlideMotion.codexPlan`,
/// measured frame-by-frame from Codex videos): a straight line with no overshoot
/// and a critically damped approach `u(t) = 1 - (1 + ωt)e^(-ωt)` (`ω = 22 rad/s`),
/// settling once remaining distance is under `CODEX_SETTLE_PT` (~0.15 s for short
/// hops, ~0.3 s for long ones).
pub const CODEX_OMEGA: f64 = 22.0;
pub const CODEX_SETTLE_PT: f64 = 0.3;

/// Evaluates the critically damped Codex glide at `elapsed` from `from` to `to`.
/// Returns `(position, settled)`.
pub fn codex_glide(from: Point, to: Point, elapsed: Duration) -> (Point, bool) {
    let dx = to.x - from.x;
    let dy = to.y - from.y;
    let dist = dx.hypot(dy);
    if dist < CODEX_SETTLE_PT {
        return (to, true);
    }
    let wt = CODEX_OMEGA * elapsed.as_secs_f64().max(0.0);
    let u = 1.0 - (1.0 + wt) * (-wt).exp();
    if (1.0 - u) * dist < CODEX_SETTLE_PT {
        (to, true)
    } else {
        (Point { x: from.x + dx * u, y: from.y + dy * u }, false)
    }
}

/// `computerUse.showCursor` in front of the overlay: while off, no event
/// draws; turning it off hides every cursor up now. Hides always pass.
pub struct ShowCursor {
    inner: Arc<dyn CursorSink>,
    on: AtomicBool,
    up: Mutex<BTreeSet<String>>,
}

impl ShowCursor {
    pub fn new(inner: Arc<dyn CursorSink>, on: bool) -> Self {
        Self { inner, on: AtomicBool::new(on), up: Mutex::new(BTreeSet::new()) }
    }

    /// Whether the person's setting lets the cursor draw now.
    pub fn on(&self) -> bool {
        self.on.load(Ordering::SeqCst)
    }

    pub fn set(&self, on: bool) {
        if self.on.swap(on, Ordering::SeqCst) && !on {
            let up = std::mem::take(&mut *self.up.lock().unwrap_or_else(PoisonError::into_inner));
            for session in up {
                self.inner.show(CursorEvent::Hide { session });
            }
        }
    }
}

impl CursorSink for ShowCursor {
    fn show(&self, event: CursorEvent) {
        let ends =
            matches!(event, CursorEvent::Hide { .. } | CursorEvent::Refused { ends: true, .. });
        let mut up = self.up.lock().unwrap_or_else(PoisonError::into_inner);
        if ends {
            // A hide of a session never drawn (the setting was off) is still passed on:
            // harmless, and the overlay forgets it.
            up.remove(event.session());
        } else if self.on.load(Ordering::SeqCst) {
            up.insert(event.session().to_string());
        } else {
            return;
        }
        drop(up);
        self.inner.show(event);
    }

    fn set_target_window(&self, session: &str, window_id: Option<&str>) {
        self.inner.set_target_window(session, window_id);
    }
}

#[cfg(test)]
#[path = "cursor_draw_tests.rs"]
mod tests;
