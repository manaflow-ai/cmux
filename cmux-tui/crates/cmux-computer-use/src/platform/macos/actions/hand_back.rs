//! Posting under the app's lock and handing the window back.

#[allow(unused_imports)]
use super::*;

/// Characters per chunk of background typing: the lock is held per chunk.
pub(super) const TYPE_CHUNK: usize = 16;

/// Posts `post` on `route`: a process route only while the app is not
/// primed (under its lock; [`super::super::activation::post_unprimed`]), the
/// system-wide route at once.
pub(super) fn unprimed(
    route: Route,
    post: impl FnOnce(&super::super::activation::Posting) -> DResult<()>,
) -> DResult<()> {
    super::super::activation::post_unprimed(route, post).unwrap_or_else(|| {
        Err(DesktopError::Unsupported(super::super::activation::PRIMED_KEYS_REFUSAL.into()))
    })
}

/// Runs an action that may open a key-in-app scope: the hand-back flag is
/// cleared first (no earlier call's failure leaks in) and a failure during
/// the action is added to its result or refusal, once.
pub(in crate::platform::macos) fn reporting_hand_back(
    action: impl FnOnce() -> DResult<ActionOutcome>,
) -> DResult<ActionOutcome> {
    super::super::activation::take_hand_back_failed();
    with_hand_back_flag(action())
}

/// Adds a failed hand-back to an action's result or refusal, however the
/// scope ended (an explicit end or a drop on an early return).
pub(super) fn with_hand_back_flag(res: DResult<ActionOutcome>) -> DResult<ActionOutcome> {
    if !super::super::activation::take_hand_back_failed() {
        return res;
    }
    let note = super::super::activation::HAND_BACK_FAILED;
    match res {
        Ok(mut out) => {
            super::super::activation::append_note(&mut out.note, note);
            Ok(out)
        }
        Err(DesktopError::Unsupported(m)) if !m.contains(note) => {
            Err(DesktopError::Unsupported(with_notes(m, note)))
        }
        Err(DesktopError::Failed(m)) if !m.contains(note) => {
            Err(DesktopError::Failed(with_notes(m, note)))
        }
        // Their message is built around the target or element id: the note
        // goes after the whole message, not into the id.
        Err(e @ (DesktopError::TargetNotFound(_) | DesktopError::StaleElement(_))) => {
            Err(DesktopError::Failed(with_notes(e.to_string(), note)))
        }
        other => other,
    }
}

/// A refusal inside a key-in-app scope: the scope ends first (the app is
/// handed back), and a failed hand-back is said in the message.
pub(super) fn scope_refusal(
    key: Option<super::super::activation::KeyInApp<'static>>,
    why: &str,
) -> DesktopError {
    with_hand_back(DesktopError::Unsupported(why.into()), key)
}

/// Ends the scope, if one is open, and adds a failed hand-back to `err`.
pub(super) fn with_hand_back(
    err: DesktopError,
    key: Option<super::super::activation::KeyInApp<'static>>,
) -> DesktopError {
    let failed = key.is_some_and(|k| k.end() == super::super::activation::Ended::HandBackFailed);
    if !failed {
        return err;
    }
    let add = |m: String| with_notes(m, super::super::activation::HAND_BACK_FAILED);
    match err {
        DesktopError::Unsupported(m) => DesktopError::Unsupported(add(m)),
        DesktopError::Failed(m) => DesktopError::Failed(add(m)),
        e @ (DesktopError::TargetNotFound(_) | DesktopError::StaleElement(_)) => {
            DesktopError::Failed(add(e.to_string()))
        }
        other => other,
    }
}

/// `message` with `notes` after it, when there are any.
pub(super) fn with_notes(message: String, notes: &str) -> String {
    if notes.is_empty() { message } else { format!("{message} ({notes})") }
}

/// Whether the chord is a Services shortcut (read from the pasteboard
/// server's list; unread counts as one): never primed.
pub(super) fn chord_is_service(code: u16, flags: u64) -> bool {
    match workspace::service_shortcuts() {
        Some(list) => keymap::is_service_shortcut(code, flags, &list),
        None => true,
    }
}

/// Why a disabled menu item must not be made available through the
/// key-in-app scope, if it must not: it runs a Service or another launch
/// list item, or it opens or reveals documents or apps (File > Open runs
/// whatever app the document names, which the item's title does not show).
/// Read from the item's own place and key equivalent, with AppKit's
/// localized titles.
pub(super) fn prime_block_of(
    item: &Ax,
    scope: Option<&super::super::activation::KeyInApp<'static>>,
) -> Option<&'static str> {
    // Short reads; the item keeps the timeout it had (short inside a scope).
    let restore = if scope.is_some() {
        super::super::activation::AX_TIMEOUT_IN_SCOPE
    } else {
        super::super::ax::MESSAGE_TIMEOUT_SECONDS
    };
    let _short = item.timeout_until_drop(super::super::activation::AX_TIMEOUT_IN_SCOPE, restore);
    let live = || scope.is_none_or(|k| k.live());
    // The item's place: its menu items' titles up to the menu bar, read one
    // parent at a time with the short timeout.
    let mut node = item.element("AXParent");
    let parents = std::iter::from_fn(|| {
        let n = node.take()?;
        n.set_timeout(super::super::activation::AX_TIMEOUT_IN_SCOPE);
        let role = n.attr("AXRole").ok().flatten().and_then(|v| v.as_string());
        let title = n.attr("AXTitle").map(|t| t.and_then(|t| t.as_string())).map_err(|_| ());
        node = n.element("AXParent");
        Some(roles::MenuNode { role, title })
    });
    let ancestors = roles::menu_place(parents, &live);
    // Unreadable title or key equivalent: None (blocked).
    let title =
        item.attr("AXTitle").ok().map(|t| t.and_then(|t| t.as_string()).unwrap_or_default());
    let number = |name: &str| -> Result<Option<i64>, ()> {
        item.attr(name).map(|v| v.and_then(|v| v.as_f64()).map(|v| v as i64)).map_err(|_| ())
    };
    let opens_by_key = (|| {
        let cmd_char = item.attr("AXMenuItemCmdChar").ok()?.and_then(|v| v.as_string());
        let key = keymap::menu_item_key(
            cmd_char.as_deref(),
            number("AXMenuItemCmdVirtualKey").ok()?,
            number("AXMenuItemCmdGlyph").ok()?,
        );
        let mods = number("AXMenuItemCmdModifiers").ok()?.unwrap_or(0);
        Some(roles::is_open_key_equivalent(&key, mods))
    })();
    roles::prime_block(
        title.as_deref(),
        ancestors.as_deref(),
        opens_by_key,
        workspace::launch_submenu_titles(),
        workspace::open_item_titles(),
    )
}

/// Whether the target's app reports the target window as its focused
/// window (the key-in-app scope landed there), with a short AX timeout.
pub(super) fn focused_on_target(t: &Target) -> bool {
    let Some(app) = Ax::application(t.window.pid) else { return false };
    app.set_timeout(super::super::activation::AX_TIMEOUT_IN_SCOPE);
    app.element("AXFocusedWindow").and_then(|w| w.window_id()) == Some(t.window.id)
}

/// The outcome of an AXPress on a menu item: an error the item did not take
/// is an error; a timeout or cannot-complete may come back after the item
/// ran (a dialog or menu it opened), so it is delivered with a note.
pub(super) fn press_outcome(
    res: Result<(), super::super::sys::AXError>,
    route: &str,
) -> DResult<ActionOutcome> {
    match res {
        Ok(()) => Ok(ActionOutcome::delivered(route)),
        Err(e) if roles::press_error_falls_back(e) => Err(ax_error(e, "press the menu item")),
        Err(_) => {
            let mut out = ActionOutcome::delivered(route);
            out.note = "the app did not answer the press in time; it may have run (a dialog or menu it opened would hold it)".into();
            Ok(out)
        }
    }
}
