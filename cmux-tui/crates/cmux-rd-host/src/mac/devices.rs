//! AVFoundation for `__browser-capture`'s cameras and microphones
//! (src/browser_capture/devices.rs): the helper's own capture sessions, under its own Camera and
//! Microphone grants, for the web pages cmux allowed. Bound at run time like the rest of src/mac
//! (`super::sys`): AVCaptureDevice, AVCaptureSession and the data outputs are messaged through the
//! Objective-C runtime, and one runtime class is both the outputs' sample buffer delegate and the
//! sessions' observer.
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

mod session;

use super::sys::{
    self, block, msg, sel, AutoreleasePool, Block, CFStringRef, CFTypeRef, CMSampleBufferRef,
    CMTime, CVPixelBufferRef, DispatchQueue, Id, Sel,
};
use cmux_encode::framework;
use std::ffi::{c_long, c_void, CStr};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::ptr::null_mut;
use std::sync::Mutex;

pub use session::{Frame, Session};

/// NSUTF8StringEncoding.
const UTF8: usize = 4;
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
    sys::objc::available()?;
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
