//! The C ABI the app's stage-0 window calls (include/cmux_launch_shell.h): one plan read before
//! the window is made, one disposition per input event while it is up, and whether each held one
//! is replayed at the swap.
use std::ffi::{CStr, c_char};
use std::path::Path;

use crate::plan::{front_saved_window, plan_front, prior_state};
use crate::{Appearance, Display, Frame, InputKind, Now, Reason, input_disposition};

const STACK_DISPLAYS: usize = 8;

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CmuxLaunchShellDisplay {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub scale: f64,
}

#[repr(C)]
pub struct CmuxLaunchShellNow {
    /// NUL-terminated UTF-8: the running app's build.
    pub build: *const c_char,
    /// 0 light, 1 dark: the system's appearance now.
    pub appearance: u8,
    pub displays: *const CmuxLaunchShellDisplay,
    pub display_count: usize,
    /// NUL-terminated UTF-8: the app's Application Support folder, where an earlier run left
    /// `launch-times.jsonl` (read only when there is no record).
    pub support_dir: *const c_char,
    /// NUL-terminated UTF-8 or null: the user's `Library/Application Support` and the daemon
    /// session name, for the registry id this home last saw live (cmux-window-rules
    /// `launch::current_registry_id`). Null: unknown, so no session check.
    pub app_support: *const c_char,
    pub daemon_session: *const c_char,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CmuxLaunchShellPlan {
    pub frame_x: f64,
    pub frame_y: f64,
    pub frame_width: f64,
    pub frame_height: f64,
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    pub appearance: u8,
    /// `Reason`: 0 image, 1 fresh install, 2 no windows, 3 build, 4 layout, 5 scale,
    /// 6 appearance, 7 image unreadable, 8 image size, 9 full screen, 10 upgrade,
    /// 11 another session's windows.
    pub reason: u8,
    pub shows_window: bool,
    /// Nothing of the record is restored: the app's default frame.
    pub uses_default_frame: bool,
    /// The bare launch's content (Home); otherwise the plain shell when there is no image.
    pub shows_bare: bool,
    /// The real window takes `frame_*` before its first commit even with no stage-0 window
    /// (`Reason::pins_frame`, and the record names a window).
    pub pins_frame: bool,
    pub window_id: [c_char; 129],
    /// Absolute; empty unless `reason` is 0.
    pub image_path: [c_char; 1025],
}

impl Default for CmuxLaunchShellPlan {
    fn default() -> Self {
        Self {
            frame_x: 0.0,
            frame_y: 0.0,
            frame_width: 0.0,
            frame_height: 0.0,
            background_rgba: [0; 4],
            bar_rgba: [0; 4],
            appearance: 0,
            reason: Reason::Upgrade as u8,
            shows_window: false,
            uses_default_frame: false,
            shows_bare: false,
            pins_frame: false,
            window_id: [0; 129],
            image_path: [0; 1025],
        }
    }
}

unsafe fn c_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { unsafe { CStr::from_ptr(p) }.to_str().ok() }
}

fn copy_c(dst: &mut [c_char], s: &str) -> bool {
    if s.len() >= dst.len() || s.contains('\0') {
        return false;
    }
    for (d, b) in dst.iter_mut().zip(s.bytes()) {
        *d = b as c_char;
    }
    if let Some(nul) = dst.get_mut(s.len()) {
        *nul = 0;
    }
    true
}

pub(crate) unsafe fn with_displays<R>(
    displays: *const CmuxLaunchShellDisplay,
    count: usize,
    f: impl FnOnce(&[Display]) -> R,
) -> R {
    if displays.is_null() || count == 0 {
        return f(&[]);
    }
    // SAFETY: caller guarantees `displays` is valid for `count` reads.
    let raw = unsafe { std::slice::from_raw_parts(displays, count) };
    let to_display = |d: &CmuxLaunchShellDisplay| Display {
        frame: Frame { x: d.x, y: d.y, width: d.width, height: d.height },
        scale: d.scale,
    };
    if count <= STACK_DISPLAYS {
        let mut stack =
            [Display { frame: Frame { x: 0.0, y: 0.0, width: 0.0, height: 0.0 }, scale: 0.0 };
                STACK_DISPLAYS];
        for (dst, src) in stack.iter_mut().zip(raw.iter()) {
            *dst = to_display(src);
        }
        return f(stack.get(..count).unwrap_or(&[]));
    }
    let heap: Vec<Display> = raw.iter().map(to_display).collect();
    f(&heap)
}

/// Fills `out` with stage 0's plan from the launch record at `record_path` and the image store
/// at `image_dir` (absolute). False only for a null `out` or `now`, or a missing or non-UTF-8
/// argument (then `out` makes no window); a missing or unreadable record is a plan (reason 1 or
/// 10), not a failure. A window whose id or image path does not fit its field makes no window.
///
/// # Safety
/// `record_path`, `image_dir`, `now.build` and `now.support_dir` are null or NUL-terminated
/// strings; `now.displays` is valid for reads of `now.display_count` displays (or null with a
/// count of 0); `out` is null or valid for writes of one `CmuxLaunchShellPlan`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_shell_plan(
    record_path: *const c_char,
    image_dir: *const c_char,
    now: *const CmuxLaunchShellNow,
    out: *mut CmuxLaunchShellPlan,
) -> bool {
    if out.is_null() {
        return false;
    }
    // Cleared before any other check, so every failed call leaves a plan that makes no window,
    // even when the caller reuses one that did.
    let o = unsafe { &mut *out };
    *o = CmuxLaunchShellPlan::default();
    if now.is_null() {
        return false;
    }
    let now = unsafe { &*now };
    let (Some(build), Some(support_dir), Some(record_path), Some(image_dir)) = (
        unsafe { c_str(now.build) },
        unsafe { c_str(now.support_dir) },
        unsafe { c_str(record_path) },
        unsafe { c_str(image_dir) },
    ) else {
        return false;
    };
    // One small file read, the same reader the launch snapshot's check uses.
    let registry_id =
        match (unsafe { c_str(now.app_support) }, unsafe { c_str(now.daemon_session) }) {
            (Some(app_support), Some(session)) => {
                cmux_window_rules::launch::current_registry_id(Path::new(app_support), session)
            }
            _ => None,
        };
    let appearance = Appearance::from_u8(now.appearance);
    unsafe {
        with_displays(now.displays, now.display_count, |displays| {
            let now = Now { build, appearance, displays, registry_id: registry_id.as_deref() };
            fill(o, record_path, image_dir, support_dir, &now);
        });
    }
    true
}

fn fill(
    o: &mut CmuxLaunchShellPlan,
    record_path: &str,
    image_dir: &str,
    support_dir: &str,
    now: &Now<'_>,
) {
    let front = cmux_launch_record::LaunchRecord::read(record_path).map(|r| front_saved_window(&r));
    let prior = front.is_none() && prior_state(Path::new(support_dir));
    let plan = plan_front(front, prior, Path::new(image_dir), now);
    if let Some(w) = &plan.window {
        if !copy_c(&mut o.window_id, &w.id) {
            return;
        }
        (o.frame_x, o.frame_y, o.frame_width, o.frame_height) =
            (w.frame.x, w.frame.y, w.frame.width, w.frame.height);
        (o.background_rgba, o.bar_rgba, o.appearance) =
            (w.background_rgba, w.bar_rgba, w.appearance as u8);
    }
    let mut reason = plan.reason;
    if let Some(path) = &plan.image
        && !path.to_str().is_some_and(|p| copy_c(&mut o.image_path, p))
    {
        if let Some(first) = o.image_path.first_mut() {
            *first = 0;
        }
        reason = Reason::ImageUnreadable;
    }
    o.reason = reason as u8;
    o.shows_window = reason.shows_window();
    o.uses_default_frame = reason.uses_default_frame();
    o.shows_bare = reason.shows_bare();
    o.pins_frame = plan.window.is_some() && reason.pins_frame();
}

/// What the stage-0 window does with an event of `kind` (`InputKind`) when `held` events are held:
/// 0 pass to AppKit, 1 hold, 2 hold and swap now.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_launch_shell_input_disposition(kind: u8, held: usize) -> u8 {
    input_disposition(InputKind::from_u8(kind), held) as u8
}

/// Whether a held event of `kind` is replayed to the real window at the swap: keys always;
/// buttons, drags and scrolls only over the saved image (`showed_image`) when the real window drew
/// the same place (`mismatch` false).
#[unsafe(no_mangle)]
pub extern "C" fn cmux_launch_shell_replays(kind: u8, showed_image: bool, mismatch: bool) -> bool {
    crate::replays(InputKind::from_u8(kind), showed_image, mismatch)
}

/// A rectangle in screen points (AppKit's coordinates).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct CmuxLaunchShellRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<CmuxLaunchShellRect> for Frame {
    fn from(r: CmuxLaunchShellRect) -> Self {
        Frame { x: r.x, y: r.y, width: r.width, height: r.height }
    }
}

impl From<Frame> for CmuxLaunchShellRect {
    fn from(f: Frame) -> Self {
        Self { x: f.x, y: f.y, width: f.width, height: f.height }
    }
}

unsafe fn with_screens<R>(
    visible: *const CmuxLaunchShellRect,
    count: usize,
    f: impl FnOnce(&[Frame]) -> R,
) -> R {
    if visible.is_null() || count == 0 {
        return f(&[]);
    }
    // SAFETY: the caller passes `count` rects at `visible`.
    let raw = unsafe { std::slice::from_raw_parts(visible, count) };
    if count <= STACK_DISPLAYS {
        let mut stack = [Frame { x: 0.0, y: 0.0, width: 0.0, height: 0.0 }; STACK_DISPLAYS];
        for (dst, src) in stack.iter_mut().zip(raw.iter()) {
            *dst = Frame::from(*src);
        }
        return f(stack.get(..count).unwrap_or(&[]));
    }
    let heap: Vec<Frame> = raw.iter().map(|r| Frame::from(*r)).collect();
    f(&heap)
}

/// `crate::placement::restored_frame`: `visible` is each display's visible frame, main first;
/// `saved` the index of the saved display among them, or -1.
///
/// # Safety
/// `visible` points at `count` rects (or is null with `count` 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_shell_restored_frame(
    frame: CmuxLaunchShellRect,
    visible: *const CmuxLaunchShellRect,
    count: usize,
    saved: isize,
    display_gone: bool,
) -> CmuxLaunchShellRect {
    let saved = usize::try_from(saved).ok();
    let frame = frame.into();
    unsafe {
        with_screens(visible, count, |screens| {
            crate::placement::restored_frame(&frame, screens, saved, display_gone).into()
        })
    }
}

/// `crate::placement::keeps_shown_frame`: a launch window already on screen at `shown` stays
/// there rather than move to `target`.
///
/// # Safety
/// `visible` points at `count` rects (or is null with `count` 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_shell_keeps_shown_frame(
    shown: CmuxLaunchShellRect,
    target: CmuxLaunchShellRect,
    visible: *const CmuxLaunchShellRect,
    count: usize,
) -> bool {
    let shown = shown.into();
    let target = target.into();
    unsafe {
        with_screens(visible, count, |screens| {
            crate::placement::keeps_shown_frame(&shown, &target, screens)
        })
    }
}

/// `crate::placement::can_grab_title_bar`: the title bar of `frame` shows enough of itself on
/// `visible` to drag.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_launch_shell_can_grab_title_bar(
    frame: CmuxLaunchShellRect,
    visible: CmuxLaunchShellRect,
) -> bool {
    crate::placement::can_grab_title_bar(&frame.into(), &visible.into())
}

#[cfg(test)]
#[path = "ffi_tests.rs"]
mod tests;
