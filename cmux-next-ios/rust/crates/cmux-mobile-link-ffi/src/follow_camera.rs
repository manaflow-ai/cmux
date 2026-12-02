//! The screen-share viewer's Follow mode: the shared follow camera
//! (`cmux-follow-cam`) behind a uniffi object, so the phone shows a portrait
//! crop of the Mac's screen that follows the pointer, the text caret, the
//! focused window and changed pixels.
//!
//! The Mac sends one JSON event per message on the screen stream's `focus`
//! channel. Its `t_us` is the Mac's clock, so each event is stamped again
//! with the phone's clock when it arrives ([`FollowCamera::push_json`]); the
//! camera then runs on one clock, the one the viewer's display link reads
//! (`CACurrentMediaTime` in microseconds).
//!
//! One object per viewer. Events come from the link's thread and frames from
//! the main thread, so the camera sits behind a mutex held only for the call.

use std::sync::{Mutex, MutexGuard, PoisonError};

use cmux_follow_cam::{Camera, Config, Event, Mode, Rect, Signal};

use crate::CmuxMobileError;

/// A rect in the shared screen's pixels, origin top left.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct FollowRect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl From<Rect> for FollowRect {
    fn from(rect: Rect) -> Self {
        Self { x: rect.x, y: rect.y, w: rect.w, h: rect.h }
    }
}

impl From<FollowRect> for Rect {
    fn from(rect: FollowRect) -> Self {
        Rect::new(rect.x, rect.y, rect.w, rect.h)
    }
}

/// Who moves the crop: the camera, or the person (a pinch or a drag).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FollowCameraMode {
    Follow,
    Manual,
}

struct Inner {
    camera: Camera,
    /// The shared screen's size, from the constructor or the last `source`
    /// event: what the crop's pixels are relative to.
    source: (f64, f64),
    /// The last event's Mac time and the phone time it was given: the next
    /// event at the same Mac time takes the same phone time, so the rects of
    /// one redraw stay one instant to the engine.
    last_stamp: Option<(u64, u64)>,
}

/// One viewer's follow camera.
#[derive(uniffi::Object)]
pub struct FollowCamera {
    inner: Mutex<Inner>,
}

impl FollowCamera {
    fn inner(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[uniffi::export]
impl FollowCamera {
    /// A crop of `aspect` (width over height) over a screen of `source_w` x
    /// `source_h` pixels: the largest rect of `aspect` the screen holds,
    /// divided by `zoom` (at least 1), centred. The viewer picks both: a
    /// portrait crop as wide as reads well (its height then the full screen,
    /// shown letterboxed) or, zoomed further, its own shape. `reduce_motion`
    /// (the system's Reduce Motion) cuts to each new framing instead of
    /// panning.
    #[uniffi::constructor]
    pub fn new(aspect: f64, zoom: f64, source_w: f64, source_h: f64, reduce_motion: bool) -> Self {
        let mut config = Config::default();
        if aspect.is_finite() && aspect > 0.0 {
            config.aspect = aspect;
        }
        if zoom.is_finite() && zoom >= 1.0 {
            config.zoom = zoom;
        }
        if reduce_motion {
            // Fast enough that the crop reaches any goal in one motion step: a cut.
            config.max_speed = 1e6;
            config.max_accel = 1e9;
        }
        let source = (source_w.max(1.0), source_h.max(1.0));
        Self {
            inner: Mutex::new(Inner {
                camera: Camera::new(config, source.0, source.1),
                source,
                last_stamp: None,
            }),
        }
    }

    /// One message of the `focus` channel (a JSON event), received at
    /// `now_us` on the phone's clock. Its own `t_us` (the Mac's clock) is
    /// replaced by `now_us`, except that events sharing one Mac `t_us` (the
    /// rects of one redraw) all take the phone time the first of them got.
    /// A message that is not an event is refused and changes nothing.
    pub fn push_json(&self, line: String, now_us: u64) -> Result<(), CmuxMobileError> {
        let event: Event = serde_json::from_str(&line)
            .map_err(|error| CmuxMobileError::InvalidArgument { message: format!("focus event: {error}") })?;
        let mut inner = self.inner();
        if let Signal::Source { w, h } = event.signal {
            if !(w > 0.0 && h > 0.0) {
                return Err(CmuxMobileError::InvalidArgument { message: format!("focus source {w}x{h}") });
            }
            inner.source = (w, h);
        }
        let t_us = match inner.last_stamp {
            Some((mac, phone)) if mac == event.t_us => phone,
            _ => now_us,
        };
        inner.last_stamp = Some((event.t_us, t_us));
        inner.camera.push(Event { t_us, signal: event.signal });
        Ok(())
    }

    /// Moves time to `now_us` and returns the crop: once per display frame.
    pub fn advance(&self, now_us: u64) -> FollowRect {
        self.inner().camera.advance(now_us).into()
    }

    /// The person took the camera: hold `rect` (and its size).
    pub fn manual(&self, rect: FollowRect) {
        self.inner().camera.manual(rect.into());
    }

    /// Hands the camera back: it pans from where the person left it.
    pub fn resume(&self) {
        self.inner().camera.resume();
    }

    pub fn mode(&self) -> FollowCameraMode {
        match self.inner().camera.mode() {
            Mode::Follow => FollowCameraMode::Follow,
            Mode::Manual => FollowCameraMode::Manual,
        }
    }

    /// The shared screen's size (`x` and `y` are 0).
    pub fn source(&self) -> FollowRect {
        let (w, h) = self.inner().source;
        FollowRect { x: 0.0, y: 0.0, w, h }
    }
}

#[cfg(test)]
#[path = "follow_camera_tests.rs"]
mod tests;
