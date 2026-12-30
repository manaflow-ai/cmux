//! Compact open-addressing map keyed by 16-bit transport sequence numbers.
//!
//! Avoids per-lookup SipHash overhead on the per-datagram hot paths in
//! [`crate::cc::CongestionController`] and [`crate::loss::LossMeter`].
//! Uses Fibonacci multiplicative hashing (`(key * 0x9E37) >> shift`) so
//! sequential wrapping sequence numbers scatter uniformly with O(1) cluster
//! lengths, and backward-shift deletion so probe chains never accumulate tombstones.

const INITIAL_CAP: usize = 64;
const MAX_CAP: usize = 65_536;
/// Odd 16-bit golden-ratio multiplier (`round(2^16 / phi)`), bijective on `u16`.
const FIB_MUL: u16 = 0x9E37;

#[derive(Debug, Clone, Copy, Default)]
struct Slot<V> {
    val: V,
    key: u16,
    occupied: bool,
}

/// Open-addressing hash map for `u16` sequence numbers.
#[derive(Debug, Clone)]
pub(crate) struct SeqMap<V: Copy + Default> {
    slots: Vec<Slot<V>>,
    len: usize,
    shift: u32,
}

impl<V: Copy + Default> Default for SeqMap<V> {
    fn default() -> Self {
        Self::new()
    }
}

impl<V: Copy + Default> SeqMap<V> {
    pub(crate) fn new() -> Self {
        Self { slots: Vec::new(), len: 0, shift: 16 }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub(crate) fn clear(&mut self) {
        if self.len == 0 {
            return;
        }
        for slot in &mut self.slots {
            slot.occupied = false;
        }
        self.len = 0;
    }

    #[inline(always)]
    fn bucket(key: u16, shift: u32) -> usize {
        usize::from(key.wrapping_mul(FIB_MUL)) >> shift
    }

    #[inline(always)]
    fn find_slot(&self, key: u16) -> Option<usize> {
        let cap = self.slots.len();
        if self.len == 0 || cap == 0 {
            return None;
        }
        let mask = cap.wrapping_sub(1);
        let mut idx = Self::bucket(key, self.shift);
        for _ in 0..cap {
            let slot = self.slots.get(idx)?;
            if !slot.occupied {
                return None;
            }
            if slot.key == key {
                return Some(idx);
            }
            idx = idx.wrapping_add(1) & mask;
        }
        None
    }

    #[inline(always)]
    pub(crate) fn get(&self, key: u16) -> Option<&V> {
        let idx = self.find_slot(key)?;
        self.slots.get(idx).map(|s| &s.val)
    }

    #[inline(always)]
    pub(crate) fn get_mut(&mut self, key: u16) -> Option<&mut V> {
        let idx = self.find_slot(key)?;
        self.slots.get_mut(idx).map(|s| &mut s.val)
    }

    #[inline(always)]
    fn ensure_capacity(&mut self) {
        if self.slots.is_empty() {
            self.slots = vec![Slot::default(); INITIAL_CAP];
            self.shift = 16u32.wrapping_sub(INITIAL_CAP.trailing_zeros());
        } else if self.len.saturating_add(1).saturating_mul(2) > self.slots.len()
            && self.slots.len() < MAX_CAP
        {
            self.grow();
        }
    }

    #[inline(always)]
    pub(crate) fn insert(&mut self, key: u16, val: V) -> Option<V> {
        self.ensure_capacity();
        let cap = self.slots.len();
        let mask = cap.wrapping_sub(1);
        let mut idx = Self::bucket(key, self.shift);
        for _ in 0..cap {
            let slot = self.slots.get_mut(idx)?;
            if !slot.occupied {
                *slot = Slot { val, key, occupied: true };
                self.len = self.len.saturating_add(1);
                return None;
            }
            if slot.key == key {
                let prev = slot.val;
                slot.val = val;
                return Some(prev);
            }
            idx = idx.wrapping_add(1) & mask;
        }
        None
    }

    /// Inserts `val` if `key` is absent (returning `true`), else calls `on_existing`
    /// on the existing value in a single probe (returning `false`).
    #[inline(always)]
    pub(crate) fn insert_or_update(
        &mut self,
        key: u16,
        val: V,
        on_existing: impl FnOnce(&mut V),
    ) -> bool {
        self.ensure_capacity();
        let cap = self.slots.len();
        let mask = cap.wrapping_sub(1);
        let mut idx = Self::bucket(key, self.shift);
        for _ in 0..cap {
            let Some(slot) = self.slots.get_mut(idx) else {
                return false;
            };
            if !slot.occupied {
                *slot = Slot { val, key, occupied: true };
                self.len = self.len.saturating_add(1);
                return true;
            }
            if slot.key == key {
                on_existing(&mut slot.val);
                return false;
            }
            idx = idx.wrapping_add(1) & mask;
        }
        false
    }

    #[inline(always)]
    fn remove_at(&mut self, idx: usize) -> Option<V> {
        let cap = self.slots.len();
        let mask = cap.wrapping_sub(1);
        let shift = self.shift;
        let removed = self.slots.get(idx)?.val;
        let next_idx = idx.wrapping_add(1) & mask;
        if cap == MAX_CAP || self.slots.get(next_idx).is_none_or(|s| !s.occupied) {
            if let Some(slot) = self.slots.get_mut(idx) {
                slot.occupied = false;
            }
            self.len = self.len.saturating_sub(1);
            return Some(removed);
        }
        let mut hole = idx;
        let mut curr = next_idx;
        for _ in 0..cap {
            let Some(slot) = self.slots.get(curr).copied() else {
                break;
            };
            if !slot.occupied {
                break;
            }
            let ideal = Self::bucket(slot.key, shift);
            if (hole.wrapping_sub(ideal) & mask) < (curr.wrapping_sub(ideal) & mask) {
                if let Some(dst) = self.slots.get_mut(hole) {
                    *dst = slot;
                }
                hole = curr;
            }
            curr = curr.wrapping_add(1) & mask;
        }
        if let Some(dst) = self.slots.get_mut(hole) {
            dst.occupied = false;
        }
        self.len = self.len.saturating_sub(1);
        Some(removed)
    }

    #[inline(always)]
    pub(crate) fn remove(&mut self, key: u16) -> Option<V> {
        let idx = self.find_slot(key)?;
        self.remove_at(idx)
    }

    #[inline(always)]
    pub(crate) fn remove_if_eq(&mut self, key: u16, expected: V) -> bool
    where
        V: PartialEq,
    {
        let Some(idx) = self.find_slot(key) else {
            return false;
        };
        if self.slots.get(idx).is_some_and(|s| s.val == expected) {
            let _ = self.remove_at(idx);
            return true;
        }
        false
    }

    #[cold]
    fn grow(&mut self) {
        let new_cap = self.slots.len().saturating_mul(2).min(MAX_CAP);
        let new_shift = 16u32.wrapping_sub(new_cap.trailing_zeros());
        let mask = new_cap.wrapping_sub(1);
        let mut next = vec![Slot::default(); new_cap];
        for old in &self.slots {
            if !old.occupied {
                continue;
            }
            let mut idx = Self::bucket(old.key, new_shift);
            for _ in 0..new_cap {
                let Some(slot) = next.get_mut(idx) else {
                    break;
                };
                if !slot.occupied {
                    *slot = *old;
                    break;
                }
                idx = idx.wrapping_add(1) & mask;
            }
        }
        self.slots = next;
        self.shift = new_shift;
    }
}

#[cfg(test)]
#[path = "seq_map_tests.rs"]
mod tests;
