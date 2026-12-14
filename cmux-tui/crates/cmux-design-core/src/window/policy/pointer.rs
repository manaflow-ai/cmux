//! `PointerHover` (PointerHover.swift) and `KeyWindowObserver` (KeyWindowObserver.swift): whether a
//! target hovers, the window on top under the pointer, which targets a refresh reads, and when a
//! key change recomputes a window. The app keeps the tracking areas, the view walk and the window
//! server reads (`windowNumber(at:)`); it passes their answers here.
//!
//! The re-entrant `refresh(in:)` queue and `TargetIndex.views(under:)` (a view tree walk in AppKit
//! coordinates) stay with the views.

use crate::ops::OpResult;
use crate::window::{Point, Rect, run};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

use super::intersection;

/// `topmostWindow`'s bound (PointerHover.swift:191): a handful of stacked hover windows at most.
pub const TOPMOST_PASSES: usize = 8;
/// `TargetIndex.sweepAt`'s floor.
pub const SWEEP_FLOOR: usize = 256;

/// What `computeHovering` (PointerHover.swift:98-105) reads, in the target view's coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HoverFacts {
    /// The view is in a window.
    pub in_window: bool,
    /// `isHiddenOrHasHiddenAncestor`.
    pub hidden: bool,
    /// `isHoverable()`.
    pub hoverable: bool,
    /// `window.isVisible`.
    pub window_visible: bool,
    /// `requiresKeyWindow`.
    pub requires_key: bool,
    /// `window.isKeyWindow`.
    pub is_key: bool,
    /// A synthesized pointer (DEBUG): it skips the visible and key checks.
    pub synthetic: bool,
    /// The pointer in the view's coordinates; `None`: no pointer.
    pub pointer: Option<Point>,
    /// `region?(view)`; `None`: the bounds.
    pub region: Option<Rect>,
    pub bounds: Rect,
    /// `view.visibleRect`.
    pub visible_rect: Rect,
}

/// `computeHovering`'s answer before its window server read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HoverCheck {
    /// Not hovering; no topmost read.
    No,
    /// Hovering when `isTopmost` says so (the app reads the window server only then).
    IfTopmost,
}

/// `PointerHover.pointer(in:requireKey:)`'s gate: a real pointer needs a visible window, and the
/// key window when the target asks for it.
pub fn pointer_available(window_visible: bool, requires_key: bool, is_key: bool) -> bool {
    window_visible && (!requires_key || is_key)
}

/// `computeHovering` up to `isTopmost` (PointerHover.swift:98-105).
pub fn hover_check(f: &HoverFacts) -> HoverCheck {
    if !f.in_window || f.hidden || !f.hoverable {
        return HoverCheck::No;
    }
    if !f.synthetic && !pointer_available(f.window_visible, f.requires_key, f.is_key) {
        return HoverCheck::No;
    }
    let Some(local) = f.pointer else { return HoverCheck::No };
    let rect = intersection(&f.region.unwrap_or(f.bounds), &f.visible_rect);
    match rect {
        Some(rect) if rect.contains(local) => HoverCheck::IfTopmost,
        _ => HoverCheck::No,
    }
}

/// `PointerHover.isTopmost` (PointerHover.swift:174-186): an overlay that takes the mouse at the
/// pointer covers the window; a synthesized pointer is on top; otherwise the window server's top
/// window (after the pass-through windows) is this window or one that passes to it.
pub fn is_topmost(
    overlay_takes_mouse: bool,
    synthetic: bool,
    top: i64,
    window_number: i64,
    pass_through: &[i64],
) -> bool {
    if overlay_takes_mouse {
        return false;
    }
    if synthetic {
        return true;
    }
    top == window_number || pass_through.contains(&top)
}

/// `PointerHover.topmostWindow(passes:below:)` (PointerHover.swift:189-194).
pub fn topmost_window(passes: impl Fn(i64) -> bool, below: impl Fn(i64) -> i64) -> i64 {
    let mut top = below(0);
    for _ in 0..TOPMOST_PASSES {
        if top == 0 || !passes(top) {
            break;
        }
        top = below(top);
    }
    top
}

/// `TargetIndex`'s next sweep mark after a sweep left `count` views.
pub fn next_sweep(count: usize) -> usize {
    SWEEP_FLOOR.max(count * 2)
}

/// A target and its insertion order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Target {
    pub id: u64,
    pub order: u64,
}

/// `TargetIndex.candidates(in:)` (PointerHover.swift:318-341): every target that hovers (it may
/// end), then the targets of the views under the pointer that do not (they may start), each part
/// by order. `under` is `None` with no pointer.
pub fn candidates(hovering: &[Target], under: Option<&[Target]>) -> Vec<u64> {
    let mut seen: Vec<u64> = hovering.iter().map(|t| t.id).collect();
    let mut ending = hovering.to_vec();
    let mut starting = Vec::new();
    for target in under.unwrap_or(&[]) {
        if seen.contains(&target.id) {
            continue;
        }
        seen.push(target.id);
        starting.push(*target);
    }
    ending.sort_by_key(|t| t.order);
    starting.sort_by_key(|t| t.order);
    ending.into_iter().chain(starting).map(|t| t.id).collect()
}

// MARK: KeyWindowObserver

/// A window in a parent chain.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ChainWindow {
    pub id: u64,
    /// A Chromium page window (`CefNSWindow`).
    pub is_page: bool,
    /// `isBeingDeallocated`.
    pub deallocating: bool,
}

/// A window a key notice names, with its parents nearest first.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct KeyWindow {
    #[serde(flatten)]
    pub window: ChainWindow,
    pub parents: Vec<ChainWindow>,
}

/// What a key notice does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum KeyEvent {
    /// `didResignKeyNotification`.
    Resign { window: Option<KeyWindow> },
    /// `didBecomeKeyNotification`.
    Become { window: Option<KeyWindow> },
    /// `willCloseNotification`.
    Closed { window: u64 },
    /// The run loop pass of a notice ends (the block `settleWhenThePassEnds` queued).
    Settle,
}

/// What the app does, in order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "window", rename_all = "camelCase")]
pub enum KeyEffect {
    /// `PointerHover.keyChanged(in:)`: the window's key targets update.
    KeyChanged(u64),
    /// `PointerHover.refresh(in:)`.
    Refresh(u64),
    /// Queue a `Settle` at the end of this run loop pass.
    ScheduleSettle,
}

/// `KeyWindowObserver`'s state (KeyWindowObserver.swift).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct KeyObserver {
    pub resigned: Option<u64>,
    pub resigned_home: Option<u64>,
    pub moved: Option<u64>,
    pub settles: bool,
    /// A page window → the window it was a child of when a key change last saw it with a parent.
    pub homes: BTreeMap<u64, u64>,
}

impl KeyObserver {
    /// Applies one notice; the effects come back in the order the Swift observer runs them.
    pub fn step(&mut self, event: KeyEvent) -> Vec<KeyEffect> {
        let mut out = Vec::new();
        match event {
            KeyEvent::Resign { window } => self.resign(window, &mut out),
            KeyEvent::Become { window } => self.become_key(window, &mut out),
            KeyEvent::Closed { window } => self.closed(window),
            KeyEvent::Settle => self.settle(&mut out),
        }
        out
    }

    fn resign(&mut self, window: Option<KeyWindow>, out: &mut Vec<KeyEffect>) {
        let Some(window) = window.filter(|w| !w.window.deallocating) else { return };
        let id = window.window.id;
        out.push(KeyEffect::KeyChanged(id));
        if let Some(earlier) = self.resigned
            && earlier != id
        {
            out.push(KeyEffect::Refresh(earlier));
        }
        self.resigned = Some(id);
        self.resigned_home = self.home(&window);
        self.settle_when_the_pass_ends(out);
    }

    fn become_key(&mut self, window: Option<KeyWindow>, out: &mut Vec<KeyEffect>) {
        if window.as_ref().is_some_and(|w| w.window.deallocating) {
            return;
        }
        let (old, old_home) = (self.resigned.take(), self.resigned_home.take());
        let Some(window) = window else { return };
        let id = window.window.id;
        out.push(KeyEffect::KeyChanged(id));
        let new_home = self.home(&window);
        if let Some(old) = old {
            if let Some(old_home) = old_home
                && Some(old_home) == new_home
            {
                return self.moved_inside(old_home, out);
            }
            out.push(KeyEffect::Refresh(old));
        }
        out.push(KeyEffect::Refresh(id));
    }

    fn moved_inside(&mut self, home: u64, out: &mut Vec<KeyEffect>) {
        if let Some(earlier) = self.moved
            && earlier != home
        {
            out.push(KeyEffect::Refresh(earlier));
        }
        self.moved = Some(home);
        self.settle_when_the_pass_ends(out);
    }

    fn settle_when_the_pass_ends(&mut self, out: &mut Vec<KeyEffect>) {
        if self.settles {
            return;
        }
        self.settles = true;
        out.push(KeyEffect::ScheduleSettle);
    }

    /// `home(of:)` (KeyWindowObserver.swift:131-150): a window is its own home; a page's is the
    /// first window up its parents that is not a page (4 parents at most), or with no parent the
    /// one a key change last saw it in.
    pub fn home(&mut self, window: &KeyWindow) -> Option<u64> {
        let id = window.window.id;
        if !window.window.is_page {
            return Some(id);
        }
        let Some(mut current) = window.parents.first().copied() else {
            return self.homes.get(&id).copied();
        };
        for index in 0..4 {
            if !current.is_page {
                if current.deallocating {
                    break;
                }
                self.homes.insert(id, current.id);
                return Some(current.id);
            }
            let Some(parent) = window.parents.get(index + 1).copied() else { break };
            current = parent;
        }
        self.homes.remove(&id);
        None
    }

    fn closed(&mut self, window: u64) {
        self.homes.remove(&window);
        self.homes.retain(|_, home| *home != window);
        if self.moved == Some(window) {
            self.moved = None;
        }
    }

    fn settle(&mut self, out: &mut Vec<KeyEffect>) {
        self.settles = false;
        let (lone, lone_home, family) =
            (self.resigned.take(), self.resigned_home.take(), self.moved.take());
        if let Some(family) = family {
            out.push(KeyEffect::Refresh(family));
        }
        if let Some(lone) = lone
            && (family.is_none() || lone_home != family)
        {
            out.push(KeyEffect::Refresh(lone));
        }
    }
}

// MARK: Ops

/// `window.pointerHovers` `HoverFacts` → `"no"` or `"ifTopmost"`. Typed: `cmux_design_pointer_hover_check`.
pub(super) fn op_hovers(request: &Value) -> OpResult {
    run(request, |f: HoverFacts| hover_check(&f))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StackWindow {
    number: i64,
    #[serde(default)]
    passes: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TopmostRequest {
    /// The windows under the pointer, front to back, as the window server answers.
    #[serde(default)]
    stack: Vec<StackWindow>,
    #[serde(default)]
    overlay_takes_mouse: bool,
    #[serde(default)]
    synthetic: bool,
    window_number: Option<i64>,
    #[serde(default)]
    pass_through: Vec<i64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TopmostReply {
    top: i64,
    is_topmost: Option<bool>,
}

/// `window.pointerTopmostWindow` `{stack, windowNumber?, overlayTakesMouse?, synthetic?,
/// passThrough?}` → `{top, isTopmost}` (`isTopmost` only with a window number).
pub(super) fn op_topmost_window(request: &Value) -> OpResult {
    run(request, |r: TopmostRequest| {
        let stack = &r.stack;
        let below = |number: i64| -> i64 {
            let next = if number == 0 {
                0
            } else {
                stack.iter().position(|w| w.number == number).map_or(stack.len(), |i| i + 1)
            };
            stack.get(next).map_or(0, |w| w.number)
        };
        let passes = |number: i64| stack.iter().any(|w| w.number == number && w.passes);
        let top = topmost_window(passes, below);
        let is_topmost = r
            .window_number
            .map(|n| is_topmost(r.overlay_takes_mouse, r.synthetic, top, n, &r.pass_through));
        TopmostReply { top, is_topmost }
    })
}

#[derive(Deserialize)]
struct CandidatesRequest {
    #[serde(default)]
    hovering: Vec<Target>,
    under: Option<Vec<Target>>,
}

/// `window.pointerCandidates` `{hovering, under?}` → target ids.
pub(super) fn op_candidates(request: &Value) -> OpResult {
    run(request, |r: CandidatesRequest| candidates(&r.hovering, r.under.as_deref()))
}

#[derive(Deserialize)]
struct KeyStepRequest {
    #[serde(default)]
    state: KeyObserver,
    event: KeyEvent,
}

#[derive(Serialize)]
struct KeyStepReply {
    state: KeyObserver,
    effects: Vec<KeyEffect>,
}

/// `window.keyObserverStep` `{state?, event}` → `{state, effects}`.
pub(super) fn op_key_observer_step(request: &Value) -> OpResult {
    run(request, |r: KeyStepRequest| {
        let mut state = r.state;
        let effects = state.step(r.event);
        KeyStepReply { state, effects }
    })
}
