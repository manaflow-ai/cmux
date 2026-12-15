//! Where a desktop overlay's cursor panel goes in the window server's
//! z-order for a tip on screen, platform-free so it is tested on every host.
//! The macOS worker's overlay (`platform/macos/overlay.rs`) places its panel
//! with it on every glide frame and every resting re-check.

use crate::desktop::{Point, Rect};

/// One window of the on-screen list, front to back (`cgwindows::on_screen()`
/// on macOS).
pub trait StackedWindow {
    fn id(&self) -> u32;
    fn pid(&self) -> i32;
    fn layer(&self) -> i64;
    fn frame(&self) -> Rect;
    fn alpha(&self) -> f64;
}

/// Where the cursor panel belongs in the window server's z-order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placement {
    /// Target window is off-screen (minimized, hidden, another Space), covered at `tip`
    /// by another app's window in front of it (such as cmux), or a resting tip is no
    /// longer over it: hide the panel.
    Hidden,
    /// Place the panel at `level`, immediately above `window_id` (the target window, or
    /// the target app's menu or popup under the tip), so windows in front of it
    /// naturally cover the cursor.
    AboveWindow { window_id: u32, level: i64 },
    /// No target window (display-level action or explicit Show Cursor spotlight): float on top.
    AlwaysOnTop,
}

/// A usable window contains the tip in its current bounds. Half-open bounds
/// match the window's pixel extent.
pub fn contains_tip(w: &impl StackedWindow, tip: Point) -> bool {
    let frame = w.frame();
    w.alpha() > 0.0
        && frame.width >= 2.0
        && frame.height >= 2.0
        && tip.x >= frame.x
        && tip.x < frame.x + frame.width
        && tip.y >= frame.y
        && tip.y < frame.y + frame.height
}

/// The window an action at `tip` lands on: the frontmost visible window under
/// it in `on_screen` (front to back), excluding this process's own panel.
pub fn window_at<W: StackedWindow>(tip: Point, on_screen: &[W], own_pid: i32) -> Option<u32> {
    on_screen.iter().find(|w| w.pid() != own_pid && contains_tip(*w, tip)).map(|w| w.id())
}

/// Decides whether and at what z-order to show the cursor at `tip`, given
/// `on_screen` windows ordered front to back.
///
/// The frontmost window under the tip decides: the target app's own menu or
/// popup above the target's layer carries the cursor above it (the agent is
/// choosing in it); another app's window at the target's layer or above
/// covers it. A tip over no window in front shows right above the target.
///
/// A `gliding` tip is on its way to the point the agent acts at: it starts
/// where the person's pointer or the last action was, often outside the
/// target window, and shows above the target the whole way. Only a resting
/// tip must be over the target (or its menu), so a cursor whose window moved
/// or shrank away from it hides (#83301) without hiding every glide into the
/// window (#84379).
pub fn placement_for<W: StackedWindow>(
    tip: Point,
    window_id: Option<u32>,
    on_screen: &[W],
    own_pid: i32,
    gliding: bool,
) -> Placement {
    let Some(wid) = window_id else {
        return Placement::AlwaysOnTop;
    };
    let Some((idx, target)) = on_screen.iter().enumerate().find(|(_, w)| w.id() == wid) else {
        return Placement::Hidden;
    };
    for w in &on_screen[..idx] {
        if w.pid() == own_pid || !contains_tip(w, tip) {
            continue;
        }
        if w.pid() == target.pid() && w.layer() > target.layer() {
            return Placement::AboveWindow { window_id: w.id(), level: w.layer() };
        }
        if w.layer() >= target.layer() {
            return Placement::Hidden;
        }
    }
    if gliding || contains_tip(target, tip) {
        Placement::AboveWindow { window_id: wid, level: target.layer() }
    } else {
        Placement::Hidden
    }
}

#[cfg(test)]
#[path = "cursor_placement_tests.rs"]
mod tests;
