//! C ABI of the cmux remote desktop viewer core (`include/cmux_rd_ffi.h`).
//!
//! The macOS client links this staticlib through the client xcframework
//! (`scripts/cmux-next/build-rd-ffi.sh`; plans/cmux-next/remote-desktop.md
//! section 3). The surface is small on purpose: received bytes in, access
//! units, messages and feedback datagrams out; upstream media frames in,
//! datagrams out. No I/O (except the one recording file the app names,
//! `record_ffi.rs`), no threads, no async
//! runtime. Every entry point catches panics; a panic poisons the receiver
//! and every later call on it returns `CMUX_RD_ERR_PANIC`. No handle is
//! thread-safe: the header has the host call each from one thread or actor at
//! a time, so an entry point has its handle to itself for the call.

mod bulk_ffi;
mod clipboard_ffi;
mod freeze;
mod h264;
mod input;
mod input_ffi;
mod line_reader_ffi;
mod mp4;
mod rb_client_ffi;
mod receiver;
mod record;
mod record_ffi;
mod session;
mod session_ffi;
pub mod ui;
mod upstream_ffi;
pub mod view;
mod view_ffi;

use std::panic::{AssertUnwindSafe, catch_unwind};

use cmux_rd_core::reassembly::CompleteFrame;
use cmux_rd_proto::{STREAM_BULK, STREAM_CONTROL, STREAM_DATAGRAM, encode_stream_frame};

pub use bulk_ffi::*;
pub use clipboard_ffi::*;
pub use freeze::{FreezeMeter, FreezeStats};
pub use input::InputChannel;
pub use input_ffi::*;
pub use line_reader_ffi::*;
pub use rb_client_ffi::*;
pub use receiver::{Carrier, Message, Receiver, ReceiverError, Stats};
pub use record_ffi::*;
pub use session::{MAX_STREAMS, STALL_AFTER_US, Session, SessionError};
pub use session_ffi::*;
// Keep the shared ScreenKit C ABI reachable from cmux-app-ffi's one Rust
// static library; build-app-ffi.sh packages and exports this header.
pub use cmux_rd_core::screen_kit::ffi::*;
pub use upstream_ffi::*;
pub use view_ffi::*;

/// Version of the C ABI (`CMUX_RD_FFI_ABI_VERSION`).
pub const ABI_VERSION: u32 = 9;

pub const CMUX_RD_OK: i32 = 0;
pub const CMUX_RD_ERR_NULL: i32 = -1;
pub const CMUX_RD_ERR_INVALID: i32 = -2;
pub const CMUX_RD_ERR_BUFFER: i32 = -3;
pub const CMUX_RD_ERR_CARRIER: i32 = -4;
pub const CMUX_RD_ERR_FAILED: i32 = -5;
pub const CMUX_RD_ERR_PANIC: i32 = -6;

/// Frame flag of a lossless tile frame (`CMUX_RD_FLAG_TILE`, rd change C3).
pub const CMUX_RD_FLAG_TILE: u32 = 0x08;
/// Message kind of a bulk chunk (`CMUX_RD_MESSAGE_BULK`, rd change C5).
pub const CMUX_RD_MESSAGE_BULK: u32 = 3;
pub const CMUX_RD_CARRIER_DATAGRAM: u32 = 0;
pub const CMUX_RD_CARRIER_STREAM: u32 = 1;

/// One complete access unit (`CmuxRdFrame`).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CmuxRdFrame {
    pub t_capture_us: u64,
    pub data: *const u8,
    pub len: usize,
    pub frame: u32,
    pub ref_frame: u32,
    pub flags: u8,
}

/// A control message or a non-video datagram (`CmuxRdMessage`).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CmuxRdMessage {
    pub data: *const u8,
    pub len: usize,
    pub kind: u8,
}

/// Status counters (`CmuxRdStats`).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CmuxRdStats {
    pub frames_released: u64,
    pub frames_lost: u64,
    pub acked_frame: u32,
    pub need_recovery: bool,
    /// Frames a newer keyframe replaced on the ready queue (ABI 9).
    pub frames_skipped: u64,
}

/// What a person saw on one stream (`CmuxRdFreezeStats`): W3C-style freezes,
/// counted only while the stream was impaired, plus first-frame and resume times.
/// Times are microseconds.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CmuxRdFreezeStats {
    pub freeze_count: u64,
    pub frozen_us: u64,
    pub longest_freeze_us: u64,
    pub frames_shown: u64,
    pub keyframes_shown: u64,
    pub first_frame_us: u64,
    pub resumes: u64,
    pub last_resume_to_frame_us: u64,
    pub max_resume_to_frame_us: u64,
    pub observed_us: u64,
}

impl From<FreezeStats> for CmuxRdFreezeStats {
    fn from(s: FreezeStats) -> Self {
        Self {
            freeze_count: s.freeze_count,
            frozen_us: s.frozen_us,
            longest_freeze_us: s.longest_freeze_us,
            frames_shown: s.frames_shown,
            keyframes_shown: s.keyframes_shown,
            first_frame_us: s.first_frame_us,
            resumes: s.resumes,
            last_resume_to_frame_us: s.last_resume_to_frame_us,
            max_resume_to_frame_us: s.max_resume_to_frame_us,
            observed_us: s.observed_us,
        }
    }
}

/// The opaque receiver handle (`CmuxRdReceiver`).
#[derive(Debug)]
pub struct CmuxRdReceiver {
    inner: Receiver,
    /// The frame and message last handed out; their bytes back the pointers.
    current_frame: Option<CompleteFrame>,
    current_message: Option<Message>,
    /// A feedback datagram that did not fit the caller's buffer.
    stashed_feedback: Option<Vec<u8>>,
    poisoned: bool,
}

/// Runs `f` on a live receiver; maps NULL, a poisoned receiver and panics to codes.
///
/// # Safety
/// `ptr` is NULL or came from [`cmux_rd_receiver_new`] and has not been freed, so a
/// non-NULL `ptr` is aligned and points to a live receiver. Nothing else reads or
/// writes that receiver until this returns: `f` gets it as `&mut`.
unsafe fn with_receiver(
    ptr: *mut CmuxRdReceiver,
    f: impl FnOnce(&mut CmuxRdReceiver) -> i32,
) -> i32 {
    // SAFETY: NULL or live, aligned and unaliased, by this function's contract.
    let Some(handle) = (unsafe { ptr.as_mut() }) else { return CMUX_RD_ERR_NULL };
    if handle.poisoned {
        return CMUX_RD_ERR_PANIC;
    }
    match catch_unwind(AssertUnwindSafe(|| f(handle))) {
        Ok(code) => code,
        Err(_) => {
            // SAFETY: as above; the closure's borrow ended when it unwound.
            if let Some(handle) = unsafe { ptr.as_mut() } {
                handle.poisoned = true;
            }
            CMUX_RD_ERR_PANIC
        }
    }
}

/// Borrows `len` bytes at `ptr`; NULL is allowed only for zero bytes.
///
/// # Safety
/// `ptr` must be valid for reads of `len` bytes for the returned lifetime.
pub(crate) unsafe fn bytes_in<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() {
        return None;
    }
    // SAFETY: guaranteed by the caller.
    Some(unsafe { std::slice::from_raw_parts(ptr, len) })
}

/// Copies `bytes` into the caller's buffer, or reports the size needed.
///
/// # Safety
/// `out` must be valid for writes of `cap` bytes; `out_len` must be valid for a write.
pub(crate) unsafe fn copy_out(bytes: &[u8], out: *mut u8, cap: usize, out_len: *mut usize) -> i32 {
    if out_len.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    // SAFETY: checked non-NULL; guaranteed writable by the caller.
    unsafe { *out_len = bytes.len() };
    if bytes.len() > cap {
        return CMUX_RD_ERR_BUFFER;
    }
    if bytes.is_empty() {
        return CMUX_RD_OK;
    }
    if out.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    // SAFETY: `out` holds at least `cap >= bytes.len()` writable bytes.
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    CMUX_RD_OK
}

fn ready_count(handle: &CmuxRdReceiver) -> i32 {
    i32::try_from(handle.inner.ready_frames()).unwrap_or(i32::MAX)
}

pub(crate) fn error_code(error: &ReceiverError) -> i32 {
    match error {
        ReceiverError::Invalid(_) => CMUX_RD_ERR_INVALID,
        ReceiverError::Carrier => CMUX_RD_ERR_CARRIER,
        ReceiverError::StreamFailed => CMUX_RD_ERR_FAILED,
    }
}

/// Returns [`ABI_VERSION`].
#[unsafe(no_mangle)]
pub extern "C" fn cmux_rd_ffi_abi_version() -> u32 {
    ABI_VERSION
}

/// Creates a receiver; NULL for an unknown carrier. Free it with
/// [`cmux_rd_receiver_free`].
#[unsafe(no_mangle)]
pub extern "C" fn cmux_rd_receiver_new(
    carrier: u32,
    deadline_us: u64,
    nack_after_us: u64,
) -> *mut CmuxRdReceiver {
    let carrier = match carrier {
        CMUX_RD_CARRIER_DATAGRAM => Carrier::Datagram,
        CMUX_RD_CARRIER_STREAM => Carrier::Stream,
        _ => return std::ptr::null_mut(),
    };
    catch_unwind(|| {
        Box::into_raw(Box::new(CmuxRdReceiver {
            inner: Receiver::new(carrier, deadline_us, nack_after_us),
            current_frame: None,
            current_message: None,
            stashed_feedback: None,
            poisoned: false,
        }))
    })
    .unwrap_or(std::ptr::null_mut())
}

/// Frees a receiver; NULL is ignored.
///
/// # Safety
/// `receiver` is NULL or came from [`cmux_rd_receiver_new`] and is not used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_free(receiver: *mut CmuxRdReceiver) {
    if receiver.is_null() {
        return;
    }
    // SAFETY: guaranteed by the caller; the box is dropped exactly once.
    let owned = unsafe { Box::from_raw(receiver) };
    let _ = catch_unwind(AssertUnwindSafe(move || drop(owned)));
}

/// Adds one datagram (datagram carrier). Returns the number of ready frames.
///
/// # Safety
/// `receiver` is valid (see [`cmux_rd_receiver_free`]); `bytes` is readable for `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_push_datagram(
    receiver: *mut CmuxRdReceiver,
    bytes: *const u8,
    len: usize,
    now_us: u64,
) -> i32 {
    // SAFETY: guaranteed by the caller.
    let Some(bytes) = (unsafe { bytes_in(bytes, len) }) else { return CMUX_RD_ERR_NULL };
    let run = |h: &mut CmuxRdReceiver| match h.inner.push_datagram(bytes, now_us) {
        Ok(()) => ready_count(h),
        Err(e) => error_code(&e),
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Adds received stream bytes (stream carrier). Returns the number of ready frames.
///
/// # Safety
/// As [`cmux_rd_receiver_push_datagram`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_push_stream(
    receiver: *mut CmuxRdReceiver,
    bytes: *const u8,
    len: usize,
    now_us: u64,
) -> i32 {
    // SAFETY: guaranteed by the caller.
    let Some(bytes) = (unsafe { bytes_in(bytes, len) }) else { return CMUX_RD_ERR_NULL };
    let run = |h: &mut CmuxRdReceiver| match h.inner.push_stream(bytes, now_us) {
        Ok(()) => ready_count(h),
        Err(e) => error_code(&e),
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Drops frames past their deadline. Returns the number of ready frames.
///
/// # Safety
/// `receiver` is valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_tick(receiver: *mut CmuxRdReceiver, now_us: u64) -> i32 {
    let run = |h: &mut CmuxRdReceiver| {
        h.inner.tick(now_us);
        ready_count(h)
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Hands out the oldest ready frame: 1 when `out` was filled, 0 when none is ready.
///
/// # Safety
/// `receiver` is valid; `out` is writable. `out.data` is valid until the next call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_pop_frame(
    receiver: *mut CmuxRdReceiver,
    out: *mut CmuxRdFrame,
) -> i32 {
    if out.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    let run = |h: &mut CmuxRdReceiver| {
        h.current_frame = h.inner.pop_frame();
        let Some(frame) = h.current_frame.as_ref() else { return 0 };
        let value = CmuxRdFrame {
            t_capture_us: frame.body.t_capture_us,
            data: frame.body.access_unit.as_ptr(),
            len: frame.body.access_unit.len(),
            frame: frame.frame,
            ref_frame: frame.body.ref_frame,
            flags: frame.flags,
        };
        // SAFETY: checked non-NULL; writable by contract.
        unsafe { out.write(value) };
        1
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Hands out the oldest queued message: 1 when `out` was filled, 0 when none is queued.
///
/// # Safety
/// `receiver` is valid; `out` is writable. `out.data` is valid until the next call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_pop_message(
    receiver: *mut CmuxRdReceiver,
    out: *mut CmuxRdMessage,
) -> i32 {
    if out.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    let run = |h: &mut CmuxRdReceiver| {
        h.current_message = h.inner.pop_message();
        let Some(message) = h.current_message.as_ref() else { return 0 };
        let value = CmuxRdMessage {
            data: message.bytes.as_ptr(),
            len: message.bytes.len(),
            kind: message.kind,
        };
        // SAFETY: checked non-NULL; writable by contract.
        unsafe { out.write(value) };
        1
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Records one decode time, naming no frame: no LTR token is acknowledged
/// (the app's call before `cmux_rd_receiver_note_frame_decode`).
///
/// # Safety
/// `receiver` is valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_note_decode(
    receiver: *mut CmuxRdReceiver,
    decode_us: u32,
) -> i32 {
    let run = |h: &mut CmuxRdReceiver| {
        h.inner.note_decode(None, decode_us);
        CMUX_RD_OK
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Records one decode time of popped frame `frame`, the frame that decoded:
/// its LTR token is acknowledged to the host.
///
/// # Safety
/// `receiver` is valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_note_frame_decode(
    receiver: *mut CmuxRdReceiver,
    frame: u32,
    decode_us: u32,
) -> i32 {
    let run = |h: &mut CmuxRdReceiver| {
        h.inner.note_decode(Some(frame), decode_us);
        CMUX_RD_OK
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Asks the host for a keyframe until one is released.
///
/// # Safety
/// `receiver` is valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_request_keyframe(receiver: *mut CmuxRdReceiver) -> i32 {
    let run = |h: &mut CmuxRdReceiver| {
        h.inner.request_keyframe();
        CMUX_RD_OK
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// Writes the next due feedback datagram: 1 when written, 0 when none is due,
/// `CMUX_RD_ERR_BUFFER` (with `*out_len` = size needed) when `cap` is too small;
/// the datagram is kept for the next call.
///
/// # Safety
/// `receiver` is valid; `out` is writable for `cap` bytes; `out_len` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_feedback(
    receiver: *mut CmuxRdReceiver,
    now_us: u64,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    if out_len.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    // SAFETY: checked non-NULL; writable by contract. Every path, including a
    // NULL or unusable receiver, leaves a defined length.
    unsafe { *out_len = 0 };
    let run = |h: &mut CmuxRdReceiver| {
        let Some(datagram) = h.stashed_feedback.take().or_else(|| h.inner.feedback(now_us)) else {
            // SAFETY: checked non-NULL; writable by contract.
            unsafe { *out_len = 0 };
            return 0;
        };
        // SAFETY: guaranteed by the caller.
        match unsafe { copy_out(&datagram, out, cap, out_len) } {
            CMUX_RD_OK => 1,
            code => {
                h.stashed_feedback = Some(datagram);
                code
            }
        }
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    unsafe { with_receiver(receiver, run) }
}

/// The time at which tick and feedback must run next (0 = now); `u64::MAX`
/// for NULL or an unusable receiver.
///
/// # Safety
/// `receiver` is NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_next_deadline_us(receiver: *const CmuxRdReceiver) -> u64 {
    // SAFETY: guaranteed by the caller.
    let Some(handle) = (unsafe { receiver.as_ref() }) else { return u64::MAX };
    if handle.poisoned {
        return u64::MAX;
    }
    if handle.stashed_feedback.is_some() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| handle.inner.next_deadline_us())).unwrap_or(u64::MAX)
}

/// Fills the freeze counters (`CmuxRdFreezeStats`).
///
/// # Safety
/// `receiver` is valid; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_freeze_stats(
    receiver: *const CmuxRdReceiver,
    out: *mut CmuxRdFreezeStats,
) -> i32 {
    if out.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    let run = |h: &mut CmuxRdReceiver| {
        // SAFETY: checked non-NULL; writable by contract.
        unsafe { out.write(h.inner.freeze_stats().into()) };
        CMUX_RD_OK
    };
    // SAFETY: as `cmux_rd_receiver_stats`.
    unsafe { with_receiver(receiver.cast_mut(), run) }
}

/// Fills the status counters.
///
/// # Safety
/// `receiver` is valid; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_receiver_stats(
    receiver: *const CmuxRdReceiver,
    out: *mut CmuxRdStats,
) -> i32 {
    if out.is_null() {
        return CMUX_RD_ERR_NULL;
    }
    let run = |h: &mut CmuxRdReceiver| {
        let s = h.inner.stats();
        let value = CmuxRdStats {
            frames_released: s.frames_released,
            frames_lost: s.frames_lost,
            acked_frame: s.acked_frame,
            need_recovery: s.need_recovery,
            frames_skipped: s.frames_skipped,
        };
        // SAFETY: checked non-NULL; writable by contract.
        unsafe { out.write(value) };
        CMUX_RD_OK
    };
    // SAFETY: `receiver` is NULL or valid by this function's contract, and the
    // header lets one thread at a time call a receiver, so no other access overlaps.
    // The C type is `*const`, but the pointer came from `_new` as `*mut`.
    unsafe { with_receiver(receiver.cast_mut(), run) }
}

/// Frames a payload for the stream carrier.
///
/// # Safety
/// `payload` is readable for `len` bytes; `out` is writable for `cap` bytes;
/// `out_len` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_rd_encode_stream_frame(
    kind: u32,
    payload: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: guaranteed by the caller.
    let Some(payload) = (unsafe { bytes_in(payload, len) }) else { return CMUX_RD_ERR_NULL };
    let Ok(kind) = u8::try_from(kind) else { return CMUX_RD_ERR_INVALID };
    if !matches!(kind, STREAM_CONTROL | STREAM_DATAGRAM | STREAM_BULK) {
        return CMUX_RD_ERR_INVALID;
    }
    catch_unwind(|| {
        let mut framed = Vec::new();
        if encode_stream_frame(kind, payload, &mut framed).is_err() {
            return CMUX_RD_ERR_INVALID;
        }
        // SAFETY: guaranteed by the caller.
        unsafe { copy_out(&framed, out, cap, out_len) }
    })
    .unwrap_or(CMUX_RD_ERR_PANIC)
}

#[cfg(test)]
mod bulk_tests;
#[cfg(test)]
mod clipboard_tests;
#[cfg(test)]
mod freeze_tests;
#[cfg(test)]
mod input_tests;
#[cfg(test)]
mod line_reader_tests;
#[cfg(test)]
mod rb_client_tests;
#[cfg(test)]
mod receiver_tests;
#[cfg(test)]
mod record_tests;
#[cfg(test)]
mod session_tests;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod upstream_tests;
#[cfg(test)]
mod view_session_tests;
#[cfg(test)]
mod view_tests;
#[cfg(test)]
mod view_transport_tests;
