//! `HoverReveal` (HoverReveal.swift): views that show while the pointer is over their region, a
//! hold is out or the focus is inside, and rest at `restAlpha` otherwise. The app keeps the
//! tracking area, the views and the animation; [`HoverReveal::step`] decides each change.

use crate::ops::OpResult;
use crate::window::run;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `HoverRevealState` (HoverReveal.swift:7-18).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HoverRevealState {
    pub is_enabled: bool,
    pub pointer_inside: bool,
    pub holds: i64,
    pub focus_inside: bool,
}

impl Default for HoverRevealState {
    fn default() -> Self {
        Self { is_enabled: true, pointer_inside: false, holds: 0, focus_inside: false }
    }
}

impl HoverRevealState {
    /// `isRevealed` (HoverReveal.swift:17): a disabled reveal always shows.
    pub fn is_revealed(&self) -> bool {
        !self.is_enabled || self.pointer_inside || self.holds > 0 || self.focus_inside
    }
}

/// One `HoverReveal`'s stored state: its `HoverRevealState`, `restAlpha` and hold generation.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HoverReveal {
    pub state: HoverRevealState,
    /// `restAlpha` (default 0, HoverReveal.swift:73).
    pub rest_alpha: f64,
    /// Bumped by `windowWillChange`: a hold of an earlier window ends nothing.
    pub generation: i64,
}

impl Default for HoverReveal {
    fn default() -> Self {
        Self { state: HoverRevealState::default(), rest_alpha: 0.0, generation: 0 }
    }
}

/// What changes a `HoverReveal`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum HoverRevealEvent {
    /// `isEnabled = enabled`.
    SetEnabled { enabled: bool },
    /// The probe: `mouseEntered`/`mouseMoved` (true), `mouseExited` (false), a pointer read.
    Pointer { inside: bool },
    /// The focus router's `setFocusInside`.
    Focus { inside: bool },
    /// `hold()`: the reply's `holdGeneration` is the hold's token.
    Hold,
    /// `Hold.release()`: `generation` is the token `hold()` gave.
    EndHold { generation: i64 },
    /// The region moves to another window (or none): pointer, holds and focus reset.
    WindowWillChange,
    /// `restAlpha = alpha`.
    RestAlpha { alpha: f64 },
}

/// What the app does after a [`HoverRevealEvent`].
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HoverRevealStep {
    /// `onStateChange` fires.
    pub state_changed: bool,
    /// `isRevealed` flipped: `onChange` fires and the views animate to `alpha`.
    pub reveal_changed: bool,
    /// The alpha the views take; `None` leaves them.
    pub alpha: Option<f64>,
    /// The alpha change is animated (`Motion.feedback.animate(.hover)`); a rest alpha change is not.
    pub animates: bool,
    /// For a hold: its generation.
    pub hold_generation: Option<i64>,
}

impl HoverReveal {
    /// `isRevealed`.
    pub fn is_revealed(&self) -> bool {
        self.state.is_revealed()
    }

    /// The alpha a view takes when it joins (`add`, HoverReveal.swift: `isRevealed ? 1 : restAlpha`);
    /// a view that leaves (`remove`) goes back to 1.
    pub fn view_alpha(&self) -> f64 {
        if self.is_revealed() { 1.0 } else { self.rest_alpha }
    }

    /// `update(_:)` (HoverReveal.swift:231-242).
    fn update(&mut self, change: impl FnOnce(&mut HoverRevealState)) -> HoverRevealStep {
        let old = self.state;
        change(&mut self.state);
        let mut step =
            HoverRevealStep { state_changed: self.state != old, ..HoverRevealStep::default() };
        if self.state.is_revealed() == old.is_revealed() {
            return step;
        }
        step.reveal_changed = true;
        step.alpha = Some(if self.state.is_revealed() { 1.0 } else { self.rest_alpha });
        step.animates = true;
        step
    }

    /// Applies one event.
    pub fn step(&mut self, event: HoverRevealEvent) -> HoverRevealStep {
        match event {
            HoverRevealEvent::SetEnabled { enabled } => self.update(|s| s.is_enabled = enabled),
            HoverRevealEvent::Pointer { inside } => self.update(|s| s.pointer_inside = inside),
            HoverRevealEvent::Focus { inside } => self.update(|s| s.focus_inside = inside),
            HoverRevealEvent::Hold => {
                let mut step = self.update(|s| s.holds += 1);
                step.hold_generation = Some(self.generation);
                step
            }
            HoverRevealEvent::EndHold { generation } => {
                if generation != self.generation {
                    return HoverRevealStep::default();
                }
                self.update(|s| s.holds = (s.holds - 1).max(0))
            }
            HoverRevealEvent::WindowWillChange => {
                self.generation += 1;
                self.update(|s| {
                    s.pointer_inside = false;
                    s.holds = 0;
                    s.focus_inside = false;
                })
            }
            HoverRevealEvent::RestAlpha { alpha } => {
                let old = self.rest_alpha;
                self.rest_alpha = alpha;
                // HoverReveal.swift:73-77: applied at once (not animated) while resting.
                if alpha == old || self.is_revealed() {
                    return HoverRevealStep::default();
                }
                HoverRevealStep { alpha: Some(alpha), ..HoverRevealStep::default() }
            }
        }
    }
}

/// `HoverRevealFocusRouter.responderDidChange` (HoverReveal.swift:314-328): of the reveals that
/// held the focus and those that hold it now, the ones that lost it (told first) and the ones
/// that gained it, each in its list's order.
pub fn focus_route(focused: &[u64], now: &[u64]) -> (Vec<u64>, Vec<u64>) {
    let left = focused.iter().copied().filter(|id| !now.contains(id)).collect();
    let entered = now.iter().copied().filter(|id| !focused.contains(id)).collect();
    (left, entered)
}

// MARK: Ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StepRequest {
    #[serde(default)]
    reveal: HoverReveal,
    event: HoverRevealEvent,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct StepReply {
    reveal: HoverReveal,
    is_revealed: bool,
    view_alpha: f64,
    #[serde(flatten)]
    step: HoverRevealStep,
}

/// `window.hoverRevealStep` `{reveal?, event}` → `{reveal, isRevealed, viewAlpha, stateChanged,
/// revealChanged, alpha, animates, holdGeneration}`. Typed: `cmux_design_hover_reveal_step`.
pub(super) fn op_step(request: &Value) -> OpResult {
    run(request, |r: StepRequest| {
        let mut reveal = r.reveal;
        let step = reveal.step(r.event);
        StepReply {
            is_revealed: reveal.is_revealed(),
            view_alpha: reveal.view_alpha(),
            reveal,
            step,
        }
    })
}

#[derive(Deserialize)]
struct FocusRouteRequest {
    #[serde(default)]
    focused: Vec<u64>,
    #[serde(default)]
    now: Vec<u64>,
}

#[derive(Serialize)]
struct FocusRouteReply {
    left: Vec<u64>,
    entered: Vec<u64>,
}

/// `window.hoverRevealFocusRoute` `{focused, now}` → `{left, entered}`.
pub(super) fn op_focus_route(request: &Value) -> OpResult {
    run(request, |r: FocusRouteRequest| {
        let (left, entered) = focus_route(&r.focused, &r.now);
        FocusRouteReply { left, entered }
    })
}
