//! The tab strip's in-strip drag rules, ported from the app's `TabStripView+Drag`
//! (step A of the Swift-to-Rust move in RFD why-swift; the Swift stays until the
//! app-ffi re-pin, then goes). Pure geometry and ordering: no I/O.
//!
//! - [`past_tear_off`]: whether the pointer is far enough past the strip to hand the drag off.
//! - [`trailing_limit`]: the content x a dragged tab's trailing edge may reach.
//! - [`held_index`]: Chrome's reorder threshold, which keeps the index until the pointer has moved.
//! - [`autoscroll_speed`]: the strip's scroll speed while a dragged tab sits in an edge fade.
//! - [`reordered_ids`]: the order a released drag settles into.

/// Whether `(x, y)` (strip coordinates) is more than `distance` past the strip
/// (`width` by `height`) on any side: above, below, or sideways past its ends.
pub fn past_tear_off(x: f64, y: f64, width: f64, height: f64, distance: f64) -> bool {
    y < -distance || y > height + distance || x < -distance || x > width + distance
}

/// The content x a dragged tab's trailing edge may reach. A pinned tab stays in
/// its band (`region_end`); an unpinned one follows the pointer to the end of
/// the visible strip (`viewport_end`, in content x), not only to the end of the others.
pub fn trailing_limit(is_pinned: bool, region_end: f64, viewport_end: f64) -> f64 {
    if is_pinned { region_end } else { region_end.max(viewport_end) }
}

/// The index a drag takes once Chrome's reorder threshold is applied: a reorder
/// waits until the pointer moved more than `threshold` (that of the tab being
/// passed) since the last one. `passed_width` is the width of the tab passed,
/// given the others' widths in display order: moving right it is the tab just
/// left of the target index among the others, moving left the one at it.
/// A move into another group, or a drag with no other tab, is never held.
#[allow(clippy::too_many_arguments)]
pub fn held_index(
    index: usize,
    current_index: usize,
    group_changed: bool,
    other_widths: &[f64],
    dragged_width: f64,
    content_x: f64,
    last_move_x: f64,
    threshold_of: impl Fn(f64) -> f64,
) -> usize {
    if index == current_index || group_changed || other_widths.is_empty() {
        return index;
    }
    let passed_index = if index > current_index { index - 1 } else { index };
    let last = other_widths.len() - 1;
    let passed = other_widths.get(passed_index.min(last)).copied().unwrap_or(dragged_width);
    if (content_x - last_move_x).abs() <= threshold_of(passed) { current_index } else { index }
}

/// The scroll speed (content points per second, negative leftward) for a pointer
/// at `local` (clamped to the pinned band's end `band`) while it is within `edge`
/// of either end of a `viewport_width` strip; 0 when it is in neither fade.
pub fn autoscroll_speed(local: f64, band: f64, edge: f64, viewport_width: f64, gain: f64) -> f64 {
    let local = local.max(band);
    let mut speed = 0.0;
    if local < band + edge {
        speed = -(band + edge - local) * gain;
    }
    if local > viewport_width - edge {
        speed = (local - (viewport_width - edge)) * gain;
    }
    speed
}

/// The order a released drag settles into: `id` taken out of `ids` and put back
/// at `index` (clamped to the others' end). `ids` unchanged when `id` is not in it.
pub fn reordered_ids(ids: &[String], id: &str, index: i64) -> Vec<String> {
    if !ids.iter().any(|other| other == id) {
        return ids.to_vec();
    }
    let mut others: Vec<String> =
        ids.iter().filter(|other| other.as_str() != id).cloned().collect();
    let at = usize::try_from(index.max(0)).unwrap_or(0).min(others.len());
    others.insert(at, id.to_string());
    others
}

#[cfg(test)]
#[path = "tab_strip_drag_tests.rs"]
mod tests;
