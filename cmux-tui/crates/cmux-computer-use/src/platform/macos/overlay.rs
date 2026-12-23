//! The agent cursor of the Rust worker on macOS (the Screen Sharing
//! helper's `__computer-use-worker`; cmux Remote's Swift worker draws its
//! own, `AgentCursorOverlay.swift`): cmux Computer Use's blue kite (its logo
//! without the tile) in a borderless,
//! click-through, non-activating panel above every window, on every Space.
//! The process never activates (accessory policy, `orderFrontRegardless`),
//! so drawing takes no focus from the person.
//!
//! AppKit runs on the main thread, so the worker that draws must start
//! through [`run_with_app`]: the main thread runs the application and the
//! worker runs on its own thread. Without it (tests, a worker not on the
//! main thread) [`cursor_overlay`] is [`NoCursor`]. Events go to a glide
//! thread ([`crate::cursor_draw`] decides where and when), which hands each
//! frame's panel origin to the main queue.

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use objc2::encode::{Encode, Encoding};
use objc2::msg_send;
use objc2::rc::{Allocated, Retained, autoreleasepool};
use objc2::runtime::{AnyClass, AnyObject, Bool};

use super::cgwindows::{self, CgWindow};
use super::sys::{CFRelease, CFTypeRef, CGDisplayBounds, CGMainDisplayID};
use crate::cursor::{CursorEvent, CursorSink, NoCursor};
use crate::cursor_draw::{Draw, LINGER, Track, codex_glide, first_show};
use crate::desktop::Point;

/// The panel's side, in points.
pub const SIZE: f64 = 24.0;
/// The kite's tip inside the panel (points from its top-left): the event's
/// point is where it lands.
const TIP: Point = Point { x: 2.5, y: 2.5 };
/// 120 Hz frame step matching `CmuxAgentCursor` `GlideMotion.dt`.
const FRAME: Duration = Duration::from_millis(8);
/// How often a resting cursor re-checks its target window's visibility and
/// z-order so covering, minimizing, hiding, or switching Spaces hides it and
/// raising the target window puts the cursor back directly above it.
const REPLACE: Duration = Duration::from_millis(100);
/// Session-key prefix of Show Cursor's spotlight (`worker.rs`): the only
/// cursor drawn above every window, since it exists to be found.
const SPOTLIGHT_PREFIX: &str = "spotlight:";
/// Window-pinned collection behavior: canJoinAllSpaces | stationary | ignoresCycle |
/// fullScreenAuxiliary so the cursor renders across secondary displays ("Displays have separate
/// Spaces") and full-screen Spaces while `level` and `orderWindow:relativeTo:` keep it directly
/// above the target window (behind foreground apps).
const WINDOW_BEHAVIOR: usize = 1 | 16 | 64 | 256;
/// macOS system chrome begins at `kCGDockWindowLevel` (20): Dock (20), Notification Center (23),
/// Menubar (24), Window Server status indicators, etc.
const DOCK_LAYER: i64 = 20;
/// Spotlight collection behavior: canJoinAllSpaces | stationary | ignoresCycle | fullScreenAuxiliary.
const SPOTLIGHT_BEHAVIOR: usize = 1 | 16 | 64 | 256;
/// Pixels per point the kite is drawn at (sharp on Retina, scaled on 1x).
const SCALE: f64 = 2.0;

/// cmux Computer Use's logo without its midnight tile: the rounded blue kite
/// of `computerUseTile.png` (webviews, also `ComputerUseIcon.icns`). Its
/// corners in the tile's 192-pixel grid (y down), each with the radius it is
/// rounded by: the tip, the right wing, the notch, the tail.
const KITE: [(f64, f64, f64); 4] =
    [(21.0, 28.0, 16.0), (168.0, 91.0, 8.0), (112.0, 124.0, 6.0), (84.5, 190.0, 15.0)];
/// The rounded tip's apex in the tile's grid: it lands on [`TIP`].
const KITE_APEX: (f64, f64) = (38.4, 45.9);
/// Panel points per tile pixel (the kite is about 19 points across).
const KITE_SCALE: f64 = 0.15;
/// The logo's fill, top-left to bottom-right: sky, cmux blue, deep blue
/// (sampled from the tile), at these places along the gradient.
const KITE_STOPS: [([u8; 3], f64); 3] =
    [([0x62, 0xD8, 0xFB], 0.0), ([0x26, 0x91, 0xFC], 0.45), ([0x30, 0x60, 0xF6], 1.0)];
/// The gradient's ends in the tile's grid.
const KITE_GRADIENT: [(f64, f64); 2] = [(38.4, 45.9), (115.0, 145.0)];

/// A point of the tile's grid in panel points (y down).
fn kite_point((x, y): (f64, f64)) -> (f64, f64) {
    (TIP.x + (x - KITE_APEX.0) * KITE_SCALE, TIP.y + (y - KITE_APEX.1) * KITE_SCALE)
}

static APP_RUNNING: AtomicBool = AtomicBool::new(false);

unsafe extern "C" {
    fn pthread_main_np() -> i32;
    static _dispatch_main_q: u8;
    fn dispatch_async_f(
        queue: *const c_void,
        context: *mut c_void,
        work: extern "C" fn(*mut c_void),
    );
    fn dispatch_sync_f(
        queue: *const c_void,
        context: *mut c_void,
        work: extern "C" fn(*mut c_void),
    );
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGColorSpaceCreateDeviceRGB() -> CFTypeRef;
    fn CGBitmapContextCreate(
        data: *mut c_void,
        width: usize,
        height: usize,
        bits_per_component: usize,
        bytes_per_row: usize,
        space: CFTypeRef,
        bitmap_info: u32,
    ) -> CFTypeRef;
    fn CGBitmapContextCreateImage(context: CFTypeRef) -> CFTypeRef;
    fn CGContextScaleCTM(context: CFTypeRef, sx: f64, sy: f64);
    fn CGContextBeginPath(context: CFTypeRef);
    fn CGContextMoveToPoint(context: CFTypeRef, x: f64, y: f64);
    fn CGContextClosePath(context: CFTypeRef);
    fn CGContextSetRGBFillColor(context: CFTypeRef, r: f64, g: f64, b: f64, a: f64);
    fn CGContextDrawPath(context: CFTypeRef, mode: i32);
    fn CGContextAddArcToPoint(context: CFTypeRef, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64);
    fn CGContextSaveGState(context: CFTypeRef);
    fn CGContextRestoreGState(context: CFTypeRef);
    fn CGContextClip(context: CFTypeRef);
    fn CGContextSetShadowWithColor(context: CFTypeRef, offset: NsSize, blur: f64, color: CFTypeRef);
    fn CGColorCreateGenericRGB(r: f64, g: f64, b: f64, a: f64) -> CFTypeRef;
    fn CGGradientCreateWithColorComponents(
        space: CFTypeRef,
        components: *const f64,
        locations: *const f64,
        count: usize,
    ) -> CFTypeRef;
    fn CGContextDrawLinearGradient(
        context: CFTypeRef,
        gradient: CFTypeRef,
        start: NsPoint,
        end: NsPoint,
        options: u32,
    );
}

#[link(name = "QuartzCore", kind = "framework")]
unsafe extern "C" {}

/// NSPoint / CGPoint, for messages.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
struct NsPoint {
    x: f64,
    y: f64,
}

/// NSSize / CGSize, for messages.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
struct NsSize {
    width: f64,
    height: f64,
}

/// NSRect / CGRect, for messages.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
struct NsRect {
    origin: NsPoint,
    size: NsSize,
}

// SAFETY: the layouts above are CoreGraphics' (two doubles; a point and a size).
unsafe impl Encode for NsPoint {
    const ENCODING: Encoding = Encoding::Struct("CGPoint", &[f64::ENCODING, f64::ENCODING]);
}
// SAFETY: as above.
unsafe impl Encode for NsSize {
    const ENCODING: Encoding = Encoding::Struct("CGSize", &[f64::ENCODING, f64::ENCODING]);
}
// SAFETY: as above.
unsafe impl Encode for NsRect {
    const ENCODING: Encoding = Encoding::Struct("CGRect", &[NsPoint::ENCODING, NsSize::ENCODING]);
}

fn is_main_thread() -> bool {
    // SAFETY: plain libc call.
    unsafe { pthread_main_np() != 0 }
}

/// Runs `work` (the worker) with AppKit on the main thread, so the agent
/// cursor can be drawn, and returns `work`'s code once it returns: the
/// worker thread stops the application, and the main thread hands the code
/// back to its caller. Off the main thread it just runs `work`, with no
/// cursor.
pub fn run_with_app(work: impl FnOnce() -> i32 + Send + 'static) -> i32 {
    if !is_main_thread() {
        return work();
    }
    let Some(app) = shared_application() else {
        return work();
    };
    APP_RUNNING.store(true, Ordering::SeqCst);
    // A worker that panics still stops the application (the guard's drop), with code 101.
    WORKER_CODE.store(101, Ordering::SeqCst);
    let started = std::thread::Builder::new().name("cmux-cu-worker".into()).spawn(move || {
        let _stop = StopAppOnDrop;
        WORKER_CODE.store(work(), Ordering::SeqCst);
    });
    if started.is_err() {
        APP_RUNNING.store(false, Ordering::SeqCst);
        return 1;
    }
    // SAFETY: -[NSApplication run] on the main thread; it returns after `stop_app`.
    unsafe {
        let _: () = msg_send![&*app, run];
    }
    APP_RUNNING.store(false, Ordering::SeqCst);
    WORKER_CODE.load(Ordering::SeqCst)
}

static WORKER_CODE: AtomicI32 = AtomicI32::new(0);

/// Stops the application when the worker thread ends, however it ends.
struct StopAppOnDrop;

impl Drop for StopAppOnDrop {
    fn drop(&mut self) {
        // SAFETY: the main queue runs `stop_app` once, with no context.
        unsafe {
            dispatch_async_f((&raw const _dispatch_main_q).cast(), std::ptr::null_mut(), stop_app);
        }
    }
}

/// On the main queue: `-[NSApp stop:]`, then an application-defined event so
/// `run` sees the stop now (it checks after each event).
extern "C" fn stop_app(_: *mut c_void) {
    let Some(cls) = AnyClass::get(c"NSApplication") else { return };
    let Some(event_cls) = AnyClass::get(c"NSEvent") else { return };
    autoreleasepool(|_| {
        // SAFETY: AppKit on the main queue; the event is NSEventTypeApplicationDefined (15),
        // posted at the head of the queue.
        unsafe {
            let app: Option<Retained<AnyObject>> = msg_send![cls, sharedApplication];
            let Some(app) = app else { return };
            let none: *const AnyObject = std::ptr::null();
            let _: () = msg_send![&*app, stop: none];
            let event: Option<Retained<AnyObject>> = msg_send![
                event_cls,
                otherEventWithType: 15usize,
                location: NsPoint { x: 0.0, y: 0.0 },
                modifierFlags: 0usize,
                timestamp: 0.0f64,
                windowNumber: 0isize,
                context: none,
                subtype: 0i16,
                data1: 0isize,
                data2: 0isize
            ];
            if let Some(event) = event {
                let _: () = msg_send![&*app, postEvent: &*event, atStart: Bool::YES];
            }
        }
    });
}

/// Puts the helper in front as a regular app while macOS's Camera dialog is up (`on`), and back to
/// the accessory policy once it is answered. tccd delays the dialog of an accessory process even
/// while it is the front process ("Delaying prompt"; 2026-12-22, the helper's ask was never seen),
/// so for the dialog the helper is a regular app: its Dock icon shows until the answer.
pub(super) fn dialog_presence(on: bool) {
    extern "C" fn run(context: *mut c_void) {
        let on = !context.is_null();
        let Some(cls) = AnyClass::get(c"NSApplication") else { return };
        autoreleasepool(|_| {
            // SAFETY: AppKit on the main queue: +sharedApplication, -setActivationPolicy: (0
            // regular, 1 accessory) and -activateIgnoringOtherApps:.
            unsafe {
                let app: Option<Retained<AnyObject>> = msg_send![cls, sharedApplication];
                let Some(app) = app else { return };
                let _: Bool =
                    msg_send![&*app, setActivationPolicy: if on { 0isize } else { 1isize }];
                if on {
                    let _: () = msg_send![&*app, activateIgnoringOtherApps: Bool::YES];
                }
            }
        });
    }
    if !APP_RUNNING.load(Ordering::SeqCst) {
        return;
    }
    let context =
        if on { std::ptr::NonNull::<c_void>::dangling().as_ptr() } else { std::ptr::null_mut() };
    // SAFETY: the main queue lives for the process; `run` reads only whether `context` is null.
    // Putting the helper in front waits for it (the ask follows at once), unless this is the main
    // thread; going back never waits.
    unsafe {
        let main = (&raw const _dispatch_main_q).cast();
        if on && !is_main_thread() {
            dispatch_sync_f(main, context, run);
        } else {
            dispatch_async_f(main, context, run);
        }
    }
}

/// `NSApplication.shared` with the accessory policy: no Dock icon, no menu
/// bar, activated only for macOS's Camera dialog ([`dialog_presence`]).
fn shared_application() -> Option<Retained<AnyObject>> {
    let cls = AnyClass::get(c"NSApplication")?;
    // SAFETY: +[NSApplication sharedApplication] and -setActivationPolicy: on the main thread.
    unsafe {
        let app: Option<Retained<AnyObject>> = msg_send![cls, sharedApplication];
        let app = app?;
        // NSApplicationActivationPolicyAccessory.
        let _: Bool = msg_send![&*app, setActivationPolicy: 1isize];
        Some(app)
    }
}

enum Msg {
    Event(CursorEvent),
    TargetWindow { session: String, window_id: Option<u32> },
}

fn parse_cg_window_id(id: &str) -> Option<u32> {
    id.strip_prefix("w:").unwrap_or(id).parse::<u32>().ok()
}

/// The macOS agent cursor, when AppKit runs ([`run_with_app`]).
pub fn cursor_overlay() -> Arc<dyn CursorSink> {
    if !APP_RUNNING.load(Ordering::SeqCst) {
        return Arc::new(NoCursor);
    }
    let (tx, rx) = mpsc::channel();
    match std::thread::Builder::new().name("cmux-cu-cursor".into()).spawn(move || glide_loop(rx)) {
        Ok(_) => Arc::new(Overlay(tx)),
        Err(_) => Arc::new(NoCursor),
    }
}

struct Overlay(Sender<Msg>);

impl CursorSink for Overlay {
    fn show(&self, event: CursorEvent) {
        let _ = self.0.send(Msg::Event(event));
    }

    fn set_target_window(&self, session: &str, window_id: Option<&str>) {
        let _ = self.0.send(Msg::TargetWindow {
            session: session.to_string(),
            window_id: window_id.and_then(parse_cg_window_id),
        });
    }
}

/// One change to the panel, run on the main queue.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Op {
    /// Put the tip at this point (global desktop points, top-left origin) and show it,
    /// z-ordered directly above `window_id` when set (hidden if occluded or off-screen),
    /// or floating above every window only when `spotlight` is true.
    Show {
        tip: Point,
        window_id: Option<u32>,
        spotlight: bool,
    },
    Hide,
}

/// Where the cursor panel belongs in the window server's z-order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Placement {
    /// Target window is off-screen (minimized, hidden, another Space) or covered at `tip`
    /// by a window in front of it (such as cmux): hide the panel.
    Hidden,
    /// Target window is visible at `tip`: place the panel at `level`, immediately above `window_id`,
    /// so windows in front of the target naturally cover the cursor.
    AboveWindow { window_id: u32, level: i64 },
    /// No target window (display-level action or explicit Show Cursor spotlight): float on top.
    AlwaysOnTop,
}

/// A usable window contains the tip in its current bounds. The cursor must
/// disappear if its target moves or shrinks out from under its last point.
/// Half-open bounds match the window's pixel extent.
fn contains_tip(w: &CgWindow, tip: Point) -> bool {
    w.alpha > 0.0
        && w.frame.width >= 2.0
        && w.frame.height >= 2.0
        && tip.x >= w.frame.x
        && tip.x < w.frame.x + w.frame.width
        && tip.y >= w.frame.y
        && tip.y < w.frame.y + w.frame.height
}

/// The window an action at `tip` lands on: the frontmost visible app window under
/// it in `on_screen` (front to back), excluding this process's own panel and system chrome.
pub(super) fn window_at(tip: Point, on_screen: &[CgWindow], own_pid: i32) -> Option<u32> {
    on_screen
        .iter()
        .find(|w| w.pid != own_pid && w.layer < DOCK_LAYER && contains_tip(w, tip))
        .map(|w| w.id)
}

/// Decides whether and at what z-order to show the cursor at `tip`, given `on_screen`
/// windows ordered front-to-back (`cgwindows::on_screen()`).
pub(super) fn placement_for(
    tip: Point,
    window_id: Option<u32>,
    on_screen: &[CgWindow],
    own_pid: i32,
) -> Placement {
    let Some(wid) = window_id else {
        return Placement::AlwaysOnTop;
    };
    let Some((idx, target)) = on_screen.iter().enumerate().find(|(_, w)| w.id == wid) else {
        return Placement::Hidden;
    };
    if !contains_tip(target, tip) {
        return Placement::Hidden;
    }
    // Only a window on the target's own layer hides the cursor. The panel is
    // ordered right above the target at the target's level, so the window
    // server already draws every higher layer over it: the Dock, the menu
    // bar, floating panels. On macOS 27 the Dock's layer-20 window spans the
    // whole main display (mostly transparent), so counting higher layers hid
    // the cursor on every window of that display.
    let occluded = on_screen[..idx]
        .iter()
        .any(|w| w.pid != own_pid && w.layer == target.layer && contains_tip(w, tip));
    if occluded {
        Placement::Hidden
    } else {
        Placement::AboveWindow { window_id: wid, level: target.layer }
    }
}

/// Follows the events: a new point starts a glide from where the tip is now;
/// frames step it until it arrives.
fn glide_loop(rx: Receiver<Msg>) {
    let mut track = Track::default();
    let mut tip: Option<Point> = None;
    let mut glide_from = Point::default();
    let mut glide_to: Option<(Point, Instant)> = None;
    let mut last_event = Instant::now();
    let mut last_placement = Instant::now();
    let mut session_windows: HashMap<String, u32> = HashMap::new();
    let mut active_window: Option<u32> = None;
    let mut active_spotlight = false;
    loop {
        let wait = match (glide_to.is_some(), track.shown()) {
            (true, _) => FRAME,
            // A drawn cursor's backstop (classic cmux's feed freshness): see LINGER.
            // A cursor on a window re-checks visibility and z-order meanwhile: see REPLACE.
            (false, true) => {
                let linger = LINGER.saturating_sub(last_event.elapsed());
                if tip.is_some() && active_window.is_some() {
                    linger.min(REPLACE.saturating_sub(last_placement.elapsed()))
                } else {
                    linger
                }
            }
            (false, false) => Duration::from_secs(3600),
        };
        let received = rx.recv_timeout(wait);
        match received {
            Ok(Msg::TargetWindow { session, window_id }) => {
                if let Some(wid) = window_id {
                    session_windows.insert(session, wid);
                } else {
                    session_windows.remove(&session);
                }
            }
            Ok(Msg::Event(event)) => {
                let session = event.session().to_string();
                let target_window = session_windows.get(&session).copied();
                let draw = track.apply(&event);
                if track.owner() == Some(session.as_str()) {
                    last_event = Instant::now();
                }
                match draw {
                    Draw::Glide(at) => {
                        // Only Show Cursor's spotlight floats above every window. Any other
                        // action stays pinned to its target window (or the window under `at`
                        // for screen-coordinate calls) and hides if none is resolved.
                        active_spotlight = session.starts_with(SPOTLIGHT_PREFIX);
                        active_window = if active_spotlight {
                            None
                        } else {
                            target_window.or_else(|| {
                                window_at(at, &cgwindows::on_screen(), std::process::id() as i32)
                            })
                        };
                        match tip {
                            // First show: from the person's real pointer, z-ordered with the
                            // target window from the first frame, then a glide to the point
                            // (#74466). The spotlight shows where the cursor was, at once.
                            None => {
                                let pointer = if active_spotlight {
                                    None
                                } else {
                                    super::idle::pointer_location()
                                };
                                let (start, to) = first_show(at, pointer);
                                tip = Some(start);
                                on_main(Op::Show {
                                    tip: start,
                                    window_id: active_window,
                                    spotlight: active_spotlight,
                                });
                                last_placement = Instant::now();
                                if let Some(to) = to {
                                    glide_from = start;
                                    glide_to = Some((to, Instant::now()));
                                }
                            }
                            Some(now) => {
                                glide_from = now;
                                glide_to = Some((at, Instant::now()));
                            }
                        }
                    }
                    Draw::Hide => {
                        session_windows.remove(&session);
                        tip = None;
                        glide_to = None;
                        active_window = None;
                        active_spotlight = false;
                        on_main(Op::Hide);
                    }
                    Draw::Nothing => {
                        if matches!(
                            event,
                            CursorEvent::Hide { .. } | CursorEvent::Refused { ends: true, .. }
                        ) {
                            session_windows.remove(&session);
                        }
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                on_main(Op::Hide);
                return;
            }
        }
        // Check expiry even when unrelated sessions keep the channel busy.
        // Their events cannot extend the lifetime of the visible pointer.
        if glide_to.is_none() && track.shown() && last_event.elapsed() >= LINGER {
            if let Some(owner) = track.owner() {
                session_windows.remove(owner);
            }
            if track.expire() == Draw::Hide {
                tip = None;
                active_window = None;
                active_spotlight = false;
                on_main(Op::Hide);
            }
        }
        if let Some((to, start)) = glide_to {
            let (at, settled) = codex_glide(glide_from, to, start.elapsed());
            tip = Some(at);
            on_main(Op::Show { tip: at, window_id: active_window, spotlight: active_spotlight });
            last_placement = Instant::now();
            if settled {
                glide_to = None;
            }
        } else if track.shown()
            && !active_spotlight
            && last_placement.elapsed() >= REPLACE
            && let (Some(at), Some(window_id)) = (tip, active_window)
        {
            // Revalidate resting cursors even when other sessions keep the
            // message channel busy enough to prevent a receive timeout.
            on_main(Op::Show { tip: at, window_id: Some(window_id), spotlight: false });
            last_placement = Instant::now();
        }
    }
}

fn on_main(op: Op) {
    extern "C" fn run(context: *mut c_void) {
        // SAFETY: the Box this was made from in on_main, run once.
        let op = unsafe { Box::from_raw(context.cast::<Op>()) };
        autoreleasepool(|_| apply(*op));
    }
    let context = Box::into_raw(Box::new(op)).cast::<c_void>();
    // SAFETY: the main queue lives for the process; `run` takes ownership of `context`.
    unsafe {
        dispatch_async_f((&raw const _dispatch_main_q).cast(), context, run);
    }
}

thread_local! {
    /// The panel (main thread only).
    static PANEL: RefCell<Option<Retained<AnyObject>>> = const { RefCell::new(None) };
}

/// The panel's origin (AppKit: bottom-left of the primary screen, y up) that
/// puts the arrow's tip at `tip` (global desktop points, y down).
fn panel_origin(tip: Point, primary_height: f64) -> (f64, f64) {
    (tip.x - TIP.x, primary_height - tip.y - (SIZE - TIP.y))
}

fn apply(op: Op) {
    PANEL.with(|cell| {
        let mut panel = cell.borrow_mut();
        match op {
            Op::Hide => {
                if let Some(p) = panel.as_deref() {
                    // SAFETY: -[NSWindow orderOut:] on the main thread.
                    unsafe {
                        let _: () = msg_send![p, orderOut: None::<&AnyObject>];
                    }
                }
            }
            Op::Show { tip, window_id, spotlight } => {
                let placement = if spotlight {
                    Placement::AlwaysOnTop
                } else {
                    match window_id {
                        Some(_) => placement_for(
                            tip,
                            window_id,
                            &cgwindows::on_screen(),
                            std::process::id() as i32,
                        ),
                        None => Placement::Hidden,
                    }
                };
                if placement == Placement::Hidden {
                    if let Some(p) = panel.as_deref() {
                        // SAFETY: -[NSWindow orderOut:] on the main thread.
                        unsafe {
                            let _: () = msg_send![p, orderOut: None::<&AnyObject>];
                        }
                    }
                    return;
                }
                if panel.is_none() {
                    *panel = make_panel();
                }
                let Some(p) = panel.as_deref() else { return };
                // SAFETY: CGMainDisplayID and CGDisplayBounds are plain calls.
                let primary = unsafe { CGDisplayBounds(CGMainDisplayID()) }.size.height;
                let (x, y) = panel_origin(tip, primary);
                // SAFETY: main-thread AppKit calls; neither activates this process.
                unsafe {
                    match placement {
                        Placement::AboveWindow { window_id, level } => {
                            let cur_behavior: usize = msg_send![p, collectionBehavior];
                            if cur_behavior != WINDOW_BEHAVIOR {
                                let _: () = msg_send![p, setCollectionBehavior: WINDOW_BEHAVIOR];
                            }
                            let cur_level: isize = msg_send![p, level];
                            if cur_level != level as isize {
                                let _: () = msg_send![p, setLevel: level as isize];
                            }
                            let _: () = msg_send![p, setFrameOrigin: NsPoint { x, y }];
                            // NSWindowOrderingModeAbove = 1: right above the target window on the
                            // same layer, behind any foreground app covering it.
                            let _: () =
                                msg_send![p, orderWindow: 1isize, relativeTo: window_id as isize];
                        }
                        Placement::AlwaysOnTop => {
                            // Show Cursor spotlight only: above menus and full-screen apps.
                            let cur_behavior: usize = msg_send![p, collectionBehavior];
                            if cur_behavior != SPOTLIGHT_BEHAVIOR {
                                let _: () = msg_send![p, setCollectionBehavior: SPOTLIGHT_BEHAVIOR];
                            }
                            let cur_level: isize = msg_send![p, level];
                            if cur_level != 1000isize {
                                let _: () = msg_send![p, setLevel: 1000isize];
                            }
                            let _: () = msg_send![p, setFrameOrigin: NsPoint { x, y }];
                            let _: () = msg_send![p, orderFrontRegardless];
                        }
                        Placement::Hidden => {}
                    }
                }
            }
        }
    });
}

fn make_panel() -> Option<Retained<AnyObject>> {
    let panel_class = AnyClass::get(c"NSPanel")?;
    let color_class = AnyClass::get(c"NSColor")?;
    let rect =
        NsRect { origin: NsPoint { x: 0.0, y: 0.0 }, size: NsSize { width: SIZE, height: SIZE } };
    // Borderless (0) | NSWindowStyleMaskNonactivatingPanel (1 << 7).
    let style: usize = 1 << 7;
    // SAFETY: NSPanel creation and setup with documented selectors, on the main thread.
    unsafe {
        let alloc: Allocated<AnyObject> = msg_send![panel_class, alloc];
        let panel: Option<Retained<AnyObject>> = msg_send![
            alloc,
            initWithContentRect: rect,
            styleMask: style,
            backing: 2usize,
            defer: Bool::NO
        ];
        let panel = panel?;
        let clear: Option<Retained<AnyObject>> = msg_send![color_class, clearColor];
        let _: () = msg_send![&*panel, setOpaque: Bool::NO];
        if let Some(clear) = clear.as_deref() {
            let _: () = msg_send![&*panel, setBackgroundColor: clear];
        }
        let _: () = msg_send![&*panel, setIgnoresMouseEvents: Bool::YES];
        let _: () = msg_send![&*panel, setHasShadow: Bool::NO];
        let _: () = msg_send![&*panel, setHidesOnDeactivate: Bool::NO];
        let _: () = msg_send![&*panel, setReleasedWhenClosed: Bool::NO];
        let _: () = msg_send![&*panel, setCanHide: Bool::NO];
        let _: () = msg_send![&*panel, setLevel: 0isize];
        let _: () = msg_send![&*panel, setCollectionBehavior: WINDOW_BEHAVIOR];
        let view: Option<Retained<AnyObject>> = msg_send![&*panel, contentView];
        if let Some(view) = view.as_deref() {
            let _: () = msg_send![view, setWantsLayer: Bool::YES];
            let layer: Option<Retained<AnyObject>> = msg_send![view, layer];
            if let (Some(layer), Some(image)) = (layer.as_deref(), arrow_image()) {
                // A CGImage is a CF object, which -setContents: takes as an id.
                let _: () = msg_send![layer, setContents: &*image.cast::<AnyObject>()];
                let _: () = msg_send![layer, setContentsScale: SCALE];
                CFRelease(image);
            }
        }
        Some(panel)
    }
}

/// The kite as a +1 CGImage on a clear background (no tile).
fn arrow_image() -> Option<CFTypeRef> {
    let (_, image) = kite_bitmap(true)?;
    image
}

/// Draws the kite into a fresh RGBA bitmap ([`SIZE`] points at [`SCALE`]):
/// a +1 CGImage of it when `image`, else its pixels (premultiplied, rows
/// top-down).
fn kite_bitmap(image: bool) -> Option<(Vec<u8>, Option<CFTypeRef>)> {
    let px = (SIZE * SCALE) as usize;
    // The image's own memory when it makes one (the image may keep using it), else ours.
    let mut pixels = if image { Vec::new() } else { vec![0_u8; px * px * 4] };
    let data = if image { std::ptr::null_mut() } else { pixels.as_mut_ptr().cast::<c_void>() };
    // SAFETY: a bitmap context over CoreGraphics' memory or `pixels`, which outlives it
    // (released below); every CoreGraphics object made here is released before returning.
    unsafe {
        let space = CGColorSpaceCreateDeviceRGB();
        // kCGImageAlphaPremultipliedLast.
        let ctx = CGBitmapContextCreate(data, px, px, 8, px * 4, space, 1);
        if ctx.is_null() {
            CFRelease(space);
            return None;
        }
        CGContextScaleCTM(ctx, SCALE, SCALE);
        // The context is y up; the kite's points are y down.
        let at = |p: (f64, f64)| {
            let (x, y) = kite_point(p);
            NsPoint { x, y: SIZE - y }
        };
        let add_kite = || {
            CGContextBeginPath(ctx);
            let n = KITE.len();
            let (last, first) = (KITE[n - 1], KITE[0]);
            let start = at(((last.0 + first.0) / 2.0, (last.1 + first.1) / 2.0));
            CGContextMoveToPoint(ctx, start.x, start.y);
            for i in 0..n {
                let (x, y, radius) = KITE[i];
                let (nx, ny, _) = KITE[(i + 1) % n];
                let (corner, next) = (at((x, y)), at((nx, ny)));
                CGContextAddArcToPoint(
                    ctx,
                    corner.x,
                    corner.y,
                    next.x,
                    next.y,
                    radius * KITE_SCALE,
                );
            }
            CGContextClosePath(ctx);
        };
        // A soft shadow under the kite, so it reads on light and dark content alike.
        // Shadow offset and blur are in device pixels (not scaled by the CTM): SCALE times the points.
        let shadow = CGColorCreateGenericRGB(0.0, 0.05, 0.2, 0.45);
        CGContextSaveGState(ctx);
        if !shadow.is_null() {
            let (offset, blur) = (NsSize { width: 0.0, height: -0.5 * SCALE }, 1.5 * SCALE);
            CGContextSetShadowWithColor(ctx, offset, blur, shadow);
        }
        let (deep, _) = KITE_STOPS[KITE_STOPS.len() - 1];
        let [r, g, b] = deep.map(|c| f64::from(c) / 255.0);
        CGContextSetRGBFillColor(ctx, r, g, b, 1.0);
        add_kite();
        // kCGPathFill.
        CGContextDrawPath(ctx, 0);
        CGContextRestoreGState(ctx);
        if !shadow.is_null() {
            CFRelease(shadow);
        }
        // The logo's gradient, clipped to the kite.
        let mut components = Vec::with_capacity(KITE_STOPS.len() * 4);
        let mut locations = Vec::with_capacity(KITE_STOPS.len());
        for (rgb, location) in KITE_STOPS {
            components.extend(rgb.map(|c| f64::from(c) / 255.0));
            components.push(1.0);
            locations.push(location);
        }
        let gradient = CGGradientCreateWithColorComponents(
            space,
            components.as_ptr(),
            locations.as_ptr(),
            KITE_STOPS.len(),
        );
        CFRelease(space);
        if !gradient.is_null() {
            CGContextSaveGState(ctx);
            add_kite();
            CGContextClip(ctx);
            let (from, to) = (at(KITE_GRADIENT[0]), at(KITE_GRADIENT[1]));
            // Extend past both ends.
            CGContextDrawLinearGradient(ctx, gradient, from, to, 3);
            CGContextRestoreGState(ctx);
            CFRelease(gradient);
        }
        let image = if image {
            let made = CGBitmapContextCreateImage(ctx);
            (!made.is_null()).then_some(made)
        } else {
            None
        };
        CFRelease(ctx);
        Some((pixels, image))
    }
}

/// The kite's pixels and side in pixels, for tests.
#[cfg(test)]
pub(super) fn kite_pixels_for_tests() -> Option<(Vec<u8>, usize)> {
    kite_bitmap(false).map(|(pixels, _)| (pixels, (SIZE * SCALE) as usize))
}

/// The panel point (y down) a point of the tile's grid lands on, for tests.
#[cfg(test)]
pub(super) fn kite_point_for_tests(p: (f64, f64)) -> (f64, f64) {
    kite_point(p)
}

#[cfg(test)]
pub(super) fn tip_origin_for_tests(tip: Point, primary_height: f64) -> (f64, f64) {
    panel_origin(tip, primary_height)
}

#[cfg(test)]
mod z_order_tests {
    use super::{Placement, placement_for, window_at};
    use crate::desktop::{Point, Rect};
    use crate::platform::macos::cgwindows::CgWindow;

    #[test]
    fn cursor_hides_under_two_stacked_foreground_apps_and_resolves_window_at() {
        let win = |id, pid, layer, frame| CgWindow {
            id,
            pid,
            layer,
            frame,
            title: String::new(),
            on_screen: true,
            alpha: 1.0,
        };
        let own = win(30, 999, 0, Rect { x: 0.0, y: 0.0, width: 24.0, height: 24.0 });
        let app2 = win(11, 101, 0, Rect { x: 750.0, y: 50.0, width: 200.0, height: 500.0 });
        let cmux = win(10, 100, 0, Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 });
        let target = win(20, 200, 0, Rect { x: 100.0, y: 100.0, width: 900.0, height: 400.0 });
        let stacked = vec![own, app2, cmux, target];

        assert_eq!(
            placement_for(Point { x: 850.0, y: 200.0 }, Some(20), &stacked, 999),
            Placement::Hidden
        );
        assert_eq!(
            placement_for(Point { x: 970.0, y: 200.0 }, Some(20), &stacked, 999),
            Placement::AboveWindow { window_id: 20, level: 0 }
        );
        assert_eq!(window_at(Point { x: 850.0, y: 200.0 }, &stacked, 999), Some(11));
        assert_eq!(window_at(Point { x: 970.0, y: 200.0 }, &stacked, 999), Some(20));
    }

    #[test]
    fn a_cursor_never_follows_an_old_tip_outside_the_target_window() {
        let mut target = CgWindow {
            id: 20,
            pid: 200,
            layer: 0,
            frame: Rect { x: -200.0, y: 100.0, width: 300.0, height: 200.0 },
            title: String::new(),
            on_screen: true,
            alpha: 1.0,
        };
        let tip = Point { x: -100.0, y: 150.0 };
        let placement = |w: &CgWindow| placement_for(tip, Some(20), std::slice::from_ref(w), 999);
        assert_eq!(placement(&target), Placement::AboveWindow { window_id: 20, level: 0 });
        target.frame.x = 200.0;
        assert_eq!(placement(&target), Placement::Hidden, "window moved");
        target.frame.x = -200.0;
        target.frame.width = 100.0;
        assert_eq!(placement(&target), Placement::Hidden, "right edge is exclusive");
        target.frame.width = 300.0;
        target.frame.height = 50.0;
        assert_eq!(placement(&target), Placement::Hidden, "bottom edge is exclusive");
        target.frame.height = 200.0;
        target.alpha = 0.0;
        assert_eq!(placement(&target), Placement::Hidden, "transparent window");
        target.alpha = 1.0;
        target.frame.width = 1.0;
        assert_eq!(placement(&target), Placement::Hidden, "collapsed window");
    }

    #[test]
    fn window_at_skips_dock_and_notification_center_system_chrome() {
        let win = |id, pid, layer, frame| CgWindow {
            id,
            pid,
            layer,
            frame,
            title: String::new(),
            on_screen: true,
            alpha: 1.0,
        };
        let notif_center =
            win(3304, 39067, 23, Rect { x: 0.0, y: 0.0, width: 1920.0, height: 1080.0 });
        let dock = win(14, 860, 20, Rect { x: 0.0, y: 0.0, width: 1920.0, height: 1080.0 });
        let calc = win(62, 850, 0, Rect { x: 510.0, y: 400.0, width: 230.0, height: 408.0 });
        let stack = vec![notif_center, dock, calc];
        let tip = Point { x: 600.0, y: 500.0 };
        assert_eq!(window_at(tip, &stack, 999), Some(62));
    }

    /// macOS 27's window list (seen 2026-12-16): the Dock owns a
    /// layer-20 window over the whole main display, in front of every app.
    /// The cursor must still draw on an uncovered window there (it is ordered
    /// at the target's level, so the Dock's real pixels still cover it), and
    /// still hide under a same-layer app in front.
    #[test]
    fn the_docks_full_screen_window_does_not_hide_the_cursor() {
        let win = |id, pid, layer, frame| CgWindow {
            id,
            pid,
            layer,
            frame,
            title: String::new(),
            on_screen: true,
            alpha: 1.0,
        };
        let dock = win(38296, 67999, 20, Rect { x: 0.0, y: 0.0, width: 2560.0, height: 1440.0 });
        let menu_bar = win(5, 410, 24, Rect { x: 0.0, y: 0.0, width: 2560.0, height: 33.0 });
        let cmux = win(47968, 39280, 0, Rect { x: 155.0, y: 162.0, width: 600.0, height: 400.0 });
        let calculator =
            win(43616, 93677, 0, Rect { x: 830.0, y: 688.0, width: 230.0, height: 408.0 });
        let on_screen = vec![menu_bar, dock, cmux.clone(), calculator.clone()];
        let center = Point { x: 945.0, y: 892.0 };

        assert_eq!(
            placement_for(center, Some(43616), &on_screen, 999),
            Placement::AboveWindow { window_id: 43616, level: 0 },
            "an uncovered window on the Dock's display shows the cursor"
        );
        let mut covering = cmux;
        covering.frame = Rect { x: 800.0, y: 600.0, width: 600.0, height: 600.0 };
        let covered = vec![on_screen[0].clone(), on_screen[1].clone(), covering, calculator];
        assert_eq!(
            placement_for(center, Some(43616), &covered, 999),
            Placement::Hidden,
            "a same-layer app in front still hides it"
        );
    }
}
