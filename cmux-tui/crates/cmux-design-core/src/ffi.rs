//! The C ABI of the design system's rules for the macOS app (`include/cmux_design.h`, Swift
//! module `CCmuxDesignFFI`), linked into the app through cmux-app-ffi.
//!
//! `cmux_design_call` runs one JSON op of [`crate::ops`] (`AREA.NAME`); the reply buffer is
//! freed with `cmux_design_bytes_free`. No function unwinds across the boundary.

use serde_json::Value;
use std::ffi::{CStr, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

use crate::ops::{self, OpError};

/// Bumped on any change to a type or a function (a new op is not one).
pub const CMUX_DESIGN_ABI_VERSION: u32 = 2;
/// The op ran; `*out` holds its reply.
pub const CMUX_DESIGN_OK: i32 = 0;
/// A null pointer where one is required.
pub const CMUX_DESIGN_ERR_NULL: i32 = -1;
/// Not UTF-8, or not the JSON the op takes.
pub const CMUX_DESIGN_ERR_INVALID: i32 = -2;
/// No such op.
pub const CMUX_DESIGN_ERR_UNKNOWN_OP: i32 = -3;
/// A panic inside, caught.
pub const CMUX_DESIGN_ERR_PANIC: i32 = -4;

/// A reply buffer owned by the caller (JSON, UTF-8). `ptr` is null when `len` is 0.
#[repr(C)]
pub struct CmuxDesignBytes {
    pub ptr: *mut u8,
    pub len: usize,
}

/// `CMUX_DESIGN_ABI_VERSION`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_design_abi_version() -> u32 {
    CMUX_DESIGN_ABI_VERSION
}

fn run(op: &str, bytes: &[u8]) -> Result<Vec<u8>, i32> {
    let request = if bytes.is_empty() {
        Value::Object(serde_json::Map::new())
    } else {
        match serde_json::from_slice::<Value>(bytes) {
            Ok(value @ Value::Object(_)) => value,
            _ => return Err(CMUX_DESIGN_ERR_INVALID),
        }
    };
    match ops::call(op, &request) {
        Ok(reply) => serde_json::to_vec(&reply).map_err(|_| CMUX_DESIGN_ERR_INVALID),
        Err(OpError::Unknown) => Err(CMUX_DESIGN_ERR_UNKNOWN_OP),
        Err(OpError::Invalid(_)) => Err(CMUX_DESIGN_ERR_INVALID),
    }
}

/// Runs one JSON op: `op` (NUL-terminated, such as `toast.plan`) on `request` (a JSON object,
/// UTF-8; empty reads as `{}`); `*out` gets the reply's JSON, which the caller frees with
/// `cmux_design_bytes_free`.
///
/// # Safety
///
/// `op` is a NUL-terminated string; `request_ptr` with `request_len` is readable; `out` is
/// writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_design_call(
    op: *const c_char,
    request_ptr: *const u8,
    request_len: usize,
    out: *mut CmuxDesignBytes,
) -> i32 {
    if op.is_null() || out.is_null() || (request_ptr.is_null() && request_len != 0) {
        return CMUX_DESIGN_ERR_NULL;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: a NUL-terminated string from the caller.
        let Ok(op) = unsafe { CStr::from_ptr(op) }.to_str() else {
            return Err(CMUX_DESIGN_ERR_INVALID);
        };
        let bytes: &[u8] = if request_len == 0 {
            &[]
        } else {
            // SAFETY: readable for `request_len` bytes per the contract.
            unsafe { std::slice::from_raw_parts(request_ptr, request_len) }
        };
        run(op, bytes)
    }));
    let reply = match result {
        Ok(Ok(reply)) => reply,
        Ok(Err(code)) => return code,
        Err(_) => return CMUX_DESIGN_ERR_PANIC,
    };
    let boxed = reply.into_boxed_slice();
    let len = boxed.len();
    let ptr = if len == 0 { std::ptr::null_mut() } else { Box::into_raw(boxed).cast::<u8>() };
    // SAFETY: `out` is writable per the contract.
    unsafe { out.write(CmuxDesignBytes { ptr, len }) };
    CMUX_DESIGN_OK
}

/// Frees a reply buffer. A null `ptr` is ignored.
///
/// # Safety
///
/// `bytes` came from `cmux_design_call` and is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_design_bytes_free(bytes: CmuxDesignBytes) {
    if bytes.ptr.is_null() {
        return;
    }
    // SAFETY: a boxed slice of `len` bytes from `cmux_design_call`.
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes.ptr, bytes.len)) });
}

// Window, pointer and scroll policy: typed calls for the per-event decisions (a mouse move, a
// scroll, a drag), which skip the JSON round trip. Each is the pure function its JSON op runs.

/// A rect (`CGRect`): origin and size.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<CmuxDesignRect> for crate::window::Rect {
    fn from(r: CmuxDesignRect) -> Self {
        Self::new(r.x, r.y, r.width, r.height)
    }
}

/// `window.scrollEdgesHidden`'s top edge bit.
pub const CMUX_DESIGN_SCROLL_EDGE_TOP: u32 = 1;
/// `window.scrollEdgesHidden`'s bottom edge bit.
pub const CMUX_DESIGN_SCROLL_EDGE_BOTTOM: u32 = 2;

/// `ScrollEdges.hidden(visible:document:isFlipped:)` (`window.scrollEdgesHidden`): the edges with
/// content past them, as `CMUX_DESIGN_SCROLL_EDGE_TOP | CMUX_DESIGN_SCROLL_EDGE_BOTTOM`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_design_scroll_edges_hidden(
    visible: CmuxDesignRect,
    document: CmuxDesignRect,
    flipped: bool,
) -> u32 {
    crate::window::policy::scroll::hidden_edges(&visible.into(), &document.into(), flipped)
}

/// `computeHovering`'s facts (`window.pointerHovers`); `has_pointer`/`has_region` mark the
/// optional `pointer` and `region` (no region: the bounds).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignHoverFacts {
    pub in_window: bool,
    pub hidden: bool,
    pub hoverable: bool,
    pub window_visible: bool,
    pub requires_key: bool,
    pub is_key: bool,
    pub synthetic: bool,
    pub has_pointer: bool,
    pub pointer_x: f64,
    pub pointer_y: f64,
    pub has_region: bool,
    pub region: CmuxDesignRect,
    pub bounds: CmuxDesignRect,
    pub visible_rect: CmuxDesignRect,
}

/// Not hovering; no topmost read.
pub const CMUX_DESIGN_HOVER_NO: i32 = 0;
/// Hovering when the topmost check says so.
pub const CMUX_DESIGN_HOVER_IF_TOPMOST: i32 = 1;

/// `window.pointerHovers` for one mouse move: `CMUX_DESIGN_HOVER_NO` or
/// `CMUX_DESIGN_HOVER_IF_TOPMOST`; `CMUX_DESIGN_ERR_NULL` for a null `facts`.
///
/// # Safety
///
/// `facts` is null or readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_design_pointer_hover_check(
    facts: *const CmuxDesignHoverFacts,
) -> i32 {
    use crate::window::Point;
    use crate::window::policy::pointer::{HoverCheck, HoverFacts, hover_check};
    if facts.is_null() {
        return CMUX_DESIGN_ERR_NULL;
    }
    // SAFETY: readable per the contract.
    let f = unsafe { *facts };
    let facts = HoverFacts {
        in_window: f.in_window,
        hidden: f.hidden,
        hoverable: f.hoverable,
        window_visible: f.window_visible,
        requires_key: f.requires_key,
        is_key: f.is_key,
        synthetic: f.synthetic,
        pointer: f.has_pointer.then_some(Point { x: f.pointer_x, y: f.pointer_y }),
        region: f.has_region.then_some(f.region.into()),
        bounds: f.bounds.into(),
        visible_rect: f.visible_rect.into(),
    };
    match hover_check(&facts) {
        HoverCheck::No => CMUX_DESIGN_HOVER_NO,
        HoverCheck::IfTopmost => CMUX_DESIGN_HOVER_IF_TOPMOST,
    }
}

/// One `HoverReveal`'s state (`window.hoverRevealStep`'s `reveal`).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignHoverReveal {
    pub is_enabled: bool,
    pub pointer_inside: bool,
    pub holds: i64,
    pub focus_inside: bool,
    pub rest_alpha: f64,
    pub generation: i64,
}

/// `isEnabled = flag`.
pub const CMUX_DESIGN_HOVER_REVEAL_SET_ENABLED: u32 = 0;
/// The pointer is inside (`flag`) or not.
pub const CMUX_DESIGN_HOVER_REVEAL_POINTER: u32 = 1;
/// The focus is inside (`flag`) or not.
pub const CMUX_DESIGN_HOVER_REVEAL_FOCUS: u32 = 2;
/// `hold()`.
pub const CMUX_DESIGN_HOVER_REVEAL_HOLD: u32 = 3;
/// A hold of `generation` ends.
pub const CMUX_DESIGN_HOVER_REVEAL_END_HOLD: u32 = 4;
/// The region moves to another window.
pub const CMUX_DESIGN_HOVER_REVEAL_WINDOW_WILL_CHANGE: u32 = 5;
/// `restAlpha = alpha`.
pub const CMUX_DESIGN_HOVER_REVEAL_REST_ALPHA: u32 = 6;

/// A `HoverReveal` event: `kind` is a `CMUX_DESIGN_HOVER_REVEAL_*`; `flag`, `generation` and
/// `alpha` are read by the kinds that take them.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignHoverRevealEvent {
    pub kind: u32,
    pub flag: bool,
    pub generation: i64,
    pub alpha: f64,
}

/// What the app does after the event (`window.hoverRevealStep`'s reply); `has_alpha` and
/// `has_hold_generation` mark the optional fields.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignHoverRevealStep {
    pub state_changed: bool,
    pub reveal_changed: bool,
    pub has_alpha: bool,
    pub alpha: f64,
    pub animates: bool,
    pub has_hold_generation: bool,
    pub hold_generation: i64,
    pub is_revealed: bool,
    pub view_alpha: f64,
}

/// `window.hoverRevealStep` for one tracking event: updates `*reveal` and writes `*out`.
/// `CMUX_DESIGN_ERR_NULL` for a null pointer, `CMUX_DESIGN_ERR_INVALID` for an unknown kind.
///
/// # Safety
///
/// `reveal` is readable and writable; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_design_hover_reveal_step(
    reveal: *mut CmuxDesignHoverReveal,
    event: CmuxDesignHoverRevealEvent,
    out: *mut CmuxDesignHoverRevealStep,
) -> i32 {
    use crate::window::policy::hover_reveal::{HoverReveal, HoverRevealEvent, HoverRevealState};
    if reveal.is_null() || out.is_null() {
        return CMUX_DESIGN_ERR_NULL;
    }
    let event = match event.kind {
        CMUX_DESIGN_HOVER_REVEAL_SET_ENABLED => {
            HoverRevealEvent::SetEnabled { enabled: event.flag }
        }
        CMUX_DESIGN_HOVER_REVEAL_POINTER => HoverRevealEvent::Pointer { inside: event.flag },
        CMUX_DESIGN_HOVER_REVEAL_FOCUS => HoverRevealEvent::Focus { inside: event.flag },
        CMUX_DESIGN_HOVER_REVEAL_HOLD => HoverRevealEvent::Hold,
        CMUX_DESIGN_HOVER_REVEAL_END_HOLD => {
            HoverRevealEvent::EndHold { generation: event.generation }
        }
        CMUX_DESIGN_HOVER_REVEAL_WINDOW_WILL_CHANGE => HoverRevealEvent::WindowWillChange,
        CMUX_DESIGN_HOVER_REVEAL_REST_ALPHA => HoverRevealEvent::RestAlpha { alpha: event.alpha },
        _ => return CMUX_DESIGN_ERR_INVALID,
    };
    // SAFETY: readable per the contract.
    let r = unsafe { *reveal };
    let mut state = HoverReveal {
        state: HoverRevealState {
            is_enabled: r.is_enabled,
            pointer_inside: r.pointer_inside,
            holds: r.holds,
            focus_inside: r.focus_inside,
        },
        rest_alpha: r.rest_alpha,
        generation: r.generation,
    };
    let step = state.step(event);
    let next = CmuxDesignHoverReveal {
        is_enabled: state.state.is_enabled,
        pointer_inside: state.state.pointer_inside,
        holds: state.state.holds,
        focus_inside: state.state.focus_inside,
        rest_alpha: state.rest_alpha,
        generation: state.generation,
    };
    let reply = CmuxDesignHoverRevealStep {
        state_changed: step.state_changed,
        reveal_changed: step.reveal_changed,
        has_alpha: step.alpha.is_some(),
        alpha: step.alpha.unwrap_or(0.0),
        animates: step.animates,
        has_hold_generation: step.hold_generation.is_some(),
        hold_generation: step.hold_generation.unwrap_or(0),
        is_revealed: state.is_revealed(),
        view_alpha: state.view_alpha(),
    };
    // SAFETY: writable per the contract.
    unsafe {
        reveal.write(next);
        out.write(reply);
    }
    CMUX_DESIGN_OK
}

/// `ThinScrollerTrack` (`window.thinScrollerTrack`'s `track`).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CmuxDesignThinScrollerTrack {
    pub slot_start: f64,
    pub slot_length: f64,
    pub knob_start: f64,
    pub knob_length: f64,
}

impl From<CmuxDesignThinScrollerTrack> for crate::window::policy::scroll::Track {
    fn from(t: CmuxDesignThinScrollerTrack) -> Self {
        Self {
            slot_start: t.slot_start,
            slot_length: t.slot_length,
            knob_start: t.knob_start,
            knob_length: t.knob_length,
        }
    }
}

/// `ThinScrollerTrack.Part.before`.
pub const CMUX_DESIGN_THIN_SCROLLER_BEFORE: u32 = 0;
/// `ThinScrollerTrack.Part.knob`.
pub const CMUX_DESIGN_THIN_SCROLLER_KNOB: u32 = 1;
/// `ThinScrollerTrack.Part.after`.
pub const CMUX_DESIGN_THIN_SCROLLER_AFTER: u32 = 2;

/// `ThinScrollerTrack.part(at:)` for a press or a page loop's turn: a `CMUX_DESIGN_THIN_SCROLLER_*`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_design_thin_scroller_part(
    track: CmuxDesignThinScrollerTrack,
    position: f64,
) -> u32 {
    use crate::window::policy::scroll::{Part, Track};
    match Track::from(track).part(position) {
        Part::Before => CMUX_DESIGN_THIN_SCROLLER_BEFORE,
        Part::Knob => CMUX_DESIGN_THIN_SCROLLER_KNOB,
        Part::After => CMUX_DESIGN_THIN_SCROLLER_AFTER,
    }
}

/// `ThinScrollerTrack.value(knobStart:)` for each drag event: the scroll value 0…1.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_design_thin_scroller_value(
    track: CmuxDesignThinScrollerTrack,
    knob_start: f64,
) -> f64 {
    crate::window::policy::scroll::Track::from(track).value_at_knob_start(knob_start)
}
