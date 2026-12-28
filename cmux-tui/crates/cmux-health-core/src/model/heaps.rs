//! Fast deterministic id hasher and intrusive 4-ary indexed min-heaps for deadlines and timed pages.

use super::{DeadlineEntry, Health, Siblings, TimedEntry, prune};
use crate::{Kind, policy};
use std::hash::{BuildHasher, Hasher};

pub(super) const ABSENT_POS: u32 = u32::MAX;

/// Fast deterministic non-cryptographic hasher for internal `id -> slot` lookups.
#[derive(Debug, Default, Clone, Copy)]
pub(super) struct FastBuildHasher;

impl BuildHasher for FastBuildHasher {
    type Hasher = FastHasher;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        FastHasher(0)
    }
}

pub(super) struct FastHasher(u64);

impl FastHasher {
    const K: u64 = 0x517c_c1b7_2722_0a95;

    #[inline]
    fn mix(&mut self, word: u64) {
        self.0 = (self.0.rotate_left(5) ^ word).wrapping_mul(Self::K);
    }
}

impl Hasher for FastHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let (chunks, rem) = bytes.as_chunks::<8>();
        for &chunk in chunks {
            self.mix(u64::from_ne_bytes(chunk));
        }
        if !rem.is_empty() {
            let mut tail = 0u64;
            for &b in rem {
                tail = tail.wrapping_shl(8) | u64::from(b);
            }
            self.mix(tail);
        }
        self.mix(u64::try_from(bytes.len()).unwrap_or(u64::MAX));
    }
}

#[inline]
pub(super) fn deadline_less(a: DeadlineEntry, b: DeadlineEntry) -> bool {
    a.0 < b.0 || (a.0 == b.0 && a.1 < b.1)
}

#[inline]
pub(super) fn pos_to_u32(pos: usize) -> u32 {
    u32::try_from(pos).unwrap_or(ABSENT_POS)
}

#[inline]
pub(super) fn pos_from_u32(pos: u32) -> Option<usize> {
    if pos == ABSENT_POS { None } else { usize::try_from(pos).ok() }
}

impl Health {
    // --- 4-ary indexed deadline min-heap with hole-sifting (L1-resident `heap_pos`) ---

    pub(super) fn heap_sift_up(&mut self, mut pos: usize) {
        let Some(&item) = self.heap.get(pos) else { return };
        let mut moved = false;
        while pos > 0 {
            let parent = pos.saturating_sub(1) / 4;
            let Some(&par) = self.heap.get(parent) else { break };
            if !deadline_less(item, par) {
                break;
            }
            if let Some(dst) = self.heap.get_mut(pos) {
                *dst = par;
            }
            if let Some(hp) = self.heap_pos.get_mut(par.2) {
                *hp = pos_to_u32(pos);
            }
            pos = parent;
            moved = true;
        }
        if moved {
            if let Some(dst) = self.heap.get_mut(pos) {
                *dst = item;
            }
            if let Some(hp) = self.heap_pos.get_mut(item.2) {
                *hp = pos_to_u32(pos);
            }
        }
    }

    pub(super) fn heap_sift_down(&mut self, mut pos: usize) {
        let len = self.heap.len();
        let Some(&item) = self.heap.get(pos) else { return };
        let mut moved = false;
        loop {
            let first = pos.saturating_mul(4).saturating_add(1);
            if first >= len {
                break;
            }
            let end = first.saturating_add(4).min(len);
            let Some(children) = self.heap.get(first..end) else { break };
            let Some(&first_child) = children.first() else { break };
            let mut best_entry = first_child;
            let mut best_idx = first;
            for (off, &cand) in children.iter().enumerate().skip(1) {
                if deadline_less(cand, best_entry) {
                    best_entry = cand;
                    best_idx = first.saturating_add(off);
                }
            }
            if !deadline_less(best_entry, item) {
                break;
            }
            if let Some(dst) = self.heap.get_mut(pos) {
                *dst = best_entry;
            }
            if let Some(hp) = self.heap_pos.get_mut(best_entry.2) {
                *hp = pos_to_u32(pos);
            }
            pos = best_idx;
            moved = true;
        }
        if moved {
            if let Some(dst) = self.heap.get_mut(pos) {
                *dst = item;
            }
            if let Some(hp) = self.heap_pos.get_mut(item.2) {
                *hp = pos_to_u32(pos);
            }
        }
    }

    pub(super) fn heap_remove_at(&mut self, pos: usize) -> Option<DeadlineEntry> {
        let last_idx = self.heap.len().checked_sub(1)?;
        if pos > last_idx {
            return None;
        }
        let last = self.heap.pop()?;
        if pos == last_idx {
            self.set_heap_pos(last.2, ABSENT_POS);
            return Some(last);
        }
        let removed = *self.heap.get(pos)?;
        self.set_heap_pos(removed.2, ABSENT_POS);
        if let Some(dst) = self.heap.get_mut(pos) {
            *dst = last;
        }
        self.set_heap_pos(last.2, pos_to_u32(pos));
        if deadline_less(last, removed) {
            self.heap_sift_up(pos);
        } else {
            self.heap_sift_down(pos);
        }
        Some(removed)
    }

    // --- 4-ary indexed timed-page min-heap with hole-sifting (L1-resident `timed_pos`) ---

    pub(super) fn timed_sift_up(&mut self, mut pos: usize) {
        let Some(&item) = self.timed.get(pos) else { return };
        let mut moved = false;
        while pos > 0 {
            let parent = pos.saturating_sub(1) / 4;
            let Some(&par) = self.timed.get(parent) else { break };
            if item >= par {
                break;
            }
            if let Some(dst) = self.timed.get_mut(pos) {
                *dst = par;
            }
            if let Some(tp) = self.timed_pos.get_mut(par.1) {
                *tp = pos_to_u32(pos);
            }
            pos = parent;
            moved = true;
        }
        if moved {
            if let Some(dst) = self.timed.get_mut(pos) {
                *dst = item;
            }
            if let Some(tp) = self.timed_pos.get_mut(item.1) {
                *tp = pos_to_u32(pos);
            }
        }
    }

    pub(super) fn timed_sift_down(&mut self, mut pos: usize) {
        let len = self.timed.len();
        let Some(&item) = self.timed.get(pos) else { return };
        let mut moved = false;
        loop {
            let first = pos.saturating_mul(4).saturating_add(1);
            if first >= len {
                break;
            }
            let end = first.saturating_add(4).min(len);
            let Some(children) = self.timed.get(first..end) else { break };
            let Some(&first_child) = children.first() else { break };
            let mut best_entry = first_child;
            let mut best_idx = first;
            for (off, &cand) in children.iter().enumerate().skip(1) {
                if cand < best_entry {
                    best_entry = cand;
                    best_idx = first.saturating_add(off);
                }
            }
            if best_entry >= item {
                break;
            }
            if let Some(dst) = self.timed.get_mut(pos) {
                *dst = best_entry;
            }
            if let Some(tp) = self.timed_pos.get_mut(best_entry.1) {
                *tp = pos_to_u32(pos);
            }
            pos = best_idx;
            moved = true;
        }
        if moved {
            if let Some(dst) = self.timed.get_mut(pos) {
                *dst = item;
            }
            if let Some(tp) = self.timed_pos.get_mut(item.1) {
                *tp = pos_to_u32(pos);
            }
        }
    }

    pub(super) fn timed_remove_at(&mut self, pos: usize) -> Option<TimedEntry> {
        let last_idx = self.timed.len().checked_sub(1)?;
        if pos > last_idx {
            return None;
        }
        let last = self.timed.pop()?;
        if pos == last_idx {
            self.set_timed_pos(last.1, ABSENT_POS);
            return Some(last);
        }
        let removed = *self.timed.get(pos)?;
        self.set_timed_pos(removed.1, ABSENT_POS);
        if let Some(dst) = self.timed.get_mut(pos) {
            *dst = last;
        }
        self.set_timed_pos(last.1, pos_to_u32(pos));
        if last < removed {
            self.timed_sift_up(pos);
        } else {
            self.timed_sift_down(pos);
        }
        Some(removed)
    }

    /// Keeps `slot` in [`Self::timed`] while it is a timed page, then reads its siblings: the
    /// oldest timed page and the oldest other than it in O(1).
    pub(super) fn time_page(&mut self, slot: usize, now: u64) -> Siblings {
        let Some((kind, old_beat, new_beat)) =
            self.slots.get_mut(slot).and_then(Option::as_mut).map(|part| {
                let s = &part.signals;
                let timed = part.kind == Kind::Page && part.visible && !s.resting && !s.crashed;
                let next = s.last_beat.filter(|_| timed);
                let prev = part.timed_beat;
                if prev != next {
                    part.timed_beat = next;
                }
                (part.kind, prev, next)
            })
        else {
            return Siblings::default();
        };
        if old_beat != new_beat {
            let old_pos = self.timed_pos.get(slot).copied().and_then(pos_from_u32);
            match (old_pos, new_beat) {
                (Some(pos), Some(beat)) => {
                    if let Some(entry) = self.timed.get_mut(pos) {
                        let prev = *entry;
                        let next = (beat, slot);
                        *entry = next;
                        if next < prev {
                            self.timed_sift_up(pos);
                        } else {
                            self.timed_sift_down(pos);
                        }
                    }
                }
                (None, Some(beat)) => {
                    let pos = self.timed.len();
                    self.set_timed_pos(slot, pos_to_u32(pos));
                    self.timed.push((beat, slot));
                    self.timed_sift_up(pos);
                }
                (Some(pos), None) => {
                    let _ = self.timed_remove_at(pos);
                }
                (None, None) => {}
            }
        }
        if kind != Kind::Page {
            return Siblings::default();
        }
        let oldest = self.timed.first().copied();
        let other_beat = match oldest {
            Some((_, first)) if first == slot => {
                // In a 4-ary min-heap, the minimum element excluding index 0 is among indices 1..=4.
                let end = self.timed.len().min(5);
                self.timed
                    .get(1..end)
                    .and_then(|children| children.iter().copied().min())
                    .map(|(b, _)| b)
            }
            other => other.map(|(beat, _)| beat),
        };
        if !self.renderer_restarts.is_empty() {
            prune(&mut self.renderer_restarts, policy::REPAIR_WINDOW_MS, now);
        }
        let restarts = &self.renderer_restarts;
        Siblings {
            oldest,
            other_beat,
            restarted_at: restarts.back().copied(),
            restarts: u32::try_from(restarts.len()).unwrap_or(u32::MAX),
            restarts_free_at: restarts
                .front()
                .map(|&at| at.saturating_add(policy::REPAIR_WINDOW_MS)),
        }
    }

    pub(super) fn set_deadline(&mut self, slot: usize, deadline: Option<u64>) {
        let Some(part) = self.part(slot) else { return };
        if part.deadline == deadline {
            return;
        }
        part.deadline = deadline;
        let existing_pos = self.heap_pos.get(slot).copied().and_then(pos_from_u32);
        match (existing_pos, deadline) {
            (Some(pos), Some(at)) => {
                self.generation = self.generation.saturating_add(1);
                let gen_id = self.generation;
                if let Some(entry) = self.heap.get_mut(pos) {
                    let prev = *entry;
                    let next = (at, gen_id, slot);
                    *entry = next;
                    if deadline_less(next, prev) {
                        self.heap_sift_up(pos);
                    } else {
                        self.heap_sift_down(pos);
                    }
                }
            }
            (None, Some(at)) => {
                self.generation = self.generation.saturating_add(1);
                let gen_id = self.generation;
                let pos = self.heap.len();
                self.set_heap_pos(slot, pos_to_u32(pos));
                self.armed = self.armed.saturating_add(1);
                self.heap.push((at, gen_id, slot));
                self.heap_sift_up(pos);
            }
            (Some(pos), None) => {
                self.armed = self.armed.saturating_sub(1);
                let _ = self.heap_remove_at(pos);
            }
            (None, None) => {}
        }
    }

    /// Moves every silence clock forward by `late` (never past `now`): the time the observer stalled
    /// is not charged to the parts it watches.
    pub(super) fn forgive(&mut self, late: u64, now: u64) {
        let shift = |t: &mut Option<u64>| {
            if let Some(at) = t {
                *at = at.saturating_add(late).min(now);
            }
        };
        self.observer_stalls = self.observer_stalls.saturating_add(1);
        self.timed.clear();
        for (slot, part) in self.slots.iter_mut().enumerate() {
            let Some(part) = part.as_mut() else { continue };
            let s = &mut part.signals;
            shift(&mut s.last_beat);
            shift(&mut s.input_since);
            shift(&mut s.loading_since);
            shift(&mut s.unresponsive_since);
            shift(&mut s.roster_since);
            s.last_progress = s.last_progress.saturating_add(late).min(now);
            shift(&mut part.timed_beat);
            if let Some(beat) = part.timed_beat {
                let pos = self.timed.len();
                if let Some(tp) = self.timed_pos.get_mut(slot) {
                    *tp = pos_to_u32(pos);
                }
                self.timed.push((beat, slot));
            } else if let Some(tp) = self.timed_pos.get_mut(slot) {
                *tp = ABSENT_POS;
            }
        }
        // Bottom-up Floyd heapify on the 4-ary heap in O(n) with zero allocations.
        let mut i = self.timed.len().saturating_add(2) / 4;
        while i > 0 {
            i = i.saturating_sub(1);
            self.timed_sift_down(i);
        }
    }
}
