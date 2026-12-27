//! An app pane that keeps showing its app (Leo, 2026-12-15: "kinda cmuxception for dev iterations"): a cmux DEV
//! build in a pane of the app being worked on, rebuilt and relaunched again and again, resized with its pane.
//! The rules, for the app's glue (`CmuxNextMacScreen/MacScreenAppPaneFollow.swift`):
//!
//! - `appPane.match` `{target: Target, windows: [Window], exclude?: u32}` → `{id, pid}` or null: the
//!   window that is the target now. Its own id while it is listed (and not `exclude`), else the same
//!   app's (bundle identifier, else app name) window: the same title first, then the same title stem
//!   (before " — ", " - " or " | "), then the largest; front to back among equals.
//! - `appPane.follow` `{state, event}` → `{state, action, cover}`: the pane's follow state machine. `state`
//!   is opaque to the app (it hands back what it was given, `{}` at first). Events (`event` field):
//!   `attached {window}` (the session shows `window`), `ended {reason, nowMs}` (the session ended or failed
//!   with the host's reason), `poll {windows, nowMs}` (the offered windows now, when asked). Actions (`do`):
//!   `none`, `reconnect {window}` (start a session on that window now), `poll {afterMs}` (send a poll after
//!   that long), `gone` (stop: the app did not come back). `cover`: `reconnecting` while the pane waits for
//!   the app or restarts on its resized window (the pane's Reconnecting card), else null (the pane's own card).
//! - `appPane.resize` `{pane, window, visible, last?, changedAtMs, nowMs, live}` → `{size}`, `{waitMs}` or
//!   null: the size (points) to give the shown window so it fills its pane at 1:1 (the pane's screen area,
//!   rounded, at least [`MIN_WIDTH`] x [`MIN_HEIGHT`], at most the screen's visible frame), once the pane's
//!   size has held for [`SETTLE_MS`]; nothing while within [`SIZE_SLACK`] points, while the session is not
//!   live, or when that size was asked within [`RETRY_MS`] (the app kept another: its own minimum).
//!
//! The host ends a session whose window closed ("the shared window N was closed") or was resized ("... was
//! resized from AxB to CxD points; share it again", cmux-rd-host `mac/window.rs`); [`end_kind`] reads which.

use cmux_rd_proto::app_pane::fold;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::app_pane::Window;
use super::{Answer, RawArgs, answer, args};

/// Between polls while waiting for the app, for the first [`FAST_POLL_FOR_MS`].
pub(crate) const FAST_POLL_MS: u64 = 250;
/// Between polls after that.
pub(crate) const SLOW_POLL_MS: u64 = 1_000;
pub(crate) const FAST_POLL_FOR_MS: u64 = 10_000;
/// How long the pane waits for the app to open again (a DEV build's rebuild and launch).
pub(crate) const GIVE_UP_MS: u64 = 180_000;
/// The smallest window size asked.
pub(crate) const MIN_WIDTH: f64 = 320.0;
pub(crate) const MIN_HEIGHT: f64 = 200.0;
/// A window this close to the wanted size is left as it is.
pub(crate) const SIZE_SLACK: f64 = 2.0;
/// The pane's size holds this long before the window follows (a drag resizes once, at its end).
pub(crate) const SETTLE_MS: u64 = 200;
/// A size the app did not take is not asked again for this long.
pub(crate) const RETRY_MS: u64 = 3_000;

pub(crate) fn handle_raw(name: &str, a: RawArgs<'_>) -> Answer {
    Some(match name {
        "match" => {
            args::<MatchArgs>(a).and_then(|m| match find(&m.target, &m.windows, m.exclude) {
                Some(w) => {
                    #[derive(Serialize)]
                    struct Found {
                        id: u32,
                        pid: i32,
                    }
                    answer(&Found { id: w.id, pid: w.pid })
                }
                None => answer(&Value::Null),
            })
        }
        "follow" => args::<FollowArgs>(a).and_then(|f| answer(&step(f.state, f.event))),
        "resize" => args::<ResizeArgs>(a).and_then(|r| match resize(&r) {
            Resize::Size(width, height) => {
                #[derive(Serialize)]
                struct Dims {
                    width: f64,
                    height: f64,
                }
                #[derive(Serialize)]
                struct Out {
                    size: Dims,
                }
                answer(&Out { size: Dims { width, height } })
            }
            Resize::Wait(ms) => {
                #[derive(Serialize)]
                #[serde(rename_all = "camelCase")]
                struct Out {
                    wait_ms: u64,
                }
                answer(&Out { wait_ms: ms })
            }
            Resize::Keep => answer(&Value::Null),
        }),
        _ => return None,
    })
}

/// The window an app pane shows, as it was when last attached.
#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Target {
    pub id: u32,
    pub pid: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle: Option<String>,
    pub title: String,
}

impl From<&Window> for Target {
    fn from(w: &Window) -> Self {
        Self {
            id: w.id,
            pid: w.pid,
            app: w.app.clone(),
            bundle: w.bundle.clone(),
            title: w.title.clone(),
        }
    }
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct MatchArgs {
    target: Target,
    windows: Vec<Window>,
    exclude: Option<u32>,
}

/// The title before its first " — ", " - " or " | " (a document or workspace name after it changes).
fn stem(title: &str) -> String {
    let cut = [" — ", " - ", " | "].iter().filter_map(|sep| title.find(sep)).min();
    fold(cut.map_or(title, |at| &title[..at]))
}

/// The window that is `target` now among `windows` (front to back), never `exclude`.
pub(crate) fn find<'w>(
    target: &Target,
    windows: &'w [Window],
    exclude: Option<u32>,
) -> Option<&'w Window> {
    let allowed = |w: &&Window| Some(w.id) != exclude;
    if let Some(same) = windows.iter().filter(allowed).find(|w| w.id == target.id) {
        return Some(same);
    }
    let same_app = |w: &&Window| match (&target.bundle, &w.bundle) {
        (Some(t), Some(b)) => t == b,
        (Some(_), None) => false,
        (None, _) => target
            .app
            .as_deref()
            .is_some_and(|t| w.app.as_deref().is_some_and(|a| fold(a) == fold(t))),
    };
    let title = fold(&target.title);
    let target_stem = stem(&target.title);
    let rank = |w: &Window| {
        if fold(&w.title) == title {
            0
        } else if !target_stem.is_empty() && stem(&w.title) == target_stem {
            1
        } else {
            2
        }
    };
    let area = |w: &Window| u64::from(w.width) * u64::from(w.height);
    // min_by_key keeps the first of equals: the frontmost.
    windows
        .iter()
        .filter(allowed)
        .filter(same_app)
        .min_by_key(|w| (rank(w), std::cmp::Reverse(area(w))))
}

/// What a host's end reason says happened to the window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EndKind {
    /// The window closed (its app quit, or is relaunching), or is not there to start on.
    Closed,
    /// The window was resized: the same window, on a new session.
    Resized,
    /// Anything else (a link, a grant): the pane's own card says it.
    Other,
}

pub(crate) fn end_kind(reason: &str) -> EndKind {
    let r = reason.to_lowercase();
    if r.contains("was resized") {
        EndKind::Resized
    } else if ["was closed", "is not offered", "no window", "window not found", "is not open"]
        .iter()
        .any(|text| r.contains(text))
    {
        EndKind::Closed
    } else {
        EndKind::Other
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Phase {
    /// No window yet.
    #[default]
    Idle,
    /// The session shows the target.
    Attached,
    /// The target's window was resized: a new session on it is starting.
    Resizing,
    /// The target's window closed: waiting for its app's window to open again.
    Relaunching,
    /// A window of the app is back: a session on it is starting.
    Reattaching,
    /// The app did not come back in time.
    Gone,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Follow {
    pub phase: Phase,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<Target>,
    /// When the wait for the app began.
    pub since_ms: u64,
    /// The window that closed (never taken back while waiting).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub closed: Option<u32>,
}

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(tag = "event", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub(crate) enum Event {
    Attached { window: Window },
    Ended { reason: String, now_ms: u64 },
    Poll { windows: Vec<Window>, now_ms: u64 },
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "do", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub(crate) enum Action {
    None,
    Reconnect { window: u32 },
    Poll { after_ms: u64 },
    Gone,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub(crate) struct Step {
    pub state: Follow,
    #[serde(rename = "action")]
    pub action: Action,
    /// `reconnecting` while the pane covers its failure card with Reconnecting; null otherwise.
    pub cover: Option<&'static str>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FollowArgs {
    #[serde(default)]
    state: Follow,
    event: Event,
}

const RECONNECTING: Option<&str> = Some("reconnecting");

fn poll_after(elapsed: u64) -> u64 {
    if elapsed < FAST_POLL_FOR_MS { FAST_POLL_MS } else { SLOW_POLL_MS }
}

/// One step of the follow state machine.
pub(crate) fn step(mut state: Follow, event: Event) -> Step {
    let done =
        |state: Follow, action: Action, cover: Option<&'static str>| Step { state, action, cover };
    match event {
        Event::Attached { window } => {
            state.phase = Phase::Attached;
            state.target = Some(Target::from(&window));
            state.closed = None;
            done(state, Action::None, None)
        }
        Event::Ended { reason, now_ms } => {
            let Some(target) = state.target.clone() else { return done(state, Action::None, None) };
            match (end_kind(&reason), state.phase) {
                (_, Phase::Gone) => done(state, Action::None, None),
                (EndKind::Resized, _) => {
                    state.phase = Phase::Resizing;
                    done(state, Action::Reconnect { window: target.id }, RECONNECTING)
                }
                (EndKind::Closed, Phase::Relaunching | Phase::Reattaching)
                | (EndKind::Other, Phase::Relaunching | Phase::Reattaching) => {
                    // A start on the window found failed (it closed again, or was not ready): keep waiting.
                    state.closed = Some(target.id);
                    state.phase = Phase::Relaunching;
                    let elapsed = now_ms.saturating_sub(state.since_ms);
                    done(state, Action::Poll { after_ms: poll_after(elapsed) }, RECONNECTING)
                }
                (EndKind::Closed, _) => {
                    state.phase = Phase::Relaunching;
                    state.since_ms = now_ms;
                    state.closed = Some(target.id);
                    done(state, Action::Poll { after_ms: FAST_POLL_MS }, RECONNECTING)
                }
                (EndKind::Other, _) => done(state, Action::None, None),
            }
        }
        Event::Poll { windows, now_ms } => {
            if state.phase != Phase::Relaunching {
                return done(state, Action::None, None);
            }
            let Some(target) = state.target.clone() else { return done(state, Action::None, None) };
            if let Some(window) = find(&target, &windows, state.closed) {
                let id = window.id;
                // The new window is the target from now on; its title updates when attached.
                state.target = Some(Target { id, pid: window.pid, ..target });
                state.phase = Phase::Reattaching;
                return done(state, Action::Reconnect { window: id }, RECONNECTING);
            }
            let elapsed = now_ms.saturating_sub(state.since_ms);
            if elapsed >= GIVE_UP_MS {
                state.phase = Phase::Gone;
                return done(state, Action::Gone, None);
            }
            done(state, Action::Poll { after_ms: poll_after(elapsed) }, RECONNECTING)
        }
    }
}

/// A width and height in points.
#[derive(Debug, Clone, Copy, Default, Deserialize, PartialEq)]
#[serde(default)]
pub(crate) struct Size {
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Asked {
    pub width: f64,
    pub height: f64,
    pub at_ms: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct ResizeArgs {
    /// The pane's screen area.
    pub pane: Size,
    /// The shown window's size now.
    pub window: Size,
    /// The visible frame of the window's screen (zero: unknown, no bound).
    pub visible: Size,
    /// The last size asked, and when.
    pub last: Option<Asked>,
    /// When the pane's size last changed.
    pub changed_at_ms: u64,
    pub now_ms: u64,
    /// The session shows the window now.
    pub live: bool,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Resize {
    Size(f64, f64),
    Wait(u64),
    Keep,
}

pub(crate) fn resize(a: &ResizeArgs) -> Resize {
    if !a.live || a.pane.width < 1.0 || a.pane.height < 1.0 {
        return Resize::Keep;
    }
    let bound = |value: f64, min: f64, max: f64| {
        let v = value.round().max(min);
        if max >= min { v.min(max.floor()) } else { v }
    };
    let width = bound(a.pane.width, MIN_WIDTH, a.visible.width);
    let height = bound(a.pane.height, MIN_HEIGHT, a.visible.height);
    if (width - a.window.width).abs() <= SIZE_SLACK
        && (height - a.window.height).abs() <= SIZE_SLACK
    {
        return Resize::Keep;
    }
    let held = a.now_ms.saturating_sub(a.changed_at_ms);
    if held < SETTLE_MS {
        return Resize::Wait(SETTLE_MS - held);
    }
    if let Some(last) = a.last
        && last.width == width
        && last.height == height
        && a.now_ms.saturating_sub(last.at_ms) < RETRY_MS
    {
        return Resize::Keep;
    }
    Resize::Size(width, height)
}

#[cfg(test)]
pub(crate) fn handle(name: &str, raw: &Value) -> Option<Result<Value, String>> {
    super::handle_value(handle_raw(name, RawArgs::Value(raw)))
}

#[cfg(test)]
#[path = "app_pane_follow_tests.rs"]
mod tests;
