//! The C ABI of the relaunch cover (include/cmux_launch_shell.h): the old process writes the
//! manifest at quit, the new process takes it once, plans, and keeps one `Reveal` per launch.
//! Plans and steps cross as JSON (a handful per launch, never on a hot path); the app frees every
//! returned string with `cmux_relaunch_cover_string_free`.
use std::ffi::{CStr, CString, c_char};
use std::path::Path;

use serde::Deserialize;

use crate::ffi::{CmuxLaunchShellDisplay, with_displays};
use crate::relaunch_cover::{
    CoverManifest, CoverNow, CoverReason, CoverSurface, Rect, Reveal, RevealStep, SwapStyle,
    clear_images, cover_plan, take, write,
};

unsafe fn c_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { unsafe { CStr::from_ptr(p) }.to_str().ok() }
}

fn c_string_bytes(bytes: Vec<u8>) -> *mut c_char {
    CString::new(bytes).map_or(std::ptr::null_mut(), CString::into_raw)
}

fn steps_json(steps: &[RevealStep]) -> *mut c_char {
    if steps.is_empty() {
        return CString::new("[]").map_or(std::ptr::null_mut(), CString::into_raw);
    }
    let mut bytes = Vec::with_capacity(steps.len().saturating_mul(64).saturating_add(3));
    if serde_json::to_writer(&mut bytes, steps).is_err() {
        return CString::new("[]").map_or(std::ptr::null_mut(), CString::into_raw);
    }
    c_string_bytes(bytes)
}

/// Frees a string this module returned. Null does nothing.
///
/// # Safety
/// `s` is null or a pointer a `cmux_relaunch_cover_*` function returned, not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

/// Writes `manifest_json` (a `CoverManifest`) into `dir` atomically, after the app wrote the
/// pictures there. False when it is not a well-formed manifest or the write failed.
///
/// # Safety
/// Both arguments are null or NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_write(
    dir: *const c_char,
    manifest_json: *const c_char,
) -> bool {
    let (Some(dir), Some(json)) = (unsafe { c_str(dir) }, unsafe { c_str(manifest_json) }) else {
        return false;
    };
    CoverManifest::from_json(json).is_some_and(|m| write(Path::new(dir), &m).is_ok())
}

/// Takes the manifest in `dir` (it is removed whatever it held) and returns the plan as JSON
/// (`CoverPlan`: `reason`, `failed_window`, `windows` front first). `restoring_json` is a JSON
/// array of the window ids this launch opens. When the plan does not show, the pictures are
/// removed at once; when it shows, the app calls `cmux_relaunch_cover_clear` once every cover is
/// gone. Null only for a null or non-UTF-8 argument.
///
/// # Safety
/// `dir` and `restoring_json` are null or NUL-terminated strings; `displays` is valid for reads
/// of `display_count` displays (or null with a count of 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_take_plan(
    dir: *const c_char,
    now_ms: u64,
    max_age_ms: u64,
    displays: *const CmuxLaunchShellDisplay,
    display_count: usize,
    restoring_json: *const c_char,
) -> *mut c_char {
    let (Some(dir), Some(restoring)) = (unsafe { c_str(dir) }, unsafe { c_str(restoring_json) })
    else {
        return std::ptr::null_mut();
    };
    let restoring_owned: Vec<String> = serde_json::from_str(restoring).unwrap_or_default();
    let dir = Path::new(dir);
    let manifest = take(dir);
    let plan = unsafe {
        with_displays(displays, display_count, |displays| {
            if restoring_owned.len() <= 8 {
                let mut stack = [""; 8];
                for (dst, src) in stack.iter_mut().zip(restoring_owned.iter()) {
                    *dst = src.as_str();
                }
                let restoring = stack.get(..restoring_owned.len()).unwrap_or(&[]);
                let now = CoverNow { now_ms, max_age_ms, displays, restoring };
                cover_plan(manifest.as_ref(), dir, &now)
            } else {
                let restoring: Vec<&str> = restoring_owned.iter().map(String::as_str).collect();
                let now = CoverNow { now_ms, max_age_ms, displays, restoring: &restoring };
                cover_plan(manifest.as_ref(), dir, &now)
            }
        })
    };
    if plan.reason != CoverReason::Show
        && let Some(m) = &manifest
    {
        clear_images(dir, m);
    }
    let mut bytes = Vec::with_capacity(plan.windows.len().saturating_mul(256).saturating_add(64));
    let _ = serde_json::to_writer(&mut bytes, &plan);
    c_string_bytes(bytes)
}

#[derive(Deserialize)]
struct ClearWindowWire {
    #[serde(default)]
    image_path: Option<String>,
}

#[derive(Deserialize)]
struct ClearPlanWire {
    #[serde(default)]
    windows: Vec<ClearWindowWire>,
}

/// Removes every picture the plan named (the covers are all gone).
///
/// # Safety
/// `dir` and `plan_json` are null or NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_clear(dir: *const c_char, plan_json: *const c_char) {
    let (Some(dir), Some(plan)) = (unsafe { c_str(dir) }, unsafe { c_str(plan_json) }) else {
        return;
    };
    let Ok(plan) = serde_json::from_str::<ClearPlanWire>(plan) else { return };
    let dir = Path::new(dir);
    for path in plan.windows.iter().filter_map(|w| w.image_path.as_deref()) {
        let path = Path::new(path);
        // Only files inside the cover folder.
        if path.parent() == Some(dir) {
            let _ = std::fs::remove_file(path);
        }
    }
}

#[derive(Deserialize)]
struct ShowWindowWire {
    id: String,
    #[allow(dead_code)]
    frame: Rect,
    #[allow(dead_code)]
    order: u32,
    #[allow(dead_code)]
    key: bool,
    #[allow(dead_code)]
    image_path: String,
    surfaces: Vec<CoverSurface>,
}

#[derive(Deserialize)]
struct ShowPlanWire {
    reason: String,
    windows: Vec<ShowWindowWire>,
}

/// A launch's reveal bookkeeping for the plan `plan_json` (what `take_plan` returned), in style
/// `style` (0 instant, 1 crossfade, 2 progressive; anything else crossfade), the windows put on
/// screen at `opened_ms`. Null when the plan is not readable or does not show.
///
/// # Safety
/// `plan_json` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_new(
    plan_json: *const c_char,
    style: u8,
    opened_ms: u64,
) -> *mut Reveal {
    let Some(json) = (unsafe { c_str(plan_json) }) else { return std::ptr::null_mut() };
    let Ok(plan) = serde_json::from_str::<ShowPlanWire>(json) else { return std::ptr::null_mut() };
    if plan.reason != "show" {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Reveal::from_owned_windows(
        SwapStyle::from_u8(style),
        plan.windows.into_iter().map(|w| (w.id, w.surfaces)),
        opened_ms,
    )))
}

/// Frees a reveal. Null does nothing.
///
/// # Safety
/// `reveal` is null or a pointer `cmux_relaunch_cover_reveal_new` returned, not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_free(reveal: *mut Reveal) {
    if !reveal.is_null() {
        drop(unsafe { Box::from_raw(reveal) });
    }
}

/// The steps for windows with nothing to wait for (JSON array of `RevealStep`).
///
/// # Safety
/// `reveal` is null or a live pointer from `cmux_relaunch_cover_reveal_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_start(reveal: *mut Reveal) -> *mut c_char {
    let Some(r) = (unsafe { reveal.as_mut() }) else { return std::ptr::null_mut() };
    steps_json(&r.start())
}

/// A surface drew its live content; the steps it releases (JSON array).
///
/// # Safety
/// `reveal` is null or a live pointer from `cmux_relaunch_cover_reveal_new`; `window` and
/// `surface` are null or NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_surface_ready(
    reveal: *mut Reveal,
    window: *const c_char,
    surface: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    let (Some(r), Some(window), Some(surface)) =
        (unsafe { reveal.as_mut() }, unsafe { c_str(window) }, unsafe { c_str(surface) })
    else {
        return std::ptr::null_mut();
    };
    steps_json(&r.surface_ready(window, surface, now_ms))
}

/// The live window does not match its picture; the step that takes it (JSON array).
///
/// # Safety
/// As `cmux_relaunch_cover_reveal_surface_ready`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_mismatch(
    reveal: *mut Reveal,
    window: *const c_char,
) -> *mut c_char {
    let (Some(r), Some(window)) = (unsafe { reveal.as_mut() }, unsafe { c_str(window) }) else {
        return std::ptr::null_mut();
    };
    steps_json(&r.mismatch(window))
}

/// The steps due at `now_ms` (the deadline), JSON array; `next_deadline_ms` gets when to call
/// again (0 when every cover is gone).
///
/// # Safety
/// `reveal` is null or a live pointer from `cmux_relaunch_cover_reveal_new`; `next_deadline_ms`
/// is null or valid for one write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_relaunch_cover_reveal_tick(
    reveal: *mut Reveal,
    now_ms: u64,
    next_deadline_ms: *mut u64,
) -> *mut c_char {
    let Some(r) = (unsafe { reveal.as_mut() }) else { return std::ptr::null_mut() };
    let steps = r.tick(now_ms);
    if let Some(out) = unsafe { next_deadline_ms.as_mut() } {
        *out = r.next_deadline_ms().unwrap_or(0);
    }
    steps_json(&steps)
}

#[cfg(test)]
#[path = "relaunch_cover_ffi_tests.rs"]
mod tests;
