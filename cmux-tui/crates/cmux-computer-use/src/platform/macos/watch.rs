//! An app's accessibility signals while an action runs and settles
//! ([`crate::desktop::Signals`]): an AXObserver on the application element,
//! on its own thread and run loop mode, for the notifications that say the app
//! changed something (a value, a title, a selection, focus, a window or sheet,
//! a menu). Each signal is counted in the target window or elsewhere (another
//! window, a menu, a popover, the app itself), so an effect outside the
//! window's pixels and elements is seen too.

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use super::ax::Ax;
use super::sys::*;
use crate::desktop::{Signals, Watch};

/// The notifications watched, registered on the application element (which
/// delivers them for every element of the app).
const NOTIFICATIONS: &[&str] = &[
    "AXValueChanged",
    "AXTitleChanged",
    "AXSelectedTextChanged",
    "AXSelectedRowsChanged",
    "AXSelectedChildrenChanged",
    "AXSelectedCellsChanged",
    "AXFocusedUIElementChanged",
    "AXFocusedWindowChanged",
    "AXWindowCreated",
    "AXSheetCreated",
    "AXDrawerCreated",
    "AXMenuOpened",
    "AXMenuClosed",
    "AXMenuItemSelected",
    "AXCreated",
    "AXUIElementDestroyed",
    "AXRowCountChanged",
    "AXLayoutChanged",
];

/// What the callback writes to (its refcon).
struct Sink {
    signals: Arc<Mutex<Signals>>,
    /// Woken on every signal ([`Watch::wait_for_signal`]).
    changed: Arc<Condvar>,
    stop: Arc<AtomicBool>,
    target: u32,
    start: Instant,
}

unsafe extern "C" fn on_signal(
    _observer: CFTypeRef,
    element: CFTypeRef,
    notification: CFTypeRef,
    refcon: *mut c_void,
) {
    if refcon.is_null() {
        return;
    }
    // SAFETY: refcon is the Sink the watching thread owns for as long as the
    // observer is registered.
    let sink = unsafe { &*(refcon as *const Sink) };
    // An action may have returned while this worker removes its observer.
    // Do not start new accessibility queries for a stopped watch.
    if sink.stop.load(Ordering::Acquire) {
        return;
    }
    let name = Cf::retained(notification).and_then(|c| c.as_string()).unwrap_or_default();
    // The element's window: the element itself when it is one, else its
    // AXWindow (menus, the app and elements already gone have none).
    let window = Cf::retained(element).and_then(Ax::from_cf).and_then(|el| {
        el.set_timeout(0.1);
        el.window_id().or_else(|| el.element("AXWindow").and_then(|w| w.window_id()))
    });
    let mut s = sink.signals.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if window == Some(sink.target) {
        s.in_window += 1;
    } else {
        s.elsewhere += 1;
    }
    *s.kinds.entry(name).or_insert(0) += 1;
    s.last_ms = Some(sink.start.elapsed().as_millis() as u64);
    drop(s);
    sink.changed.notify_all();
}

/// How long the action waits for the observer to register: a stalled app
/// answers each registration only at its AX timeout.
const REGISTER_BUDGET: Duration = Duration::from_millis(150);

/// Watch threads alive at most per app, including those still registering
/// or cleaning up after their action returns. Past this limit no new watch
/// starts for the app (nothing listens, so its actions are never no_effect)
/// until one ends.
const LIVE_MAX: usize = 4;

/// Watch threads alive, per app. A place is taken and given back only under
/// this lock: taking checks the cap in the same step, and a thread's
/// [`Place`] gives its place back when the thread ends, a panic included.
fn live() -> std::sync::MutexGuard<'static, std::collections::HashMap<i32, usize>> {
    static L: std::sync::OnceLock<Mutex<std::collections::HashMap<i32, usize>>> =
        std::sync::OnceLock::new();
    L.get_or_init(Default::default).lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Whether another watch may start for an app with `running` live ones.
pub(super) fn may_start(running: usize) -> bool {
    running < LIVE_MAX
}

/// One app's place among the live watches, given back on drop.
struct Place(i32);

impl Place {
    /// Takes a place for `pid` when the cap allows, in one locked step.
    fn take(pid: i32) -> Option<Place> {
        let mut map = live();
        let n = map.entry(pid).or_insert(0);
        if !may_start(*n) {
            return None;
        }
        *n += 1;
        Some(Place(pid))
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut map = live();
        if let Some(n) = map.get_mut(&self.0) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                map.remove(&self.0);
            }
        }
    }
}

#[repr(C)]
struct CFRunLoopSourceContext {
    version: isize,
    info: *mut c_void,
    retain: Option<unsafe extern "C" fn(*const c_void) -> *const c_void>,
    release: Option<unsafe extern "C" fn(*const c_void)>,
    copy_description: Option<unsafe extern "C" fn(*const c_void) -> CFTypeRef>,
    equal: Option<unsafe extern "C" fn(*const c_void, *const c_void) -> u8>,
    hash: Option<unsafe extern "C" fn(*const c_void) -> usize>,
    schedule: Option<unsafe extern "C" fn(*mut c_void, CFTypeRef, CFTypeRef)>,
    cancel: Option<unsafe extern "C" fn(*mut c_void, CFTypeRef, CFTypeRef)>,
    perform: Option<unsafe extern "C" fn(*mut c_void)>,
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRunLoopStop(rl: CFTypeRef);
    fn CFRunLoopWakeUp(rl: CFTypeRef);
    fn CFRunLoopSourceCreate(
        allocator: CFTypeRef,
        order: isize,
        context: *mut CFRunLoopSourceContext,
    ) -> CFTypeRef;
    fn CFRunLoopSourceSignal(source: CFTypeRef);
    fn CFRunLoopSourceInvalidate(source: CFTypeRef);
}

/// Retained `(CFRunLoopRef, CFRunLoopSourceRef)` handle allowing any thread to
/// stop the watch's run loop immediately without periodic polling.
///
/// CoreFoundation documents `CFRunLoopSourceSignal`, `CFRunLoopWakeUp`,
/// `CFRetain`, and `CFRelease` as thread-safe. Because `CFRunLoopSourceSignal`
/// sets a sticky signaled bit on the version-0 source, signaling before
/// `CFRunLoopRunInMode` enters still triggers `stop_perform` immediately with
/// no lost-wakeup race.
struct RunLoopStopper {
    run_loop: CFTypeRef,
    source: CFTypeRef,
}

// SAFETY: CoreFoundation run loops and version-0 sources support cross-thread
// signal/wake/retain/release.
unsafe impl Send for RunLoopStopper {}

impl RunLoopStopper {
    /// Creates and retains a stopper for the current thread's run loop and
    /// attaches a version-0 stop source in `mode`.
    fn attach(run_loop: CFTypeRef, mode: &Cf) -> Option<(Self, Cf)> {
        let mut ctx = CFRunLoopSourceContext {
            version: 0,
            info: std::ptr::null_mut(),
            retain: None,
            release: None,
            copy_description: None,
            equal: None,
            hash: None,
            schedule: None,
            cancel: None,
            perform: Some(stop_perform),
        };
        // SAFETY: `ctx` is valid for the duration of `CFRunLoopSourceCreate`,
        // which copies it. Returns a +1 owned `CFRunLoopSourceRef`.
        let raw = unsafe { CFRunLoopSourceCreate(std::ptr::null(), 0, &mut ctx) };
        let source = Cf::created(raw)?;
        // SAFETY: live run loop, source, and mode on this thread.
        unsafe { CFRunLoopAddSource(run_loop, source.ptr(), mode.ptr()) };
        // SAFETY: retain both refs so `RunLoopStopper` owns independent +1 refs.
        unsafe {
            CFRetain(run_loop);
            CFRetain(source.ptr());
        }
        Some((Self { run_loop, source: source.ptr() }, source))
    }

    fn signal(&self) {
        // SAFETY: owned retained refs; CoreFoundation allows cross-thread
        // signaling and waking.
        unsafe {
            CFRunLoopSourceSignal(self.source);
            CFRunLoopWakeUp(self.run_loop);
        }
    }
}

impl Drop for RunLoopStopper {
    fn drop(&mut self) {
        // SAFETY: balanced with `CFRetain` in `attach`.
        unsafe {
            CFRelease(self.source);
            CFRelease(self.run_loop);
        }
    }
}

unsafe extern "C" fn stop_perform(_info: *mut c_void) {
    // SAFETY: invoked on the watch's own run loop thread.
    unsafe { CFRunLoopStop(CFRunLoopGetCurrent()) };
}

/// Long sleep slice when the event-driven stop source is attached: wakes only
/// on AX notifications or `RunLoopStopper::signal` (0 Hz idle wakeups).
const EVENT_DRIVEN_SLICE_SECS: f64 = 3600.0;
/// Fallback polling slice only if `CFRunLoopSourceCreate` fails.
const FALLBACK_POLL_SLICE_SECS: f64 = 0.05;

/// A running watch (see the module notes).
pub(super) struct AxWatch {
    signals: Arc<Mutex<Signals>>,
    changed: Arc<Condvar>,
    stop: Arc<AtomicBool>,
    stopper: Arc<Mutex<Option<RunLoopStopper>>>,
    listening: bool,
    started: Instant,
    /// Detached on drop; `None` when registration already ran past its
    /// budget. The worker owns its observer, sink and per-app slot through
    /// cleanup.
    thread: Option<std::thread::JoinHandle<()>>,
}

impl AxWatch {
    /// Starts watching `pid`'s app; signals from window `target` count as in
    /// the window. Returns once the observer is registered (or failed).
    pub(super) fn start(pid: i32, target: u32) -> AxWatch {
        let signals = Arc::new(Mutex::new(Signals::default()));
        let changed = Arc::new(Condvar::new());
        let stop = Arc::new(AtomicBool::new(false));
        let stopper = Arc::new(Mutex::new(None));
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<bool>();
        let (sig, woke, stp, stop_h) =
            (signals.clone(), changed.clone(), stop.clone(), stopper.clone());
        let started = Instant::now();
        let Some(place) = Place::take(pid) else {
            return AxWatch {
                signals,
                changed,
                stop,
                stopper,
                listening: false,
                started,
                thread: None,
            };
        };
        // The place moves into the thread and is given back when it ends
        // (a panic included); a thread that could not start gives it back
        // here, as `place` drops with the failed builder.
        let thread = std::thread::Builder::new()
            .name("cu-ax-watch".into())
            .spawn(move || {
                let _place = place;
                run(pid, target, sig, woke, stp, stop_h, ready_tx, started);
            })
            .ok();
        let ready = thread.as_ref().map(|_| ready_rx.recv_timeout(REGISTER_BUDGET));
        let (listening, thread) = match ready {
            Some(Ok(ok)) => (ok, thread),
            // Past the budget: it stops when it gets there; never joined.
            Some(Err(_)) => {
                stop.store(true, Ordering::Release);
                if let Some(h) =
                    stopper.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ref()
                {
                    h.signal();
                }
                (false, None)
            }
            None => (false, None),
        };
        AxWatch { signals, changed, stop, stopper, listening, started, thread }
    }
}

fn run(
    pid: i32,
    target: u32,
    signals: Arc<Mutex<Signals>>,
    changed: Arc<Condvar>,
    stop: Arc<AtomicBool>,
    stopper: Arc<Mutex<Option<RunLoopStopper>>>,
    ready: std::sync::mpsc::Sender<bool>,
    start: Instant,
) {
    let sink = Box::new(Sink { signals, changed, stop: stop.clone(), target, start });
    let refcon = &*sink as *const Sink as *mut c_void;
    let (Some(app), Some(mode)) = (Ax::application(pid), Cf::string("com.cmuxterm.cu.watch"))
    else {
        let _ = ready.send(false);
        return;
    };
    app.set_timeout(0.25);
    let mut raw: CFTypeRef = std::ptr::null();
    // SAFETY: out-parameter; a +1 observer on success.
    if unsafe { AXObserverCreate(pid, on_signal, &mut raw) } != AX_OK {
        let _ = ready.send(false);
        return;
    }
    let Some(observer) = Cf::created(raw) else {
        let _ = ready.send(false);
        return;
    };
    let names: Vec<Cf> = NOTIFICATIONS.iter().filter_map(|n| Cf::string(n)).collect();
    let mut added = Vec::new();
    for note in &names {
        // If registration has overrun the caller's budget, stop trying
        // additional notifications and clean up the ones already added.
        if stop.load(Ordering::Acquire) {
            break;
        }
        // SAFETY: live observer, element and string; refcon outlives the
        // registration (removed below before the sink is dropped).
        if unsafe { AXObserverAddNotification(observer.ptr(), app.ptr(), note.ptr(), refcon) }
            == AX_OK
        {
            added.push(note);
        }
    }
    // SAFETY: a borrowed source of the live observer.
    let source = unsafe { AXObserverGetRunLoopSource(observer.ptr()) };
    // SAFETY: this thread's run loop (borrowed).
    let run_loop = unsafe { CFRunLoopGetCurrent() };
    let ok = !stop.load(Ordering::Acquire) && !added.is_empty() && !source.is_null();
    let mut stop_source: Option<Cf> = None;
    let slice_secs = if ok {
        // SAFETY: live run loop, source and mode.
        unsafe { CFRunLoopAddSource(run_loop, source, mode.ptr()) };
        if let Some((handle, src)) = RunLoopStopper::attach(run_loop, &mode) {
            *stopper.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(handle);
            stop_source = Some(src);
            EVENT_DRIVEN_SLICE_SECS
        } else {
            FALLBACK_POLL_SLICE_SECS
        }
    } else {
        FALLBACK_POLL_SLICE_SECS
    };
    let _ = ready.send(ok);
    while ok && !stop.load(Ordering::Acquire) {
        // SAFETY: runs this thread's loop in the private mode; wakes on AX
        // notifications or `RunLoopStopper::signal` with zero idle polling.
        unsafe { CFRunLoopRunInMode(mode.ptr(), slice_secs, 0) };
    }
    *stopper.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    if let Some(src) = stop_source {
        // SAFETY: live run loop, source and mode on this thread.
        unsafe {
            CFRunLoopRemoveSource(run_loop, src.ptr(), mode.ptr());
            CFRunLoopSourceInvalidate(src.ptr());
        }
    }
    if ok {
        // SAFETY: as above.
        unsafe { CFRunLoopRemoveSource(run_loop, source, mode.ptr()) };
    }
    for note in added {
        // SAFETY: as above.
        unsafe { AXObserverRemoveNotification(observer.ptr(), app.ptr(), note.ptr()) };
    }
    drop(observer);
    drop(sink);
}

impl Watch for AxWatch {
    fn signals(&self) -> Signals {
        let mut s = self.signals.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let now = self.started.elapsed().as_millis() as u64;
        s.since_last_ms = s.last_ms.map(|last| now.saturating_sub(last));
        s
    }
    fn listening(&self) -> bool {
        self.listening
    }
    fn wait_for_signal(&self, seen: u32, limit: Duration) -> bool {
        let s = self.signals.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let (s, _) = self
            .changed
            .wait_timeout_while(s, limit, |s| s.total() <= seen)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        s.total() > seen
    }
}

impl Drop for AxWatch {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(h) =
            self.stopper.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ref()
        {
            h.signal();
        }
        // AXObserverRemoveNotification can block on a busy app, and the
        // run loop may still be finishing a callback. The thread owns all
        // their state and retains its Place until it has cleaned up.
        drop(self.thread.take());
    }
}

#[cfg(test)]
#[path = "watch_tests.rs"]
mod tests;
