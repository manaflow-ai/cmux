//! The stream quality's names, titles and the pointer's place on a display. The preset's frame
//! rate and encoder settings are [`crate::quality`]'s and the capture cap [`crate::demand`]'s:
//! one implementation for both entry points.

pub use crate::demand::Quality;
pub use crate::quality::{
    ADAPTIVE_BITRATE_AT_BASELINE, ADAPTIVE_BITRATE_FLOOR, ADAPTIVE_BITS_PER_PIXEL_FRAME,
    BASELINE_FRAME_RATE, Degradation, MAXIMUM_ENCODED_PIXEL_RATE, MAXIMUM_FRAME_RATE,
    adaptive_bitrate, adaptive_bitrate_ceiling,
};

/// The sender's encoding ([`crate::quality::Encoding`]).
pub type Settings = crate::quality::Encoding;

pub const ALL: [Quality; 5] =
    [Quality::Auto, Quality::Smooth, Quality::Low, Quality::Medium, Quality::High];

impl Quality {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Smooth => "smooth",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        ALL.into_iter().find(|q| q.as_str() == s)
    }

    pub fn from_raw(raw: u8) -> Option<Self> {
        ALL.get(usize::from(raw)).copied()
    }

    /// The English title (the app localizes its own).
    pub fn title(self) -> &'static str {
        match self {
            Self::Auto => "Auto",
            Self::Smooth => "Smooth Motion",
            Self::Low => "Fixed Low (720p)",
            Self::Medium => "Fixed Medium (1080p)",
            Self::High => "Fixed High (Full)",
        }
    }

    /// Whether this preset follows the network and the displays (not a fixed preset).
    pub fn is_adaptive(self) -> bool {
        matches!(self, Self::Auto | Self::Smooth)
    }

    /// [`crate::quality::frame_rate`].
    pub fn frame_rate(self, host_maximum: Option<i64>, viewer_maximum: Option<i64>) -> i64 {
        crate::quality::frame_rate(self, host_maximum, viewer_maximum)
    }

    /// [`crate::quality::encoding`].
    pub fn settings(self, source_width: i64, source_height: i64, frame_rate: i64) -> Settings {
        crate::quality::encoding(self, source_width, source_height, frame_rate)
    }

    /// [`crate::demand::capture_cap`].
    pub fn capture_cap(self, demand: Option<i64>, backend_scales: bool) -> Option<i64> {
        crate::demand::capture_cap(demand, self, backend_scales)
    }
}

/// A rectangle in points (a display's frame), [`crate::geometry::Rect`].
pub use crate::geometry::Rect;

/// A point as a fraction of `display`; `None` when either is missing, the display is empty, or
/// the point is outside it (the right and bottom edges are outside, as `CGRect.contains`).
pub fn fraction(point: Option<(f64, f64)>, display: Option<Rect>) -> Option<(f64, f64)> {
    let (x, y) = point?;
    let d = display?;
    if !(d.w > 0.0 && d.h > 0.0) {
        return None;
    }
    let inside = x >= d.x && x < d.x + d.w && y >= d.y && y < d.y + d.h;
    inside.then(|| ((x - d.x) / d.w, (y - d.y) / d.h))
}

/// A normalized coordinate on a display axis starting at `origin`, `length` long: a fraction
/// clamped to 0...1, truncated to a whole pixel; a missing or non-finite fraction goes to the
/// origin. A value no `Int` holds (non-finite, too large) is 0, never a trap.
pub fn pixel(fraction: Option<f64>, origin: f64, length: f64) -> i64 {
    let value = match fraction.filter(|f| f.is_finite()) {
        None => origin.floor(),
        Some(f) => (origin + f.clamp(0.0, 1.0) * length).trunc(),
    };
    exact_int(value).unwrap_or(0)
}

/// `Int(exactly:)` of a whole value: `None` when it is not finite or out of range.
fn exact_int(value: f64) -> Option<i64> {
    // -2^63 is exact; 2^63 is the first value above i64::MAX.
    (-9_223_372_036_854_775_808.0..9_223_372_036_854_775_808.0)
        .contains(&value)
        .then_some(value as i64)
}
