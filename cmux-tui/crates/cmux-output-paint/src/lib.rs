//! Mac output to phone paint, timed on the Mac's clock only (ask-0e9bbe35bb: "the scroll occurs
//! on mac, then it delays on my actual iphone display").
//!
//! The Mac numbers every output byte it sends a viewer: byte `n` of the attach's output stream,
//! counted from the attach. [`SendStamps`] keeps, for the last [`RING`] output events, the offset
//! each one ends at and when it went out (the Mac's clock, microseconds). The viewer says, for
//! each frame it presented, how many of those bytes its terminal had parsed by then (its
//! *painted-through* offset) and how long before it sent the report that frame was (a duration
//! on the viewer's own monotonic clock: no clock sync). The Mac places each frame on its own
//! clock as `report received - age`, and [`window`] gives every output event the first frame
//! that painted all of it: `that frame - sent`.
//!
//! That time still holds the report's own trip back to the Mac, so a window has two columns:
//! [`Window::raw`] (send to paint, plus the uplink) and [`Window::less_half_rtt`] (minus half
//! the link's round trip: the phone's share). Their difference is the link.
//!
//! Bounded: a ring holds at most [`RING`] events (older ones fall off and the window says
//! [`Window::partial`]); a window walks its stamps and paints once, in order.

use std::borrow::Cow;
use std::collections::VecDeque;

/// Most output events one viewer's ring keeps.
pub const RING: usize = 4096;

/// One output event: the stream offset it ends at and when it was sent (µs, the Mac's clock).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stamp {
    pub end: u64,
    pub at_us: u64,
}

/// When each of a viewer's last [`RING`] output events was sent.
#[derive(Debug, Clone)]
pub struct SendStamps {
    ring: VecDeque<Stamp>,
    cap: usize,
    offset: u64,
    dropped_through: u64,
}

impl Default for SendStamps {
    fn default() -> Self {
        Self::new(RING)
    }
}

impl SendStamps {
    /// A ring of at most `cap` events (at least one).
    pub fn new(cap: usize) -> Self {
        let cap = cap.max(1);
        Self { ring: VecDeque::with_capacity(cap.min(RING)), cap, offset: 0, dropped_through: 0 }
    }

    /// `bytes` of output went out at `at_us`. An empty event is not one.
    pub fn sent(&mut self, bytes: u64, at_us: u64) {
        if bytes == 0 {
            return;
        }
        self.offset = self.offset.saturating_add(bytes);
        if self.ring.len() == self.cap
            && let Some(dropped) = self.ring.pop_front()
        {
            self.dropped_through = dropped.end;
        }
        self.ring.push_back(Stamp { end: self.offset, at_us });
    }

    /// Bytes sent so far: the offset the next event starts at.
    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// The offset the oldest kept event starts at: everything from there on is stamped (the
    /// end of the last event that fell off the ring; 0 when none did).
    pub fn first_kept(&self) -> u64 {
        self.dropped_through
    }

    pub fn len(&self) -> usize {
        self.ring.len()
    }

    pub fn is_empty(&self) -> bool {
        self.ring.is_empty()
    }

    pub fn stamps(&self) -> impl Iterator<Item = &Stamp> {
        self.ring.iter()
    }
}

/// Exact saturating truncation of `f64` to `u64` via IEEE-754 bit fields, matching Rust's
/// saturating `v as u64` semantics (including `+inf -> u64::MAX`, `NaN / <= 0.0 -> 0`) without
/// triggering `clippy::cast_possible_truncation`.
#[inline]
fn f64_trunc_to_u64(v: f64) -> u64 {
    if v.is_nan() || v <= 0.0 {
        return 0;
    }
    if v.is_infinite() {
        return u64::MAX;
    }
    let bits = v.to_bits();
    let exp_biased = (bits >> 52) & 0x7ff;
    if exp_biased < 1023 {
        return 0;
    }
    let exp = exp_biased.saturating_sub(1023);
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    if exp >= 52 {
        mantissa << exp.saturating_sub(52)
    } else {
        mantissa >> 52u64.saturating_sub(exp)
    }
}

/// One presented frame: the output it had parsed, and when it was on screen (µs, the Mac's clock).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Paint {
    pub through: u64,
    pub at_us: u64,
}

impl Paint {
    /// A frame the viewer reported `age_ms` before its report reached the Mac at `received_us`.
    pub fn reported(through: u64, age_ms: f64, received_us: u64) -> Self {
        let age_us =
            if age_ms.is_finite() && age_ms > 0.0 { f64_trunc_to_u64(age_ms * 1000.0) } else { 0 };
        Self { through, at_us: received_us.saturating_sub(age_us) }
    }
}

/// p50/p95/max of one column (ms, 0.01 ms steps).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Column {
    /// Output events timed.
    pub events: usize,
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub max_ms: f64,
}

/// One window's output-to-paint.
#[derive(Debug, Clone, PartialEq)]
pub struct Window {
    /// Sent to painted, as the Mac sees it (the report's trip back included).
    pub raw: Column,
    /// The same, less half the link's round trip, when the window knows it.
    pub less_half_rtt: Option<Column>,
    /// Some of the window's output fell off the ring before the report came: those events
    /// are not in it.
    pub partial: bool,
    /// Frames that said they had parsed more than the Mac sent (a stream the two sides count
    /// differently): taken as painted through what was sent.
    pub ahead: usize,
}

#[inline]
fn round_hundredths(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

#[inline]
fn percentile_index(len: usize, p: f64) -> usize {
    let rank_u64 = f64_trunc_to_u64((p * len as f64).ceil());
    let rank = usize::try_from(rank_u64).unwrap_or(usize::MAX);
    rank.clamp(1, len).saturating_sub(1)
}

/// Computes `(p50_ms, p95_ms, max_ms)` in O(N) in-place using Quickselect on raw microsecond
/// latencies, avoiding full O(N log N) sorting and intermediate `f64` buffers.
fn select_raw_ms(latencies_us: &mut [u64]) -> (f64, f64, f64) {
    let len = latencies_us.len();
    let idx50 = percentile_index(len, 0.5);
    let idx95 = percentile_index(len, 0.95);

    let (before95, p95_ref, after95) = latencies_us.select_nth_unstable(idx95);
    let p95_us = *p95_ref;
    let max_us = after95.iter().copied().max().map_or(p95_us, |m| m.max(p95_us));
    let p50_us = if idx50 == idx95 {
        p95_us
    } else {
        let (_, p50_ref, _) = before95.select_nth_unstable(idx50);
        *p50_ref
    };

    (p50_us as f64 / 1000.0, p95_us as f64 / 1000.0, max_us as f64 / 1000.0)
}

/// Every output event painted within `paints` (any order), timed from `stamps`: the first
/// frame whose painted-through offset covers the whole event, less when it was sent. Events
/// the first frame already held were painted before the window, so they are not counted.
/// `half_rtt_ms` fills [`Window::less_half_rtt`]. `None` when no event was painted in it.
pub fn window(stamps: &SendStamps, paints: &[Paint], half_rtt_ms: Option<f64>) -> Option<Window> {
    let paints: Cow<'_, [Paint]> = if paints.is_sorted_by_key(|paint| paint.at_us) {
        Cow::Borrowed(paints)
    } else {
        let mut sorted = paints.to_vec();
        sorted.sort_by_key(|paint| paint.at_us);
        Cow::Owned(sorted)
    };
    let (first, rest) = paints.split_first()?;
    let sent = stamps.offset();
    let mut ahead = 0usize;
    let mut clamp = |through: u64| {
        if through > sent {
            ahead = ahead.saturating_add(1);
            sent
        } else {
            through
        }
    };
    let base = clamp(first.through);
    let partial = stamps.first_kept() > base;
    let mut through = base;
    // `stamps.ring` has monotonically non-decreasing `end`, so binary search jumps directly to
    // the first stamp not already covered by `base`.
    let start = stamps.ring.partition_point(|stamp| stamp.end <= base);
    let max_through = rest.iter().fold(base, |acc, paint| acc.max(paint.through)).min(sent);
    let end = stamps.ring.partition_point(|stamp| stamp.end <= max_through).max(start);
    let expected = end.saturating_sub(start);
    if expected == 0 {
        return None;
    }
    let mut iter = stamps.ring.range(start..end).peekable();
    let mut latencies_us: Vec<u64> = Vec::with_capacity(expected);
    for paint in rest {
        through = through.max(clamp(paint.through));
        while let Some(stamp) = iter.next_if(|stamp| stamp.end <= through) {
            latencies_us.push(paint.at_us.saturating_sub(stamp.at_us));
        }
    }
    if latencies_us.is_empty() {
        return None;
    }
    let events = latencies_us.len();
    let (p50_raw, p95_raw, max_raw) = select_raw_ms(&mut latencies_us);
    let raw = Column {
        events,
        p50_ms: round_hundredths(p50_raw),
        p95_ms: round_hundredths(p95_raw),
        max_ms: round_hundredths(max_raw),
    };
    // `x -> (x - half).max(0.0)` is monotonically non-decreasing for finite `half >= 0.0`, so the
    // order statistics transform directly in O(1) without cloning or re-sorting `latencies_us`.
    let less_half_rtt =
        half_rtt_ms.filter(|half| half.is_finite() && *half >= 0.0).map(|half| Column {
            events,
            p50_ms: round_hundredths((p50_raw - half).max(0.0)),
            p95_ms: round_hundredths((p95_raw - half).max(0.0)),
            max_ms: round_hundredths((max_raw - half).max(0.0)),
        });
    Some(Window { raw, less_half_rtt, partial, ahead })
}

/// Nearest-rank percentile of sorted values (as `phone_frames.rs` and the phone).
pub fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = percentile_index(sorted.len(), p);
    sorted.get(idx).copied().unwrap_or(0.0)
}

/// The decoded length of a base64 string's `len` characters ending in `padding` `=`s.
pub fn base64_decoded_len(len: usize, padding: usize) -> u64 {
    ((len / 4).saturating_mul(3)).saturating_sub(padding.min(2)) as u64
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
