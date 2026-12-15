//! The Accessibility API: elements, the window lookup by CGWindowID, the
//! bounded tree walk and the per-window element cache that maps element ids
//! back to `AXUIElementRef`s.

use std::collections::{HashMap, VecDeque};
use std::ffi::c_void;
use std::sync::{Mutex, OnceLock};

use super::roles;
use super::sys::*;
use crate::desktop::{DResult, DesktopError, Element, Rect, TreeOptions, UiTree};

/// How long one AX message to an app may take before it fails with
/// `cannot complete` (a hung app must not hang the worker).
pub(super) const MESSAGE_TIMEOUT_SECONDS: f32 = 1.5;
/// The longest value text kept per element.
const MAX_VALUE_CHARS: usize = crate::desktop::MAX_AX_VALUE_CHARS;
/// Windows whose element cache is kept.
const MAX_CACHED_WINDOWS: usize = 32;

/// One accessibility element (retained).
#[derive(Clone)]
pub struct Ax(Cf);

pub fn ax_error(e: AXError, what: &str) -> DesktopError {
    match e {
        AX_INVALID_ELEMENT => DesktopError::StaleElement(what.to_string()),
        AX_API_DISABLED => DesktopError::PermissionMissing("accessibility".into()),
        AX_CANNOT_COMPLETE => {
            DesktopError::Failed(format!("{what}: the app did not answer (busy or hung)"))
        }
        AX_ATTRIBUTE_UNSUPPORTED | AX_ACTION_UNSUPPORTED => {
            DesktopError::Unsupported(format!("{what} is not supported by this element"))
        }
        other => DesktopError::Failed(format!("{what}: accessibility error {other}")),
    }
}

type GetWindowFn = unsafe extern "C" fn(CFTypeRef, *mut u32) -> AXError;

/// `_AXUIElementGetWindow`, the private call every macOS automation tool
/// uses to pair an AX window with its CGWindowID.
fn get_window_fn() -> Option<GetWindowFn> {
    static F: OnceLock<Option<GetWindowFn>> = OnceLock::new();
    *F.get_or_init(|| {
        let p = symbol(c"_AXUIElementGetWindow")?;
        // SAFETY: the symbol has this signature on every macOS since 10.6.
        Some(unsafe { std::mem::transmute::<*mut c_void, GetWindowFn>(p) })
    })
}

/// Sets the process-wide AX messaging timeout once.
pub fn init() {
    static DONE: OnceLock<()> = OnceLock::new();
    DONE.get_or_init(|| {
        // SAFETY: the system-wide element is a plain CF object we release.
        unsafe {
            if let Some(sys) = Cf::created(AXUIElementCreateSystemWide()) {
                AXUIElementSetMessagingTimeout(sys.ptr(), MESSAGE_TIMEOUT_SECONDS);
            }
        }
    });
}

pub fn trusted() -> bool {
    // SAFETY: no arguments.
    unsafe { AXIsProcessTrusted() != 0 }
}

impl Ax {
    pub fn application(pid: i32) -> Option<Ax> {
        init();
        // SAFETY: returns a +1 element (or null).
        let app = Cf::created(unsafe { AXUIElementCreateApplication(pid) })?;
        Some(Ax(app))
    }

    pub(super) fn from_cf(cf: Cf) -> Option<Ax> {
        // SAFETY: plain type id read.
        (cf.type_id() == unsafe { AXUIElementGetTypeID() }).then_some(Ax(cf))
    }

    pub fn ptr(&self) -> CFTypeRef {
        self.0.ptr()
    }

    /// An attribute's value. `Ok(None)` when the element has no value or
    /// does not support the attribute.
    pub fn attr(&self, name: &str) -> Result<Option<Cf>, AXError> {
        let Some(key) = Cf::string(name) else { return Ok(None) };
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: self and key are live; out receives a +1 reference.
        let err = unsafe { AXUIElementCopyAttributeValue(self.ptr(), key.ptr(), &mut out) };
        match err {
            AX_OK => Ok(Cf::created(out)),
            AX_NO_VALUE | AX_ATTRIBUTE_UNSUPPORTED => Ok(None),
            e => Err(e),
        }
    }

    /// Several attributes in one round trip, each as [`Ax::attr`] reads it
    /// (Ok(None) for a missing value, Err for one that could not be read).
    pub fn attrs(&self, names: &[&str]) -> Result<Vec<Result<Option<Cf>, AXError>>, AXError> {
        let keys: Vec<Cf> = names.iter().filter_map(|n| Cf::string(n)).collect();
        let ptrs: Vec<CFTypeRef> = keys.iter().map(Cf::ptr).collect();
        let list = Cf::array(&ptrs).ok_or(AX_CANNOT_COMPLETE)?;
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: self and the list are live; out receives a +1 CFArray.
        let err =
            unsafe { AXUIElementCopyMultipleAttributeValues(self.ptr(), list.ptr(), 0, &mut out) };
        if err != AX_OK {
            return Err(err);
        }
        let values = Cf::created(out).map(|a| a.items()).unwrap_or_default();
        let mut read: Vec<Result<Option<Cf>, AXError>> = values
            .into_iter()
            .map(|v| {
                if failed_read(&v) {
                    Err(AX_CANNOT_COMPLETE)
                } else if is_error_value(&v) {
                    Ok(None)
                } else {
                    Ok(Some(v))
                }
            })
            .collect();
        read.resize_with(names.len(), || Err(AX_CANNOT_COMPLETE));
        Ok(read)
    }

    // Strict reads, for read-backs: `Err` when the read failed, `Ok(None)`
    // when the attribute has no value. The lossy readers below map a failed
    // read to "nothing", which a read-back must never take for an answer.

    /// A string attribute.
    pub fn try_string(&self, name: &str) -> Result<Option<String>, AXError> {
        self.attr(name).map(|v| v.and_then(|v| v.as_string()))
    }

    /// A boolean attribute.
    pub fn try_bool(&self, name: &str) -> Result<Option<bool>, AXError> {
        self.attr(name).map(|v| v.and_then(|v| v.as_bool()))
    }

    /// A number attribute.
    pub fn try_number(&self, name: &str) -> Result<Option<f64>, AXError> {
        self.attr(name).map(|v| v.filter(Cf::is_number).and_then(|v| v.as_f64()))
    }

    /// The value as text (a string, or a number written out).
    pub fn try_value_text(&self) -> Result<Option<String>, AXError> {
        self.attr("AXValue").map(|v| v.and_then(|v| value_text(&v)))
    }

    /// The selected text range.
    pub fn try_selected_range(&self) -> Result<Option<CFRange>, AXError> {
        self.attr("AXSelectedTextRange").map(|v| v.and_then(|v| range_of(&v)))
    }

    /// One element attribute.
    pub fn try_element(&self, name: &str) -> Result<Option<Ax>, AXError> {
        self.attr(name).map(|v| v.and_then(Ax::from_cf))
    }

    /// An element-array attribute (no value: empty).
    pub fn try_elements(&self, name: &str) -> Result<Vec<Ax>, AXError> {
        self.attr(name).map(|v| {
            v.map(|v| v.items().into_iter().filter_map(Ax::from_cf).collect()).unwrap_or_default()
        })
    }

    /// How many values an array attribute holds, without reading them
    /// (`AXUIElementGetAttributeValueCount`).
    pub fn try_count(&self, name: &str) -> Result<usize, AXError> {
        let key = Cf::string(name).ok_or(AX_CANNOT_COMPLETE)?;
        let mut n: CFIndex = 0;
        // SAFETY: self and key are live; n is an out parameter.
        match unsafe { AXUIElementGetAttributeValueCount(self.ptr(), key.ptr(), &mut n) } {
            AX_OK => Ok(n.max(0) as usize),
            AX_NO_VALUE | AX_ATTRIBUTE_UNSUPPORTED => Ok(0),
            e => Err(e),
        }
    }

    pub fn string(&self, name: &str) -> Option<String> {
        self.attr(name).ok().flatten().and_then(|v| v.as_string())
    }

    pub fn bool(&self, name: &str) -> Option<bool> {
        self.attr(name).ok().flatten().and_then(|v| v.as_bool())
    }

    pub fn element(&self, name: &str) -> Option<Ax> {
        self.attr(name).ok().flatten().and_then(Ax::from_cf)
    }

    pub fn elements(&self, name: &str) -> Vec<Ax> {
        match self.attr(name) {
            Ok(Some(v)) => v.items().into_iter().filter_map(Ax::from_cf).collect(),
            _ => Vec::new(),
        }
    }

    /// AXPosition + AXSize, in global top-left points.
    pub fn frame(&self) -> Option<Rect> {
        let pos = self.attr("AXPosition").ok().flatten()?;
        let size = self.attr("AXSize").ok().flatten()?;
        frame_of(&pos, &size)
    }

    pub fn actions(&self) -> Vec<String> {
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: out receives a +1 CFArray.
        let err = unsafe { AXUIElementCopyActionNames(self.ptr(), &mut out) };
        if err != AX_OK {
            return Vec::new();
        }
        Cf::created(out)
            .map(|a| a.items().iter().filter_map(Cf::as_string).collect())
            .unwrap_or_default()
    }

    pub fn perform(&self, action: &str) -> Result<(), AXError> {
        let Some(name) = Cf::string(action) else { return Err(AX_ACTION_UNSUPPORTED) };
        // SAFETY: both live.
        match unsafe { AXUIElementPerformAction(self.ptr(), name.ptr()) } {
            AX_OK => Ok(()),
            e => Err(e),
        }
    }

    pub fn set(&self, name: &str, value: &Cf) -> Result<(), AXError> {
        let Some(key) = Cf::string(name) else { return Err(AX_ATTRIBUTE_UNSUPPORTED) };
        // SAFETY: all live.
        match unsafe { AXUIElementSetAttributeValue(self.ptr(), key.ptr(), value.ptr()) } {
            AX_OK => Ok(()),
            e => Err(e),
        }
    }

    pub fn settable(&self, name: &str) -> bool {
        let Some(key) = Cf::string(name) else { return false };
        let mut out = 0u8;
        // SAFETY: all live; out is a Boolean.
        let err = unsafe { AXUIElementIsAttributeSettable(self.ptr(), key.ptr(), &mut out) };
        err == AX_OK && out != 0
    }

    /// The app's AXWindows that are windows (role AXWindow).
    pub fn windows(&self) -> Vec<Ax> {
        self.elements("AXWindows")
            .into_iter()
            .filter(|w| w.string("AXRole").as_deref() == Some("AXWindow"))
            .collect()
    }

    /// The CGWindowID of a window element.
    pub fn window_id(&self) -> Option<u32> {
        let f = get_window_fn()?;
        let mut id = 0u32;
        // SAFETY: f is _AXUIElementGetWindow; self is live.
        (unsafe { f(self.ptr(), &mut id) } == AX_OK && id != 0).then_some(id)
    }

    /// Whether the element still exists (its role can be read).
    pub fn alive(&self) -> Result<(), AXError> {
        self.attr("AXRole").map(|_| ())
    }

    /// The element's value as text (strings, numbers, booleans).
    pub fn value_text(&self) -> Option<String> {
        self.attr("AXValue").ok().flatten().and_then(|v| value_text(&v))
    }

    /// A number attribute.
    pub fn number(&self, name: &str) -> Option<f64> {
        self.attr(name).ok().flatten().filter(Cf::is_number).and_then(|v| v.as_f64())
    }

    /// The selected text range (`AXSelectedTextRange`).
    pub fn selected_range(&self) -> Option<CFRange> {
        let v = self.attr("AXSelectedTextRange").ok().flatten()?;
        range_of(&v)
    }

    /// Selects `range` of the element's text (`AXSelectedTextRange`).
    pub fn set_selected_range(&self, range: CFRange) -> Result<(), AXError> {
        // SAFETY: range outlives the call; AXValueCreate copies it (+1).
        let v = Cf::created(unsafe { AXValueCreate(AX_VALUE_CFRANGE, (&raw const range).cast()) })
            .ok_or(AX_CANNOT_COMPLETE)?;
        self.set("AXSelectedTextRange", &v)
    }

    /// The text range at a global point (`AXRangeForPosition`): its
    /// location is the character offset there.
    pub fn range_for_position(&self, x: f64, y: f64) -> Option<CFRange> {
        let p = CGPoint { x, y };
        // SAFETY: p outlives the call; AXValueCreate copies it (+1).
        let param = Cf::created(unsafe { AXValueCreate(AX_VALUE_CGPOINT, (&raw const p).cast()) })?;
        let attr = Cf::string("AXRangeForPosition")?;
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: live element, attribute and parameter; out receives +1.
        let err = unsafe {
            AXUIElementCopyParameterizedAttributeValue(
                self.ptr(),
                attr.ptr(),
                param.ptr(),
                &mut out,
            )
        };
        if err != AX_OK {
            return None;
        }
        range_of(&Cf::created(out)?)
    }

    /// The process that owns the element.
    pub fn pid(&self) -> Option<i32> {
        let mut pid = 0i32;
        // SAFETY: self is live; pid is an out parameter.
        (unsafe { AXUIElementGetPid(self.ptr(), &mut pid) } == AX_OK && pid > 0).then_some(pid)
    }

    /// The app's frontmost element at a global point (`self` is an app element).
    pub fn element_at(&self, x: f64, y: f64) -> Option<Ax> {
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: self is live; out receives a +1 element.
        let err =
            unsafe { AXUIElementCopyElementAtPosition(self.ptr(), x as f32, y as f32, &mut out) };
        if err != AX_OK {
            return None;
        }
        Cf::created(out).and_then(Ax::from_cf)
    }

    /// The system-wide element (where the keyboard focus is).
    pub fn system_wide() -> Option<Ax> {
        init();
        // SAFETY: returns a +1 element (or null).
        Cf::created(unsafe { AXUIElementCreateSystemWide() }).map(Ax)
    }

    /// How long messages to this element may take (a press that runs a
    /// menu-tracking loop answers only when the menu closes).
    /// The element's AX messaging timeout set to `seconds` until the guard
    /// drops, then set to `restore` (on every exit).
    pub fn timeout_until_drop(&self, seconds: f32, restore: f32) -> TimeoutGuard {
        self.set_timeout(seconds);
        TimeoutGuard { el: self.clone(), restore }
    }

    pub fn set_timeout(&self, seconds: f32) {
        // SAFETY: self is a live element.
        unsafe { AXUIElementSetMessagingTimeout(self.ptr(), seconds) };
    }

    /// The element's hash: equal for two references to the same element
    /// (CFHash agrees with CFEqual), across tree walks.
    pub fn identity(&self) -> u64 {
        unsafe extern "C" {
            fn CFHash(cf: CFTypeRef) -> usize;
        }
        // SAFETY: self is live.
        unsafe { CFHash(self.ptr()) as u64 }
    }

    pub fn same(&self, other: &Ax) -> bool {
        unsafe extern "C" {
            fn CFEqual(a: CFTypeRef, b: CFTypeRef) -> u8;
        }
        // SAFETY: both live.
        unsafe { CFEqual(self.ptr(), other.ptr()) != 0 }
    }
}

fn frame_of(pos: &Cf, size: &Cf) -> Option<Rect> {
    let mut p = CGPoint::default();
    let mut s = CGSize::default();
    // SAFETY: each value is checked to be an AXValue of the expected type
    // before it is read into a struct of that type.
    unsafe {
        if pos.type_id() != AXValueGetTypeID() || size.type_id() != AXValueGetTypeID() {
            return None;
        }
        if AXValueGetType(pos.ptr()) != AX_VALUE_CGPOINT
            || AXValueGetType(size.ptr()) != AX_VALUE_CGSIZE
        {
            return None;
        }
        if AXValueGetValue(pos.ptr(), AX_VALUE_CGPOINT, (&raw mut p).cast()) == 0
            || AXValueGetValue(size.ptr(), AX_VALUE_CGSIZE, (&raw mut s).cast()) == 0
        {
            return None;
        }
    }
    Some(Rect { x: p.x, y: p.y, width: s.width, height: s.height })
}

fn range_of(v: &Cf) -> Option<CFRange> {
    let mut r = CFRange::default();
    // SAFETY: v is live; the type is checked before the copy into r.
    let ok = unsafe {
        v.type_id() == AXValueGetTypeID()
            && AXValueGetType(v.ptr()) == AX_VALUE_CFRANGE
            && AXValueGetValue(v.ptr(), AX_VALUE_CFRANGE, (&raw mut r).cast()) != 0
    };
    ok.then_some(r)
}

/// A value as text (a string, or a number written out); `None` for any
/// other kind of value.
pub(super) fn value_as_text(v: &Cf) -> Option<String> {
    value_text(v)
}

fn value_text(v: &Cf) -> Option<String> {
    if let Some(s) = v.as_string() {
        return Some(s);
    }
    if v.is_number() {
        let n = v.as_f64()?;
        return Some(if n.fract() == 0.0 && n.abs() < 1e15 {
            format!("{}", n as i64)
        } else {
            format!("{n}")
        });
    }
    None
}

/// Whether a value from CopyMultipleAttributeValues is an error placeholder.
fn is_error_value(v: &Cf) -> bool {
    // SAFETY: type checked before reading the AXValue type.
    unsafe { v.type_id() == AXValueGetTypeID() && AXValueGetType(v.ptr()) == AX_VALUE_ERROR }
}

/// How long `find_window` waits for an app's windows the second time, after
/// one read in MESSAGE_TIMEOUT_SECONDS failed or did not list the window. An
/// app macOS runs at background priority (launched with `open -g` and never
/// activated: App Nap, scheduler priority 4) on a busy Mac answers no AX
/// message in 1.5 s: 2026-12-15, load average 270, Calculator and TextEdit
/// at priority 4 failed every lookup while Finder at 46 answered in 3 s.
const WINDOWS_READ_TIMEOUT_SECONDS: f32 = 6.0;

/// The app's AXWindows that are windows, each message bounded by `patient`
/// seconds when given (else the process-wide MESSAGE_TIMEOUT_SECONDS). The
/// error is the AXWindows read's own, so a timeout is not "no window".
fn answered_windows(app: &Ax, patient: Option<f32>) -> Result<Vec<Ax>, AXError> {
    let _slow = patient.map(|seconds| app.timeout_until_drop(seconds, MESSAGE_TIMEOUT_SECONDS));
    let all = app.try_elements("AXWindows")?;
    Ok(all
        .into_iter()
        .filter(|w| {
            let _slow =
                patient.map(|seconds| w.timeout_until_drop(seconds, MESSAGE_TIMEOUT_SECONDS));
            w.string("AXRole").as_deref() == Some("AXWindow")
        })
        .collect())
}

/// Whether a first, quick read of the windows may have missed `id`: none of
/// them is it (an app that answered nothing in time lists nothing).
fn needs_patient_read(windows: &[Ax], id: u32) -> bool {
    get_window_fn().is_some() && !windows.iter().any(|w| w.window_id() == Some(id))
}

/// Finds the AX window of `pid` whose CGWindowID is `id`. When the private
/// lookup is missing, a window whose frame (and title, when known) matches.
pub fn find_window(pid: i32, id: u32, frame: &Rect, title: &str) -> DResult<(Ax, Ax)> {
    let app = Ax::application(pid)
        .ok_or_else(|| DesktopError::Failed(format!("no accessibility element for pid {pid}")))?;
    if !trusted() {
        return Err(DesktopError::PermissionMissing("accessibility".into()));
    }
    // A kernel-paused app times out every AX message: say so instead of
    // "no accessibility element" after MESSAGE_TIMEOUT_SECONDS.
    if paused_by_kernel(pid) {
        return Err(DesktopError::Failed(roles::paused_app_message(pid)));
    }
    // Only real windows: some apps list other elements in AXWindows (Safari
    // lists an image and a text area of its Start Page), and
    // _AXUIElementGetWindow answers the containing window's id for any
    // element, so the first of those "matched" and every call acted on it.
    // An app that did not answer in MESSAGE_TIMEOUT_SECONDS is asked again
    // with WINDOWS_READ_TIMEOUT_SECONDS before its window counts as missing.
    let windows = match answered_windows(&app, None) {
        Ok(windows) if !needs_patient_read(&windows, id) => windows,
        _ => match answered_windows(&app, Some(WINDOWS_READ_TIMEOUT_SECONDS)) {
            Ok(windows) => windows,
            Err(AX_CANNOT_COMPLETE) => {
                return Err(DesktopError::Failed(roles::unanswered_windows_message(
                    pid,
                    id,
                    WINDOWS_READ_TIMEOUT_SECONDS,
                    task_priority(pid),
                )));
            }
            Err(_) => Vec::new(),
        },
    };
    if get_window_fn().is_some() {
        if let Some(w) = windows.iter().find(|w| w.window_id() == Some(id)) {
            return Ok((app, w.clone()));
        }
    } else if let Some(w) = windows.iter().find(|w| {
        let same_frame = w.frame().is_some_and(|f| {
            (f.x - frame.x).abs() < 1.0
                && (f.y - frame.y).abs() < 1.0
                && (f.width - frame.width).abs() < 1.0
                && (f.height - frame.height).abs() < 1.0
        });
        same_frame && (title.is_empty() || w.string("AXTitle").as_deref() == Some(title))
    }) {
        return Ok((app, w.clone()));
    }
    // An inline editor (Finder's rename field) is listed in AXWindows as
    // the text element itself, with a CG window of its own: say where its
    // keys go instead of "not found".
    if get_window_fn().is_some()
        && let Some(editor) = app.elements("AXWindows").into_iter().find(|e| {
            e.string("AXRole").as_deref() != Some("AXWindow") && e.window_id() == Some(id)
        })
    {
        let role = editor.string("AXRole").unwrap_or_default();
        let over = app
            .element("AXMainWindow")
            .filter(|m| m.frame().is_some_and(|f| roles::rect_within(frame, &f)))
            .and_then(|m| m.window_id())
            .or_else(|| {
                windows
                    .iter()
                    .find(|w| w.frame().is_some_and(|f| roles::rect_within(frame, &f)))
                    .and_then(|w| w.window_id())
            });
        return Err(DesktopError::TargetNotFound(roles::overlay_editor_window_hint(
            id, &role, over,
        )));
    }
    Err(DesktopError::TargetNotFound(format!(
        "window {id} has no accessibility element (it may be on another Space or not a standard window)"
    )))
}

/// Per-window AX state: CGWindowID -> (title, minimized), one AX pass for
/// one app. Empty without the Accessibility grant.
pub fn window_states(pid: i32) -> HashMap<u32, (String, bool)> {
    let mut out = HashMap::new();
    if !trusted() || get_window_fn().is_none() || paused_by_kernel(pid) {
        return out;
    }
    let Some(app) = Ax::application(pid) else { return out };
    for w in app.windows() {
        if let Some(id) = w.window_id() {
            let state = window_state_from_batch(
                w.attrs(&["AXTitle", "AXMinimized"]),
                || w.string("AXTitle"),
                || w.bool("AXMinimized"),
            );
            out.insert(id, state);
        }
    }
    out
}

/// A successful batch slot has the same semantics as a single attribute
/// read, including an explicitly absent value. An incomplete or failed
/// slot gets the original single-attribute read as a compatibility fallback.
fn window_state_slot<T>(
    slot: Option<&Result<Option<Cf>, AXError>>,
    decode: impl FnOnce(&Cf) -> Option<T>,
    read: impl FnOnce() -> Option<T>,
) -> Option<T> {
    match slot {
        Some(Ok(Some(value))) => decode(value).or_else(read),
        Some(Ok(None)) => None,
        _ => read(),
    }
}

/// Read title and minimized state together on the normal path, without
/// dropping the individual reads for applications with incomplete batch
/// support. An entire failed batch falls back to both legacy reads.
fn window_state_from_batch(
    batch: Result<Vec<Result<Option<Cf>, AXError>>, AXError>,
    read_title: impl FnOnce() -> Option<String>,
    read_minimized: impl FnOnce() -> Option<bool>,
) -> (String, bool) {
    let slots = batch.unwrap_or_default();
    let title = window_state_slot(slots.first(), Cf::as_string, read_title).unwrap_or_default();
    let minimized = window_state_slot(slots.get(1), Cf::as_bool, read_minimized).unwrap_or(false);
    (title, minimized)
}

const NODE_ATTRS: [&str; 17] = [
    "AXRole",
    "AXSubrole",
    "AXTitle",
    "AXDescription",
    "AXValue",
    "AXPosition",
    "AXSize",
    "AXFocused",
    "AXEnabled",
    "AXChildren",
    "AXPlaceholderValue",
    "AXHelp",
    "AXIdentifier",
    "AXMenuItemCmdChar",
    "AXMenuItemCmdModifiers",
    "AXMenuItemMarkChar",
    "AXSelected",
];

struct Walk {
    attrs: Cf,
    options: TreeOptions,
    generation: u64,
    elements: Vec<Ax>,
    truncated: bool,
}

impl Walk {
    /// One element's attributes (NODE_ATTRS order, None for a missing or
    /// unreadable one), and which slots failed with an error other than "no
    /// value" or "unsupported" (a value that exists but could not be read).
    fn read_checked(&self, ax: &Ax) -> Result<(Vec<Option<Cf>>, Vec<bool>), AXError> {
        let mut out: CFTypeRef = std::ptr::null();
        // SAFETY: ax and the attribute array are live; out receives a +1 CFArray.
        let err = unsafe {
            AXUIElementCopyMultipleAttributeValues(ax.ptr(), self.attrs.ptr(), 0, &mut out)
        };
        if err != AX_OK {
            return Err(err);
        }
        let values = Cf::created(out).map(|a| a.items()).unwrap_or_default();
        let mut failed: Vec<bool> = values.iter().map(failed_read).collect();
        let mut slots: Vec<Option<Cf>> =
            values.into_iter().map(|v| (!is_error_value(&v)).then_some(v)).collect();
        slots.resize_with(NODE_ATTRS.len(), || None);
        failed.resize(NODE_ATTRS.len(), false);
        Ok((slots, failed))
    }

    /// One element's own fields (no children) and its AXChildren value.
    fn describe(&self, ax: &Ax, index: usize) -> Result<(Element, Option<Cf>), AXError> {
        self.describe_raw(ax, index).map(|(e, c, _)| (e, c))
    }

    /// [`Walk::describe`], with the raw role and title as read (for the deny
    /// list in menus, with no second read).
    fn describe_raw(
        &self,
        ax: &Ax,
        index: usize,
    ) -> Result<(Element, Option<Cf>, RawNode), AXError> {
        let (mut v, failed) = self.read_checked(ax)?;
        let text = |slot: &Option<Cf>| slot.as_ref().and_then(Cf::as_string).unwrap_or_default();
        let role = text(&v[0]);
        let subrole = v[1].as_ref().and_then(Cf::as_string);
        let secure = roles::is_secure(&role, subrole.as_deref());
        let name = [&v[2], &v[3], &v[10], &v[11]]
            .into_iter()
            .map(text)
            .find(|s| !s.trim().is_empty())
            .unwrap_or_default();
        let value = if secure {
            String::new()
        } else {
            let mut s = v[4].as_ref().and_then(value_text).unwrap_or_default();
            if s.chars().count() > MAX_VALUE_CHARS {
                s = s.chars().take(MAX_VALUE_CHARS).collect();
                s.push('\u{2026}');
            }
            s
        };
        let frame = match (&v[5], &v[6]) {
            (Some(p), Some(s)) => frame_of(p, s),
            _ => None,
        };
        let actions = ax
            .actions()
            .iter()
            .filter(|a| !roles::is_foreground_action(a))
            .map(|a| roles::action_name(a))
            .collect();
        let element = Element {
            id: roles::element_id(self.generation, index),
            role: roles::role_name(&role, subrole.as_deref()),
            name,
            value,
            frame,
            actions,
            focused: v[7].as_ref().and_then(Cf::as_bool).unwrap_or(false),
            disabled: v[8].as_ref().and_then(Cf::as_bool).is_some_and(|enabled| !enabled),
            identifier: text(&v[12]),
            shortcut: crate::observe::outline::menu_shortcut(
                &text(&v[13]),
                v[14].as_ref().and_then(Cf::as_i64).unwrap_or(0),
            ),
            checked: !text(&v[15]).trim().is_empty(),
            selected: v[16].as_ref().and_then(Cf::as_bool).unwrap_or(false),
            identity: Some(ax.identity()),
            children: Vec::new(),
        };
        let raw = RawNode {
            role: if failed[0] { None } else { Some(role) },
            title: if failed[2] { None } else { Some(text(&v[2])) },
        };
        Ok((element, v[9].take(), raw))
    }

    /// The menu bar, breadth-first (every top menu's items before any
    /// submenu's), at most `budget` nodes and MENU_DEPTH levels
    /// ([`roles::breadth_first`]); items `blocked` says reach a denied app are
    /// left out. Sets `truncated` when the budget or depth cuts it short.
    fn menu_bar(
        &mut self,
        bar: Ax,
        budget: usize,
        blocked: &dyn Fn(&roles::MenuItemContext) -> bool,
    ) -> Result<Element, AXError> {
        struct Node {
            ax: Ax,
            top_index: Option<usize>,
            menus: usize,
            siblings: std::rc::Rc<Vec<String>>,
        }
        let mut described: Vec<Element> = Vec::new();
        let mut failure: Option<AXError> = None;
        let root =
            Node { ax: bar, top_index: None, menus: 0, siblings: std::rc::Rc::new(Vec::new()) };
        let first = self.elements.len();
        let mut kept = 0usize;
        let (slots, truncated) = roles::breadth_first(root, budget, MENU_DEPTH, |n, depth| {
            // The element id is its index in self.elements: kept nodes are
            // pushed below, in this same order.
            let index = first + kept;
            let (element, children) = match self.describe(&n.ax, index) {
                Ok(v) => v,
                Err(e) => {
                    if depth == 0 {
                        failure = Some(e);
                    }
                    return None;
                }
            };
            let role = n.ax.string("AXRole").unwrap_or_default();
            if role == "AXMenuItem" {
                let title = n.ax.string("AXTitle").unwrap_or_default();
                let ctx = roles::MenuItemContext {
                    title: &title,
                    top_index: n.top_index,
                    depth: n.menus,
                    siblings: &n.siblings,
                    launch: None,
                };
                if blocked(&ctx) {
                    return None;
                }
            }
            kept += 1;
            described.push(element);
            let children: Vec<Ax> = children
                .map(|c| c.items().into_iter().filter_map(Ax::from_cf).collect())
                .unwrap_or_default();
            let is_menu = role == "AXMenu";
            let siblings = if is_menu {
                std::rc::Rc::new(
                    children.iter().map(|c| c.string("AXTitle").unwrap_or_default()).collect(),
                )
            } else {
                n.siblings.clone()
            };
            Some(
                children
                    .into_iter()
                    .enumerate()
                    .map(|(i, ax)| Node {
                        ax,
                        top_index: if depth == 0 { Some(i) } else { n.top_index },
                        menus: n.menus + usize::from(is_menu),
                        siblings: siblings.clone(),
                    })
                    .collect(),
            )
        });
        if let Some(e) = failure {
            return Err(e);
        }
        if truncated {
            self.truncated = true;
        }
        let mut parents: Vec<Option<usize>> = Vec::with_capacity(slots.len());
        for slot in slots {
            self.elements.push(slot.node.ax);
            parents.push(slot.parent);
        }
        // Children come after their parents: attach from the end.
        while described.len() > 1 {
            let i = described.len() - 1;
            let Some(element) = described.pop() else { break };
            if let Some(p) = parents[i] {
                described[p].children.insert(0, element);
            }
        }
        described.pop().ok_or(AX_INVALID_ELEMENT)
    }

    /// One element and its subtree, or None when it is a menu item `f` hides.
    /// Inside a menu (an open pop-up's, one a closed pop-up lists, or one this
    /// desktop opened) every item is held to the deny list from what this
    /// walk already read: its own role and title, how many menus enclose it,
    /// the titles above it, and (only when `f` needs them) its menu's titles.
    fn node(
        &mut self,
        ax: Ax,
        depth: usize,
        f: &MenuFilter<'_>,
        place: Option<&MenuPlace>,
        launch: bool,
    ) -> Result<Option<Element>, AXError> {
        let index = self.elements.len();
        self.elements.push(ax.clone());
        let (mut element, children, raw) = self.describe_raw(&ax, index)?;
        let role = raw.role.as_deref();
        // An item of a menu, or a child of a menu whose role cannot be read.
        if let Some(place) = place
            && place.in_menu
            && (role == Some("AXMenuItem") || role.is_none())
        {
            let item = OpenedItem {
                title: raw.title.as_deref().unwrap_or(""),
                title_failed: raw.title.is_none(),
                depth: place.depth,
                path: place.path.as_deref(),
                launch,
            };
            if (f.blocked)(&ax, &item) {
                self.elements.truncate(index);
                return Ok(None);
            }
        }
        // Retain children only as the walk reaches them. At the depth limit
        // we need only one valid child to know that the result is truncated.
        let mut children =
            children.iter().flat_map(|c| c.iter_items()).filter_map(Ax::from_cf).peekable();
        if children.peek().is_none() {
            return Ok(Some(element));
        }
        if depth + 1 >= self.options.max_depth {
            self.truncated = true;
            return Ok(Some(element));
        }
        // Where this node's children are: a menu (an unreadable role counts
        // as one: its items are checked), an item's submenu, or as before.
        let next = MenuPlace::below(place, role, raw.title.as_deref());
        // Menu launch detection needs the entire sibling list, including
        // siblings past the traversal budget. Keep that policy read intact.
        let mut siblings = Vec::new();
        let child_launch = match &next {
            Some(n) if n.in_menu && (f.needs_siblings)(n.depth) => {
                siblings.extend(children.by_ref());
                // A title that cannot be read leaves the siblings unknown.
                let titles: Option<Vec<String>> = siblings
                    .iter()
                    .map(|c| {
                        c.attr("AXTitle").map(|v| v.and_then(|v| v.as_string()).unwrap_or_default())
                    })
                    .collect::<Result<Vec<_>, _>>()
                    .ok();
                (f.launch_list)(titles.as_deref())
            }
            _ => false,
        };
        for child in siblings.into_iter().chain(children) {
            if self.elements.len() >= self.options.max_nodes {
                self.truncated = true;
                break;
            }
            match self.node(child, depth + 1, f, next.as_ref(), child_launch) {
                Ok(Some(e)) => element.children.push(e),
                Ok(None) => {}
                // A child that vanished mid-walk is skipped; the rest stands.
                Err(AX_INVALID_ELEMENT) => {}
                Err(e) => return Err(e),
            }
        }
        Ok(Some(element))
    }
}

/// An element's role and title as one read returned them: None when the
/// value exists but could not be read.
struct RawNode {
    role: Option<String>,
    title: Option<String>,
}

/// Whether an attribute value is an error other than "no value" or
/// "unsupported" (the attribute is there, and reading it failed).
fn failed_read(v: &Cf) -> bool {
    if !is_error_value(v) {
        return false;
    }
    let mut code: AXError = 0;
    // SAFETY: an AXValue of the error type holds an AXError.
    let ok =
        unsafe { AXValueGetValue(v.ptr(), AX_VALUE_ERROR, (&mut code as *mut AXError).cast()) };
    ok == 0 || !matches!(code, AX_NO_VALUE | AX_ATTRIBUTE_UNSUPPORTED)
}

/// Where a walk is relative to menus: whether the next elements are a
/// menu's children, how many menus enclose them, and the titles of the
/// items above (None when one could not be read).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct MenuPlace {
    pub in_menu: bool,
    pub depth: usize,
    pub path: Option<Vec<String>>,
}

impl MenuPlace {
    /// The place of the children of an element with `role` and `title`
    /// that sits at `place`.
    pub fn below(
        place: Option<&MenuPlace>,
        role: Option<&str>,
        title: Option<&str>,
    ) -> Option<Self> {
        match role {
            Some("AXMenu") | None => {
                let mut p = place
                    .cloned()
                    .unwrap_or(MenuPlace { path: Some(vec![]), ..Default::default() });
                p.in_menu = true;
                p.depth += 1;
                Some(p)
            }
            Some("AXMenuItem") => place.map(|p| MenuPlace {
                in_menu: false,
                depth: p.depth,
                path: match (&p.path, title) {
                    (Some(path), Some(t)) => {
                        Some(path.iter().cloned().chain([t.to_string()]).collect())
                    }
                    _ => None,
                },
            }),
            _ => place.map(|p| MenuPlace { in_menu: false, ..p.clone() }),
        }
    }
}

/// A menu item a walk reached, as it read it.
pub struct OpenedItem<'a> {
    pub title: &'a str,
    /// The title could not be read.
    pub title_failed: bool,
    /// How many menus enclose it.
    pub depth: usize,
    /// The titles of the items above it, outermost first (None: one could
    /// not be read).
    pub path: Option<&'a [String]>,
    /// Its menu is a launch list by its items (most name installed apps),
    /// worked out once per menu when [`MenuFilter::needs_siblings`] asked.
    pub launch: bool,
}

/// How a walk holds menu items to the deny list.
pub struct MenuFilter<'a> {
    pub blocked: &'a dyn Fn(&Ax, &OpenedItem) -> bool,
    /// Whether items at this menu depth need their menu's titles (read once
    /// per menu, only then).
    pub needs_siblings: &'a dyn Fn(usize) -> bool,
    /// Whether a menu with these titles is a launch list (once per menu);
    /// None when a title could not be read.
    pub launch_list: &'a dyn Fn(Option<&[String]>) -> bool,
}

/// The menu bar's own node budget in a tree, and its depth: bar, top menu,
/// its menu, an item, a submenu, its items.
const MENU_NODES: usize = 600;
const MENU_DEPTH: usize = 6;

struct WindowCache {
    generation: u64,
    elements: Vec<Ax>,
}

/// Element ids of the latest tree of each window. A new tree of a window
/// replaces its ids; an id of an older tree is stale.
#[derive(Default)]
pub struct ElementCache {
    inner: Mutex<CacheInner>,
}

#[derive(Default)]
struct CacheInner {
    next_generation: u64,
    windows: HashMap<String, WindowCache>,
    order: VecDeque<String>,
}

impl ElementCache {
    fn next_generation(&self) -> u64 {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.next_generation += 1;
        inner.next_generation
    }

    fn store(&self, window_id: &str, generation: u64, elements: Vec<Ax>) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.order.retain(|w| w != window_id);
        inner.order.push_back(window_id.to_string());
        inner.windows.insert(window_id.to_string(), WindowCache { generation, elements });
        while inner.order.len() > MAX_CACHED_WINDOWS {
            if let Some(old) = inner.order.pop_front() {
                inner.windows.remove(&old);
            }
        }
    }

    /// The element behind `element_id` of `window_id`'s latest tree.
    pub fn lookup(&self, window_id: &str, element_id: &str) -> DResult<Ax> {
        let (generation, index) = roles::parse_element_id(element_id).ok_or_else(|| {
            DesktopError::TargetNotFound(format!("element {element_id} (not an element id)"))
        })?;
        let ax = {
            let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let cache = inner
                .windows
                .get(window_id)
                .filter(|c| c.generation == generation)
                .ok_or_else(|| DesktopError::StaleElement(element_id.to_string()))?;
            cache
                .elements
                .get(index)
                .cloned()
                .ok_or_else(|| DesktopError::StaleElement(element_id.to_string()))?
        };
        match ax.alive() {
            Ok(()) => Ok(ax),
            Err(AX_INVALID_ELEMENT) => Err(DesktopError::StaleElement(element_id.to_string())),
            Err(e) => Err(ax_error(e, &format!("element {element_id}"))),
        }
    }

    /// Walks `window` (the AX element of `window_id`) and caches its ids.
    /// With `options.menus`, the app's menu bar follows the window: every
    /// menu's items while the menus stay closed, so an agent presses a menu
    /// item (click or perform_action) and it runs with no menu opening over
    /// the person's screen. `blocked` hides items that would reach a denied app.
    /// `extra` elements outside the window that belong to it (a menu this
    /// desktop opened for it) are walked as more children of the root, once;
    /// their menu items `menu_filter` says reach a denied app are left out.
    pub fn tree(
        &self,
        window_id: &str,
        window: Ax,
        extra: Vec<Ax>,
        options: TreeOptions,
        blocked: &dyn Fn(&roles::MenuItemContext) -> bool,
        menu_filter: &MenuFilter<'_>,
    ) -> DResult<UiTree> {
        let names: Vec<Cf> = NODE_ATTRS.iter().filter_map(|n| Cf::string(n)).collect();
        let ptrs: Vec<CFTypeRef> = names.iter().map(Cf::ptr).collect();
        let attrs = Cf::array(&ptrs)
            .ok_or_else(|| DesktopError::Failed("could not build the attribute list".into()))?;
        let max_nodes = options.max_nodes.max(1);
        let bar = options
            .menus
            .then(|| {
                window.pid().and_then(Ax::application).and_then(|app| app.element("AXMenuBar"))
            })
            .flatten();
        // The menu bar's share of max_nodes is kept back from the window walk,
        // so a large window never crowds the menus out (and the reverse).
        let menu_share = if bar.is_some() { (max_nodes / 4).min(MENU_NODES) } else { 0 };
        let mut walk = Walk {
            attrs,
            options: TreeOptions {
                max_nodes: (max_nodes - menu_share).max(1),
                max_depth: options.max_depth.max(1),
                menus: options.menus,
            },
            generation: self.next_generation(),
            elements: Vec::new(),
            truncated: false,
        };
        let mut root = walk
            .node(window, 0, menu_filter, None, false)
            .map_err(|e| ax_error(e, &format!("window {window_id}")))?
            .ok_or_else(|| DesktopError::Failed(format!("window {window_id} could not be read")))?;
        for more in extra {
            if walk.elements.iter().any(|seen| seen.same(&more)) {
                continue;
            }
            if walk.elements.len() >= walk.options.max_nodes {
                walk.truncated = true;
                break;
            }
            if let Ok(Some(node)) = walk.node(more, 1, menu_filter, None, false) {
                root.children.push(node);
            }
        }
        if let Some(bar) = bar {
            let budget = max_nodes.saturating_sub(walk.elements.len()).min(MENU_NODES);
            if let Ok(menus) = walk.menu_bar(bar, budget, blocked) {
                root.children.push(menus);
            }
        }
        let truncated = walk.truncated;
        self.store(window_id, walk.generation, walk.elements);
        Ok(UiTree { window_id: window_id.to_string(), root, truncated })
    }
}

/// Where a menu item sits: the index of the menu bar item it is under, how
/// many menus it is inside, and the titles of the items of its own menu
/// (None when one of them cannot be read: the siblings are unknown, which
/// is not the item's place).
pub type MenuContext = (Option<usize>, usize, Option<Vec<String>>);

pub fn menu_context(item: &Ax) -> Option<MenuContext> {
    // A read on the item's own chain that fails is None (the caller fails
    // closed); a sibling's title that fails only leaves the siblings unknown.
    let role = |n: &Ax| n.attr("AXRole").map(|v| v.and_then(|v| v.as_string()));
    let kids = |n: &Ax| -> Option<Vec<Ax>> {
        n.attr("AXChildren").ok().map(|v| {
            v.map(|l| l.items().into_iter().filter_map(Ax::from_cf).collect()).unwrap_or_default()
        })
    };
    let parent = item.attr("AXParent").ok()?.and_then(Ax::from_cf);
    let siblings = match &parent {
        Some(p) if role(p).ok()?.as_deref() == Some("AXMenu") => kids(p).and_then(|k| {
            k.iter()
                .map(|c| {
                    c.attr("AXTitle").map(|v| v.and_then(|v| v.as_string()).unwrap_or_default())
                })
                .collect::<Result<Vec<_>, _>>()
                .ok()
        }),
        _ => Some(Vec::new()),
    };
    let mut menus = 0usize;
    let mut top_item: Option<Ax> = None;
    let mut current = parent;
    for _ in 0..16 {
        let Some(node) = current else { break };
        match role(&node).ok()?.as_deref() {
            Some("AXMenu") => menus += 1,
            Some("AXMenuBarItem") => top_item = Some(node.clone()),
            Some("AXMenuBar") => {
                let index = top_item
                    .as_ref()
                    .and_then(|t| kids(&node).and_then(|k| k.iter().position(|c| c.same(t))));
                return Some((index, menus, siblings));
            }
            _ => {}
        }
        current = node.attr("AXParent").ok()?.and_then(Ax::from_cf);
    }
    Some((None, menus, siblings))
}

/// Whether the element is a menu item (or menu bar item) of an app's menu bar.
pub fn in_menu_bar(el: &Ax) -> bool {
    let mut current = Some(el.clone());
    for _ in 0..16 {
        let Some(node) = current else { return false };
        match node.string("AXRole").as_deref() {
            Some("AXMenuBar") => return true,
            Some("AXWindow") | Some("AXApplication") | None => return false,
            _ => {}
        }
        current = node.element("AXParent");
    }
    false
}

/// [`in_menu_bar`], read strictly ([`roles::menu_bar_walk`]): `Some(true)`
/// under the menu bar, `Some(false)` at the window or the application,
/// `None` when a role or parent could not be read or the walk passed its
/// cap.
pub fn try_in_menu_bar(el: &Ax) -> Option<bool> {
    let mut current = Some(el.clone());
    roles::menu_bar_walk(|depth| {
        let node = current.take()?;
        let role = node.try_string("AXRole").ok()??;
        // The parent is read only when the walk goes on past this role.
        if roles::menu_bar_walk_step(&role).is_none() && depth + 1 < roles::MENU_WALK_MAX {
            current = node.try_element("AXParent").ok().flatten();
        }
        Some(role)
    })
}

/// CFRunLoopRunInMode's kCFRunLoopRunFinished.
const RUN_LOOP_FINISHED: i32 = 1;

/// Waits until `pid` is the active app (`is_front` says so), up to `limit`:
/// an AXObserver for the app's kAXApplicationActivatedNotification, its
/// source on this thread's run loop in a private mode, run until a wake
/// finds the app in front or the time is up. True when it is in front.
///
/// An app that takes no AX observer (some non-AppKit apps) gets one check
/// right after it was asked to activate, which can come too early: callers
/// see a refusal they can retry. No polling replaces the notification.
pub fn wait_activated(pid: i32, limit: std::time::Duration, is_front: &dyn Fn() -> bool) -> bool {
    if is_front() {
        return true;
    }
    unsafe extern "C" fn on_activated(
        _observer: CFTypeRef,
        _element: CFTypeRef,
        _notification: CFTypeRef,
        _refcon: *mut c_void,
    ) {
        // The wake itself is the signal: the loop below reads the front app.
    }
    let deadline = std::time::Instant::now() + limit;
    let (Some(app), Some(note), Some(mode)) = (
        Ax::application(pid),
        Cf::string("AXApplicationActivated"),
        Cf::string("com.cmuxterm.cu.raise"),
    ) else {
        return is_front();
    };
    let mut raw: CFTypeRef = std::ptr::null();
    // SAFETY: out-parameter; a +1 observer on success.
    if unsafe { AXObserverCreate(pid, on_activated, &mut raw) } != AX_OK {
        return is_front();
    }
    let Some(observer) = Cf::created(raw) else { return is_front() };
    // SAFETY: live observer, element and string; refcon unused.
    let added = unsafe {
        AXObserverAddNotification(observer.ptr(), app.ptr(), note.ptr(), std::ptr::null_mut())
    } == AX_OK;
    // SAFETY: a borrowed source of the live observer.
    let source = unsafe { AXObserverGetRunLoopSource(observer.ptr()) };
    // SAFETY: the current thread's run loop (borrowed).
    let run_loop = unsafe { CFRunLoopGetCurrent() };
    if added && !source.is_null() {
        // SAFETY: live run loop, source and mode.
        unsafe { CFRunLoopAddSource(run_loop, source, mode.ptr()) };
    }
    let mut front = is_front();
    while !front {
        let now = std::time::Instant::now();
        if now >= deadline {
            break;
        }
        if added && !source.is_null() {
            // SAFETY: runs this thread's loop in the private mode until a
            // source fires or the remaining time passes.
            let result =
                unsafe { CFRunLoopRunInMode(mode.ptr(), (deadline - now).as_secs_f64(), 1) };
            // kCFRunLoopRunFinished: no source left in the mode (the observer's
            // was invalidated); nothing more can wake it.
            if result == RUN_LOOP_FINISHED {
                front = is_front();
                break;
            }
        } else {
            // No observer (the app does not take one): one last look at the
            // deadline, no polling.
            break;
        }
        front = is_front();
    }
    if added && !source.is_null() {
        // SAFETY: as above.
        unsafe {
            CFRunLoopRemoveSource(run_loop, source, mode.ptr());
            AXObserverRemoveNotification(observer.ptr(), app.ptr(), note.ptr());
        }
    }
    front || is_front()
}

/// Restores an element's AX messaging timeout when dropped
/// ([`Ax::timeout_until_drop`]).
pub struct TimeoutGuard {
    el: Ax,
    restore: f32,
}

impl Drop for TimeoutGuard {
    fn drop(&mut self) {
        self.el.set_timeout(self.restore);
    }
}

#[cfg(test)]
mod window_state_tests {
    use super::*;

    #[test]
    fn window_state_batch_uses_both_values_without_extra_reads() {
        let slots = vec![
            Ok(Some(Cf::string("Fixture").expect("fixture title"))),
            Ok(Some(Cf::boolean(true).expect("fixture minimized state"))),
        ];
        let actual = window_state_from_batch(
            Ok(slots),
            || panic!("unexpected title read"),
            || panic!("unexpected minimized read"),
        );
        assert_eq!(actual, ("Fixture".to_string(), true));
    }

    #[test]
    fn window_state_batch_defaults_explicitly_absent_values() {
        let actual = window_state_from_batch(
            Ok(vec![Ok(None), Ok(None)]),
            || panic!("unexpected title read"),
            || panic!("unexpected minimized read"),
        );
        assert_eq!(actual, (String::new(), false));
    }

    #[test]
    fn window_state_batch_retries_only_the_failed_or_missing_slot() {
        let slots = vec![
            Ok(Some(Cf::string("Batch title").expect("fixture title"))),
            Err(AX_CANNOT_COMPLETE),
        ];
        let actual =
            window_state_from_batch(Ok(slots), || panic!("unexpected title read"), || Some(true));
        assert_eq!(actual, ("Batch title".to_string(), true));

        let actual = window_state_from_batch(
            Ok(vec![Ok(Some(Cf::string("Short batch").expect("fixture title")))]),
            || panic!("unexpected title read"),
            || Some(false),
        );
        assert_eq!(actual, ("Short batch".to_string(), false));
    }

    #[test]
    fn window_state_batch_recovers_from_failed_batch_and_invalid_types() {
        let actual = window_state_from_batch(
            Err(AX_ATTRIBUTE_UNSUPPORTED),
            || Some("Legacy title".into()),
            || Some(true),
        );
        assert_eq!(actual, ("Legacy title".to_string(), true));

        let slots = vec![
            Ok(Some(Cf::boolean(false).expect("fixture wrong title type"))),
            Ok(Some(Cf::string("wrong type").expect("fixture wrong minimized type"))),
        ];
        let actual = window_state_from_batch(Ok(slots), || None, || Some(true));
        assert_eq!(actual, (String::new(), true));
    }
}
