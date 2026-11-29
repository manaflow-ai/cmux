//! The agent cursor on Linux: the Mac's blue kite (crate::cursor_kite) in a
//! click-through overlay, shown while an agent acts and hidden when its
//! Computer Use ends or no act moved it for [`LINGER`] (as on macOS), so a
//! Cloud machine's desktop never keeps a cursor no agent moves.
//!
//! - X11: an override-redirect 32-bit ARGB window (falls back to a shaped
//!   opaque window with no compositor) with an empty input shape, so every
//!   click passes through; it never takes focus and is raised above
//!   everything when it moves. It glides between points on its own thread.
//! - wlroots: a wlr-layer-shell overlay surface with an empty input region,
//!   positioned by its margins.
//! - Portal desktops (GNOME, KDE): no overlay protocol for outside
//!   processes; [`NoCursor`], logged once.

use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use crate::cursor::{CursorEvent, CursorSink, NoCursor};
use crate::cursor_draw::{Draw, LINGER, Track, glide};
use crate::cursor_kite;
use crate::desktop::Point;

mod layer;
mod x11;

pub const SIZE: u32 = 24;
const GLIDE: Duration = Duration::from_millis(180);
const FRAME: Duration = Duration::from_millis(16);

pub fn open() -> Arc<dyn CursorSink> {
    let env = super::Env::from_process();
    if env.wayland_socket().is_some() {
        if let Some(s) = layer::spawn() {
            return s;
        }
        if env.display.is_none() {
            eprintln!(
                "cmux computer use: this Wayland compositor has no layer-shell; the agent cursor is not drawn"
            );
            return Arc::new(NoCursor);
        }
    }
    if env.display.is_some()
        && let Some(s) = x11::spawn()
    {
        return s;
    }
    Arc::new(NoCursor)
}

/// The kite (crate::cursor_kite) at one pixel a point: premultiplied BGRA
/// (the byte order of X11 ARGB visuals and wl_shm ARGB8888), plus a mask of
/// its own pixels for a window with no alpha.
pub fn kite() -> (Vec<u8>, Vec<bool>) {
    let (pixels, _, mask) = cursor_kite::bitmap(1.0);
    (pixels, mask)
}

/// The cursor box's top-left for a tip at `p` (the kite's tip is at
/// [`cursor_kite::TIP`] inside it).
pub fn origin(p: Point) -> (i32, i32) {
    ((p.x - cursor_kite::TIP.0).round() as i32, (p.y - cursor_kite::TIP.1).round() as i32)
}

/// What an overlay can do; the shared glide loop drives it.
pub(crate) trait Overlay {
    fn show_at(&mut self, p: Point);
    fn hide(&mut self);
}

pub(crate) struct Channel(pub Sender<CursorEvent>);

impl CursorSink for Channel {
    fn show(&self, event: CursorEvent) {
        let _ = self.0.send(event);
    }
}

/// Glides the overlay to each event's point ([`Track`] decides where and
/// when, as on macOS) and hides it when every session's Computer Use ended
/// ([`CursorEvent::Hide`], or a refusal that ends it) or no act moved it for
/// [`LINGER`]; it stays through the agent's pauses shorter than that. Looks
/// do not count: a Cloud machine's preview takes a display screenshot every
/// second or two, which must not keep a cursor up that no agent moves.
pub(crate) fn run(mut overlay: impl Overlay, rx: Receiver<CursorEvent>) {
    run_with(&mut overlay, rx, LINGER);
}

pub(crate) fn run_with(overlay: &mut impl Overlay, rx: Receiver<CursorEvent>, linger: Duration) {
    let mut track = Track::default();
    let mut at: Option<Point> = None;
    let mut gliding: Option<(Point, Point, Instant)> = None;
    let mut last_event = Instant::now();
    loop {
        let wait = match (gliding.is_some(), track.shown()) {
            (true, _) => FRAME,
            (false, true) => linger.saturating_sub(last_event.elapsed()),
            // Nothing on screen: nothing changes until the next event.
            (false, false) => Duration::from_secs(3600),
        };
        match rx.recv_timeout(wait) {
            Ok(event) => {
                let draw = track.apply(&event);
                // Only an act moves the cursor and keeps it up: a look (a screenshot, the
                // person's preview polling its own session) never does.
                if matches!(draw, Draw::Glide(_)) {
                    last_event = Instant::now();
                }
                match draw {
                    Draw::Glide(to) => match at {
                        Some(from) if distance(from, to) > 1.0 => {
                            gliding = Some((from, to, Instant::now()));
                        }
                        _ => {
                            at = Some(to);
                            overlay.show_at(to);
                        }
                    },
                    Draw::Hide => {
                        overlay.hide();
                        at = None;
                        gliding = None;
                    }
                    Draw::Nothing => {}
                }
            }
            Err(RecvTimeoutError::Timeout) => {
                if gliding.is_none()
                    && last_event.elapsed() >= linger
                    && track.expire() == Draw::Hide
                {
                    overlay.hide();
                    at = None;
                }
            }
            Err(RecvTimeoutError::Disconnected) => {
                overlay.hide();
                return;
            }
        }
        if let Some((from, to, start)) = gliding {
            let t = (start.elapsed().as_secs_f64() / GLIDE.as_secs_f64()).min(1.0);
            let p = glide(from, to, t);
            overlay.show_at(p);
            at = Some(p);
            if t >= 1.0 {
                gliding = None;
            }
        }
    }
}

fn distance(a: Point, b: Point) -> f64 {
    ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt()
}

pub(crate) fn channel() -> (Sender<CursorEvent>, Receiver<CursorEvent>) {
    mpsc::channel()
}
