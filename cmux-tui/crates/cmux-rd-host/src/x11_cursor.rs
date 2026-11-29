//! The X11 cursor as metadata (cap `cursor`): XShm reads of the root never hold the cursor,
//! so without this the viewer drew only its own arrow, wherever the host's pointer was and
//! whatever shape it wore (a text beam over a field, a hand over a link). XFixes reports the
//! shape and tells this connection when it changes (CursorNotify), so a sample is one
//! QueryPointer and the shape's pixels are read only after a change.

use crate::cursor::{CursorImage, CursorSample};
use crate::x11_view::View;
use x11rb::connection::Connection;
use x11rb::protocol::xfixes::{ConnectionExt as _, CursorNotifyMask};
use x11rb::protocol::xproto::{ConnectionExt as _, Window};
use x11rb::rust_connection::RustConnection;

/// Reads the X display's cursor, in the view's stream pixels.
pub struct X11Cursor {
    conn: RustConnection,
    root: Window,
    /// A CursorNotify came (or none was read yet): the next sample reads the shape.
    dirty: bool,
    shape: u32,
}

impl X11Cursor {
    /// A reader on `display`; None when the server has no XFixes 4 (no cursor images).
    pub fn open(display: &str) -> Option<Self> {
        let (conn, _) = x11rb::connect(Some(display)).ok()?;
        let version = conn.xfixes_query_version(4, 0).ok()?.reply().ok()?;
        if version.major_version < 4 {
            return None;
        }
        let root = conn.setup().roots.first()?.root;
        conn.xfixes_select_cursor_input(root, CursorNotifyMask::DISPLAY_CURSOR)
            .ok()?
            .check()
            .ok()?;
        Some(Self { conn, root, dirty: true, shape: 0 })
    }

    /// The cursor now, in `view`'s stream pixels (outside the frame when it is off the view).
    pub fn sample(&mut self, view: &View) -> Option<CursorSample> {
        while let Ok(Some(_)) = self.conn.poll_for_event() {
            // The only events this connection selected are cursor changes.
            self.dirty = true;
        }
        let pointer = self.conn.query_pointer(self.root).ok()?.reply().ok()?;
        let (x, y) = to_stream(view, i32::from(pointer.root_x), i32::from(pointer.root_y));
        let mut image = None;
        if self.dirty {
            self.dirty = false;
            let reply = self.conn.xfixes_get_cursor_image().ok()?.reply().ok()?;
            let read = to_image(
                u32::from(reply.width),
                u32::from(reply.height),
                u32::from(reply.xhot),
                u32::from(reply.yhot),
                &reply.cursor_image,
                view,
            );
            if let Some(read) = read {
                let id = read.id();
                if id != self.shape {
                    self.shape = id;
                    image = Some(read);
                }
            }
        }
        Some(CursorSample { x, y, visible: true, shape: self.shape, image })
    }
}

/// A screen position as the view's stream pixels (the inverse of `View::pointer`).
pub fn to_stream(view: &View, x: i32, y: i32) -> (i32, i32) {
    let map = |v: i32, origin: u32, src: u32, out: u32| {
        let rel = i64::from(v) - i64::from(origin);
        (rel * i64::from(out) / i64::from(src.max(1))) as i32
    };
    (map(x, view.src.x, view.src.w, view.out.0), map(y, view.src.y, view.src.h, view.out.1))
}

/// XFixes' premultiplied ARGB words (one per pixel, top row first) as the cursor's RGBA8,
/// scaled with the view (nearest pixel) so the viewer draws it at the picture's size.
pub fn to_image(
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    argb: &[u32],
    view: &View,
) -> Option<CursorImage> {
    if width == 0 || height == 0 || argb.len() < (width * height) as usize {
        return None;
    }
    let (sx, sy) = (
        f64::from(view.out.0) / f64::from(view.src.w.max(1)),
        f64::from(view.out.1) / f64::from(view.src.h.max(1)),
    );
    let ow = ((f64::from(width) * sx).round() as u32).max(1);
    let oh = ((f64::from(height) * sy).round() as u32).max(1);
    let mut rgba = Vec::with_capacity((ow * oh * 4) as usize);
    for oy in 0..oh {
        let y = ((f64::from(oy) / sy) as u32).min(height - 1);
        for ox in 0..ow {
            let x = ((f64::from(ox) / sx) as u32).min(width - 1);
            let p = argb[(y * width + x) as usize];
            rgba.extend_from_slice(&[(p >> 16) as u8, (p >> 8) as u8, p as u8, (p >> 24) as u8]);
        }
    }
    let hot = |h: u32, s: f64, max: u32| ((f64::from(h) * s) as u32).min(max - 1);
    Some(CursorImage {
        width: ow,
        height: oh,
        hot_x: hot(hot_x, sx, ow),
        hot_y: hot(hot_y, sy, oh),
        rgba,
    })
}

#[cfg(test)]
#[path = "x11_cursor_tests.rs"]
mod tests;
