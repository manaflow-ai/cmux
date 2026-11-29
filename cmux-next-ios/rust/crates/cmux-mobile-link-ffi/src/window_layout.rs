//! How the phone's window is laid out at a size: one pane, or a list beside
//! its detail. A foldable iPhone resizes the window live, from a phone's
//! screen folded to a nearly square one unfolded and back, so this is a pure
//! function of the window's size in points that Swift asks on every size
//! change and only renders. The thresholds are cmuxterm-hq
//! `docs/design/ios-foldable.md`'s.
//!
//! Every size between a compact iPhone and an unfolded, nearly square screen
//! gets an answer; nothing here knows a device model.

/// A window whose shorter side is at least this is an unfolded foldable's
/// (or an iPad's). No shipping iPhone's shorter side reaches it: the largest
/// is 440 pt. The same threshold as the app's orientation rule
/// (`ScreenSharingOrientation.isUnfolded` asks this function).
pub const UNFOLDED_SHORT_SIDE: f64 = 600.0;

/// An unfolded window at least this wide shows a list beside its detail.
/// Below it the detail would be narrower than a compact phone (~375 pt) once
/// the list takes its minimum. It sits between the widest phone-shaped
/// window (the foldable's outer screen in landscape, 678 pt) and an iPad mini
/// in portrait (744 pt). The unfolded foldable passes in landscape (890 or
/// 951 pt) and stays one pane in portrait (626 or 669 pt).
pub const TWO_PANE_MIN_WIDTH: f64 = 700.0;

/// The list column's share of the window, and its bounds.
const LIST_SHARE: f64 = 0.36;
const LIST_MIN_WIDTH: f64 = 300.0;
const LIST_MAX_WIDTH: f64 = 380.0;

/// A tab overview card is at least this wide; the overview shows as many
/// columns as fit, between two and four.
const OVERVIEW_MIN_CARD: f64 = 200.0;
const OVERVIEW_MIN_COLUMNS: u32 = 2;
const OVERVIEW_MAX_COLUMNS: u32 = 4;

/// The window's layout at one size.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct WindowLayout {
    /// The shorter side reaches [`UNFOLDED_SHORT_SIDE`]: the window turns
    /// with the phone, as an iPad's does.
    pub unfolded: bool,
    /// A list beside its detail (Home's chats beside the open chat,
    /// Workspaces' list beside the open workspace).
    pub two_pane: bool,
    /// The list column's width in points; the whole width with one pane.
    pub list_width: f64,
    /// The detail's width in points (the window less the list and its
    /// divider); the whole width with one pane.
    pub detail_width: f64,
    /// Columns of the tab overview at the detail's width.
    pub overview_columns: u32,
}

/// Width of the line between the two panes, in points.
pub const DIVIDER_WIDTH: f64 = 1.0;

/// The layout of a window `width` by `height` points. A size with either side
/// not finite or not positive is unknown, laid out as a zero-sized compact
/// window, so a transient zero size during a scene change never shows two
/// panes or a wide overview.
#[uniffi::export]
pub fn window_layout(width: f64, height: f64) -> WindowLayout {
    let (width, height) = match (sane(width), sane(height)) {
        (w, h) if w > 0.0 && h > 0.0 => (w, h),
        _ => (0.0, 0.0),
    };
    let unfolded = width.min(height) >= UNFOLDED_SHORT_SIDE;
    let two_pane = unfolded && width >= TWO_PANE_MIN_WIDTH;
    let (list_width, detail_width) = if two_pane {
        let list = (width * LIST_SHARE).round().clamp(LIST_MIN_WIDTH, LIST_MAX_WIDTH);
        (list, width - list - DIVIDER_WIDTH)
    } else {
        (width, width)
    };
    WindowLayout {
        unfolded,
        two_pane,
        list_width,
        detail_width,
        overview_columns: overview_columns(detail_width),
    }
}

/// Columns of the tab overview in a page `width` points wide: as many
/// [`OVERVIEW_MIN_CARD`]-wide cards as fit, two to four.
#[uniffi::export]
pub fn overview_columns(width: f64) -> u32 {
    let fit = (sane(width) / OVERVIEW_MIN_CARD).floor();
    // A non-negative whole number of at most OVERVIEW_MAX_COLUMNS: the cast is exact.
    let fit = fit.min(f64::from(OVERVIEW_MAX_COLUMNS)) as u32;
    fit.clamp(OVERVIEW_MIN_COLUMNS, OVERVIEW_MAX_COLUMNS)
}

fn sane(value: f64) -> f64 {
    if value.is_finite() && value > 0.0 { value } else { 0.0 }
}

#[cfg(test)]
#[path = "window_layout_tests.rs"]
mod tests;
