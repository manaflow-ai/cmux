//! The C ABI of cmux-motion's terminal selection rule for the macOS app
//! (`include/cmux_motion_ffi.h`, the "Terminal selection" functions; Swift
//! module `CCmuxMotionFFI`): Option-drag selects text while a program has the
//! mouse, and the first plain drag a program takes shows a hint once
//! (`cmux_motion::terminal_selection`). The app's `TerminalSurfaceView` keeps
//! one `CmuxTerminalSelection` per view, converts the event's keys to the
//! `KEY_*` bits (Command 1, Shift 2, Option 4, Control 8, Fn 16), asks
//! whether the program has the mouse, draws the hint and runs its timer; the
//! rule lives once, in cmux-motion.
//!
//! Per pointer event, in process, no allocation and no JSON. These functions
//! only check pointers; none panics on any input.

use std::panic::{AssertUnwindSafe, catch_unwind};

use cmux_motion::terminal_selection::CmuxTerminalSelection;

/// Whether a left press with `keys` needs to know if the program has the
/// mouse: Option alone, or no key while the hint has yet to show. False for a
/// null `state`.
///
/// # Safety
/// `state` is null or points to a readable `CmuxTerminalSelection`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_terminal_selection_press_asks_capture(
    state: *const CmuxTerminalSelection,
    keys: u32,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `state` is null or readable per the contract above.
        unsafe { state.as_ref() }.is_some_and(|s| s.press_asks_capture(keys))
    }))
    .unwrap_or(false)
}

/// A left press with `keys`; `captured` is whether the program has the mouse.
/// Updates `state` and returns the keys Ghostty gets with the press (`keys`
/// for a null `state`).
///
/// # Safety
/// `state` is null or points to a writable `CmuxTerminalSelection`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_terminal_selection_press(
    state: *mut CmuxTerminalSelection,
    keys: u32,
    captured: bool,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `state` is null or writable per the contract above.
        match unsafe { state.as_mut() } {
            Some(s) => s.press(keys, captured),
            None => keys,
        }
    }))
    .unwrap_or(keys)
}

/// The keys Ghostty gets with a drag or the release of the press held now
/// (`keys` for a null `state`).
///
/// # Safety
/// `state` is null or points to a readable `CmuxTerminalSelection`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_terminal_selection_following(
    state: *const CmuxTerminalSelection,
    keys: u32,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `state` is null or readable per the contract above.
        unsafe { state.as_ref() }.map_or(keys, |s| s.following(keys))
    }))
    .unwrap_or(keys)
}

/// A drag of the left press. True once per terminal, when the app shows the
/// hint. False for a null `state`.
///
/// # Safety
/// `state` is null or points to a writable `CmuxTerminalSelection`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_terminal_selection_dragged(
    state: *mut CmuxTerminalSelection,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `state` is null or writable per the contract above.
        unsafe { state.as_mut() }.is_some_and(|s| s.dragged())
    }))
    .unwrap_or(false)
}

/// The left button's release, after its keys went out. Does nothing for a
/// null `state`.
///
/// # Safety
/// `state` is null or points to a writable `CmuxTerminalSelection`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_terminal_selection_released(state: *mut CmuxTerminalSelection) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `state` is null or writable per the contract above.
        if let Some(s) = unsafe { state.as_mut() } {
            s.released();
        }
    }));
}

#[cfg(test)]
#[path = "terminal_selection_tests.rs"]
mod tests;
