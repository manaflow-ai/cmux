//! The X11 agent cursor: override-redirect, ARGB when the server has a
//! 32-bit TrueColor visual, an empty input shape (every pointer event goes
//! to the window below), and a bounding shape of the kite when there is no
//! compositor to blend the alpha (Xvfb on a Cloud machine has a 32-bit
//! visual but no compositor: without the shape its clear pixels would paint
//! black, a box around the kite).

use std::sync::Arc;

use x11rb::connection::{Connection as _, RequestConnection as _};
use x11rb::protocol::shape::{self, ConnectionExt as _};
use x11rb::protocol::xproto::{
    ClipOrdering, ColormapAlloc, ConfigureWindowAux, ConnectionExt as _, CreateGCAux,
    CreateWindowAux, ImageFormat, Rectangle, StackMode, VisualClass, Window, WindowClass,
};
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;

use super::{Channel, Overlay, SIZE, channel, kite, origin, run};
use crate::cursor::CursorSink;
use crate::desktop::Point;

struct XOverlay {
    conn: RustConnection,
    win: Window,
    mapped: bool,
}

pub fn spawn() -> Option<Arc<dyn CursorSink>> {
    let overlay = XOverlay::create().ok()?;
    let (tx, rx) = channel();
    std::thread::Builder::new()
        .name("cmux-cu-cursor".into())
        .spawn(move || run(overlay, rx))
        .ok()?;
    Some(Arc::new(Channel(tx)))
}

impl XOverlay {
    fn create() -> Result<Self, Box<dyn std::error::Error>> {
        let (conn, screen_num) = x11rb::connect(None)?;
        conn.extension_information(shape::X11_EXTENSION_NAME)?.ok_or("no SHAPE extension")?;
        let screen = conn.setup().roots.get(screen_num).ok_or("no X screen")?.clone();
        let argb = screen
            .allowed_depths
            .iter()
            .filter(|d| d.depth == 32)
            .flat_map(|d| d.visuals.iter())
            .find(|v| v.class == VisualClass::TRUE_COLOR)
            .map(|v| v.visual_id);
        let (depth, visual, colormap) = match argb {
            Some(v) => {
                let cmap = conn.generate_id()?;
                conn.create_colormap(ColormapAlloc::NONE, cmap, screen.root, v)?;
                (32u8, v, cmap)
            }
            None => (screen.root_depth, screen.root_visual, screen.default_colormap),
        };
        let win = conn.generate_id()?;
        let aux = CreateWindowAux::new()
            .override_redirect(1)
            .background_pixel(0)
            .border_pixel(0)
            .colormap(colormap);
        conn.create_window(
            depth,
            win,
            screen.root,
            -100,
            -100,
            SIZE as u16,
            SIZE as u16,
            0,
            WindowClass::INPUT_OUTPUT,
            visual,
            &aux,
        )?;
        // Marks it, so the backend never takes it for a window covering a target.
        let marker =
            conn.intern_atom(false, super::super::x11::OVERLAY_ATOM.as_bytes())?.reply()?.atom;
        conn.change_property8(
            x11rb::protocol::xproto::PropMode::REPLACE,
            win,
            marker,
            x11rb::protocol::xproto::AtomEnum::STRING,
            b"1",
        )?;
        // Click-through: an empty input region.
        conn.shape_rectangles(
            shape::SO::SET,
            shape::SK::INPUT,
            ClipOrdering::UNSORTED,
            win,
            0,
            0,
            &[],
        )?;
        let (pixels, mask) = kite();
        if argb.is_none() || !composited(&conn, screen_num)? {
            // No alpha blending: cut the window to the kite's shape.
            let rects: Vec<Rectangle> = mask
                .iter()
                .enumerate()
                .filter(|(_, on)| **on)
                .map(|(i, _)| Rectangle {
                    x: (i as u32 % SIZE) as i16,
                    y: (i as u32 / SIZE) as i16,
                    width: 1,
                    height: 1,
                })
                .collect();
            conn.shape_rectangles(
                shape::SO::SET,
                shape::SK::BOUNDING,
                ClipOrdering::UNSORTED,
                win,
                0,
                0,
                &rects,
            )?;
        }
        let pixmap = conn.generate_id()?;
        conn.create_pixmap(depth, pixmap, win, SIZE as u16, SIZE as u16)?;
        let gc = conn.generate_id()?;
        conn.create_gc(gc, pixmap, &CreateGCAux::new())?;
        let data: Vec<u8> = if depth >= 24 { pixels } else { to_depth16(&pixels) };
        conn.put_image(
            ImageFormat::Z_PIXMAP,
            pixmap,
            gc,
            SIZE as u16,
            SIZE as u16,
            0,
            0,
            0,
            depth,
            &data,
        )?;
        conn.change_window_attributes(
            win,
            &x11rb::protocol::xproto::ChangeWindowAttributesAux::new().background_pixmap(pixmap),
        )?;
        conn.free_gc(gc)?;
        conn.flush()?;
        Ok(Self { conn, win, mapped: false })
    }
}

/// Whether a compositing manager runs on the screen (it owns the
/// `_NET_WM_CM_Sn` selection): only then does an ARGB window blend.
fn composited(
    conn: &RustConnection,
    screen_num: usize,
) -> Result<bool, Box<dyn std::error::Error>> {
    let name = format!("_NET_WM_CM_S{screen_num}");
    let atom = conn.intern_atom(false, name.as_bytes())?.reply()?.atom;
    Ok(conn.get_selection_owner(atom)?.reply()?.owner != x11rb::NONE)
}

fn to_depth16(bgra: &[u8]) -> Vec<u8> {
    bgra.chunks_exact(4)
        .filter_map(|p| <[u8; 4]>::try_from(p).ok())
        .flat_map(|[b, g, r, _]| {
            let v = (u16::from(r >> 3) << 11) | (u16::from(g >> 2) << 5) | u16::from(b >> 3);
            v.to_le_bytes()
        })
        .collect()
}

impl Overlay for XOverlay {
    fn show_at(&mut self, p: Point) {
        // The kite's tip lands on the point.
        let (x, y) = origin(p);
        let aux = ConfigureWindowAux::new().x(x).y(y).stack_mode(StackMode::ABOVE);
        let _ = self.conn.configure_window(self.win, &aux);
        if !self.mapped {
            let _ = self.conn.map_window(self.win);
            self.mapped = true;
        }
        let _ = self.conn.flush();
    }

    fn hide(&mut self) {
        if self.mapped {
            let _ = self.conn.unmap_window(self.win);
            let _ = self.conn.flush();
            self.mapped = false;
        }
    }
}
