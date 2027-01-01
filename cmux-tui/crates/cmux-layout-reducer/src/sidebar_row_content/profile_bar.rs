//! The profile bar's pure rules (moved from Swift `ProfileBarLogic` and `ProfileSwipeTracker`,
//! `ProfileBarLogic.swift`): stepping, the strip of spaces, the hover chip, drag reorder and the
//! two-finger swipe.

use serde::{Deserialize, Serialize};

/// The index `delta` steps from `current` in `count` spaces, clamped at the ends (`step`).
/// With no current space, Next enters at the first and Previous at the last. Nil when nothing
/// changes.
pub fn step(current: Option<usize>, delta: i64, count: usize) -> Option<usize> {
    if count == 0 || delta == 0 {
        return None;
    }
    let last = i64::try_from(count.saturating_sub(1)).ok()?;
    let target = match current.filter(|c| *c < count) {
        None if delta > 0 => (delta.saturating_sub(1)).min(last),
        None => ((last.saturating_add(1)).saturating_add(delta)).max(0),
        Some(index) => {
            let index = i64::try_from(index).ok()?;
            let target = (index.saturating_add(delta)).clamp(0, last);
            if target == index {
                return None;
            }
            target
        }
    };
    usize::try_from(target).ok()
}

/// A slot's leading x and width.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Slot {
    pub x: f64,
    pub width: f64,
}

/// Where each space and the "+" sit (`SpaceStrip`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Strip {
    pub slots: Vec<Slot>,
    pub plus: Slot,
    pub compact: bool,
    pub scrolled: bool,
}

/// `strip`'s inputs.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StripRequest {
    pub count: usize,
    #[serde(default)]
    pub active: Option<usize>,
    pub width: f64,
    pub center: f64,
    #[serde(default)]
    pub min_leading: f64,
    pub slot: f64,
    pub plus: f64,
    pub full_minimum: f64,
    pub compact_minimum: f64,
    #[serde(default)]
    pub plus_rides_content: bool,
}

/// The strip of spaces in the bar (`strip`).
#[allow(clippy::cast_precision_loss)]
pub fn strip(r: &StripRequest) -> Strip {
    let plus_x = r.min_leading.max(r.width - r.plus);
    if r.count == 0 {
        return Strip {
            slots: Vec::new(),
            plus: Slot { x: plus_x, width: r.plus },
            compact: false,
            scrolled: false,
        };
    }
    let count = r.count as f64;
    let room = (plus_x - r.min_leading).max(0.0);
    let active = r.active.filter(|a| *a < r.count);
    let mut widths = vec![r.slot; r.count];
    let mut compact = false;
    if count * r.slot > room {
        let even = room / count;
        if even >= r.full_minimum {
            widths = vec![even; r.count];
        } else if let Some(active) = active
            && r.count > 1
        {
            // fleet-only-ok: a layout result (slots too narrow, so the bar packs around the active one), not a setting; ported from the Swift profile bar.
            compact = true;
            let rest = r.compact_minimum.max((room - r.slot) / (count - 1.0));
            widths = (0..r.count).map(|i| if i == active { r.slot } else { rest }).collect();
        } else {
            widths = vec![r.compact_minimum.max(even); r.count];
            compact = even < r.full_minimum;
        }
    }
    let total: f64 = widths.iter().sum();
    let scrolled = total > room + 0.5;
    let mut start = r.min_leading.max((r.center - total / 2.0).min(plus_x - total));
    if scrolled && let Some(active) = active {
        let active_end = r.min_leading + widths.iter().take(active.saturating_add(1)).sum::<f64>();
        start = r.min_leading - (active_end - plus_x).max(0.0);
    }
    let mut x = start;
    let slots = widths
        .iter()
        .map(|width| {
            let slot = Slot { x, width: *width };
            x += width;
            slot
        })
        .collect();
    let plus = Slot { x: if r.plus_rides_content { x } else { x.min(plus_x) }, width: r.plus };
    Strip { slots, plus, compact, scrolled }
}

/// A rectangle.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// A space's hover background: its slot inset, at most as tall as wide, centred (`chipRect`).
pub fn chip_rect(slot: Rect, inset: f64) -> Rect {
    let width = (slot.width - inset * 2.0).max(0.0);
    let height = width.min((slot.height - inset * 2.0).max(0.0));
    Rect {
        x: slot.x + slot.width / 2.0 - width / 2.0,
        y: slot.y + slot.height / 2.0 - height / 2.0,
        width,
        height,
    }
}

/// The position a dot dragged from `from` takes with its centre at `x` (`dropPosition`).
pub fn drop_position(from: i64, x: f64, centers: &[f64]) -> i64 {
    // `centers` split around the dragged dot, none when `from` names no dot.
    let Some((before, [_, after @ ..])) =
        usize::try_from(from).ok().and_then(|index| centers.split_at_checked(index))
    else {
        return from;
    };
    let left = before.iter().filter(|c| x <= **c).count();
    let right = after.iter().filter(|c| x >= **c).count();
    (from.saturating_sub(i64::try_from(left).unwrap_or(0)))
        .saturating_add(i64::try_from(right).unwrap_or(0))
}

/// The `move-profile` insertion index that puts `from` at `to` (`moveInsertion`).
pub fn move_insertion(from: i64, to: i64, count: i64, allows_stay: bool) -> Option<i64> {
    let range = 0..count;
    if !range.contains(&from) || !range.contains(&to) || (!allows_stay && to == from) {
        return None;
    }
    Some(if to > from { to.saturating_add(1) } else { to })
}

/// Where a dot from `from` lands after insertion at `index`; nil when it stays (`finalIndex`).
pub fn final_index(from: i64, index: i64, count: i64) -> Option<i64> {
    let target = if index > from { index.saturating_sub(1) } else { index };
    let clamped = target.max(0).min((count.saturating_sub(1)).max(0));
    (clamped != from).then_some(clamped)
}

/// A scroll event's phase (`ProfileSwipeTracker.Phase`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Began,
    Changed,
    Ended,
    Momentum,
}

/// One two-finger swipe so far (`ProfileSwipeTracker`'s state).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Swipe {
    #[serde(default)]
    pub dx: f64,
    #[serde(default)]
    pub dy: f64,
    #[serde(default)]
    pub fired: bool,
    #[serde(default)]
    pub active: bool,
}

impl Swipe {
    /// The travel, in points, before a gesture's direction is decided: past the first events, whose deltas are
    /// small and often more up or down than the fingers mean.
    pub const DECIDE: f64 = 6.0;

    /// The gesture so far is horizontal (`isHorizontal`): more sideways than up or down. A 2:1 rule over 4 points
    /// took many sideways swipes that started a little diagonal as a vertical scroll for the whole gesture, so
    /// the spaces did not move (Lucas 2026-12-05: "a sensitivity issue with horizontal scrolling").
    pub fn is_horizontal(&self) -> bool {
        self.active && self.dx.abs() > self.dy.abs() && self.dx.abs() > Self::DECIDE
    }

    /// The gesture so far can no longer turn horizontal (`isVertical`): at least as much up or down as sideways.
    pub fn is_vertical(&self) -> bool {
        self.active && self.dy.abs() >= self.dx.abs() && self.dy.abs() > Self::DECIDE
    }

    /// Feeds one scroll event: -1 (previous) or 1 (next) once per qualifying gesture (`feed`).
    pub fn feed(&mut self, dx: f64, dy: f64, phase: Phase, threshold: f64) -> Option<i64> {
        match phase {
            Phase::Began => *self = Swipe { dx, dy, fired: false, active: true },
            Phase::Changed => {
                if !self.active {
                    return None;
                }
                self.dx += dx;
                self.dy += dy;
            }
            Phase::Ended | Phase::Momentum => {
                self.active = false;
                return None;
            }
        }
        if self.fired || self.dx.abs() < threshold || self.dx.abs() <= self.dy.abs() * 2.0 {
            return None;
        }
        self.fired = true;
        Some(if self.dx > 0.0 { -1 } else { 1 })
    }
}
