//! AVFoundation for `__browser-capture`'s cameras and microphones (src/browser_devices.rs): the
//! helper's own capture sessions, under its own Camera and Microphone grants, for the web pages
//! cmux allowed. Bound at run time like the rest of src/mac (`super::sys`): AVCaptureDevice,
//! AVCaptureSession and the data outputs are messaged through the Objective-C runtime, and one
//! runtime class is both the outputs' sample buffer delegate and the sessions' observer.
//!
//! A session's samples arrive on a serial dispatch queue of its own. The delegate keeps the newest
//! camera frame (retained) or the microphone's buffers and wakes the capture thread through a
//! pipe, so the thread that sends to the app waits on descriptors only. Finding a device asks
//! macOS nothing (macOS checks Camera and Microphone access when a device is opened, not when it
//! is listed); [`request_access`] shows macOS's prompt, which only a page the person allowed
//! causes.
//!
//! The microphone is an AVCaptureAudioDataOutput, not an AUHAL unit: its `audioSettings` make
//! AVFoundation convert the device's own rate, channels and sample format into the float32 the
//! page's stream runs at (an AUHAL converts formats but not rates, so it would need an
//! AudioConverter beside it), and both kinds then share one session, delegate and disconnect
//! model and one lookup (an audio AVCaptureDevice's uniqueID is its CoreAudio UID, Chromium's id).
//! AVFoundation hands over buffers of its own size, which the capture thread cuts into the 10 ms
//! quanta the app takes (src/browser_capture/devices.rs).

use super::sys::{
    self, block, msg, objc, sel, AutoreleasePool, Block, CFStringRef, CFTypeRef, CMSampleBufferRef,
    CMTime, CVPixelBufferRef, Class, DispatchQueue, Id, Retained, Sel, CM_TIME_VALID,
};
use cmux_encode::framework;
use std::collections::VecDeque;
use std::ffi::{c_long, c_void, CStr};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::ptr::{null, null_mut};
use std::sync::{Arc, Mutex, OnceLock};

/// kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: the NV12 the app gives Chromium.
const PIXEL_420V: u32 = u32::from_be_bytes(*b"420v");
/// kAudioFormatLinearPCM, and the AudioStreamBasicDescription flags the microphone checks.
const LINEAR_PCM: u32 = u32::from_be_bytes(*b"lpcm");
const FLAG_FLOAT: u32 = 1;
const FLAG_BIG_ENDIAN: u32 = 1 << 1;
const FLAG_NON_INTERLEAVED: u32 = 1 << 5;
/// NSUTF8StringEncoding.
const UTF8: usize = 4;
/// Microphone buffers kept for the capture thread before the oldest goes (about a second).
const MAX_CHUNKS: usize = 64;
/// AVAuthorizationStatusNotDetermined and AVAuthorizationStatusAuthorized (restricted and denied
/// are both a denial here).
const STATUS_NOT_DETERMINED: c_long = 0;
const STATUS_AUTHORIZED: c_long = 3;

framework! {
    // AVCaptureDevice, AVCaptureSession and the data outputs are registered once AVFoundation
    // loaded; the constants are NSStrings.
    mod av = "/System/Library/Frameworks/AVFoundation.framework/AVFoundation" {
        static AVMediaTypeVideo: Id;
        static AVMediaTypeAudio: Id;
        static AVCaptureDeviceWasDisconnectedNotification: Id;
        static AVCaptureSessionRuntimeErrorNotification: Id;
        static AVCaptureSessionDidStopRunningNotification: Id;
        static AVCaptureSessionErrorKey: Id;
        static AVVideoScalingModeKey: Id;
        static AVVideoScalingModeResizeAspectFill: Id;
        // The audio settings keys (AVAudioSettings.h): AVFAudio's, which AVFoundation re-exports.
        static AVFormatIDKey: Id;
        static AVSampleRateKey: Id;
        static AVNumberOfChannelsKey: Id;
        static AVLinearPCMBitDepthKey: Id;
        static AVLinearPCMIsFloatKey: Id;
        static AVLinearPCMIsNonInterleaved: Id;
        static AVLinearPCMIsBigEndianKey: Id;
    }
}

framework! {
    mod media = "/System/Library/Frameworks/CoreMedia.framework/CoreMedia" {
        fn CMSampleBufferGetPresentationTimeStamp(sample: CMSampleBufferRef) -> CMTime;
        fn CMSampleBufferGetNumSamples(sample: CMSampleBufferRef) -> c_long;
        fn CMSampleBufferGetDataBuffer(sample: CMSampleBufferRef) -> CFTypeRef;
        fn CMSampleBufferGetFormatDescription(sample: CMSampleBufferRef) -> CFTypeRef;
        fn CMSampleBufferGetImageBuffer(sample: CMSampleBufferRef) -> CVPixelBufferRef;
        fn CMAudioFormatDescriptionGetStreamBasicDescription(description: CFTypeRef) -> *const c_void;
        fn CMVideoFormatDescriptionGetDimensions(description: CFTypeRef) -> Dimensions;
        fn CMBlockBufferGetDataLength(block: CFTypeRef) -> usize;
        fn CMBlockBufferCopyDataBytes(block: CFTypeRef, offset: usize, length: usize, destination: *mut c_void) -> i32;
        fn CMClockGetHostTimeClock() -> CFTypeRef;
        fn CMSyncConvertTime(time: CMTime, from: CFTypeRef, to: CFTypeRef) -> CMTime;
    }
}

framework! {
    mod video = "/System/Library/Frameworks/CoreVideo.framework/CoreVideo" {
        static kCVPixelBufferPixelFormatTypeKey: CFStringRef;
        static kCVPixelBufferWidthKey: CFStringRef;
        static kCVPixelBufferHeightKey: CFStringRef;
        fn CVPixelBufferGetPixelFormatType(buffer: CVPixelBufferRef) -> u32;
        fn CVPixelBufferGetWidth(buffer: CVPixelBufferRef) -> usize;
        fn CVPixelBufferGetHeight(buffer: CVPixelBufferRef) -> usize;
        fn CVPixelBufferGetIOSurface(buffer: CVPixelBufferRef) -> *mut c_void;
    }
}

framework! {
    mod dispatch = "/usr/lib/libSystem.B.dylib" {
        fn dispatch_sync_f(queue: DispatchQueue, context: *mut c_void, work: extern "C" fn(*mut c_void));
    }
}

/// CMVideoDimensions.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
#[allow(dead_code, reason = "made by CoreMedia (CMVideoFormatDescriptionGetDimensions), read here")]
pub struct Dimensions {
    width: i32,
    height: i32,
}

/// Every framework this module binds, loaded once; the error names what is missing.
fn load() -> Result<(), String> {
    objc::available()?;
    sys::foundation::available()?;
    sys::system::available()?;
    sys::cf::available()?;
    av::available().map_err(|e| format!("AVFoundation: {e}"))?;
    media::available()?;
    video::available()?;
    dispatch::available()?;
    if sys::class(c"AVCaptureDevice").is_null() {
        return Err("AVFoundation has no AVCaptureDevice".into());
    }
    Ok(())
}

/// A page's device kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Media {
    Camera,
    Microphone,
}

impl Media {
    /// AVMediaTypeVideo or AVMediaTypeAudio (after [`load`]).
    fn av_type(self) -> Id {
        match self {
            Self::Camera => av::AVMediaTypeVideo(),
            Self::Microphone => av::AVMediaTypeAudio(),
        }
    }

    /// The kind a start line names, if it is a device's.
    pub fn from_word(kind: &str) -> Option<Self> {
        match kind {
            "camera" => Some(Self::Camera),
            "microphone" => Some(Self::Microphone),
            _ => None,
        }
    }

    /// The protocol's word: the start line's kind.
    pub fn word(self) -> &'static str {
        match self {
            Self::Camera => "camera",
            Self::Microphone => "microphone",
        }
    }

    /// The word System Settings uses (Privacy & Security > Camera, > Microphone).
    pub fn noun(self) -> &'static str {
        match self {
            Self::Camera => "Camera",
            Self::Microphone => "Microphone",
        }
    }
}

/// The helper's Camera or Microphone access, as macOS records it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
    Granted,
    /// Denied by the person, or restricted (a profile).
    Denied,
    /// macOS never asked.
    NotDetermined,
}

impl Access {
    /// The `permissions` line's word.
    pub fn word(self) -> &'static str {
        match self {
            Self::Granted => "granted",
            Self::Denied => "denied",
            Self::NotDetermined => "not_determined",
        }
    }
}

/// The helper's access to `media`, read without asking anything.
pub fn access(media: Media) -> Result<Access, String> {
    load()?;
    let _pool = AutoreleasePool::new();
    // SAFETY: +[AVCaptureDevice authorizationStatusForMediaType:] returns AVAuthorizationStatus
    // (NSInteger) for a media type constant; it never prompts.
    let status = unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, Id) -> c_long>()(
            sys::class(c"AVCaptureDevice"),
            sel(c"authorizationStatusForMediaType:"),
            media.av_type(),
        )
    };
    Ok(match status {
        STATUS_AUTHORIZED => Access::Granted,
        STATUS_NOT_DETERMINED => Access::NotDetermined,
        _ => Access::Denied,
    })
}

/// The access prompt's answer, given once.
pub type Answer = Box<dyn FnOnce(bool) + Send>;

/// Shows macOS's Camera or Microphone prompt for the helper when it never asked (else macOS
/// answers at once with what it recorded); `answered` gets the answer, on a queue of
/// AVFoundation's, and must not block.
pub fn request_access(media: Media, answered: Answer) -> Result<(), String> {
    load()?;
    let handler = block(access_answered as *const c_void, c"v@?B", Mutex::new(Some(answered)));
    let _pool = AutoreleasePool::new();
    // SAFETY: +[AVCaptureDevice requestAccessForMediaType:completionHandler:] with a media type
    // constant and a block taking one BOOL; the block is never freed (`sys::block`).
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, Id, *mut c_void)>()(
            sys::class(c"AVCaptureDevice"),
            sel(c"requestAccessForMediaType:completionHandler:"),
            media.av_type(),
            handler.cast(),
        );
    }
    Ok(())
}

/// The access prompt's completion handler.
extern "C" fn access_answered(block: *mut Block<Mutex<Option<Answer>>>, granted: u8) {
    // SAFETY: the block this handler was built with (leaked, never freed).
    let context = unsafe { &(*block).context };
    // Once: the leaked block keeps nothing after it answered.
    let answered = context.lock().unwrap_or_else(|p| p.into_inner()).take();
    if let Some(answered) = answered {
        answered(granted != 0);
    }
}

/// A non-blocking, close-on-exec pipe: (read, write).
fn wake_pipe() -> std::io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as RawFd; 2];
    // SAFETY: a valid two-element out-array.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let [read, write] = fds;
    // SAFETY: two descriptors pipe() just made, each owned once.
    let ends = unsafe { (OwnedFd::from_raw_fd(read), OwnedFd::from_raw_fd(write)) };
    for fd in [read, write] {
        // SAFETY: our own descriptors.
        unsafe {
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
            libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK);
        }
    }
    Ok(ends)
}

/// One byte on a wake pipe; a full pipe already holds a wake.
fn wake_fd(fd: &OwnedFd) {
    // SAFETY: one byte from a local to our own non-blocking descriptor.
    unsafe { libc::write(fd.as_raw_fd(), [1u8].as_ptr().cast(), 1) };
}

/// Empties a wake pipe (non-blocking: it stops when nothing is left).
fn drain(fd: &OwnedFd) {
    let mut scratch = [0u8; 64];
    // SAFETY: reads into a local from our own non-blocking descriptor.
    while unsafe { libc::read(fd.as_raw_fd(), scratch.as_mut_ptr().cast(), scratch.len()) } > 0 {}
}

/// A retained NSString of `text`, released by the caller (nil on failure).
fn ns_string(text: &str) -> Id {
    let alloc = sys::send_id(sys::class(c"NSString"), c"alloc");
    if alloc.is_null() {
        return null_mut();
    }
    // SAFETY: -initWithBytes:length:encoding: reads `text.len()` bytes and returns a +1 string.
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, *const c_void, usize, usize) -> Id>()(
            alloc,
            sel(c"initWithBytes:length:encoding:"),
            text.as_ptr().cast(),
            text.len(),
            UTF8,
        )
    }
}

/// An NSError's text, or that there was none.
fn why(error: Id) -> String {
    if error.is_null() {
        "no reason given".into()
    } else {
        sys::error_text(error)
    }
}

/// `[object retain]`.
fn retain(object: Id) -> Id {
    // SAFETY: -retain on a live object returns it.
    unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> Id>()(object, sel(c"retain")) }
}

/// An autoreleased NSNumber.
fn number_u32(value: u32) -> Id {
    // SAFETY: +[NSNumber numberWithUnsignedInt:].
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, u32) -> Id>()(
            sys::class(c"NSNumber"),
            sel(c"numberWithUnsignedInt:"),
            value,
        )
    }
}

/// An autoreleased NSNumber.
fn number_f64(value: f64) -> Id {
    // SAFETY: +[NSNumber numberWithDouble:].
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, f64) -> Id>()(
            sys::class(c"NSNumber"),
            sel(c"numberWithDouble:"),
            value,
        )
    }
}

/// An autoreleased NSDictionary of `pairs` (key, value), none of them nil.
fn dictionary(pairs: &[(Id, Id)]) -> Result<Id, String> {
    if pairs.iter().any(|(key, value)| key.is_null() || value.is_null()) {
        return Err("a capture setting could not be made".into());
    }
    let (keys, values): (Vec<Id>, Vec<Id>) = pairs.iter().copied().unzip();
    // SAFETY: +[NSDictionary dictionaryWithObjects:forKeys:count:] reads `pairs.len()` non-nil
    // objects from each array and returns an autoreleased dictionary.
    let dictionary = unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, *const Id, *const Id, usize) -> Id>()(
            sys::class(c"NSDictionary"),
            sel(c"dictionaryWithObjects:forKeys:count:"),
            values.as_ptr(),
            keys.as_ptr(),
            pairs.len(),
        )
    };
    if dictionary.is_null() {
        return Err("a capture setting could not be made".into());
    }
    Ok(dictionary)
}

/// `-[object name]` for a BOOL getter or a BOOL-returning one-object method.
fn yes(object: Id, name: &CStr, argument: Option<Id>) -> bool {
    // SAFETY: a method returning BOOL (signed char or bool: one byte either way), with no
    // argument or one object.
    unsafe {
        match argument {
            Some(argument) => {
                msg::<unsafe extern "C" fn(Id, Sel, Id) -> u8>()(object, sel(name), argument) != 0
            }
            None => msg::<unsafe extern "C" fn(Id, Sel) -> u8>()(object, sel(name)) != 0,
        }
    }
}

/// The objects of an NSArray (borrowed while it lives).
fn items(array: Id) -> Vec<Id> {
    if array.is_null() {
        return Vec::new();
    }
    // SAFETY: -[NSArray count] and -objectAtIndex: with an index below count.
    unsafe {
        let count = msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(array, sel(c"count"));
        (0..count)
            .map(|index| {
                msg::<unsafe extern "C" fn(Id, Sel, usize) -> Id>()(
                    array,
                    sel(c"objectAtIndex:"),
                    index,
                )
            })
            .collect()
    }
}

/// A connected camera or microphone (retained).
pub struct Device {
    object: Id,
    media: Media,
}

impl Device {
    /// The connected device of `media` whose AVCaptureDevice uniqueID (Chromium's device id on
    /// macOS; a microphone's is its CoreAudio UID) is `unique_id`, or the system's default one;
    /// None when there is none. It never falls back to another device.
    pub fn find(media: Media, unique_id: Option<&str>) -> Result<Option<Self>, String> {
        load()?;
        let _pool = AutoreleasePool::new();
        let class = sys::class(c"AVCaptureDevice");
        let device = match unique_id {
            Some(unique_id) => {
                let text = ns_string(unique_id);
                if text.is_null() {
                    return Ok(None);
                }
                // SAFETY: +[AVCaptureDevice deviceWithUniqueID:] returns an autoreleased device
                // or nil.
                let device = unsafe {
                    msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                        class,
                        sel(c"deviceWithUniqueID:"),
                        text,
                    )
                };
                sys::release(text);
                device
            }
            // SAFETY: +[AVCaptureDevice defaultDeviceWithMediaType:] returns an autoreleased
            // device or nil.
            None => unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                    class,
                    sel(c"defaultDeviceWithMediaType:"),
                    media.av_type(),
                )
            },
        };
        if device.is_null()
            || !yes(device, c"hasMediaType:", Some(media.av_type()))
            || !yes(device, c"isConnected", None)
        {
            return Ok(None);
        }
        Ok(Some(Self { object: retain(device), media }))
    }
}

impl Drop for Device {
    fn drop(&mut self) {
        sys::release(self.object);
    }
}

/// One camera frame: its pixel buffer (retained, so AVFoundation's pool never reuses its surface
/// while held) and its capture time.
pub struct Frame {
    pixels: Retained,
    /// CLOCK_UPTIME_RAW µs (the session's host time clock), when AVFoundation gave one.
    pub timestamp_us: Option<i64>,
}

impl Frame {
    /// The frame's IOSurface (owned by its pixel buffer).
    pub fn surface(&self) -> Option<*mut c_void> {
        // SAFETY: a live pixel buffer.
        let surface = unsafe { video::CVPixelBufferGetIOSurface(self.pixels.as_ptr().cast_mut()) };
        (!surface.is_null()).then_some(surface)
    }

    /// Its size in pixels.
    pub fn size(&self) -> (u32, u32) {
        let buffer = self.pixels.as_ptr().cast_mut();
        // SAFETY: a getter on a live pixel buffer.
        let width = unsafe { video::CVPixelBufferGetWidth(buffer) };
        // SAFETY: as above.
        let height = unsafe { video::CVPixelBufferGetHeight(buffer) };
        (u32::try_from(width).unwrap_or(0), u32::try_from(height).unwrap_or(0))
    }
}

/// Some of the microphone's interleaved float32 samples, as AVFoundation delivered them.
pub struct Chunk {
    /// The first frame's capture time, CLOCK_UPTIME_RAW µs, when AVFoundation gave one.
    pub timestamp_us: Option<i64>,
    pub samples: Vec<f32>,
}

/// What a session delivered since the last [`Session::take`].
pub struct News {
    /// The newest camera frame (older ones were never sent: the app wants the newest).
    pub frame: Option<Frame>,
    pub audio: Vec<Chunk>,
    /// The device or the session ended by itself: the reason.
    pub ended: Option<String>,
    /// Microphone frames dropped (whole buffers, oldest first) because the capture thread fell a
    /// second behind: a gap in the stream after what it took before.
    pub lost_frames: u64,
}

#[derive(Default)]
struct State {
    frame: Option<Frame>,
    audio: VecDeque<Chunk>,
    ended: Option<String>,
    lost_frames: u64,
}

/// What the delegate writes into (one per session), found by the delegate object's address.
struct Sink {
    media: Media,
    /// "camera <id>", "microphone <id>": the subject of the reasons a session ends with.
    label: String,
    /// A microphone's rate and channels (what each buffer must carry).
    rate: u32,
    channels: u32,
    /// The AVCaptureSession (its address; alive while samples arrive: [`Session`]'s drop stops it
    /// and waits out the delegate's queue first), whose clock stamps the samples.
    session: usize,
    state: Mutex<State>,
    wake: OwnedFd,
}

impl Sink {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The session ended by itself (the first reason holds).
    fn end(&self, reason: String) {
        self.state().ended.get_or_insert(reason);
        wake_fd(&self.wake);
    }
}

type SinkList = Mutex<Vec<(usize, Arc<Sink>)>>;

fn sinks() -> &'static SinkList {
    static SINKS: OnceLock<SinkList> = OnceLock::new();
    SINKS.get_or_init(SinkList::default)
}

fn sink_of(object: Id) -> Option<Arc<Sink>> {
    let sinks = sinks().lock().unwrap_or_else(|p| p.into_inner());
    sinks.iter().find(|(address, _)| *address == object as usize).map(|(_, sink)| sink.clone())
}

/// One running capture session: a device, its data output and the delegate on its own queue.
/// Dropping it stops the session first, so no sample reaches a released object.
pub struct Session {
    session: Id,
    output: Id,
    delegate: Id,
    device: Id,
    queue: DispatchQueue,
    sink: Arc<Sink>,
    wake: OwnedFd,
    observing: bool,
}

impl Session {
    /// The session's objects and its sink, not yet connected to the device.
    fn new(device: &Device, (rate, channels): (u32, u32), label: &str) -> Result<Self, String> {
        let class = delegate_class()?;
        let (wake, wake_write) = wake_pipe().map_err(|e| format!("the capture's pipe: {e}"))?;
        let session = sys::send_id(sys::class(c"AVCaptureSession"), c"new");
        let delegate = sys::send_id(class, c"new");
        // SAFETY: a serial dispatch queue (+1), released in drop.
        let queue = unsafe {
            sys::system::dispatch_queue_create(c"com.cmuxterm.browser-device".as_ptr(), null())
        };
        let sink = Arc::new(Sink {
            media: device.media,
            label: label.to_owned(),
            rate,
            channels,
            session: session as usize,
            state: Mutex::default(),
            wake: wake_write,
        });
        // The objects are this value's from here: its drop releases each one that was made.
        let this = Self {
            session,
            output: null_mut(),
            delegate,
            device: retain(device.object),
            queue,
            sink,
            wake,
            observing: false,
        };
        if session.is_null() || delegate.is_null() || queue.is_null() {
            return Err("AVFoundation did not make a capture session".into());
        }
        let mut sinks = sinks().lock().unwrap_or_else(|p| p.into_inner());
        sinks.push((delegate as usize, this.sink.clone()));
        drop(sinks);
        Ok(this)
    }

    /// Opens the device as the session's input and adds the output beside it.
    fn connect(&self) -> Result<(), String> {
        let output = self.output;
        let label = &self.sink.label;
        if output.is_null() {
            return Err(format!("AVFoundation did not make an output for {label}"));
        }
        let mut error: Id = null_mut();
        // SAFETY: +[AVCaptureDeviceInput deviceInputWithDevice:error:] returns an autoreleased
        // input, or nil and an autoreleased error. Opening the device is what macOS checks access
        // on.
        let input = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id, *mut Id) -> Id>()(
                sys::class(c"AVCaptureDeviceInput"),
                sel(c"deviceInputWithDevice:error:"),
                self.device,
                &raw mut error,
            )
        };
        if input.is_null() {
            return Err(format!("{label} could not be opened: {}", why(error)));
        }
        let configure = |name: &CStr| {
            // SAFETY: -beginConfiguration and -commitConfiguration on our own session.
            unsafe { msg::<unsafe extern "C" fn(Id, Sel)>()(self.session, sel(name)) }
        };
        let add = |name: &CStr, object: Id| {
            // SAFETY: -addInput: and -addOutput: with an object the session said it can add.
            unsafe { msg::<unsafe extern "C" fn(Id, Sel, Id)>()(self.session, sel(name), object) }
        };
        configure(c"beginConfiguration");
        let added = yes(self.session, c"canAddInput:", Some(input));
        if added {
            add(c"addInput:", input);
        }
        let added = added && yes(self.session, c"canAddOutput:", Some(output));
        if added {
            add(c"addOutput:", output);
        }
        configure(c"commitConfiguration");
        if !added {
            return Err(format!("{label} cannot join a capture session"));
        }
        Ok(())
    }

    /// Hears the device go and the session fail or stop.
    fn observe(&mut self) {
        let center = sys::send_id(sys::class(c"NSNotificationCenter"), c"defaultCenter");
        let observe = |selector: &CStr, name: Id, object: Id| {
            // SAFETY: -[NSNotificationCenter addObserver:selector:name:object:] with our delegate,
            // one of its methods taking the notification, a notification name and its object.
            unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id, Sel, Id, Id)>()(
                    center,
                    sel(c"addObserver:selector:name:object:"),
                    self.delegate,
                    sel(selector),
                    name,
                    object,
                );
            }
        };
        observe(c"cmuxDeviceGone:", av::AVCaptureDeviceWasDisconnectedNotification(), self.device);
        observe(
            c"cmuxSessionFailed:",
            av::AVCaptureSessionRuntimeErrorNotification(),
            self.session,
        );
        observe(
            c"cmuxSessionStopped:",
            av::AVCaptureSessionDidStopRunningNotification(),
            self.session,
        );
        self.observing = true;
    }

    /// Starts the session (it blocks until the device runs or failed).
    fn run(&self) -> Result<(), String> {
        // SAFETY: -startRunning on our own session, off the main thread as Apple asks.
        unsafe { msg::<unsafe extern "C" fn(Id, Sel)>()(self.session, sel(c"startRunning")) };
        if yes(self.session, c"isRunning", None) {
            return Ok(());
        }
        let ended = self.sink.state().ended.take();
        Err(ended.unwrap_or_else(|| format!("{} did not start", self.sink.label)))
    }

    /// The camera's session: IOSurface-backed 420v frames of exactly `size` (scaled and cropped
    /// to it, as Chromium's own capture does), from the smallest format that covers it, at `fps`
    /// where that format runs at it.
    pub fn camera(
        device: &Device,
        size: (u32, u32),
        fps: u32,
        label: &str,
    ) -> Result<Self, String> {
        load()?;
        let _pool = AutoreleasePool::new();
        let mut this = Self::new(device, (0, 0), label)?;
        // +1, this value's from here (released in drop).
        this.output = sys::send_id(sys::class(c"AVCaptureVideoDataOutput"), c"new");
        let output = this.output;
        if !output.is_null() {
            // SAFETY: AVCaptureVideoDataOutput's setters with their C signatures; the delegate
            // and queue live as long as the session.
            unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, bool)>()(
                    output,
                    sel(c"setAlwaysDiscardsLateVideoFrames:"),
                    true,
                );
                msg::<unsafe extern "C" fn(Id, Sel, Id, DispatchQueue)>()(
                    output,
                    sel(c"setSampleBufferDelegate:queue:"),
                    this.delegate,
                    this.queue,
                );
            }
        }
        this.connect()?;
        // Chromium's own camera capture's keys: macOS's camera buffers are IOSurfaces already (a
        // frame that is not one ends the capture, `camera_sample`).
        let settings = dictionary(&[
            (video::kCVPixelBufferPixelFormatTypeKey().cast_mut(), number_u32(PIXEL_420V)),
            (video::kCVPixelBufferWidthKey().cast_mut(), number_u32(size.0)),
            (video::kCVPixelBufferHeightKey().cast_mut(), number_u32(size.1)),
            (av::AVVideoScalingModeKey(), av::AVVideoScalingModeResizeAspectFill()),
        ])?;
        // SAFETY: -[AVCaptureVideoDataOutput setVideoSettings:] with keys macOS supports for it.
        unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id)>()(output, sel(c"setVideoSettings:"), settings);
        }
        this.observe();
        let formats = formats(this.device);
        let chosen = pick(&formats, size, fps);
        // The device stays locked through the start: an unlocked device's format is reset when
        // its session starts.
        let locked = chosen.is_some() && lock(this.device);
        if let (true, Some(format)) = (locked, chosen) {
            // SAFETY: -setActiveFormat: with one of the device's own formats, and
            // -setActiveVideoMinFrameDuration: only with a duration that format supports, both
            // while the device is locked for configuration.
            unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id)>()(
                    this.device,
                    sel(c"setActiveFormat:"),
                    format.object,
                );
                if let Some(duration) = format.duration(fps) {
                    msg::<unsafe extern "C" fn(Id, Sel, CMTime)>()(
                        this.device,
                        sel(c"setActiveVideoMinFrameDuration:"),
                        duration,
                    );
                }
            }
        }
        let started = this.run();
        if locked {
            let unlock = sel(c"unlockForConfiguration");
            // SAFETY: the lock taken above.
            unsafe { msg::<unsafe extern "C" fn(Id, Sel)>()(this.device, unlock) };
        }
        started?;
        Ok(this)
    }

    /// The microphone's session: interleaved float32 at `rate` in `channels` channels
    /// (AVFoundation converts from the device's own rate and format).
    pub fn microphone(
        device: &Device,
        rate: u32,
        channels: u32,
        label: &str,
    ) -> Result<Self, String> {
        load()?;
        let _pool = AutoreleasePool::new();
        let mut this = Self::new(device, (rate, channels), label)?;
        // +1, this value's from here (released in drop).
        this.output = sys::send_id(sys::class(c"AVCaptureAudioDataOutput"), c"new");
        let output = this.output;
        let settings = dictionary(&[
            (av::AVFormatIDKey(), number_u32(LINEAR_PCM)),
            (av::AVSampleRateKey(), number_f64(f64::from(rate))),
            (av::AVNumberOfChannelsKey(), number_u32(channels)),
            (av::AVLinearPCMBitDepthKey(), number_u32(32)),
            (av::AVLinearPCMIsFloatKey(), number_u32(1)),
            (av::AVLinearPCMIsNonInterleaved(), number_u32(0)),
            (av::AVLinearPCMIsBigEndianKey(), number_u32(0)),
        ])?;
        if !output.is_null() {
            // SAFETY: AVCaptureAudioDataOutput's setters (audioSettings is macOS's own) with their
            // C signatures; the delegate and queue live as long as the session.
            unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id)>()(
                    output,
                    sel(c"setAudioSettings:"),
                    settings,
                );
                msg::<unsafe extern "C" fn(Id, Sel, Id, DispatchQueue)>()(
                    output,
                    sel(c"setSampleBufferDelegate:queue:"),
                    this.delegate,
                    this.queue,
                );
            }
        }
        this.connect()?;
        this.observe();
        this.run()?;
        Ok(this)
    }

    /// Readable when the session delivered something or ended.
    pub fn fd(&self) -> RawFd {
        self.wake.as_raw_fd()
    }

    /// What arrived since the last call (the wake pipe is emptied first, so a later delivery
    /// wakes again).
    pub fn take(&self) -> News {
        drain(&self.wake);
        let mut state = self.sink.state();
        News {
            frame: state.frame.take(),
            audio: state.audio.drain(..).collect(),
            ended: state.ended.take(),
            lost_frames: std::mem::take(&mut state.lost_frames),
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _pool = AutoreleasePool::new();
        // SAFETY: messages with their C signatures to this session's own objects. The observer
        // goes first (stopping posts a notification), the session stops, the delegate leaves the
        // output, and an empty task on the delegate's queue waits out a sample handler still
        // running, so none touches an object released below.
        unsafe {
            if self.observing {
                let center = sys::send_id(sys::class(c"NSNotificationCenter"), c"defaultCenter");
                msg::<unsafe extern "C" fn(Id, Sel, Id)>()(
                    center,
                    sel(c"removeObserver:"),
                    self.delegate,
                );
            }
            if !self.session.is_null() {
                msg::<unsafe extern "C" fn(Id, Sel)>()(self.session, sel(c"stopRunning"));
            }
            if !self.output.is_null() {
                msg::<unsafe extern "C" fn(Id, Sel, Id, DispatchQueue)>()(
                    self.output,
                    sel(c"setSampleBufferDelegate:queue:"),
                    null_mut(),
                    null_mut(),
                );
            }
            if !self.queue.is_null() {
                dispatch::dispatch_sync_f(self.queue, null_mut(), drained);
                sys::system::dispatch_release(self.queue);
            }
        }
        sinks()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .retain(|(address, _)| *address != self.delegate as usize);
        sys::release(self.output);
        sys::release(self.session);
        sys::release(self.delegate);
        sys::release(self.device);
    }
}

/// The empty task that waits out the delegate's queue.
extern "C" fn drained(_context: *mut c_void) {}

/// `-[device lockForConfiguration:]`.
fn lock(device: Id) -> bool {
    let mut error: Id = null_mut();
    // SAFETY: -lockForConfiguration: returns BOOL and an autoreleased error on failure.
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, *mut Id) -> u8>()(
            device,
            sel(c"lockForConfiguration:"),
            &raw mut error,
        ) != 0
    }
}

/// One of a camera's formats: its size and frame rate ranges (min, max).
struct Format {
    /// Borrowed from the device's formats (alive while the device and the pool are).
    object: Id,
    size: (u32, u32),
    rates: Vec<(f64, f64)>,
}

impl Format {
    /// The highest rate it runs at.
    fn top_rate(&self) -> f64 {
        self.rates.iter().map(|&(_, top)| top).fold(0.0, f64::max)
    }

    /// 1/fps when one of its ranges holds `fps` (else the device keeps its own pace, and the
    /// capture thread passes at most `fps`).
    fn duration(&self, fps: u32) -> Option<CMTime> {
        let rate = f64::from(fps);
        let held = self.rates.iter().any(|&(low, high)| low <= rate && rate <= high);
        let timescale = i32::try_from(fps).ok()?;
        held.then_some(CMTime { value: 1, timescale, flags: CM_TIME_VALID, epoch: 0 })
    }
}

/// The device's formats.
fn formats(device: Id) -> Vec<Format> {
    items(sys::send_id(device, c"formats"))
        .into_iter()
        .filter_map(|object| {
            let description = sys::send_id(object, c"formatDescription");
            if description.is_null() {
                return None;
            }
            // SAFETY: a video format description (the format's own).
            let dimensions =
                unsafe { media::CMVideoFormatDescriptionGetDimensions(description.cast_const()) };
            let size =
                (u32::try_from(dimensions.width).ok()?, u32::try_from(dimensions.height).ok()?);
            let rates = items(sys::send_id(object, c"videoSupportedFrameRateRanges"))
                .into_iter()
                .map(|range| {
                    // SAFETY: AVFrameRateRange's minFrameRate and maxFrameRate return Float64.
                    unsafe {
                        let rate = msg::<unsafe extern "C" fn(Id, Sel) -> f64>();
                        (rate(range, sel(c"minFrameRate")), rate(range, sel(c"maxFrameRate")))
                    }
                })
                .collect();
            Some(Format { object, size, rates })
        })
        .collect()
}

/// The format to run: the smallest that covers `size` and reaches `fps`, else the smallest that
/// covers `size`, else the largest (the output scales it up).
fn pick(formats: &[Format], size: (u32, u32), fps: u32) -> Option<&Format> {
    let area = |format: &&Format| u64::from(format.size.0) * u64::from(format.size.1);
    let covers = |format: &&Format| format.size.0 >= size.0 && format.size.1 >= size.1;
    let fast = |format: &&Format| format.top_rate() >= f64::from(fps);
    formats
        .iter()
        .filter(|format| covers(format) && fast(format))
        .min_by_key(area)
        .or_else(|| formats.iter().filter(covers).min_by_key(area))
        .or_else(|| formats.iter().max_by_key(|format| (fast(format), area(format))))
}

/// A sample buffer's capture time, CLOCK_UPTIME_RAW µs: AVFoundation stamps samples on the
/// session's clock (an audio device's own clock, for a microphone), converted here to the host
/// time clock (mach_absolute_time, which CLOCK_UPTIME_RAW reads).
fn presentation_us(sink: &Sink, sample: CMSampleBufferRef) -> Option<i64> {
    // SAFETY: the sample buffer AVFoundation handed the delegate.
    let time = unsafe { media::CMSampleBufferGetPresentationTimeStamp(sample) };
    if time.flags & CM_TIME_VALID == 0 || time.timescale <= 0 {
        return None;
    }
    let session = sink.session as Id;
    let getter = c"synchronizationClock";
    let getter = if yes(session, c"respondsToSelector:", Some(sel(getter).cast_mut())) {
        getter
    } else {
        c"masterClock"
    };
    let clock = sys::send_id(session, getter).cast_const();
    // SAFETY: the host time clock (a singleton), and a conversion between two live clocks.
    let time = unsafe {
        let host = media::CMClockGetHostTimeClock();
        if clock.is_null() || host.is_null() || clock == host {
            time
        } else {
            media::CMSyncConvertTime(time, clock, host)
        }
    };
    if time.flags & CM_TIME_VALID == 0 || time.timescale <= 0 {
        return None;
    }
    i64::try_from(i128::from(time.value) * 1_000_000 / i128::from(time.timescale)).ok()
}

/// AVCaptureVideoDataOutputSampleBufferDelegate and AVCaptureAudioDataOutputSampleBufferDelegate:
/// one sample buffer, on the session's queue.
extern "C" fn did_output(
    this: Id,
    _cmd: Sel,
    _output: Id,
    sample: CMSampleBufferRef,
    _connection: Id,
) {
    let Some(sink) = sink_of(this) else { return };
    if sample.is_null() {
        return;
    }
    let _pool = AutoreleasePool::new();
    let timestamp_us = presentation_us(&sink, sample);
    match sink.media {
        Media::Camera => camera_sample(&sink, sample, timestamp_us),
        Media::Microphone => microphone_sample(&sink, sample, timestamp_us),
    }
}

/// Keeps the newest frame for the capture thread.
fn camera_sample(sink: &Sink, sample: CMSampleBufferRef, timestamp_us: Option<i64>) {
    // SAFETY: the sample buffer AVFoundation handed the delegate; its image buffer is borrowed
    // from it for the call (retained below to keep it).
    let buffer = unsafe { media::CMSampleBufferGetImageBuffer(sample) };
    if buffer.is_null() {
        return;
    }
    // SAFETY: getters on a live pixel buffer.
    let (format, surface) = unsafe {
        (video::CVPixelBufferGetPixelFormatType(buffer), video::CVPixelBufferGetIOSurface(buffer))
    };
    // The output was asked for IOSurface-backed 420v: anything else is not a frame the app takes.
    if format != PIXEL_420V || surface.is_null() {
        return sink.end(format!("{} delivered frames that are not 420v IOSurfaces", sink.label));
    }
    let frame = Frame { pixels: Retained::retain(buffer.cast_const()), timestamp_us };
    sink.state().frame = Some(frame);
    wake_fd(&sink.wake);
}

/// The fields of an AudioStreamBasicDescription the microphone checks.
struct Pcm {
    rate: f64,
    format: u32,
    flags: u32,
    channels: u32,
    bits: u32,
}

/// A sample buffer's audio format.
fn pcm(sample: CMSampleBufferRef) -> Option<Pcm> {
    // SAFETY: the sample buffer AVFoundation handed the delegate; its format description and that
    // description's AudioStreamBasicDescription are borrowed from it for the call.
    let basic = unsafe {
        let description = media::CMSampleBufferGetFormatDescription(sample);
        if description.is_null() {
            return None;
        }
        media::CMAudioFormatDescriptionGetStreamBasicDescription(description).cast::<u8>()
    };
    if basic.is_null() {
        return None;
    }
    // SAFETY: an AudioStreamBasicDescription, 40 bytes: Float64 mSampleRate, then UInt32
    // mFormatID, mFormatFlags, mBytesPerPacket, mFramesPerPacket, mBytesPerFrame,
    // mChannelsPerFrame, mBitsPerChannel, mReserved.
    unsafe {
        let word = |offset: usize| basic.add(offset).cast::<u32>().read_unaligned();
        Some(Pcm {
            rate: basic.cast::<f64>().read_unaligned(),
            format: word(8),
            flags: word(12),
            channels: word(28),
            bits: word(32),
        })
    }
}

/// Queues the microphone's samples for the capture thread.
fn microphone_sample(sink: &Sink, sample: CMSampleBufferRef, timestamp_us: Option<i64>) {
    let Some(pcm) = pcm(sample) else { return };
    let (rate, channels) = (sink.rate, sink.channels);
    let asked = pcm.format == LINEAR_PCM
        && pcm.flags & (FLAG_FLOAT | FLAG_BIG_ENDIAN | FLAG_NON_INTERLEAVED) == FLAG_FLOAT
        && pcm.bits == 32
        && pcm.channels == channels
        && (pcm.rate - f64::from(rate)).abs() < 0.5;
    if !asked {
        // Never another rate or layout than the page's stream runs at.
        return sink.end(format!(
            "{} delivered {} Hz in {} channels, not the {rate} Hz float32 in {channels} asked for",
            sink.label, pcm.rate, pcm.channels
        ));
    }
    // SAFETY: the sample buffer AVFoundation handed the delegate; its data buffer is borrowed
    // from it for the call, and the copy writes at most the bytes of `samples`.
    let samples = unsafe {
        let frames = usize::try_from(media::CMSampleBufferGetNumSamples(sample)).unwrap_or(0);
        let count = frames.saturating_mul(channels as usize);
        let data = media::CMSampleBufferGetDataBuffer(sample);
        let mut samples = vec![0f32; count];
        let bytes = size_of_val(samples.as_slice());
        if count == 0 || data.is_null() || media::CMBlockBufferGetDataLength(data) < bytes {
            return;
        }
        if media::CMBlockBufferCopyDataBytes(data, 0, bytes, samples.as_mut_ptr().cast()) != 0 {
            return;
        }
        samples
    };
    {
        let mut state = sink.state();
        state.audio.push_back(Chunk { timestamp_us, samples });
        while state.audio.len() > MAX_CHUNKS {
            let lost = state.audio.pop_front().map_or(0, |chunk| chunk.samples.len());
            state.lost_frames += (lost / channels.max(1) as usize) as u64;
        }
    }
    wake_fd(&sink.wake);
}

/// AVCaptureDeviceWasDisconnectedNotification for the session's device.
extern "C" fn device_gone(this: Id, _cmd: Sel, _notification: Id) {
    if let Some(sink) = sink_of(this) {
        sink.end(format!("{} was disconnected", sink.label));
    }
}

/// AVCaptureSessionRuntimeErrorNotification: the session failed (AVCaptureSessionErrorKey says
/// why).
extern "C" fn session_failed(this: Id, _cmd: Sel, notification: Id) {
    let Some(sink) = sink_of(this) else { return };
    let _pool = AutoreleasePool::new();
    let info = sys::send_id(notification, c"userInfo");
    let error = if info.is_null() {
        null_mut()
    } else {
        // SAFETY: -[NSDictionary objectForKey:] with an NSString key.
        unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                info,
                sel(c"objectForKey:"),
                av::AVCaptureSessionErrorKey(),
            )
        }
    };
    sink.end(format!("{} failed: {}", sink.label, why(error)));
}

/// AVCaptureSessionDidStopRunningNotification: the session stopped by itself (the device went,
/// or another app took it).
extern "C" fn session_stopped(this: Id, _cmd: Sel, _notification: Id) {
    if let Some(sink) = sink_of(this) {
        sink.end(format!("{} stopped", sink.label));
    }
}

/// Registered once: NSObject, the two sample buffer delegate protocols and three observer methods.
fn delegate_class() -> Result<Class, String> {
    static CLASS: OnceLock<Result<usize, String>> = OnceLock::new();
    let class = CLASS.get_or_init(|| {
        // SAFETY: registers a new NSObject subclass with four methods, once per process.
        unsafe {
            let class = objc::objc_allocateClassPair(
                sys::class(c"NSObject"),
                c"CmuxBrowserDeviceOutput".as_ptr(),
                0,
            );
            if class.is_null() {
                return Err("could not create the device output class".to_string());
            }
            for name in [
                c"AVCaptureVideoDataOutputSampleBufferDelegate",
                c"AVCaptureAudioDataOutputSampleBufferDelegate",
            ] {
                let protocol = objc::objc_getProtocol(name.as_ptr());
                if !protocol.is_null() {
                    objc::class_addProtocol(class, protocol);
                }
            }
            let sample: &CStr = c"v@:@^v@";
            objc::class_addMethod(
                class,
                sel(c"captureOutput:didOutputSampleBuffer:fromConnection:"),
                did_output as *const c_void,
                sample.as_ptr(),
            );
            let note: &CStr = c"v@:@";
            let observers: [(&CStr, *const c_void); 3] = [
                (c"cmuxDeviceGone:", device_gone as *const c_void),
                (c"cmuxSessionFailed:", session_failed as *const c_void),
                (c"cmuxSessionStopped:", session_stopped as *const c_void),
            ];
            for (name, method) in observers {
                objc::class_addMethod(class, sel(name), method, note.as_ptr());
            }
            objc::objc_registerClassPair(class);
            Ok(class as usize)
        }
    });
    class.clone().map(|c| c as Class)
}
