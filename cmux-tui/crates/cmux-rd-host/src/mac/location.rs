//! CoreLocation for `__browser-capture` (src/browser_location.rs): the helper's own location,
//! under its own Location Services grant, for the web pages cmux allowed. One CLLocationManager
//! on a thread of its own that runs a run loop (CoreLocation calls a manager's delegate on the run
//! loop of the thread that made it), bound at run time like the rest of src/mac (`super::sys`).
//! Commands reach that thread through a run loop source; events leave it through the `on_event`
//! the caller gave. Making the manager and reading its status never asks macOS anything; macOS
//! asks for the helper on the first watch (or on `request`), which only a page the person allowed
//! starts.

use super::sys::{self, msg, objc, sel, AutoreleasePool, CFStringRef, CFTypeRef, Class, Id, Sel};
use cmux_encode::framework;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::ffi::{c_long, c_void, CStr};
use std::sync::mpsc::{sync_channel, SyncSender};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;

/// `CFRunLoopSourceContext` (version 0): `perform` runs on the run loop's thread after a signal.
#[repr(C)]
pub struct SourceContext {
    version: c_long,
    info: *mut c_void,
    retain: Option<extern "C" fn(*const c_void) -> *const c_void>,
    release: Option<extern "C" fn(*const c_void)>,
    copy_description: Option<extern "C" fn(*const c_void) -> CFTypeRef>,
    equal: Option<extern "C" fn(*const c_void, *const c_void) -> u8>,
    hash: Option<extern "C" fn(*const c_void) -> usize>,
    schedule: Option<extern "C" fn(*mut c_void, CFTypeRef, CFStringRef)>,
    cancel: Option<extern "C" fn(*mut c_void, CFTypeRef, CFStringRef)>,
    perform: Option<extern "C" fn(*mut c_void)>,
}

framework! {
    mod run_loop = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation" {
        static kCFRunLoopDefaultMode: CFStringRef;
        fn CFRetain(value: CFTypeRef) -> CFTypeRef;
        fn CFRelease(value: CFTypeRef);
        fn CFRunLoopGetCurrent() -> CFTypeRef;
        fn CFRunLoopRun();
        fn CFRunLoopStop(run_loop: CFTypeRef);
        fn CFRunLoopWakeUp(run_loop: CFTypeRef);
        fn CFRunLoopSourceCreate(allocator: CFTypeRef, order: c_long, context: *mut SourceContext) -> CFTypeRef;
        fn CFRunLoopAddSource(run_loop: CFTypeRef, source: CFTypeRef, mode: CFStringRef);
        fn CFRunLoopSourceSignal(source: CFTypeRef);
        fn CFRunLoopSourceInvalidate(source: CFTypeRef);
    }
}

framework! {
    // CLLocationManager and CLLocation are registered once CoreLocation loaded.
    mod core_location = "/System/Library/Frameworks/CoreLocation.framework/CoreLocation" {
        static kCLLocationAccuracyBest: f64;
        static kCLLocationAccuracyHundredMeters: f64;
    }
}

/// A position as CLLocation gives it (the fork's `cmux_geolocation_position`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Fix {
    pub latitude: f64,
    pub longitude: f64,
    /// Horizontal, in meters.
    pub accuracy: f64,
    /// Meters; None when CoreLocation has no altitude (its vertical accuracy is negative).
    pub altitude: Option<f64>,
    /// Meters; negative when unknown.
    pub altitude_accuracy: f64,
    /// Course, degrees clockwise from true north; negative when unknown.
    pub heading: f64,
    /// Meters per second; negative when unknown.
    pub speed: f64,
    /// Milliseconds since the Unix epoch.
    pub timestamp_ms: f64,
}

/// What the location thread reports.
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// The helper's authorization ([`status_of`]) and whether Location Services are on.
    Status {
        status: u8,
        services: bool,
    },
    Position(Fix),
    /// 1 permission denied, 2 position unavailable ([`error_of`]).
    Error {
        code: u8,
        message: String,
    },
}

/// CLAuthorizationStatus as the fork's `cmux_geolocation_permission` takes it: 0 not determined,
/// 1 denied (denied or restricted), 2 allowed (always, or when in use).
pub fn status_of(raw: i32) -> u8 {
    match raw {
        0 => 0,
        3 | 4 => 2,
        _ => 1,
    }
}

/// The helper's Location Services authorization now ([`status_of`]), from a manager made and
/// released here without a delegate, so it needs no run loop and asks macOS nothing (module doc).
/// Off the main thread, as [`Location`]'s own reads are.
pub fn authorization() -> Result<u8, String> {
    core_location::available().map_err(|e| format!("CoreLocation: {e}"))?;
    sys::objc::available()?;
    sys::foundation::available()?;
    let _pool = AutoreleasePool::new();
    let class = sys::class(c"CLLocationManager");
    if class.is_null() {
        return Err("CoreLocation has no CLLocationManager".into());
    }
    // SAFETY: +new returns a +1 CLLocationManager, released below; -authorizationStatus (macOS 11)
    // returns CLAuthorizationStatus (int32_t).
    let raw = unsafe {
        let manager = sys::send_id(class, c"new");
        let raw =
            msg::<unsafe extern "C" fn(Id, Sel) -> i32>()(manager, sel(c"authorizationStatus"));
        sys::release(manager);
        raw
    };
    Ok(status_of(raw))
}

/// A CLError code as the fork's `cmux_geolocation_error` takes it, as Chromium's own CoreLocation
/// delegate maps it (location_manager_delegate.mm): kCLErrorDenied (1) and
/// kCLErrorPromptDeclined (18) are a denial, kCLErrorLocationUnknown (0) and kCLErrorNetwork (2)
/// leave the position unavailable, and the rest (heading, ranging, regions) are not for a page.
pub fn error_of(code: c_long) -> Option<u8> {
    match code {
        1 | 18 => Some(1),
        0 | 2 => Some(2),
        _ => None,
    }
}

enum Command {
    Status,
    Request,
    Watch { high_accuracy: bool },
    Unwatch,
    Quit,
}

/// Commands for the location thread, taken by its run loop source.
#[derive(Default)]
struct Queue(Mutex<VecDeque<Command>>);

/// The location thread: its manager and its run loop. Dropping it stops updating, ends the run
/// loop and joins the thread.
pub struct Location {
    queue: Arc<Queue>,
    /// The thread's run loop and its command source, retained until the thread ended.
    run_loop: usize,
    source: usize,
    thread: Option<JoinHandle<()>>,
}

type Sink = Box<dyn Fn(Event) + Send>;

thread_local! {
    /// The location thread's `on_event`: its delegate's methods run on that thread.
    static SINK: RefCell<Option<Sink>> = const { RefCell::new(None) };
}

fn emit(event: Event) {
    SINK.with(|sink| {
        if let Some(sink) = sink.borrow().as_ref() {
            sink(event);
        }
    });
}

impl Location {
    /// Starts the thread and its manager; the manager's status follows as the first event.
    pub fn start(on_event: impl Fn(Event) + Send + 'static) -> Result<Self, String> {
        run_loop::available()?;
        core_location::available().map_err(|e| format!("CoreLocation: {e}"))?;
        sys::objc::available()?;
        sys::foundation::available()?;
        let class = delegate_class()? as usize;
        let queue = Arc::new(Queue::default());
        let (ready, started) = sync_channel(1);
        let thread_queue = queue.clone();
        let thread = std::thread::Builder::new()
            .name("browser-location".into())
            .spawn(move || run(class as Class, thread_queue, Box::new(on_event), &ready))
            .map_err(|e| e.to_string())?;
        // The thread made its run loop and source, or said why it could not.
        match started.recv() {
            Ok(Ok((run_loop, source))) => {
                Ok(Self { queue, run_loop, source, thread: Some(thread) })
            }
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => {
                let _ = thread.join();
                Err("the location thread ended before it started".into())
            }
        }
    }

    /// Reports the status again.
    pub fn status(&self) {
        self.send(Command::Status);
    }

    /// macOS's location prompt for the helper (shown only while its status is not determined).
    pub fn request(&self) {
        self.send(Command::Request);
    }

    /// Starts (or retunes) updating: best accuracy when a page asked for it, else ~100 m.
    pub fn watch(&self, high_accuracy: bool) {
        self.send(Command::Watch { high_accuracy });
    }

    pub fn unwatch(&self) {
        self.send(Command::Unwatch);
    }

    fn send(&self, command: Command) {
        self.queue.0.lock().unwrap_or_else(|p| p.into_inner()).push_back(command);
        // SAFETY: the source and run loop this value retained; signalling and waking a run loop
        // are thread-safe.
        unsafe {
            run_loop::CFRunLoopSourceSignal(self.source as CFTypeRef);
            run_loop::CFRunLoopWakeUp(self.run_loop as CFTypeRef);
        }
    }
}

impl Drop for Location {
    fn drop(&mut self) {
        self.send(Command::Quit);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        // SAFETY: the references the thread retained for this value; the thread has ended.
        unsafe {
            run_loop::CFRelease(self.source as CFTypeRef);
            run_loop::CFRelease(self.run_loop as CFTypeRef);
        }
    }
}

/// The location thread's state while its run loop runs (the source's `info`).
struct Runner {
    queue: Arc<Queue>,
    manager: Id,
}

type Started = Result<(usize, usize), String>;

fn run(class: Class, queue: Arc<Queue>, on_event: Sink, ready: &SyncSender<Started>) {
    SINK.with(|sink| *sink.borrow_mut() = Some(on_event));
    let manager = {
        let _pool = AutoreleasePool::new();
        let manager_class = sys::class(c"CLLocationManager");
        if manager_class.is_null() {
            let _ = ready.send(Err("CoreLocation has no CLLocationManager".into()));
            return;
        }
        // SAFETY: +new on NSObject subclasses returning a +1 object (released below), and
        // -setDelegate: with an object of the delegate class (the manager does not retain it).
        unsafe {
            let manager = sys::send_id(manager_class, c"new");
            let delegate = sys::send_id(class, c"new");
            msg::<unsafe extern "C" fn(Id, Sel, Id)>()(manager, sel(c"setDelegate:"), delegate);
            (manager, delegate)
        }
    };
    let mut runner = Runner { queue, manager: manager.0 };
    let mut context = SourceContext {
        version: 0,
        info: (&raw mut runner).cast(),
        retain: None,
        release: None,
        copy_description: None,
        equal: None,
        hash: None,
        schedule: None,
        cancel: None,
        perform: Some(perform),
    };
    // SAFETY: this thread's run loop; CFRunLoopSourceCreate copies the context, whose `info`
    // (`runner`) lives on this frame until the run loop ended and the source is invalidated.
    let (run_loop, source) = unsafe {
        let run_loop = run_loop::CFRunLoopGetCurrent();
        let source = run_loop::CFRunLoopSourceCreate(std::ptr::null(), 0, &raw mut context);
        if source.is_null() {
            let _ = ready.send(Err("could not create the location run loop source".into()));
            stop_manager(manager);
            return;
        }
        run_loop::CFRunLoopAddSource(run_loop, source, run_loop::kCFRunLoopDefaultMode());
        (run_loop, source)
    };
    // SAFETY: retained for the `Location`, which releases them after this thread ended.
    let retained =
        unsafe { (run_loop::CFRetain(run_loop) as usize, run_loop::CFRetain(source) as usize) };
    if ready.send(Ok(retained)).is_err() {
        // SAFETY: the references just retained for a caller that is gone.
        unsafe {
            run_loop::CFRelease(retained.0 as CFTypeRef);
            run_loop::CFRelease(retained.1 as CFTypeRef);
        }
    }
    {
        let _pool = AutoreleasePool::new();
        emit(status(runner.manager));
    }
    // SAFETY: runs this thread's run loop until `Command::Quit` stops it (the source keeps it
    // from returning at once), then invalidates and releases the source this thread created.
    unsafe {
        run_loop::CFRunLoopRun();
        run_loop::CFRunLoopSourceInvalidate(source);
        run_loop::CFRelease(source);
    }
    stop_manager(manager);
    SINK.with(|sink| *sink.borrow_mut() = None);
}

/// Stops updating, unhooks the delegate and releases both.
fn stop_manager((manager, delegate): (Id, Id)) {
    let _pool = AutoreleasePool::new();
    // SAFETY: the manager and delegate this thread made (+1 each).
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel)>()(manager, sel(c"stopUpdatingLocation"));
        msg::<unsafe extern "C" fn(Id, Sel, Id)>()(
            manager,
            sel(c"setDelegate:"),
            std::ptr::null_mut(),
        );
    }
    sys::release(manager);
    sys::release(delegate);
}

/// The run loop source: the queued commands, on the location thread.
extern "C" fn perform(info: *mut c_void) {
    // SAFETY: `info` is the `Runner` on the location thread's frame, alive while its run loop runs
    // (this callback only runs inside CFRunLoopRun there).
    let runner = unsafe { &*info.cast::<Runner>() };
    let commands: Vec<Command> =
        runner.queue.0.lock().unwrap_or_else(|p| p.into_inner()).drain(..).collect();
    for command in commands {
        let _pool = AutoreleasePool::new();
        let manager = runner.manager;
        // SAFETY: CLLocationManager methods with their real signatures, on the thread that made it.
        unsafe {
            match command {
                Command::Status => emit(status(manager)),
                Command::Request => msg::<unsafe extern "C" fn(Id, Sel)>()(
                    manager,
                    sel(c"requestWhenInUseAuthorization"),
                ),
                Command::Watch { high_accuracy } => {
                    // A watch comes only from a page the person allowed in cmux: macOS asks for the
                    // helper then, the first time (Chromium's own request may never come).
                    let raw = msg::<unsafe extern "C" fn(Id, Sel) -> i32>()(
                        manager,
                        sel(c"authorizationStatus"),
                    );
                    if raw == 0 {
                        msg::<unsafe extern "C" fn(Id, Sel)>()(
                            manager,
                            sel(c"requestWhenInUseAuthorization"),
                        );
                    }
                    let accuracy = if high_accuracy {
                        core_location::kCLLocationAccuracyBest()
                    } else {
                        core_location::kCLLocationAccuracyHundredMeters()
                    };
                    msg::<unsafe extern "C" fn(Id, Sel, f64)>()(
                        manager,
                        sel(c"setDesiredAccuracy:"),
                        accuracy,
                    );
                    msg::<unsafe extern "C" fn(Id, Sel)>()(manager, sel(c"startUpdatingLocation"));
                }
                Command::Unwatch => {
                    msg::<unsafe extern "C" fn(Id, Sel)>()(manager, sel(c"stopUpdatingLocation"));
                }
                Command::Quit => {
                    msg::<unsafe extern "C" fn(Id, Sel)>()(manager, sel(c"stopUpdatingLocation"));
                    run_loop::CFRunLoopStop(run_loop::CFRunLoopGetCurrent());
                }
            }
        }
    }
}

/// The manager's authorization and Location Services' switch.
fn status(manager: Id) -> Event {
    // SAFETY: -[CLLocationManager authorizationStatus] (macOS 11) returns CLAuthorizationStatus
    // (int32_t); +[CLLocationManager locationServicesEnabled] returns BOOL. Off the main thread,
    // where Apple says the class method may block.
    let (raw, services) = unsafe {
        let raw =
            msg::<unsafe extern "C" fn(Id, Sel) -> i32>()(manager, sel(c"authorizationStatus"));
        let services = msg::<unsafe extern "C" fn(Id, Sel) -> u8>()(
            sys::class(c"CLLocationManager"),
            sel(c"locationServicesEnabled"),
        );
        (raw, services != 0)
    };
    Event::Status { status: status_of(raw), services }
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Coordinate {
    latitude: f64,
    longitude: f64,
}

/// A CLLocation's fields.
fn fix(location: Id) -> Fix {
    let double = |name: &CStr| {
        // SAFETY: a CLLocation property returning a double (CLLocationDistance, CLLocationAccuracy,
        // CLLocationDirection, CLLocationSpeed, NSTimeInterval).
        unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> f64>()(location, sel(name)) }
    };
    // SAFETY: -coordinate returns CLLocationCoordinate2D, two doubles, in registers on arm64 and
    // x86_64 alike (so through objc_msgSend, never its _stret form).
    let coordinate = unsafe {
        msg::<unsafe extern "C" fn(Id, Sel) -> Coordinate>()(location, sel(c"coordinate"))
    };
    let vertical = double(c"verticalAccuracy");
    let timestamp = sys::send_id(location, c"timestamp");
    // SAFETY: -[NSDate timeIntervalSince1970] returns a double.
    let seconds = unsafe {
        msg::<unsafe extern "C" fn(Id, Sel) -> f64>()(timestamp, sel(c"timeIntervalSince1970"))
    };
    Fix {
        latitude: coordinate.latitude,
        longitude: coordinate.longitude,
        accuracy: double(c"horizontalAccuracy"),
        altitude: (vertical >= 0.0).then(|| double(c"altitude")),
        altitude_accuracy: vertical,
        heading: double(c"course"),
        speed: double(c"speed"),
        timestamp_ms: seconds * 1000.0,
    }
}

/// CLLocationManagerDelegate: the authorization changed (also once when the manager is made).
extern "C" fn did_change_authorization(_this: Id, _cmd: Sel, manager: Id) {
    let _pool = AutoreleasePool::new();
    emit(status(manager));
}

/// CLLocationManagerDelegate: new positions; the last one is the newest.
extern "C" fn did_update_locations(_this: Id, _cmd: Sel, _manager: Id, locations: Id) {
    let _pool = AutoreleasePool::new();
    let last = sys::send_id(locations, c"lastObject");
    if !last.is_null() {
        emit(Event::Position(fix(last)));
    }
}

/// CLLocationManagerDelegate: updating failed.
extern "C" fn did_fail(_this: Id, _cmd: Sel, _manager: Id, error: Id) {
    let _pool = AutoreleasePool::new();
    // SAFETY: -[NSError code] returns NSInteger.
    let code = unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> c_long>()(error, sel(c"code")) };
    if let Some(mapped) = error_of(code) {
        emit(Event::Error {
            code: mapped,
            message: format!("CoreLocation error {code}: {}", sys::error_text(error)),
        });
    }
}

/// Registered once: NSObject, CLLocationManagerDelegate.
fn delegate_class() -> Result<Class, String> {
    static CLASS: OnceLock<Result<usize, String>> = OnceLock::new();
    let class = CLASS.get_or_init(|| {
        // SAFETY: registers a new NSObject subclass with three methods, once per process.
        unsafe {
            let class = objc::objc_allocateClassPair(
                sys::class(c"NSObject"),
                c"CmuxBrowserLocationDelegate".as_ptr(),
                0,
            );
            if class.is_null() {
                return Err("could not create the location delegate class".to_string());
            }
            let protocol = objc::objc_getProtocol(c"CLLocationManagerDelegate".as_ptr());
            if !protocol.is_null() {
                objc::class_addProtocol(class, protocol);
            }
            let one: &CStr = c"v@:@";
            let two: &CStr = c"v@:@@";
            objc::class_addMethod(
                class,
                sel(c"locationManagerDidChangeAuthorization:"),
                did_change_authorization as *const c_void,
                one.as_ptr(),
            );
            objc::class_addMethod(
                class,
                sel(c"locationManager:didUpdateLocations:"),
                did_update_locations as *const c_void,
                two.as_ptr(),
            );
            objc::class_addMethod(
                class,
                sel(c"locationManager:didFailWithError:"),
                did_fail as *const c_void,
                two.as_ptr(),
            );
            objc::objc_registerClassPair(class);
            Ok(class as usize)
        }
    });
    class.clone().map(|c| c as Class)
}
