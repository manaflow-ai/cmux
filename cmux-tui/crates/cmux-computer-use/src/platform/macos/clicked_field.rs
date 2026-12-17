//! The field a `type_text` without `element_id` types into when its window
//! is not its app's key window.
//!
//! Two agents each in their own window of one app (two browser windows)
//! click their field and type. Only one window can be key, so the app's
//! focused element is in the other agent's window. A background point click
//! on a text input is remembered for its window, and typing without an
//! element there goes to that input as if it were named. A web field in a
//! window that is not key takes the text as its value: keys would reach the
//! key window.

use std::sync::Mutex;

use super::ax::Ax;
use super::{MacDesktop, Target, actions, roles};
use crate::desktop::*;

/// The text input the last background point click landed on, and its window.
static CLICKED: Mutex<Option<(u32, Ax)>> = Mutex::new(None);

/// Where a type_text without element_id types.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Unnamed {
    /// The app's focused element, which is in the target window.
    Focused,
    /// The text input a background click in the target window landed on.
    Clicked,
    /// Whatever has the keys, through the key-window gate.
    Keys,
}

/// The app's focus in the target window wins; else the field last clicked there.
pub(super) fn unnamed(focused_in_window: bool, clicked_in_window: bool) -> Unnamed {
    match (focused_in_window, clicked_in_window) {
        (true, _) => Unnamed::Focused,
        (false, true) => Unnamed::Clicked,
        (false, false) => Unnamed::Keys,
    }
}

fn is_text(el: &Ax) -> bool {
    roles::is_text_input(&el.string("AXRole").unwrap_or_default())
}

fn in_window(el: &Ax, win: &Ax) -> bool {
    el.element("AXWindow").is_some_and(|w| w.same(win))
}

/// After a point click: the text input under a background click is kept as
/// its window's field (any other click forgets it).
pub(super) fn remember(d: &MacDesktop, t: &Target, at: Point, delivery: Delivery) {
    let window = if delivery == Delivery::Background { d.ax_window(t).ok() } else { None };
    let found = window.and_then(|(app, win)| {
        let el = app.element_at(at.x, at.y)?;
        (in_window(&el, &win) && is_text(&el)).then_some(el)
    });
    *CLICKED.lock().unwrap_or_else(|e| e.into_inner()) = found.map(|el| (t.window.id, el));
}

fn clicked_in(d: &MacDesktop, t: &Target) -> Option<Ax> {
    let kept = CLICKED.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let (_, el) = kept.filter(|(w, _)| *w == t.window.id)?;
    let (_, win) = d.ax_window(t).ok()?;
    (in_window(&el, &win) && is_text(&el)).then_some(el)
}

/// The element a type_text without element_id types into, and whether it is
/// typed into as if named (focused first, or written as a web field's value).
pub(super) fn unnamed_target(d: &MacDesktop, t: &Target) -> (Option<Ax>, bool) {
    let focused = d.focused_in(t);
    let clicked = if focused.is_none() { clicked_in(d, t) } else { None };
    match unnamed(focused.is_some(), clicked.is_some()) {
        Unnamed::Focused => (focused, false),
        Unnamed::Clicked => (clicked, true),
        Unnamed::Keys => (None, false),
    }
}

/// The key route for a named element; when keys cannot reach its window
/// (another window of the app is key), a web field takes the text as its
/// value instead: `Some` is that write's outcome.
pub(super) fn route_or_value(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    text: &str,
    delivery: Delivery,
) -> DResult<Option<ActionOutcome>> {
    let routed = d.key_route(t, delivery);
    if delivery == Delivery::Background
        && matches!(routed, Err(DesktopError::Unsupported(_)))
        && actions::in_web_area(el) == roles::Web::In
        && let Ok(field) = actions::web_value_eligible(t, el, text)
    {
        return actions::web_value_write(d, t, el, text, &field).map(Some);
    }
    routed.map(|_| None)
}

#[cfg(test)]
mod tests {
    use super::{Unnamed, unnamed};

    #[test]
    fn unnamed_typing_goes_to_the_field_clicked_in_a_non_key_window() {
        assert_eq!(unnamed(true, true), Unnamed::Focused);
        assert_eq!(unnamed(true, false), Unnamed::Focused);
        assert_eq!(unnamed(false, true), Unnamed::Clicked);
        assert_eq!(unnamed(false, false), Unnamed::Keys);
    }
}
