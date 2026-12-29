//! The few mach, bootstrap, IOSurface and CoreFoundation calls the handoff makes. Declared here
//! rather than pulled from crates so the app library links nothing but system frameworks.

#![allow(non_upper_case_globals, non_camel_case_types)]

use std::ffi::{c_char, c_void};

pub type kern_return_t = i32;
pub type mach_port_t = u32;
pub type IOSurfaceRef = *mut c_void;
pub type CFTypeRef = *const c_void;
pub type CFStringRef = *const c_void;
pub type CFMutableDictionaryRef = *mut c_void;

pub const KERN_SUCCESS: kern_return_t = 0;
pub const MACH_PORT_NULL: mach_port_t = 0;
pub const MACH_PORT_RIGHT_RECEIVE: u32 = 1;

pub const MACH_MSG_TYPE_MOVE_SEND: u32 = 17;
pub const MACH_MSG_TYPE_COPY_SEND: u32 = 19;
pub const MACH_MSG_TYPE_MAKE_SEND: u32 = 20;
pub const MACH_MSG_TYPE_MAKE_SEND_ONCE: u32 = 21;
pub const MACH_MSGH_BITS_COMPLEX: u32 = 0x8000_0000;
pub const MACH_MSG_PORT_DESCRIPTOR: u32 = 0;

pub const MACH_SEND_MSG: i32 = 0x1;
pub const MACH_RCV_MSG: i32 = 0x2;
pub const MACH_SEND_TIMEOUT: i32 = 0x10;
pub const MACH_RCV_TIMEOUT: i32 = 0x100;
pub const MACH_RCV_TIMED_OUT: kern_return_t = 0x1000_4003;
pub const MACH_SEND_TIMED_OUT: kern_return_t = 0x1000_0004;
pub const MACH_SEND_INVALID_DEST: kern_return_t = 0x1000_0003;
pub const MACH_RCV_TOO_LARGE: kern_return_t = 0x1000_4004;

/// `MACH_NOTIFY_DEAD_NAME` (`MACH_NOTIFY_FIRST + 010`): the app's port died.
pub const MACH_NOTIFY_DEAD_NAME: i32 = 0o110;
pub const MACH_PORT_LIMITS_INFO: i32 = 1;
pub const MACH_PORT_QLIMIT_LARGE: u32 = 1024;

pub const kCFNumberSInt32Type: isize = 3;
/// 'BGRA': what CALayer and the window server show without a conversion.
pub const PIXEL_FORMAT_BGRA: i32 = 0x4247_5241;

#[repr(C)]
pub struct mach_timebase_info_data_t {
    pub numer: u32,
    pub denom: u32,
}

unsafe extern "C" {
    pub static mach_task_self_: mach_port_t;
    pub static bootstrap_port: mach_port_t;

    pub fn mach_port_allocate(
        task: mach_port_t,
        right: u32,
        name: *mut mach_port_t,
    ) -> kern_return_t;
    pub fn mach_port_insert_right(
        task: mach_port_t,
        name: mach_port_t,
        poly: mach_port_t,
        poly_poly: u32,
    ) -> kern_return_t;
    pub fn mach_port_deallocate(task: mach_port_t, name: mach_port_t) -> kern_return_t;
    pub fn mach_port_mod_refs(
        task: mach_port_t,
        name: mach_port_t,
        right: u32,
        delta: i32,
    ) -> kern_return_t;
    pub fn mach_port_set_attributes(
        task: mach_port_t,
        name: mach_port_t,
        flavor: i32,
        info: *const u32,
        count: u32,
    ) -> kern_return_t;
    pub fn mach_port_request_notification(
        task: mach_port_t,
        name: mach_port_t,
        msgid: i32,
        sync: u32,
        notify: mach_port_t,
        notify_poly: u32,
        previous: *mut mach_port_t,
    ) -> kern_return_t;
    pub fn mach_msg(
        msg: *mut c_void,
        option: i32,
        send_size: u32,
        rcv_size: u32,
        rcv_name: mach_port_t,
        timeout: u32,
        notify: mach_port_t,
    ) -> kern_return_t;
    pub fn bootstrap_check_in(
        bp: mach_port_t,
        service_name: *const c_char,
        sp: *mut mach_port_t,
    ) -> kern_return_t;
    pub fn bootstrap_look_up(
        bp: mach_port_t,
        service_name: *const c_char,
        sp: *mut mach_port_t,
    ) -> kern_return_t;
    pub fn mach_absolute_time() -> u64;
    pub fn mach_timebase_info(info: *mut mach_timebase_info_data_t) -> kern_return_t;
}

#[link(name = "IOSurface", kind = "framework")]
unsafe extern "C" {
    pub static kIOSurfaceWidth: CFStringRef;
    pub static kIOSurfaceHeight: CFStringRef;
    pub static kIOSurfaceBytesPerElement: CFStringRef;
    pub static kIOSurfaceBytesPerRow: CFStringRef;
    pub static kIOSurfacePixelFormat: CFStringRef;

    pub fn IOSurfaceCreate(properties: CFMutableDictionaryRef) -> IOSurfaceRef;
    pub fn IOSurfaceCreateMachPort(buffer: IOSurfaceRef) -> mach_port_t;
    pub fn IOSurfaceLookupFromMachPort(port: mach_port_t) -> IOSurfaceRef;
    pub fn IOSurfaceLock(buffer: IOSurfaceRef, options: u32, seed: *mut u32) -> kern_return_t;
    pub fn IOSurfaceUnlock(buffer: IOSurfaceRef, options: u32, seed: *mut u32) -> kern_return_t;
    pub fn IOSurfaceGetBaseAddress(buffer: IOSurfaceRef) -> *mut c_void;
    pub fn IOSurfaceGetBytesPerRow(buffer: IOSurfaceRef) -> usize;
    pub fn IOSurfaceGetWidth(buffer: IOSurfaceRef) -> usize;
    pub fn IOSurfaceGetHeight(buffer: IOSurfaceRef) -> usize;
    pub fn IOSurfaceIsInUse(buffer: IOSurfaceRef) -> u8;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    pub static kCFTypeDictionaryKeyCallBacks: c_void;
    pub static kCFTypeDictionaryValueCallBacks: c_void;
    pub fn CFDictionaryCreateMutable(
        allocator: *const c_void,
        capacity: isize,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> CFMutableDictionaryRef;
    pub fn CFDictionarySetValue(
        dict: CFMutableDictionaryRef,
        key: *const c_void,
        value: *const c_void,
    );
    pub fn CFNumberCreate(
        allocator: *const c_void,
        the_type: isize,
        value: *const c_void,
    ) -> CFTypeRef;
    pub fn CFRetain(cf: CFTypeRef) -> CFTypeRef;
    pub fn CFRelease(cf: CFTypeRef);
}

pub fn task_self() -> mach_port_t {
    // SAFETY: a process-wide constant the mach runtime sets before main.
    unsafe { mach_task_self_ }
}

/// Monotonic nanoseconds (mach_absolute_time scaled), the clock every latency mark uses.
pub fn now_ns() -> u64 {
    static TIMEBASE: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();
    let (numer, denom) = *TIMEBASE.get_or_init(|| {
        let mut info = mach_timebase_info_data_t { numer: 0, denom: 0 };
        // SAFETY: writes the two fields of `info`.
        unsafe { mach_timebase_info(&mut info) };
        (u64::from(info.numer.max(1)), u64::from(info.denom.max(1)))
    });
    // SAFETY: no arguments, no state.
    let ticks = unsafe { mach_absolute_time() };
    if numer == denom {
        return ticks;
    }
    let scaled = u128::from(ticks)
        .saturating_mul(u128::from(numer))
        .checked_div(u128::from(denom))
        .unwrap_or(0);
    u64::try_from(scaled).unwrap_or(u64::MAX)
}
