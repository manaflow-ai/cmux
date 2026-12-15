//! C ABI (`include/cmux_app_surface.h`). The app side: `cmux_app_surface_*`. The pane side:
//! `cmux_app_surface_host_*`. Every pointer argument may be null; null handles do nothing.

use crate::mac::{BeginError, Client, Host, HostEvent, now_ns};
use crate::proto::Event;
use std::ffi::{CStr, c_char, c_int, c_void};

/// `cmux_app_surface_begin_frame` flag: render on the GPU into `iosurface`; no CPU lock.
pub const CMUX_APP_SURFACE_GPU: u32 = 1;

#[repr(C)]
pub struct CmuxAppSurfaceFrame {
    pub pixels: *mut c_void,
    pub bytes_per_row: usize,
    pub width: u32,
    pub height: u32,
    pub index: u32,
    pub generation: u32,
    pub iosurface: *mut c_void,
}

#[repr(C)]
#[derive(Default)]
pub struct CmuxAppSurfaceHostEvent {
    /// 1 connected, 2 frame, 3 disconnected.
    pub kind: u32,
    pub generation: u32,
    pub index: u32,
    pub width: u32,
    pub height: u32,
    pub pid: u32,
    pub seq: u64,
    pub drawn_at: u64,
    pub received_at: u64,
}

pub struct CmuxAppSurface(Client);
pub struct CmuxAppSurfaceHost(Host);

/// Connects to cmux. `service` null reads `$CMUX_APP_SURFACE`. `flags`: `CMUX_APP_SURFACE_RESIZABLE`.
/// Null when no cmux pane is waiting (the app should fall back to its own window).
///
/// # Safety
/// `service` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_connect(
    service: *const c_char,
    width: u32,
    height: u32,
    flags: u32,
) -> *mut CmuxAppSurface {
    let service = if service.is_null() {
        None
    } else {
        // SAFETY: the caller passes a NUL-terminated string.
        unsafe { CStr::from_ptr(service) }.to_str().ok()
    };
    match Client::connect(service, width, height, flags) {
        Ok(c) => Box::into_raw(Box::new(CmuxAppSurface(c))),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Returns 0 with `out` filled, 1 when every other buffer is still on screen (skip the frame),
/// -1 when cmux went away.
///
/// # Safety
/// `app` came from `cmux_app_surface_connect`; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_begin_frame(
    app: *mut CmuxAppSurface,
    flags: u32,
    out: *mut CmuxAppSurfaceFrame,
) -> c_int {
    // SAFETY: the caller's handle, or null.
    let Some(app) = (unsafe { app.as_mut() }) else { return -1 };
    match app.0.begin_frame(flags & CMUX_APP_SURFACE_GPU != 0) {
        Ok(t) => {
            if !out.is_null() {
                // SAFETY: the caller's writable struct.
                unsafe {
                    out.write(CmuxAppSurfaceFrame {
                        pixels: t.pixels,
                        bytes_per_row: t.bytes_per_row,
                        width: t.width,
                        height: t.height,
                        index: t.index,
                        generation: t.generation,
                        iosurface: t.surface,
                    });
                }
            }
            0
        }
        Err(BeginError::Busy) => 1,
        Err(BeginError::Gone) => -1,
    }
}

/// Shows the buffer from `cmux_app_surface_begin_frame`. 0 ok, -1 cmux went away.
///
/// # Safety
/// `app` came from `cmux_app_surface_connect`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_end_frame(app: *mut CmuxAppSurface) -> c_int {
    // SAFETY: the caller's handle, or null.
    let Some(app) = (unsafe { app.as_mut() }) else { return -1 };
    match app.0.end_frame() {
        Ok(_) => 0,
        Err(BeginError::Busy) => 1,
        Err(BeginError::Gone) => -1,
    }
}

/// 1 with `out` filled, 0 when nothing came within `timeout_ms` (0: just look).
///
/// # Safety
/// `app` came from `cmux_app_surface_connect`; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_next_event(
    app: *mut CmuxAppSurface,
    timeout_ms: u32,
    out: *mut Event,
) -> c_int {
    // SAFETY: the caller's handle, or null.
    let Some(app) = (unsafe { app.as_mut() }) else { return 0 };
    match app.0.next_event(timeout_ms) {
        Some(e) => {
            if !out.is_null() {
                // SAFETY: the caller's writable struct.
                unsafe { out.write(e) };
            }
            1
        }
        None => 0,
    }
}

/// The monotonic clock (ns) every `sent_at` / `drawn_at` uses.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_app_surface_now_ns() -> u64 {
    now_ns()
}

/// # Safety
/// `app` came from `cmux_app_surface_connect` and is not used after.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_close(app: *mut CmuxAppSurface) {
    if !app.is_null() {
        // SAFETY: the box `connect` made.
        drop(unsafe { Box::from_raw(app) });
    }
}

/// A pane waiting for an app. `pane_width`/`pane_height` in pixels; `buffers` 2-4 (3 is right).
#[unsafe(no_mangle)]
pub extern "C" fn cmux_app_surface_host_new(
    pane_width: u32,
    pane_height: u32,
    buffers: u32,
) -> *mut CmuxAppSurfaceHost {
    match Host::new((pane_width, pane_height), buffers as usize) {
        Ok(h) => Box::into_raw(Box::new(CmuxAppSurfaceHost(h))),
        Err(_) => std::ptr::null_mut(),
    }
}

/// The service name to put in the app's `CMUX_APP_SURFACE`. Lives as long as the host.
///
/// # Safety
/// `host` came from `cmux_app_surface_host_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_service(
    host: *const CmuxAppSurfaceHost,
) -> *const c_char {
    // SAFETY: the caller's handle, or null.
    unsafe { host.as_ref() }.map_or(std::ptr::null(), |h| h.0.service_cstr().as_ptr())
}

/// 1 with `out` filled, 0 on timeout, -1 on a transport error. Safe to call from one thread
/// while others resize and send.
///
/// # Safety
/// `host` came from `cmux_app_surface_host_new`; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_poll(
    host: *const CmuxAppSurfaceHost,
    timeout_ms: u32,
    out: *mut CmuxAppSurfaceHostEvent,
) -> c_int {
    // SAFETY: the caller's handle, or null.
    let Some(host) = (unsafe { host.as_ref() }) else { return -1 };
    let event = match host.0.poll(timeout_ms) {
        Ok(Some(e)) => e,
        Ok(None) => return 0,
        Err(_) => return -1,
    };
    let c = match event {
        HostEvent::Connected { pid, width, height, generation } => CmuxAppSurfaceHostEvent {
            kind: 1,
            pid,
            width,
            height,
            generation,
            ..Default::default()
        },
        HostEvent::Frame { generation, index, seq, drawn_at, received_at } => {
            CmuxAppSurfaceHostEvent {
                kind: 2,
                generation,
                index,
                seq,
                drawn_at,
                received_at,
                ..Default::default()
            }
        }
        HostEvent::Disconnected => CmuxAppSurfaceHostEvent { kind: 3, ..Default::default() },
    };
    if !out.is_null() {
        // SAFETY: the caller's writable struct.
        unsafe { out.write(c) };
    }
    1
}

/// The IOSurfaceRef behind a frame, retained (+1: `CFRelease` it). Null once its generation is gone.
///
/// # Safety
/// `host` came from `cmux_app_surface_host_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_copy_buffer(
    host: *const CmuxAppSurfaceHost,
    generation: u32,
    index: u32,
) -> *mut c_void {
    // SAFETY: the caller's handle, or null.
    let Some(host) = (unsafe { host.as_ref() }) else { return std::ptr::null_mut() };
    match host.0.buffer(generation, index) {
        // SAFETY: a live surface; the retain is the caller's to release.
        Some(s) => unsafe { crate::mac::sys::CFRetain(s.raw() as *const c_void) as *mut c_void },
        None => std::ptr::null_mut(),
    }
}

/// The pane's new pixel size. Returns the new generation, 0 when the app keeps its size, -1 on error.
///
/// # Safety
/// `host` came from `cmux_app_surface_host_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_resize(
    host: *const CmuxAppSurfaceHost,
    width: u32,
    height: u32,
) -> i64 {
    // SAFETY: the caller's handle, or null.
    let Some(host) = (unsafe { host.as_ref() }) else { return -1 };
    match host.0.resize(width, height) {
        Ok(Some(g)) => i64::from(g),
        Ok(None) => 0,
        Err(_) => -1,
    }
}

/// Sends one input event. 0 ok, -1 no app or its queue stayed full.
///
/// # Safety
/// `host` came from `cmux_app_surface_host_new`; `event` is readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_send(
    host: *const CmuxAppSurfaceHost,
    event: *const Event,
) -> c_int {
    // SAFETY: the caller's handle and struct, or null.
    let (Some(host), Some(event)) = (unsafe { host.as_ref() }, unsafe { event.as_ref() }) else {
        return -1;
    };
    if host.0.send(event).is_ok() { 0 } else { -1 }
}

/// # Safety
/// `host` came from `cmux_app_surface_host_new` and is not used after.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_app_surface_host_free(host: *mut CmuxAppSurfaceHost) {
    if !host.is_null() {
        // SAFETY: the box `host_new` made.
        drop(unsafe { Box::from_raw(host) });
    }
}
