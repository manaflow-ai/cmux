//! How a side-framed work fills its window when no `appearance.backgroundPlacement`
//! places it (Leo's NIGHTLY read-back: van Gogh's Sunflowers filled only the right
//! half of the window, the left half a grey blur).
//!
//! A side-framed work is a painting at full height on the right of its 16:10 image,
//! over a blurred, darkened copy of itself; the catalog records the painting's clear
//! part (`art/manifest.json` `work`, cmux-design-core `art::side_work_rect`). Unplaced,
//! the window shows that part alone: the part, as a picture of its own, in the
//! centered fill of [`crate::backdrop_placement`] (`fill 0.5 0.5 1`). A work that
//! fills its image (`work` is the whole unit rect) is today's centered fill.
//!
//! Rects use a top-left origin, y growing down, like `backdrop_placement`; `work` is a
//! unit rect of the picture. The app lays this out on every resize with a mirror
//! (Swift `BackdropWorkFill`, built on its `BackdropPlacement` mirror); this module
//! and its tests are the spec, and `tests/fixtures/backdrop-work-fill-cases.json` is
//! the table the mirror checks.

use crate::backdrop_placement::{Placement, Rect, Size, placement_rect, visible};

/// The whole picture: the `work` of a picture that fills its image.
pub const WHOLE: Rect = rect(0.0, 0.0, 1.0, 1.0);

/// A rect from its origin and size (the spec's tests and fixture build theirs here).
pub const fn rect(x: f64, y: f64, width: f64, height: f64) -> Rect {
    Rect { x, y, width, height }
}

/// The size in points of `work`'s part of an `image`-sized picture.
fn part(work: Rect, image: Size) -> Size {
    Size { width: work.width * image.width, height: work.height * image.height }
}

/// The art layer's `contentsRect` showing `work` in a bottom-left layer (Core
/// Animation's unit space starts at the bottom-left): the layer's own aspect-fill
/// gravity then covers the view with that part.
pub fn layer_contents_rect(work: Rect) -> Rect {
    Rect { x: work.x, y: 1.0 - (work.y + work.height), width: work.width, height: work.height }
}

/// The part of the picture (unit, top-left) a `view`-sized view shows when `work`
/// is aspect-filled over it, centered: always inside `work`, touching two of its
/// opposite edges. `work` itself when the work or the view has no area.
pub fn shown(work: Rect, image: Size, view: Size) -> Rect {
    let Some(seen) = visible(part(work, image), view, &Placement::default()) else { return work };
    let c = seen.contents;
    Rect {
        x: work.x + c.x * work.width,
        y: work.y + c.y * work.height,
        width: c.width * work.width,
        height: c.height * work.height,
    }
}

/// Where the whole picture is drawn in a `view`-sized view (points, top-left) when
/// `work` is aspect-filled over it, centered (the glass lens's image rect): it runs
/// past the view on the sides the work leaves out. `None` when the work or the view
/// has no area.
pub fn drawn_rect(work: Rect, image: Size, view: Size) -> Option<Rect> {
    let drawn = placement_rect(part(work, image), view, &Placement::default())?;
    let (width, height) = (drawn.width / work.width, drawn.height / work.height);
    Some(Rect { x: drawn.x - work.x * width, y: drawn.y - work.y * height, width, height })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SIDE: Rect = rect(0.5, 0.0, 0.5, 1.0);
    const IMAGE: Size = Size { width: 1600.0, height: 1000.0 };

    fn close(a: Rect, b: Rect) {
        let eq = |x: f64, y: f64| (x - y).abs() < 1e-9;
        assert!(
            eq(a.x, b.x) && eq(a.y, b.y) && eq(a.width, b.width) && eq(a.height, b.height),
            "{a:?} != {b:?}"
        );
    }

    #[test]
    fn the_layer_shows_the_work_flipped_for_a_bottom_left_layer() {
        close(layer_contents_rect(SIDE), SIDE);
        let top = rect(0.2, 0.1, 0.6, 0.5);
        close(layer_contents_rect(top), rect(0.2, 0.4, 0.6, 0.5));
        close(layer_contents_rect(WHOLE), WHOLE);
    }

    #[test]
    fn every_view_shape_sees_only_the_work_centered_and_filled() {
        for view in [
            Size { width: 1600.0, height: 1000.0 },
            Size { width: 2400.0, height: 800.0 },
            Size { width: 600.0, height: 1200.0 },
        ] {
            let s = shown(SIDE, IMAGE, view);
            let e = 1e-9;
            assert!(
                s.x >= SIDE.x - e && s.x + s.width <= SIDE.x + SIDE.width + e,
                "{view:?}: {s:?}"
            );
            assert!(s.y >= -e && s.y + s.height <= 1.0 + e, "{view:?}: {s:?}");
            assert!(
                (s.width - SIDE.width).abs() < e || (s.height - SIDE.height).abs() < e,
                "aspect fill touches two opposite edges: {s:?}"
            );
            assert!(
                (s.x + s.width / 2.0 - 0.75).abs() < e && (s.y + s.height / 2.0 - 0.5).abs() < e
            );
            // The shown part keeps the view's shape.
            let ratio = (s.width * IMAGE.width) / (s.height * IMAGE.height);
            assert!((ratio - view.width / view.height).abs() < 1e-9, "{view:?}: {ratio}");
        }
    }

    #[test]
    fn the_drawn_picture_puts_the_work_over_the_view() {
        let view = Size { width: 1000.0, height: 600.0 };
        let drawn = drawn_rect(SIDE, IMAGE, view).expect("drawn");
        let work = rect(
            drawn.x + SIDE.x * drawn.width,
            drawn.y + SIDE.y * drawn.height,
            SIDE.width * drawn.width,
            SIDE.height * drawn.height,
        );
        assert!((work.width - view.width).abs() < 1e-9, "{work:?}");
        assert!(work.x <= 1e-9 && work.y <= 1e-9 && work.y + work.height >= view.height - 1e-9);
        assert!(drawn.x < 0.0);
        assert_eq!(drawn_rect(SIDE, IMAGE, Size { width: 0.0, height: 600.0 }), None);
    }

    #[test]
    fn a_whole_work_is_the_centered_fill() {
        for view in [Size { width: 400.0, height: 400.0 }, Size { width: 1440.0, height: 900.0 }] {
            let fill = visible(IMAGE, view, &Placement::default()).expect("visible");
            close(shown(WHOLE, IMAGE, view), fill.contents);
            let rect = placement_rect(IMAGE, view, &Placement::default()).expect("rect");
            close(drawn_rect(WHOLE, IMAGE, view).expect("drawn"), rect);
        }
    }

    #[test]
    fn no_area_shows_the_work_and_draws_nothing() {
        let empty = rect(0.5, 0.0, 0.0, 1.0);
        close(shown(empty, IMAGE, Size { width: 400.0, height: 400.0 }), empty);
        close(shown(SIDE, IMAGE, Size { width: 400.0, height: 0.0 }), SIDE);
        assert_eq!(drawn_rect(empty, IMAGE, Size { width: 400.0, height: 400.0 }), None);
    }
}
