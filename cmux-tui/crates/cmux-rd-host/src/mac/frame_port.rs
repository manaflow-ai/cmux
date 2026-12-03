//! The frame channel of `__browser-capture` (src/browser_capture.rs): captured IOSurfaces go to
//! the cmux app as Mach messages, each carrying the surface's send right
//! (`IOSurfaceCreateMachPort`), so no pixel is copied. A Unix socket cannot carry a Mach port,
//! and an IOSurface shared by its global id would be readable by any process that guesses it.
//!
//! Rendezvous: before it starts the worker, the app checks in a bootstrap name of its choosing
//! (128 random bits) and keeps the receive right; the `hello` line names it, and the worker looks
//! it up here. The worker's first message on it is [`HELLO_ID`]. The app accepts a message only
//! when the audit trailer it asks the kernel for (`MACH_RCV_TRAILER_AUDIT`) names the worker's
//! pid, and pins the pid version of that first message: a process that finds the name (a
//! same-user process can list the domain's names) can send nothing the app takes.
//!
//! The message layout is a contract with the app's receiver (the CEF shim), `#pragma pack(4)`:
//!
//! ```c
//! struct CmuxCaptureFrame {                 // msgh_id 0x636d7801, MACH_MSGH_BITS_COMPLEX
//!   mach_msg_header_t header;
//!   mach_msg_body_t body;                   // msgh_descriptor_count 1
//!   mach_msg_port_descriptor_t surface;     // the IOSurface's send right (MACH_MSG_TYPE_MOVE_SEND)
//!   uint64_t stream;                        // the `start` line's id
//!   uint64_t sequence;                      // 1, 2, ... per stream
//!   int64_t timestamp_us;                   // CLOCK_UPTIME_RAW in µs (mach_absolute_time)
//!   double content_x, content_y, content_width, content_height;  // surface pixels
//!   double scale;                           // surface pixels per point
//! };                                        // 104 bytes
//! struct CmuxCaptureHello {                 // msgh_id 0x636d7800, not complex
//!   mach_msg_header_t header;
//!   uint32_t version;                       // 1
//! };                                        // 28 bytes
//! ```
//!
//! Sends never block: with the app's queue full the frame is dropped (a newer one follows).
//! Surfaces are reused (ScreenCaptureKit's pool, the synthetic source's ring), so the receiver
//! keeps its port's queue limit at 1 (`MACH_PORT_LIMITS_INFO`) and takes a use count on each
//! surface as it receives it (`IOSurfaceIncrementUseCount`, as Chromium's `ScopedInUseIOSurface`);
//! the worker keeps the last frames it sent from being written again (`HELD_FRAMES` in
//! src/browser_capture.rs: the one queued, the one being received, one more: ScreenCaptureKit's
//! stay retained, the synthetic ring's slots are skipped), so no surface is written while a
//! message naming it is on its way or before its receiver took its use count.
//!
//! A page's microphone (src/browser_capture/devices.rs) goes the same way to a second port, the audio
//! port, which the app checks in and names in `hello` as `audio`, queue limit 20 (200 ms). Its
//! first message is the same [`HELLO_ID`], then one message per 10 ms quantum, samples inline
//! (no port, no shared memory), so the audit trailer authenticates every sample as it does each
//! frame:
//!
//! ```c
//! struct CmuxCaptureAudio {                 // msgh_id 0x63617564 ('caud'), not complex
//!   mach_msg_header_t header;
//!   uint64_t stream;                        // the `start` line's id
//!   uint64_t sequence;                      // 1, 2, ... per stream; a gap is quanta dropped
//!   uint32_t frames;                        // rate / 100: 10 ms (480 at 48 kHz, 441 at 44.1 kHz)
//!   uint32_t channels;                      // 1 or 2, as the `start` line asked
//!   uint32_t rate;                          // as the `start` line asked (48000 mostly)
//!   uint32_t reserved;                      // 0
//!   int64_t timestamp_us;                   // the first frame's capture time, CLOCK_UPTIME_RAW µs
//!   float samples[];                        // frames x channels, interleaved
//! };                                        // 64 bytes, then 4 per sample: 3,904 at 48 kHz
//!                                           // stereo, 15,424 at most (192 kHz stereo)
//! ```
//!
//! An audio send never blocks either: with the app's queue full the quantum is dropped and
//! counted, and its sequence number is skipped, so the receiver fills the gap with silence.

use cmux_encode::framework;
use std::ffi::{c_char, c_void, CString};

/// `CmuxCaptureHello`'s message id ('cmx' 0).
pub const HELLO_ID: i32 = 0x636d_7800;
/// `CmuxCaptureFrame`'s message id ('cmx' 1).
pub const FRAME_ID: i32 = 0x636d_7801;
/// `CmuxCaptureAudio`'s message id ('caud').
pub const AUDIO_ID: i32 = 0x6361_7564;
/// The layout version `CmuxCaptureHello` carries.
pub const VERSION: u32 = 1;
/// The most samples one audio message carries: 10 ms at 192 kHz in two channels.
pub const MAX_AUDIO_SAMPLES: usize = 3840;

const MACH_SEND_MSG: i32 = 0x0000_0001;
const MACH_SEND_TIMEOUT: i32 = 0x0000_0010;
const MACH_MSG_TYPE_MOVE_SEND: u32 = 17;
const MACH_MSG_TYPE_COPY_SEND: u32 = 19;
const MACH_MSGH_BITS_COMPLEX: u32 = 0x8000_0000;
const MACH_MSG_PORT_DESCRIPTOR: u32 = 0;
const MACH_SEND_INVALID_DEST: i32 = 0x1000_0003;
const MACH_SEND_TIMED_OUT: i32 = 0x1000_0004;
/// The send failures that destroyed some or all of the message, its rights included (mach_msg(2):
/// INVALID_MEMORY, INVALID_RIGHT, INVALID_TYPE, MSG_TOO_SMALL); every other failure left them
/// with the sender, by doing nothing or by a pseudo-receive. Current XNU returns MSG_TOO_SMALL
/// before it copies anything in (the rights stay here); it is kept on this list because a leak is
/// the safe side of that doubt (a free here would be a double free if the kernel took them), and a
/// message of this fixed size never gets it.
const MACH_SEND_DESTROYED: [i32; 4] = [0x1000_000c, 0x1000_000a, 0x1000_000f, 0x1000_0008];
/// `BOOTSTRAP_MAX_NAME_LEN`.
const MAX_NAME: usize = 128;

framework! {
    mod mach = "/usr/lib/libSystem.B.dylib" {
        static mach_task_self_: u32;
        static bootstrap_port: u32;
        fn bootstrap_look_up(bootstrap: u32, name: *const c_char, port: *mut u32) -> i32;
        fn mach_msg(message: *mut c_void, option: i32, send_size: u32, receive_size: u32, receive_name: u32, timeout: u32, notify: u32) -> i32;
        fn mach_msg_destroy(message: *mut c_void);
        fn mach_port_deallocate(task: u32, name: u32) -> i32;
    }
}

framework! {
    mod iosurface = "/System/Library/Frameworks/IOSurface.framework/IOSurface" {
        fn IOSurfaceCreateMachPort(surface: *mut c_void) -> u32;
        fn IOSurfaceIsInUse(surface: *mut c_void) -> u8;
    }
}

/// Whether a process (the app, Chromium's GPU process) holds a use count on `surface`: it is
/// not written while so.
#[cfg_attr(not(feature = "bench"), allow(dead_code))]
pub fn in_use(surface: *mut c_void) -> bool {
    // SAFETY: a live IOSurfaceRef (the caller's); loaded before a frame port exists.
    iosurface::available().is_ok() && unsafe { iosurface::IOSurfaceIsInUse(surface) } != 0
}

#[repr(C, packed(4))]
#[derive(Clone, Copy)]
struct Header {
    bits: u32,
    size: u32,
    remote: u32,
    local: u32,
    voucher: u32,
    id: i32,
}

#[repr(C, packed(4))]
struct Hello {
    header: Header,
    version: u32,
}

#[repr(C, packed(4))]
struct Frame {
    header: Header,
    descriptor_count: u32,
    surface: u32,
    pad1: u32,
    /// `pad2:16, disposition:8, type:8`, little-endian bit fields.
    disposition_type: u32,
    stream: u64,
    sequence: u64,
    timestamp_us: i64,
    content: [f64; 4],
    scale: f64,
}

#[repr(C, packed(4))]
struct Audio {
    header: Header,
    stream: u64,
    sequence: u64,
    frames: u32,
    channels: u32,
    rate: u32,
    reserved: u32,
    timestamp_us: i64,
    samples: [f32; MAX_AUDIO_SAMPLES],
}

/// `CmuxCaptureAudio`'s bytes before its samples.
const AUDIO_HEADER: usize = 64;

const _: () = assert!(size_of::<Hello>() == 28);
const _: () = assert!(size_of::<Frame>() == 104);
const _: () = assert!(size_of::<Audio>() == AUDIO_HEADER + 4 * MAX_AUDIO_SAMPLES);

/// One frame's facts besides its surface.
#[derive(Clone, Copy, Debug)]
pub struct FrameInfo {
    pub stream: u64,
    pub sequence: u64,
    pub timestamp_us: i64,
    /// x, y, width, height in surface pixels.
    pub content: [f64; 4],
    pub scale: f64,
}

/// One audio quantum's facts besides its samples.
#[derive(Clone, Copy, Debug)]
pub struct AudioInfo {
    pub stream: u64,
    pub sequence: u64,
    pub rate: u32,
    pub channels: u32,
    pub timestamp_us: i64,
}

/// Why a frame did not go out.
#[derive(Debug, PartialEq, Eq)]
pub enum SendError {
    /// The app's queue is full: this frame is dropped, the next one goes.
    Full,
    /// The app's port is gone (the app ended).
    Gone,
    /// The surface has no Mach port, or the kernel refused the message.
    Failed(String),
}

/// A send right to the app's frame port, deallocated on drop.
pub struct FramePort {
    port: u32,
}

// SAFETY: a Mach port name is a plain integer valid in this task from any thread; mach_msg is
// thread safe.
unsafe impl Send for FramePort {}
// SAFETY: as above.
unsafe impl Sync for FramePort {}

/// A rendezvous name the app may give: printable ASCII, no spaces, below launchd's limit.
pub fn plain_name(name: &str) -> bool {
    !name.is_empty() && name.len() < MAX_NAME && name.bytes().all(|b| b.is_ascii_graphic())
}

impl FramePort {
    /// Looks up the app's checked-in frame port `name` and sends the hello message.
    pub fn connect(name: &str) -> Result<Self, String> {
        Self::rendezvous(name, "frame")
    }

    /// Looks up the app's checked-in audio port `name` and sends the hello message.
    pub fn connect_audio(name: &str) -> Result<Self, String> {
        Self::rendezvous(name, "audio")
    }

    /// The app's port `name` (`what`: frame or audio), greeted with the hello message.
    fn rendezvous(name: &str, what: &str) -> Result<Self, String> {
        if !plain_name(name) {
            return Err(format!("the {what} port name is not a plain name"));
        }
        mach::available()?;
        iosurface::available()?;
        let text = CString::new(name).map_err(|_| format!("the {what} port name holds a NUL"))?;
        let mut port = 0u32;
        // SAFETY: the process's bootstrap port, a NUL-terminated name and a valid out-pointer.
        let result = unsafe {
            mach::bootstrap_look_up(mach::bootstrap_port(), text.as_ptr(), &raw mut port)
        };
        if result != 0 || port == 0 {
            return Err(format!("the app's {what} port {name} was not found ({result:#x})"));
        }
        let this = Self { port };
        let mut hello = Hello {
            header: this.header(MACH_MSG_TYPE_COPY_SEND, 0, size_of::<Hello>(), HELLO_ID),
            version: VERSION,
        };
        // SAFETY: a complete, non-complex message of the size its header states.
        match unsafe { this.send((&raw mut hello).cast(), size_of::<Hello>()) } {
            Ok(()) => Ok(this),
            Err(e) => Err(format!("the app's {what} port did not take the hello: {e:?}")),
        }
    }

    fn header(&self, remote: u32, extra_bits: u32, size: usize, id: i32) -> Header {
        Header {
            bits: remote | extra_bits,
            size: size as u32,
            remote: self.port,
            local: 0,
            voucher: 0,
            id,
        }
    }

    /// Sends `surface` (an IOSurfaceRef this process keeps alive for the call) with `info`.
    pub fn send_frame(&self, surface: *mut c_void, info: &FrameInfo) -> Result<(), SendError> {
        // SAFETY: a live IOSurfaceRef; the result is a send right this process owns, or 0.
        let right = unsafe { iosurface::IOSurfaceCreateMachPort(surface) };
        if right == 0 {
            return Err(SendError::Failed("the surface has no Mach port".into()));
        }
        let mut frame = Frame {
            header: self.header(
                MACH_MSG_TYPE_COPY_SEND,
                MACH_MSGH_BITS_COMPLEX,
                size_of::<Frame>(),
                FRAME_ID,
            ),
            descriptor_count: 1,
            surface: right,
            pad1: 0,
            disposition_type: (MACH_MSG_TYPE_MOVE_SEND << 16) | (MACH_MSG_PORT_DESCRIPTOR << 24),
            stream: info.stream,
            sequence: info.sequence,
            timestamp_us: info.timestamp_us,
            content: info.content,
            scale: info.scale,
        };
        // SAFETY: a complete complex message of the size its header states, one port descriptor.
        unsafe { self.send((&raw mut frame).cast(), size_of::<Frame>()) }
    }

    /// Sends one audio quantum: `samples` interleaved, `info.channels` to a frame, at most
    /// [`MAX_AUDIO_SAMPLES`].
    pub fn send_audio(&self, info: &AudioInfo, samples: &[f32]) -> Result<(), SendError> {
        let channels = info.channels.max(1) as usize;
        if samples.is_empty()
            || samples.len() > MAX_AUDIO_SAMPLES
            || !samples.len().is_multiple_of(channels)
        {
            return Err(SendError::Failed(format!(
                "{} samples are not whole frames of {channels} channels",
                samples.len()
            )));
        }
        let size = AUDIO_HEADER + size_of_val(samples);
        let mut slots = [0f32; MAX_AUDIO_SAMPLES];
        for (slot, sample) in slots.iter_mut().zip(samples) {
            *slot = *sample;
        }
        let mut message = Audio {
            header: self.header(MACH_MSG_TYPE_COPY_SEND, 0, size, AUDIO_ID),
            stream: info.stream,
            sequence: info.sequence,
            frames: u32::try_from(samples.len() / channels).unwrap_or(0),
            channels: info.channels,
            rate: info.rate,
            reserved: 0,
            timestamp_us: info.timestamp_us,
            samples: slots,
        };
        // SAFETY: a complete, non-complex message whose first `size` bytes are the header, the
        // fields and the samples taken (the header states that size).
        unsafe { self.send((&raw mut message).cast(), size) }
    }

    /// Sends `message`, which moves its descriptors' rights; when it does not go, the rights it
    /// still holds are freed, so a failed frame never leaks its surface's send right.
    ///
    /// # Safety
    /// `message` points at a complete message of `size` bytes whose header names this port with
    /// `MACH_MSG_TYPE_COPY_SEND`.
    unsafe fn send(&self, message: *mut c_void, size: usize) -> Result<(), SendError> {
        // SAFETY: the caller's; a zero timeout never blocks.
        let result = unsafe {
            mach::mach_msg(message, MACH_SEND_MSG | MACH_SEND_TIMEOUT, size as u32, 0, 0, 0, 0)
        };
        if result == 0 {
            return Ok(());
        }
        if !MACH_SEND_DESTROYED.contains(&result) {
            // The rights are still in the message: as sent (it did nothing; the header's
            // COPY_SEND destroys nothing, each descriptor's moved right is freed) or as the
            // kernel handed it back (a pseudo-receive). Either way this frees exactly them.
            // SAFETY: the message buffer, as sent or as the kernel rewrote it.
            unsafe { mach::mach_msg_destroy(message) };
        }
        Err(match result {
            MACH_SEND_TIMED_OUT => SendError::Full,
            MACH_SEND_INVALID_DEST => SendError::Gone,
            other => SendError::Failed(format!("mach_msg returned {other:#x}")),
        })
    }
}

impl Drop for FramePort {
    fn drop(&mut self) {
        // SAFETY: the send right bootstrap_look_up gave this value, released once.
        unsafe { mach::mach_port_deallocate(mach::mach_task_self_(), self.port) };
    }
}
