//! The agent cursor on Linux: a cmux-blue arrow in a click-through overlay.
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

use crate::cursor::{CMUX_BLUE, CursorEvent, CursorSink, NoCursor, OUTLINE};
use crate::cursor_draw::{LINGER, codex_glide, pointer_point};
use crate::desktop::Point;

mod layer;
mod x11;

pub const SIZE: u32 = 24;
const FRAME: Duration = Duration::from_millis(8);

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

/// The arrow, premultiplied BGRA (the byte order of X11 ARGB visuals and
/// wl_shm ARGB8888), plus a 1-bit mask of its opaque pixels.
pub fn arrow() -> (Vec<u8>, Vec<bool>) {
    // The classic pointer outline, tip at (1,1), in a 24x24 box.
    const POLY: [(f64, f64); 7] = [
        (1.0, 1.0),
        (1.0, 19.0),
        (6.0, 14.5),
        (9.5, 22.0),
        (13.0, 20.5),
        (9.5, 13.5),
        (16.0, 13.5),
    ];
    let n = SIZE as usize;
    let mut px = vec![0u8; n * n * 4];
    let mut mask = vec![false; n * n];
    for y in 0..n {
        for x in 0..n {
            let (cx, cy) = (x as f64 + 0.5, y as f64 + 0.5);
            let inside = point_in_poly(cx, cy, &POLY);
            let near = POLY
                .iter()
                .zip(POLY.iter().cycle().skip(1))
                .map(|(a, b)| seg_dist(cx, cy, *a, *b))
                .fold(f64::MAX, f64::min);
            let color = if inside && near > 1.4 {
                Some(CMUX_BLUE)
            } else if inside || near <= 1.0 {
                Some(OUTLINE)
            } else {
                None
            };
            if let Some([r, g, b]) = color {
                let i = (y * n + x) * 4;
                if let Some(dst) = px.get_mut(i..i + 4) {
                    dst.copy_from_slice(&[b, g, r, 255]);
                }
                if let Some(m) = mask.get_mut(y * n + x) {
                    *m = true;
                }
            }
        }
    }
    (px, mask)
}

fn point_in_poly(x: f64, y: f64, poly: &[(f64, f64)]) -> bool {
    let mut inside = false;
    // Each vertex with the one before it (the last one before the first).
    let previous = poly.iter().cycle().skip(poly.len().saturating_sub(1));
    for (&(xi, yi), &(xj, yj)) in poly.iter().zip(previous) {
        if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi {
            inside = !inside;
        }
    }
    inside
}

fn seg_dist(x: f64, y: f64, a: (f64, f64), b: (f64, f64)) -> f64 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let t = (((x - a.0) * dx + (y - a.1) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
    ((x - a.0 - t * dx).powi(2) + (y - a.1 - t * dy).powi(2)).sqrt()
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

/// The visible pointer belongs to the last session that pointed at a location.
/// Observations and keyboard activity can refresh their own cursor, but do not
/// acquire one or move another session's cursor.
#[derive(Default)]
struct Motion {
    at: Option<Point>,
    glide: Option<(Point, Point, Instant)>,
    owner: Option<String>,
    last_event: Option<Instant>,
}

impl Motion {
    fn hide(&mut self, overlay: &mut impl Overlay) {
        if self.at.take().is_some() {
            overlay.hide();
        }
        self.glide = None;
        self.owner = None;
        self.last_event = None;
    }

    fn event(&mut self, ev: CursorEvent, now: Instant, overlay: &mut impl Overlay) {
        let ends =
            matches!(ev, CursorEvent::Hide { .. } | CursorEvent::Refused { ends: true, .. });
        if ends {
            if self.owner.as_deref() == Some(ev.session()) {
                self.hide(overlay);
            }
            return;
        }
        if let Some(to) = pointer_point(&ev) {
            self.owner = Some(ev.session().to_string());
            self.last_event = Some(now);
            match self.at {
                Some(from) if distance(from, to) > 1.0 => {
                    self.glide = Some((from, to, now));
                }
                _ => {
                    self.glide = None;
                    self.at = Some(to);
                    overlay.show_at(to);
                }
            }
        } else if self.owner.as_deref() == Some(ev.session()) {
            self.last_event = Some(now);
        }
    }

    fn tick(&mut self, now: Instant, overlay: &mut impl Overlay) {
        if self.last_event.is_some_and(|last| now.saturating_duration_since(last) >= LINGER) {
            self.hide(overlay);
            return;
        }
        if let Some((from, to, start)) = self.glide {
            let (p, settled) = codex_glide(from, to, now.saturating_duration_since(start));
            overlay.show_at(p);
            self.at = Some(p);
            if settled {
                self.glide = None;
            }
        }
    }

    fn wait(&self, now: Instant) -> Option<Duration> {
        self.last_event.map(|last| {
            let remaining = LINGER.saturating_sub(now.saturating_duration_since(last));
            if self.glide.is_some() { remaining.min(FRAME) } else { remaining }
        })
    }
}

/// Drive the overlay until the producer disconnects. Idle expiry also runs
/// under unrelated session traffic, and a hidden cursor needs no timer.
pub(crate) fn run(mut overlay: impl Overlay, rx: Receiver<CursorEvent>) {
    let mut motion = Motion::default();
    loop {
        let next = match motion.wait(Instant::now()) {
            Some(wait) => rx.recv_timeout(wait),
            None => rx.recv().map_err(|_| RecvTimeoutError::Disconnected),
        };
        let now = Instant::now();
        match next {
            Ok(ev) => motion.event(ev, now, &mut overlay),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                motion.hide(&mut overlay);
                return;
            }
        }
        motion.tick(now, &mut overlay);
    }
}

fn distance(a: Point, b: Point) -> f64 {
    ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt()
}

pub(crate) fn channel() -> (Sender<CursorEvent>, Receiver<CursorEvent>) {
    mpsc::channel()
}

#[cfg(test)]
mod tests;
