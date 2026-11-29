//! Key routing when the AX answer is missing: the locked-screen route
//! and the refusal when which window has the keys cannot be read.

use super::input::Route;
use super::{Target, roles};
use crate::desktop::*;

/// Whether this login session's screen is locked.
pub(super) fn locked() -> bool {
    crate::locked::session_screen_locked()
}

/// The key route on a locked screen, where the AX tree is empty but the
/// window server still lists the app's windows and keys posted to its
/// process land ([`roles::locked_keys_reach_target`]).
pub(super) fn locked_key_route(t: &Target) -> DResult<Route> {
    let windows: Vec<roles::ServerWindow> = super::cgwindows::all()
        .into_iter()
        .filter(|w| w.pid == t.window.pid)
        .map(|w| roles::ServerWindow {
            id: w.id,
            layer: w.layer,
            on_screen: w.on_screen,
            alpha: w.alpha,
        })
        .collect();
    if roles::locked_keys_reach_target(t.window.id, &windows) {
        return Ok(Route::Pid { pid: t.window.pid, window: t.window.id });
    }
    Err(DesktopError::Unsupported(format!(
        "this Mac is locked, so the app's key window cannot be read, and window {} is not the app's only visible window: keys sent to the app could reach another of its windows. Ask the person to unlock the Mac, or close the app's other windows",
        t.window.id
    )))
}

/// The refusal when which window of the app has the keys cannot be read.
pub(super) fn focus_unread(t: &Target) -> DesktopError {
    DesktopError::Unsupported(format!(
        "{FOCUS_UNREAD} for over a second, so no keys were sent to window {}; take a screenshot of the app, or use set_value or perform_action",
        t.window.id
    ))
}

/// The start of [`focus_unread`]'s text, which `MacDesktop::key_route` reads again on.
pub(super) const FOCUS_UNREAD: &str = "which window of the app has the keys did not answer";
