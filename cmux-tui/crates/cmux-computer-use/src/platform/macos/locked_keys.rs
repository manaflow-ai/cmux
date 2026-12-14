//! Key routing when the AX answer is missing: the locked-screen route
//! and the refusal when which window has the keys cannot be read.

use super::Target;
use super::input::Route;
use crate::desktop::*;

/// Whether this login session's screen is locked.
pub(super) fn locked() -> bool {
    crate::locked::session_screen_locked()
}

/// The key route on a locked screen, where the AX tree is empty but the
/// window server still lists the app's windows and keys posted to its
/// process land ([`locked_keys_reach_target`]).
pub(super) fn locked_key_route(t: &Target) -> DResult<Route> {
    let windows: Vec<ServerWindow> = super::cgwindows::all()
        .into_iter()
        .filter(|w| w.pid == t.window.pid)
        .map(|w| ServerWindow { id: w.id, layer: w.layer, on_screen: w.on_screen, alpha: w.alpha })
        .collect();
    if locked_keys_reach_target(t.window.id, &windows) {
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

/// One of the app's windows as the window server lists it, for
/// [`locked_keys_reach_target`].
#[derive(Clone, Copy, Debug)]
pub(super) struct ServerWindow {
    pub id: u32,
    pub layer: i64,
    pub on_screen: bool,
    pub alpha: f64,
}

/// While the screen is locked, the app's accessibility tree is empty
/// (macOS 26, cmux-ci steps 78eda65e and 20946f7a), so which window has its
/// keys cannot be read; keys posted to its process still land. They are sent
/// only when the target is the app's one visible window among its normal,
/// floating, modal and utility windows (layers 0 to 19), so no sheet, alert
/// or panel of the app could take them instead. Menu-bar extras (layer 25)
/// take no posted keys and are not counted.
pub(super) fn locked_keys_reach_target(target: u32, app_windows: &[ServerWindow]) -> bool {
    let visible: Vec<&ServerWindow> = app_windows
        .iter()
        .filter(|w| w.on_screen && w.alpha > 0.0 && (0..20).contains(&w.layer))
        .collect();
    visible.len() == 1 && visible[0].id == target && visible[0].layer == 0
}

/// How a press is aimed right before its post ([`super::roles::Aiming`]),
/// with the screen's lock read too. On a locked screen the front-app
/// readings name the lock screen (or nothing), and an unaddressed press
/// reached no window (cmux-ci step bbc84147, macOS 26: a locked click at
/// TextEdit's first line moved no caret, and the text typed after it went
/// where the caret already was). The reason a background press is
/// unaddressed (it orders the target's window over the person's) does not
/// hold while the screen is locked: nothing of theirs is on screen to
/// cover. So a locked press names its window.
pub(super) fn press_aiming_now(
    locked: bool,
    active: Option<i32>,
    keyboard: Option<i32>,
    target: i32,
) -> super::roles::Aiming {
    if locked {
        super::roles::Aiming::Addressed
    } else {
        super::roles::press_aiming(active, keyboard, target)
    }
}

#[cfg(test)]
#[path = "locked_keys_tests.rs"]
mod tests;
