//! Where the launch window sits, in screen points (AppKit's coordinates, y up): a restored
//! window's saved frame on today's displays (#25568), and whether a launch window already on
//! screen keeps the frame it first drew at when the daemon's record arrives. Leo, 2026-11-27:
//! "look like as it was asap": once the window has drawn where it was, it does not move.
use crate::Frame;

/// The top of a frame a title bar takes.
pub const TITLE_BAR_HEIGHT: f64 = 28.0;

fn intersection(a: &Frame, b: &Frame) -> Option<Frame> {
    let x0 = a.x.max(b.x);
    let y0 = a.y.max(b.y);
    let x1 = (a.x + a.width).min(b.x + b.width);
    let y1 = (a.y + a.height).min(b.y + b.height);
    (x1 >= x0 && y1 >= y0).then_some(Frame { x: x0, y: y0, width: x1 - x0, height: y1 - y0 })
}

fn area(a: &Frame, b: &Frame) -> f64 {
    intersection(a, b).map_or(0.0, |r| r.width * r.height)
}

/// The top 28 points of `frame` (its title bar) show at least 40 x 10 points on `visible`:
/// enough to grab and drag.
pub fn can_grab_title_bar(frame: &Frame, visible: &Frame) -> bool {
    let bar = Frame {
        x: frame.x,
        y: frame.y + frame.height - TITLE_BAR_HEIGHT,
        width: frame.width,
        height: TITLE_BAR_HEIGHT,
    };
    intersection(visible, &bar).is_some_and(|s| s.width >= 40.0 && s.height >= 10.0)
}

/// `frame` moved (and shrunk if needed) inside `visible`, keeping its position where it fits.
pub fn contain(frame: &Frame, visible: &Frame) -> Frame {
    let width = frame.width.min(visible.width);
    let height = frame.height.min(visible.height);
    Frame {
        x: frame.x.max(visible.x).min(visible.x + visible.width - width),
        y: frame.y.max(visible.y).min(visible.y + visible.height - height),
        width,
        height,
    }
}

/// Where a restored window opens, `screens` being each display's visible frame, main first, and
/// `saved` the index of its saved display when connected. `display_gone`: it was saved on a
/// display that is not connected now. Its saved `frame` comes back exactly while its display is
/// connected (or never recorded) and its title bar can be grabbed; one whose display is gone, or
/// that hangs off every screen, moves (and shrinks if needed) onto the screen showing most of it;
/// one no screen shows is centered on its saved display, else the main screen. No screen: kept.
pub fn restored_frame(
    frame: &Frame,
    screens: &[Frame],
    saved: Option<usize>,
    display_gone: bool,
) -> Frame {
    let Some(first) = screens.first() else {
        return *frame;
    };
    if !display_gone && screens.iter().any(|s| can_grab_title_bar(frame, s)) {
        return *frame;
    }
    if let Some(screen) = screen_of(frame, screens).and_then(|i| screens.get(i)) {
        return contain(frame, screen);
    }
    let target = saved.and_then(|i| screens.get(i)).unwrap_or(first);
    let width = frame.width.min(target.width);
    let height = frame.height.min(target.height);
    Frame {
        x: target.x + target.width / 2.0 - width / 2.0,
        y: target.y + target.height / 2.0 - height / 2.0,
        width,
        height,
    }
}

fn integral(f: &Frame) -> (f64, f64, f64, f64) {
    let x0 = f.x.floor();
    let y0 = f.y.floor();
    (x0, y0, (f.x + f.width).ceil() - x0, (f.y + f.height).ceil() - y0)
}

fn screen_of(frame: &Frame, screens: &[Frame]) -> Option<usize> {
    // The first of equals wins, as Swift's `max(by:)` did.
    let mut best: Option<(usize, f64)> = None;
    for (i, s) in screens.iter().enumerate() {
        let a = area(s, frame);
        if a > 0.0 && best.is_none_or(|(_, b)| a > b) {
            best = Some((i, a));
        }
    }
    best.map(|(i, _)| i)
}

/// Whether a launch window already on screen at `shown` stays there when the saved record says
/// `target`: it does when it can be grabbed on a screen and `target` is on that same screen. The
/// window drew there from the layout cache, which writes where the window last drew; moving it to
/// the record's frame after its first paint is the move Leo saw. A record on another display
/// (the person moved the window across displays, or a display changed) still wins.
pub fn keeps_shown_frame(shown: &Frame, target: &Frame, screens: &[Frame]) -> bool {
    if integral(shown) == integral(target) {
        return true;
    }
    let Some(here) = screen_of(shown, screens) else { return false };
    let Some(here_screen) = screens.get(here) else { return false };
    can_grab_title_bar(shown, here_screen) && screen_of(target, screens) == Some(here)
}

#[cfg(test)]
#[path = "placement_tests.rs"]
mod tests;
