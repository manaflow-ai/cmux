//! An owned IOSurfaceRef: BGRA, rows packed (bytes per row = width * 4) so an app can point its
//! framebuffer straight at the surface's memory.

use super::port::deallocate;
use super::sys::*;
use std::ffi::c_void;

pub struct Surface(IOSurfaceRef);

// SAFETY: IOSurfaceRef is a thread-safe CF object; locking is the app's business.
unsafe impl Send for Surface {}
// SAFETY: as above; every method takes the CF object's own locks or none.
unsafe impl Sync for Surface {}

fn number(v: i32) -> CFTypeRef {
    // SAFETY: reads one i32.
    unsafe { CFNumberCreate(std::ptr::null(), kCFNumberSInt32Type, (&v as *const i32).cast()) }
}

impl Surface {
    pub fn new(width: u32, height: u32) -> Option<Self> {
        let w = i32::try_from(width).ok()?;
        let h = i32::try_from(height).ok()?;
        // SAFETY: plain CF calls; every created object is released below.
        unsafe {
            let dict = CFDictionaryCreateMutable(
                std::ptr::null(),
                0,
                (&raw const kCFTypeDictionaryKeyCallBacks).cast(),
                (&raw const kCFTypeDictionaryValueCallBacks).cast(),
            );
            if dict.is_null() {
                return None;
            }
            let values = [
                (kIOSurfaceWidth, number(w)),
                (kIOSurfaceHeight, number(h)),
                (kIOSurfaceBytesPerElement, number(4)),
                (kIOSurfaceBytesPerRow, number(w.saturating_mul(4))),
                (kIOSurfacePixelFormat, number(PIXEL_FORMAT_BGRA)),
            ];
            for (key, value) in values {
                CFDictionarySetValue(dict, key, value);
                CFRelease(value);
            }
            let surface = IOSurfaceCreate(dict);
            CFRelease(dict as CFTypeRef);
            (!surface.is_null()).then_some(Self(surface))
        }
    }

    /// Takes the surface a port names (the port right is released).
    pub fn from_port(port: mach_port_t) -> Option<Self> {
        // SAFETY: returns a +1 reference or null.
        let surface = unsafe { IOSurfaceLookupFromMachPort(port) };
        deallocate(port);
        (!surface.is_null()).then_some(Self(surface))
    }

    /// A new send right naming this surface, for a message (moved with MOVE_SEND).
    pub fn port(&self) -> mach_port_t {
        // SAFETY: valid surface.
        unsafe { IOSurfaceCreateMachPort(self.0) }
    }

    pub fn raw(&self) -> IOSurfaceRef {
        self.0
    }

    pub fn width(&self) -> u32 {
        // SAFETY: valid surface.
        u32::try_from(unsafe { IOSurfaceGetWidth(self.0) }).unwrap_or(u32::MAX)
    }

    pub fn height(&self) -> u32 {
        // SAFETY: valid surface.
        u32::try_from(unsafe { IOSurfaceGetHeight(self.0) }).unwrap_or(u32::MAX)
    }

    pub fn bytes_per_row(&self) -> usize {
        // SAFETY: valid surface.
        unsafe { IOSurfaceGetBytesPerRow(self.0) }
    }

    /// The window server (or anyone) still reads it: on screen, or queued to be.
    pub fn in_use(&self) -> bool {
        // SAFETY: valid surface.
        unsafe { IOSurfaceIsInUse(self.0) != 0 }
    }

    /// Locks for CPU writes and returns the base address.
    pub fn lock(&self) -> *mut c_void {
        // SAFETY: valid surface; unlock() pairs with it.
        unsafe {
            IOSurfaceLock(self.0, 0, std::ptr::null_mut());
            IOSurfaceGetBaseAddress(self.0)
        }
    }

    pub fn unlock(&self) {
        // SAFETY: pairs with lock().
        unsafe { IOSurfaceUnlock(self.0, 0, std::ptr::null_mut()) };
    }
}

impl Drop for Surface {
    fn drop(&mut self) {
        // SAFETY: drops the reference this value owns.
        unsafe { CFRelease(self.0 as CFTypeRef) };
    }
}
