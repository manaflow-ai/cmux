//! A wired iPhone's screen through AVFoundation, as QuickTime's New Movie Recording gets it
//! ([`crate::iphone_capture`] decides which device and when): CoreMediaIO's
//! `kCMIOHardwarePropertyAllowScreenCaptureDevices` turns each wired, trusted phone into an
//! external muxed `AVCaptureDevice` (model "iOS Device", named like the phone), and an
//! `AVCaptureVideoDataOutput` delivers its frames as BGRA pixel buffers on a private queue.
//!
//! The frames are not copied: each [`Frame`] holds its pixel buffer, locked for reading, until the
//! last reader (the newest-frame slot, a frame connection's write, a still) lets it go.
//!
//! Every framework is opened at run time (as CoreBluetooth is for the Bluetooth driver), so the
//! daemon and a Mac without them load nothing: a missing symbol is `capture_unavailable`. The
//! Camera grant is read (`authorizationStatusForMediaType:`); it is asked for
//! (`requestAccessForMediaType:completionHandler:`) only for `camera_request`, the person's Allow
//! Camera in the app ([`crate::iphone_capture::camera`]). Device arrival is
//! waited on through CoreMediaIO's device list listener and AVFoundation's connected
//! notification, never a poll.

use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_void};
use std::sync::mpsc::sync_channel;
use std::sync::{Arc, Condvar, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use block2::RcBlock;
use objc2::msg_send;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::{AnyClass, AnyObject, Bool, ClassBuilder, Sel};

use crate::iphone_capture::{
    Backend, Camera, DeviceInfo, Failure, Frame, FrameSink, MODEL, Pixels, Stream,
};

const AV_FOUNDATION: &CStr = c"/System/Library/Frameworks/AVFoundation.framework/AVFoundation";
const CORE_MEDIA_IO: &CStr = c"/System/Library/Frameworks/CoreMediaIO.framework/CoreMediaIO";
const CORE_MEDIA: &CStr = c"/System/Library/Frameworks/CoreMedia.framework/CoreMedia";
const CORE_VIDEO: &CStr = c"/System/Library/Frameworks/CoreVideo.framework/CoreVideo";

/// `kCMIOObjectSystemObject`.
const SYSTEM_OBJECT: u32 = 1;
/// `kCMIOHardwarePropertyAllowScreenCaptureDevices` ('yes ').
const ALLOW_SCREEN_CAPTURE: u32 = u32::from_be_bytes(*b"yes ");
/// `kCMIOHardwarePropertyDevices` ('dev#').
const DEVICES: u32 = u32::from_be_bytes(*b"dev#");
/// `kCMIOObjectPropertyScopeGlobal` ('glob'), `kCMIOObjectPropertyElementMain`.
const SCOPE_GLOBAL: u32 = u32::from_be_bytes(*b"glob");
const ELEMENT_MAIN: u32 = 0;
/// `kCVPixelBufferLock_ReadOnly`.
const LOCK_READ_ONLY: u64 = 1;

#[repr(C)]
struct PropertyAddress {
    selector: u32,
    scope: u32,
    element: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct CMTime {
    value: i64,
    timescale: i32,
    flags: u32,
    epoch: i64,
}

type Ref = *mut c_void;

/// The C functions and constants, looked up once.
struct Api {
    set_property: unsafe extern "C" fn(
        u32,
        *const PropertyAddress,
        u32,
        *const c_void,
        u32,
        *const c_void,
    ) -> i32,
    add_listener: unsafe extern "C" fn(u32, *const PropertyAddress, Ref, *mut c_void) -> i32,
    image_buffer: unsafe extern "C" fn(Ref) -> Ref,
    presentation_time: unsafe extern "C" fn(Ref) -> CMTime,
    host_units: unsafe extern "C" fn(CMTime) -> u64,
    retain: unsafe extern "C" fn(Ref) -> Ref,
    release: unsafe extern "C" fn(Ref),
    lock: unsafe extern "C" fn(Ref, u64) -> i32,
    unlock: unsafe extern "C" fn(Ref, u64) -> i32,
    base: unsafe extern "C" fn(Ref) -> *mut c_void,
    bytes_per_row: unsafe extern "C" fn(Ref) -> usize,
    width: unsafe extern "C" fn(Ref) -> usize,
    height: unsafe extern "C" fn(Ref) -> usize,
    pixel_format: unsafe extern "C" fn(Ref) -> u32,
    type_external: Obj,
    media_muxed: Obj,
    media_video: Obj,
    connected: Obj,
    disconnected: Obj,
    runtime_error: Obj,
    pixel_format_key: Obj,
    /// ns per host tick: numerator, denominator.
    timebase: (u32, u32),
}

/// An Objective-C or CoreFoundation object that lives as long as the worker (framework constants,
/// the delegate class's objects); only read.
#[derive(Clone)]
struct Obj(*mut AnyObject);
// SAFETY: framework constants and the objects held here are immutable or thread-safe.
unsafe impl Send for Obj {}
// SAFETY: as above.
unsafe impl Sync for Obj {}

fn open(path: &CStr) -> Option<*mut c_void> {
    // SAFETY: dlopen of a system framework path; it stays loaded.
    let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_LAZY) };
    (!handle.is_null()).then_some(handle)
}

fn symbol(handle: *mut c_void, name: &CStr) -> Option<*mut c_void> {
    // SAFETY: dlsym on a handle dlopen answered.
    let found = unsafe { libc::dlsym(handle, name.as_ptr()) };
    (!found.is_null()).then_some(found)
}

/// A framework's `NSString *const` (or `CFStringRef`) constant.
fn constant(handle: *mut c_void, name: &CStr) -> Option<Obj> {
    let address = symbol(handle, name)?.cast::<*mut AnyObject>();
    // SAFETY: the symbol is a pointer-sized constant holding an object.
    let value = unsafe { *address };
    (!value.is_null()).then_some(Obj(value))
}

macro_rules! function {
    ($handle:expr, $name:literal) => {{
        let found = symbol($handle, $name)?;
        // SAFETY: the symbol has the C signature of the field it is stored in.
        unsafe { std::mem::transmute::<*mut c_void, _>(found) }
    }};
}

fn api() -> Option<&'static Api> {
    static API: OnceLock<Option<Api>> = OnceLock::new();
    API.get_or_init(|| {
        let av = open(AV_FOUNDATION)?;
        let cmio = open(CORE_MEDIA_IO)?;
        let cm = open(CORE_MEDIA)?;
        let cv = open(CORE_VIDEO)?;
        let mut timebase = Timebase { numer: 0, denom: 0 };
        // SAFETY: fills the struct.
        unsafe { mach_timebase_info(&raw mut timebase) };
        Some(Api {
            set_property: function!(cmio, c"CMIOObjectSetPropertyData"),
            add_listener: function!(cmio, c"CMIOObjectAddPropertyListenerBlock"),
            image_buffer: function!(cm, c"CMSampleBufferGetImageBuffer"),
            presentation_time: function!(cm, c"CMSampleBufferGetPresentationTimeStamp"),
            host_units: function!(cm, c"CMClockConvertHostTimeToSystemUnits"),
            retain: function!(cv, c"CVPixelBufferRetain"),
            release: function!(cv, c"CVPixelBufferRelease"),
            lock: function!(cv, c"CVPixelBufferLockBaseAddress"),
            unlock: function!(cv, c"CVPixelBufferUnlockBaseAddress"),
            base: function!(cv, c"CVPixelBufferGetBaseAddress"),
            bytes_per_row: function!(cv, c"CVPixelBufferGetBytesPerRow"),
            width: function!(cv, c"CVPixelBufferGetWidth"),
            height: function!(cv, c"CVPixelBufferGetHeight"),
            pixel_format: function!(cv, c"CVPixelBufferGetPixelFormatType"),
            type_external: constant(av, c"AVCaptureDeviceTypeExternal")?,
            media_muxed: constant(av, c"AVMediaTypeMuxed")?,
            media_video: constant(av, c"AVMediaTypeVideo")?,
            connected: constant(av, c"AVCaptureDeviceWasConnectedNotification")?,
            disconnected: constant(av, c"AVCaptureDeviceWasDisconnectedNotification")?,
            runtime_error: constant(av, c"AVCaptureSessionRuntimeErrorNotification")?,
            pixel_format_key: constant(cv, c"kCVPixelBufferPixelFormatTypeKey")?,
            timebase: (timebase.numer.max(1), timebase.denom.max(1)),
        })
    })
    .as_ref()
}

/// `mach_timebase_info_data_t`.
#[repr(C)]
struct Timebase {
    numer: u32,
    denom: u32,
}

unsafe extern "C" {
    fn mach_timebase_info(info: *mut Timebase) -> i32;
    fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> *mut c_void;
}

/// A changes counter the device waits sleep on: CoreMediaIO's device list and AVFoundation's
/// connected notification both bump it.
struct Arrivals {
    count: Mutex<u64>,
    changed: Condvar,
}

impl Arrivals {
    fn bump(&self) {
        *self.count.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        self.changed.notify_all();
    }
}

/// The Mac's iPhone screen capture.
pub struct MacCapture {
    arrivals: Arc<Arrivals>,
    /// Allowed screen capture devices and installed the listeners (once).
    ready: OnceLock<bool>,
    /// The serial queue frames arrive on.
    queue: OnceLock<Obj>,
}

impl Default for MacCapture {
    fn default() -> Self {
        MacCapture::new()
    }
}

impl MacCapture {
    pub fn new() -> MacCapture {
        MacCapture {
            arrivals: Arc::new(Arrivals { count: Mutex::new(0), changed: Condvar::new() }),
            ready: OnceLock::new(),
            queue: OnceLock::new(),
        }
    }

    /// Allows the screen capture devices in this process and listens for arrivals.
    fn prepare(&self, api: &'static Api) -> bool {
        *self.ready.get_or_init(|| {
            let arrivals = Arc::clone(&self.arrivals);
            let listener = RcBlock::new(move |_count: u32, _addresses: *const c_void| arrivals.bump());
            let devices = PropertyAddress { selector: DEVICES, scope: SCOPE_GLOBAL, element: ELEMENT_MAIN };
            let queue = self.queue();
            // SAFETY: a block of CMIOObjectPropertyListenerBlock's shape, copied by CoreMediaIO;
            // `queue` is a dispatch queue that lives as long as the worker.
            let listened = unsafe {
                (api.add_listener)(SYSTEM_OBJECT, &raw const devices, queue.0.cast(), RcBlock::as_ptr(&listener).cast())
            };
            std::mem::forget(listener);
            let arrivals = Arc::clone(&self.arrivals);
            let notified = RcBlock::new(move |_note: *mut AnyObject| arrivals.bump());
            if let Some(center) = AnyClass::get(c"NSNotificationCenter") {
                // SAFETY: +defaultCenter; -addObserverForName:object:queue:usingBlock: copies the
                // block and answers an observer token kept for the worker's life.
                let observer: Option<Retained<AnyObject>> = unsafe {
                    let center: *mut AnyObject = msg_send![center, defaultCenter];
                    msg_send![center, addObserverForName: api.connected.0, object: std::ptr::null_mut::<AnyObject>(),
                              queue: std::ptr::null_mut::<AnyObject>(), usingBlock: &*notified]
                };
                std::mem::forget(observer);
            }
            let allow: u32 = 1;
            let address = PropertyAddress { selector: ALLOW_SCREEN_CAPTURE, scope: SCOPE_GLOBAL, element: ELEMENT_MAIN };
            // SAFETY: a UInt32 property of the system object.
            let status = unsafe {
                (api.set_property)(SYSTEM_OBJECT, &raw const address, 0, std::ptr::null(), 4, (&raw const allow).cast())
            };
            // Without the device list listener, arrivals still come through the notification.
            let _ = listened;
            status == 0
        })
    }

    fn queue(&self) -> Obj {
        self.queue
            .get_or_init(|| {
                // SAFETY: a serial queue with a static label, never released.
                Obj(unsafe {
                    dispatch_queue_create(c"cmux.iphone.capture".as_ptr(), std::ptr::null())
                }
                .cast())
            })
            .clone()
    }

    /// The external muxed capture devices now.
    fn list(api: &Api) -> Vec<(DeviceInfo, Obj)> {
        autoreleasepool(|_| {
            let (Some(discovery), Some(array_class)) =
                (AnyClass::get(c"AVCaptureDeviceDiscoverySession"), AnyClass::get(c"NSArray"))
            else {
                return Vec::new();
            };
            // SAFETY: +arrayWithObject: of an NSString constant; the discovery session answers its devices.
            let devices: Option<Retained<AnyObject>> = unsafe {
                let types: *mut AnyObject =
                    msg_send![array_class, arrayWithObject: api.type_external.0];
                let session: *mut AnyObject = msg_send![discovery, discoverySessionWithDeviceTypes: types,
                                                        mediaType: api.media_muxed.0, position: 0isize];
                if session.is_null() { None } else { msg_send![session, devices] }
            };
            let Some(devices) = devices else { return Vec::new() };
            // SAFETY: an NSArray.
            let count: usize = unsafe { msg_send![&*devices, count] };
            (0..count)
                .filter_map(|index| {
                    // SAFETY: an index under the count; the array holds AVCaptureDevices.
                    let device: Retained<AnyObject> =
                        unsafe { msg_send![&*devices, objectAtIndex: index] };
                    // SAFETY: AVCaptureDevice's string properties.
                    let info = unsafe {
                        DeviceInfo {
                            unique_id: text(msg_send![&*device, uniqueID])?,
                            name: text(msg_send![&*device, localizedName])?,
                            model: text(msg_send![&*device, modelID])?,
                        }
                    };
                    Some((info, Obj(Retained::into_raw(device))))
                })
                .collect()
        })
    }
}

/// An NSString as text.
fn text(value: Option<Retained<AnyObject>>) -> Option<String> {
    let value = value?;
    // SAFETY: -[NSString UTF8String] answers a NUL-terminated buffer alive while the string is.
    let raw: *const c_char = unsafe { msg_send![&*value, UTF8String] };
    if raw.is_null() {
        return None;
    }
    // SAFETY: as above.
    Some(unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned())
}

/// Releases the devices [`MacCapture::list`] retained.
fn release_all(devices: Vec<(DeviceInfo, Obj)>) {
    for (_, device) in devices {
        // SAFETY: each was retained once by `list`.
        drop(unsafe { Retained::from_raw(device.0) });
    }
}

impl Backend for MacCapture {
    fn camera(&self) -> Camera {
        let (Some(api), Some(class)) = (api(), AnyClass::get(c"AVCaptureDevice")) else {
            return Camera::Unavailable;
        };
        // SAFETY: +authorizationStatusForMediaType: reads the grant; it never prompts.
        let status: isize =
            unsafe { msg_send![class, authorizationStatusForMediaType: api.media_video.0] };
        Camera::from_status(status)
    }

    fn request_camera(&self, wait: Duration) -> Option<Camera> {
        let (Some(api), Some(class)) = (api(), AnyClass::get(c"AVCaptureDevice")) else {
            return Some(Camera::Unavailable);
        };
        let (answered, answer) = sync_channel::<bool>(1);
        // macOS shows the dialog only for a regular app in front; back to accessory once answered.
        super::overlay::dialog_presence(true);
        let handler = RcBlock::new(move |granted: Bool| {
            super::overlay::dialog_presence(false);
            let _ = answered.try_send(granted.as_bool());
        });
        // SAFETY: +requestAccessForMediaType:completionHandler: copies the block and calls it once,
        // on a queue of its own, after the person answers (at once when the grant is decided).
        unsafe {
            let _: () = msg_send![class, requestAccessForMediaType: api.media_video.0,
                                  completionHandler: &*handler];
        }
        answer.recv_timeout(wait).ok().map(|_| self.camera())
    }

    fn hand_back(&self, pid: i32) {
        let me = i32::try_from(std::process::id()).ok();
        if me.is_some() && super::workspace::frontmost_pid() == me {
            super::workspace::activate(pid);
        }
    }

    fn devices(&self, name: &str, wait: Duration) -> Vec<DeviceInfo> {
        let Some(api) = api() else { return Vec::new() };
        if !self.prepare(api) {
            return Vec::new();
        }
        let deadline = Instant::now() + wait;
        let mut seen = *self.arrivals.count.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            let found = Self::list(api);
            let infos: Vec<DeviceInfo> = found.iter().map(|(info, _)| info.clone()).collect();
            release_all(found);
            let now = Instant::now();
            if now >= deadline || infos.iter().any(|info| info.model == MODEL && info.name == name)
            {
                return infos;
            }
            // Wait for the next arrival (or the deadline), then list again.
            let count = self.arrivals.count.lock().unwrap_or_else(PoisonError::into_inner);
            let (count, _) = self
                .arrivals
                .changed
                .wait_timeout_while(count, deadline - now, |count| *count == seen)
                .unwrap_or_else(PoisonError::into_inner);
            seen = *count;
        }
    }

    fn open(&self, unique_id: &str, sink: Arc<dyn FrameSink>) -> Result<Box<dyn Stream>, Failure> {
        let api = api().ok_or(Failure::Unavailable)?;
        let found = Self::list(api);
        let device = found
            .iter()
            .find(|(info, _)| info.unique_id == unique_id)
            .map(|(_, device)| device.clone());
        let Some(device) = device else {
            release_all(found);
            return Err(Failure::NoDevice(unique_id.to_owned()));
        };
        let session = start(api, &device, self.queue(), Arc::clone(&sink));
        release_all(found);
        session.map(|session| Box::new(session) as Box<dyn Stream>)
    }
}

/// A running AVCaptureSession and what it registered; dropping it stops it.
struct Session {
    session: Retained<AnyObject>,
    /// The sample buffer delegate, released after the session stops (field order: after it).
    delegate_object: Retained<AnyObject>,
    delegate: usize,
    observers: Vec<Retained<AnyObject>>,
}

// SAFETY: AVCaptureSession may be started and stopped from any thread; the observers are tokens.
unsafe impl Send for Session {}

impl Stream for Session {}

impl Drop for Session {
    fn drop(&mut self) {
        sinks().lock().unwrap_or_else(PoisonError::into_inner).remove(&self.delegate);
        if let Some(center) = AnyClass::get(c"NSNotificationCenter") {
            for observer in self.observers.drain(..) {
                // SAFETY: removes an observer token this session added.
                unsafe {
                    let center: *mut AnyObject = msg_send![center, defaultCenter];
                    let _: () = msg_send![center, removeObserver: &*observer];
                }
            }
        }
        // SAFETY: -stopRunning blocks until the session stops; the hub drops streams off its lock.
        let _: () = unsafe { msg_send![&*self.session, stopRunning] };
    }
}

/// The sinks of the running sessions, by their delegate's address.
fn sinks() -> &'static Mutex<HashMap<usize, Arc<dyn FrameSink>>> {
    static SINKS: OnceLock<Mutex<HashMap<usize, Arc<dyn FrameSink>>>> = OnceLock::new();
    SINKS.get_or_init(Mutex::default)
}

/// The sample buffer delegate class: one method, which hands each frame to its session's sink.
fn delegate_class() -> Option<&'static AnyClass> {
    static CLASS: OnceLock<Option<Obj>> = OnceLock::new();
    let class = CLASS.get_or_init(|| {
        let superclass = AnyClass::get(c"NSObject")?;
        let mut builder = ClassBuilder::new(c"CmuxIPhoneCaptureDelegate", superclass)?;
        // SAFETY: the signature of -captureOutput:didOutputSampleBuffer:fromConnection:.
        unsafe {
            builder.add_method(
                objc2::sel!(captureOutput:didOutputSampleBuffer:fromConnection:),
                did_output
                    as extern "C-unwind" fn(
                        *mut AnyObject,
                        Sel,
                        *mut AnyObject,
                        *mut c_void,
                        *mut AnyObject,
                    ),
            );
        }
        let class: &'static AnyClass = builder.register();
        Some(Obj((class as *const AnyClass).cast_mut().cast()))
    });
    // SAFETY: the pointer is the registered class, alive for the process.
    class.as_ref().map(|class| unsafe { &*class.0.cast::<AnyClass>() })
}

extern "C-unwind" fn did_output(
    this: *mut AnyObject,
    _cmd: Sel,
    _output: *mut AnyObject,
    sample: *mut c_void,
    _connection: *mut AnyObject,
) {
    let key = this as usize;
    let Some(sink) = sinks().lock().unwrap_or_else(PoisonError::into_inner).get(&key).cloned()
    else {
        return;
    };
    let Some(api) = api() else { return };
    if let Some(frame) = frame(api, sample) {
        sink.frame(frame);
    }
}

/// A pixel buffer locked for reading while a frame holds it.
struct Buffer {
    buffer: Ref,
    bytes: *const u8,
    len: usize,
}

// SAFETY: a locked, read-only CVPixelBuffer may be read from any thread.
unsafe impl Send for Buffer {}
// SAFETY: as above.
unsafe impl Sync for Buffer {}

impl Pixels for Buffer {
    fn bytes(&self) -> &[u8] {
        // SAFETY: the base address stays valid while the buffer is locked (until drop).
        unsafe { std::slice::from_raw_parts(self.bytes, self.len) }
    }
}

impl Drop for Buffer {
    fn drop(&mut self) {
        if let Some(api) = api() {
            // SAFETY: unlocks and releases what `frame` locked and retained.
            unsafe {
                (api.unlock)(self.buffer, LOCK_READ_ONLY);
                (api.release)(self.buffer);
            }
        }
    }
}

/// The sample buffer's frame, holding its pixel buffer (BGRA only).
fn frame(api: &Api, sample: Ref) -> Option<Frame> {
    if sample.is_null() {
        return None;
    }
    // SAFETY: a CMSampleBuffer the output delivered; its image buffer is a CVPixelBuffer.
    unsafe {
        let buffer = (api.image_buffer)(sample);
        if buffer.is_null() || (api.pixel_format)(buffer) != crate::iphone_capture::BGRA {
            return None;
        }
        let time = (api.presentation_time)(sample);
        let ticks = (api.host_units)(time);
        let host_time_ns = u64::try_from(
            u128::from(ticks) * u128::from(api.timebase.0) / u128::from(api.timebase.1),
        )
        .unwrap_or(0);
        (api.retain)(buffer);
        if (api.lock)(buffer, LOCK_READ_ONLY) != 0 {
            (api.release)(buffer);
            return None;
        }
        let (width, height, stride) =
            ((api.width)(buffer), (api.height)(buffer), (api.bytes_per_row)(buffer));
        let base = (api.base)(buffer).cast::<u8>().cast_const();
        let held = Buffer { buffer, bytes: base, len: stride.saturating_mul(height) };
        if base.is_null() {
            return None;
        }
        Some(Frame {
            width: u32::try_from(width).ok()?,
            height: u32::try_from(height).ok()?,
            bytes_per_row: u32::try_from(stride).ok()?,
            host_time_ns,
            pixels: Arc::new(held),
        })
    }
}

/// Builds and starts the session of `device`, frames to `sink`.
fn start(
    api: &Api,
    device: &Obj,
    queue: Obj,
    sink: Arc<dyn FrameSink>,
) -> Result<Session, Failure> {
    let failed = |what: &str| {
        Failure::Failed(format!("the iPhone's capture session could not start: {what}"))
    };
    autoreleasepool(|_| {
        let class =
            |name: &CStr| AnyClass::get(name).ok_or_else(|| failed("AVFoundation is missing"));
        let (session_class, input_class, output_class) = (
            class(c"AVCaptureSession")?,
            class(c"AVCaptureDeviceInput")?,
            class(c"AVCaptureVideoDataOutput")?,
        );
        let delegate_class = delegate_class().ok_or_else(|| failed("no sample buffer delegate"))?;
        // SAFETY: AVFoundation's documented calls, on objects this function made or was given.
        unsafe {
            let session: Option<Retained<AnyObject>> = msg_send![session_class, new];
            let session = session.ok_or_else(|| failed("no session"))?;
            let mut error: *mut AnyObject = std::ptr::null_mut();
            let input: Option<Retained<AnyObject>> =
                msg_send![input_class, deviceInputWithDevice: device.0, error: &raw mut error];
            let input = input.ok_or_else(|| failed("the device gave no input"))?;
            let output: Option<Retained<AnyObject>> = msg_send![output_class, new];
            let output = output.ok_or_else(|| failed("no video output"))?;
            let number = AnyClass::get(c"NSNumber").ok_or_else(|| failed("no NSNumber"))?;
            let dictionary =
                AnyClass::get(c"NSDictionary").ok_or_else(|| failed("no NSDictionary"))?;
            let format: *mut AnyObject =
                msg_send![number, numberWithUnsignedInt: crate::iphone_capture::BGRA];
            let settings: *mut AnyObject =
                msg_send![dictionary, dictionaryWithObject: format, forKey: api.pixel_format_key.0];
            let _: () = msg_send![&*output, setVideoSettings: settings];
            let _: () = msg_send![&*output, setAlwaysDiscardsLateVideoFrames: Bool::YES];
            let delegate: Option<Retained<AnyObject>> = msg_send![delegate_class, new];
            let delegate = delegate.ok_or_else(|| failed("no delegate"))?;
            let key = Retained::as_ptr(&delegate) as usize;
            sinks().lock().unwrap_or_else(PoisonError::into_inner).insert(key, Arc::clone(&sink));
            let _: () = msg_send![&*output, setSampleBufferDelegate: &*delegate, queue: queue.0];
            let _: () = msg_send![&*session, beginConfiguration];
            let can_input: Bool = msg_send![&*session, canAddInput: &*input];
            let can_output: Bool = msg_send![&*session, canAddOutput: &*output];
            if can_input.as_bool() {
                let _: () = msg_send![&*session, addInput: &*input];
            }
            if can_output.as_bool() {
                let _: () = msg_send![&*session, addOutput: &*output];
            }
            let _: () = msg_send![&*session, commitConfiguration];
            if !can_input.as_bool() || !can_output.as_bool() {
                sinks().lock().unwrap_or_else(PoisonError::into_inner).remove(&key);
                return Err(failed("the session took no input or output"));
            }
            let mut observers = Vec::new();
            if let Some(center) = AnyClass::get(c"NSNotificationCenter") {
                let center: *mut AnyObject = msg_send![center, defaultCenter];
                for (name, object) in [
                    (&api.disconnected, device.0),
                    (&api.runtime_error, Retained::as_ptr(&session).cast_mut()),
                ] {
                    let sink = Arc::clone(&sink);
                    let ended = RcBlock::new(move |_note: *mut AnyObject| sink.ended());
                    let observer: Option<Retained<AnyObject>> = msg_send![center, addObserverForName: name.0,
                        object: object, queue: std::ptr::null_mut::<AnyObject>(), usingBlock: &*ended];
                    observers.extend(observer);
                }
            }
            let _: () = msg_send![&*session, startRunning];
            let running: Bool = msg_send![&*session, isRunning];
            let session = Session { session, delegate_object: delegate, delegate: key, observers };
            if !running.as_bool() {
                return Err(failed("it did not run"));
            }
            Ok(session)
        }
    })
}
