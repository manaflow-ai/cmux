//! Client-to-server messages (RFC 6143 7.5 and the SetDesktopSize extension).

use crate::framebuffer::Rect;
use crate::pixel::PixelFormat;

/// Pointer button bits of a PointerEvent.
pub mod button {
    pub const LEFT: u8 = 1;
    pub const MIDDLE: u8 = 2;
    pub const RIGHT: u8 = 4;
    pub const WHEEL_UP: u8 = 8;
    pub const WHEEL_DOWN: u8 = 16;
    pub const WHEEL_LEFT: u8 = 32;
    pub const WHEEL_RIGHT: u8 = 64;
}

/// One screen of an ExtendedDesktopSize layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Screen {
    pub id: u32,
    pub rect: Rect,
    pub flags: u32,
}

pub(crate) fn set_pixel_format_bytes(format: &PixelFormat) -> [u8; 20] {
    let [f0, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15] = format.encode();
    [0, 0, 0, 0, f0, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15]
}

pub fn set_pixel_format(format: &PixelFormat) -> Vec<u8> {
    set_pixel_format_bytes(format).to_vec()
}

pub fn set_encodings(encodings: &[i32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(encodings.len().saturating_mul(4).saturating_add(4));
    out.extend_from_slice(&[2, 0]);
    let count = u16::try_from(encodings.len()).unwrap_or(u16::MAX);
    out.extend_from_slice(&count.to_be_bytes());
    for encoding in encodings {
        out.extend_from_slice(&encoding.to_be_bytes());
    }
    out
}

pub(crate) fn update_request_bytes(incremental: bool, rect: &Rect) -> [u8; 10] {
    let [x0, x1] = rect.x.to_be_bytes();
    let [y0, y1] = rect.y.to_be_bytes();
    let [w0, w1] = rect.width.to_be_bytes();
    let [h0, h1] = rect.height.to_be_bytes();
    [3, u8::from(incremental), x0, x1, y0, y1, w0, w1, h0, h1]
}

pub fn update_request(incremental: bool, rect: &Rect) -> Vec<u8> {
    update_request_bytes(incremental, rect).to_vec()
}

pub(crate) fn key_event_bytes(keysym: u32, down: bool) -> [u8; 8] {
    let [k0, k1, k2, k3] = keysym.to_be_bytes();
    [4, u8::from(down), 0, 0, k0, k1, k2, k3]
}

pub fn key_event(keysym: u32, down: bool) -> Vec<u8> {
    key_event_bytes(keysym, down).to_vec()
}

pub(crate) fn pointer_event_bytes(buttons: u8, x: u16, y: u16) -> [u8; 6] {
    let [x0, x1] = x.to_be_bytes();
    let [y0, y1] = y.to_be_bytes();
    [5, buttons, x0, x1, y0, y1]
}

pub fn pointer_event(buttons: u8, x: u16, y: u16) -> Vec<u8> {
    pointer_event_bytes(buttons, x, y).to_vec()
}

pub fn client_cut_text(latin1: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(latin1.len().saturating_add(8));
    out.extend_from_slice(&[6, 0, 0, 0]);
    let len = u32::try_from(latin1.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(latin1);
    out
}

pub(crate) fn set_desktop_size_bytes(width: u16, height: u16, screen_id: u32) -> [u8; 24] {
    let [w0, w1] = width.to_be_bytes();
    let [h0, h1] = height.to_be_bytes();
    let [s0, s1, s2, s3] = screen_id.to_be_bytes();
    [251, 0, w0, w1, h0, h1, 1, 0, s0, s1, s2, s3, 0, 0, 0, 0, w0, w1, h0, h1, 0, 0, 0, 0]
}

/// SetDesktopSize (251) with one screen covering the new size; the screen
/// keeps the server's id so a multi-head layout collapses to its first head.
pub fn set_desktop_size(width: u16, height: u16, screen_id: u32) -> Vec<u8> {
    set_desktop_size_bytes(width, height, screen_id).to_vec()
}

#[cfg(test)]
#[path = "message_tests.rs"]
mod tests;
