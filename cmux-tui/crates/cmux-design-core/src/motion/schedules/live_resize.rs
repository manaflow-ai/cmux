//! Motion+LiveResize.swift: `LiveResizeWindows`, the windows in a live resize and the windows in
//! a full screen transition, as a state machine over AppKit's window notifications, and
//! `Motion.isLiveResizing`, which follows a window's parent chain.

use crate::ops::{OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeSet;

/// A window's `ObjectIdentifier`, as the app numbers it.
pub type WindowId = u64;

/// How many links of a parent chain `isLiveResizing` reads (Motion+LiveResize.swift:21, the
/// bound of `Motion.canAnimate(in:)`).
pub const CHAIN_BOUND: usize = 8;

/// `LiveResizeWindows` (Motion+LiveResize.swift:64-121).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LiveResizeWindows {
    pub resizing: BTreeSet<WindowId>,
    pub transitioning: BTreeSet<WindowId>,
    /// Goes up with each start and each end this tracker sees (`Motion.liveResizeChanges`).
    pub changes: i64,
}

/// One window notification, or the failed transition AppKit posts nothing for.
#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum LiveResizeEvent {
    WillStartLiveResize {
        window: WindowId,
    },
    DidEndLiveResize {
        window: WindowId,
    },
    WillClose {
        window: WindowId,
    },
    WillEnterFullScreen {
        window: WindowId,
    },
    DidEnterFullScreen {
        window: WindowId,
    },
    WillExitFullScreen {
        window: WindowId,
    },
    DidExitFullScreen {
        window: WindowId,
    },
    /// `Motion.fullScreenTransitionFailed(_:)` (`windowDidFailToEnterFullScreen`,
    /// `windowDidFailToExitFullScreen`).
    TransitionFailed {
        window: WindowId,
    },
}

/// One window of a parent chain: its id and `NSWindow.inLiveResize`.
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ChainWindow {
    pub id: WindowId,
    pub in_live_resize: bool,
}

impl LiveResizeWindows {
    /// Runs one event (Motion+LiveResize.swift:82-120).
    pub fn apply(&mut self, event: LiveResizeEvent) {
        use LiveResizeEvent::*;
        match event {
            WillStartLiveResize { window } => {
                self.resizing.insert(window);
            }
            DidEndLiveResize { window } => {
                self.resizing.remove(&window);
            }
            WillClose { window } => {
                self.resizing.remove(&window);
                self.transitioning.remove(&window);
            }
            WillEnterFullScreen { window } | WillExitFullScreen { window } => {
                self.transitioning.insert(window);
            }
            DidEnterFullScreen { window }
            | DidExitFullScreen { window }
            | TransitionFailed { window } => {
                self.transitioning.remove(&window);
            }
        }
        self.changes += 1;
    }

    /// `isResizing(_:)`: between its `willStartLiveResize` and its `didEndLiveResize` (or close).
    pub fn is_resizing(&self, window: WindowId) -> bool {
        self.resizing.contains(&window)
    }

    /// `isTransitioning(_:)` (`Motion.isFullScreenTransitioning(_:)`).
    pub fn is_transitioning(&self, window: WindowId) -> bool {
        self.transitioning.contains(&window)
    }

    /// `isFullScreenTransitionActive` (`Motion.isFullScreenTransitioning`).
    pub fn is_full_screen_transition_active(&self) -> bool {
        !self.transitioning.is_empty()
    }

    /// `Motion.isLiveResizing(_:)` (Motion+LiveResize.swift:17-28): `chain` is the window, then
    /// its parent, then that one's, and so on; only the first [`CHAIN_BOUND`] count. An empty
    /// chain is no window.
    pub fn is_live_resizing(&self, chain: &[ChainWindow]) -> bool {
        chain
            .iter()
            .take(CHAIN_BOUND)
            .any(|w| w.in_live_resize || self.is_resizing(w.id) || self.is_transitioning(w.id))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LiveResizeRequest {
    #[serde(default)]
    state: LiveResizeWindows,
    #[serde(default)]
    events: Vec<LiveResizeEvent>,
    chain: Option<Vec<ChainWindow>>,
    window: Option<WindowId>,
}

/// `motion.liveResize`: `{state?, events, chain?: [{id, inLiveResize}], window?}` to
/// `{state, changes, fullScreenTransitionActive, liveResizing?, fullScreenTransitioning?}`
/// (`liveResizing` for `chain`, `fullScreenTransitioning` for `window`), read after the events.
pub fn op(request: &Value) -> OpResult {
    let mut r: LiveResizeRequest = parse(request)?;
    for event in r.events {
        r.state.apply(event);
    }
    let mut out = serde_json::Map::new();
    out.insert("changes".into(), json!(r.state.changes));
    out.insert(
        "fullScreenTransitionActive".into(),
        json!(r.state.is_full_screen_transition_active()),
    );
    if let Some(chain) = &r.chain {
        out.insert("liveResizing".into(), json!(r.state.is_live_resizing(chain)));
    }
    if let Some(window) = r.window {
        out.insert("fullScreenTransitioning".into(), json!(r.state.is_transitioning(window)));
    }
    let state =
        serde_json::to_value(&r.state).map_err(|e| crate::ops::OpError::Invalid(e.to_string()))?;
    out.insert("state".into(), state);
    reply(&Value::Object(out))
}
