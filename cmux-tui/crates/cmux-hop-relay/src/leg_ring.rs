//! Bounded O(1) data structures for [`crate::leg::HopLeg`].
//!
//! Replaces per-packet `BTreeMap` allocations, unbounded `latest` growth, and
//! byte-at-a-time parity XOR with fixed-size inline rings, buffer recycling,
//! word-wide XOR, and a two-generation bounded class-1 map.

use std::collections::{HashMap, HashSet, VecDeque};
use std::time::Duration;

use tokio::time::Instant;

use crate::leg::{DEDUP_WINDOW, T_PARITY, seq_lt};
use crate::wire::MAGIC;

/// Power-of-two bitset size strictly larger than `DEDUP_WINDOW + 1` (1025) so
/// `[highest - DEDUP_WINDOW, highest]` never collides with `highest`.
const SEEN_BITS: usize = 2048;
const SEEN_WORDS: usize = SEEN_BITS / 64;
const SEEN_MASK: usize = SEEN_BITS - 1;

/// Power-of-two direct-mapped ring size for recent DATA datagrams kept for FEC.
pub(crate) const RECENT_SEQS: usize = 256;
const RECENT_MASK: usize = RECENT_SEQS - 1;

/// Fixed 9-byte PARITY header: `[MAGIC, T_PARITY, first(4), count(1), len_xor(2)]`.
const PARITY_HEADER_LEN: usize = 9;

/// Bounded recycled `Vec<u8>` pool for expired `Sent` datagrams.
const MAX_FREE_BUFS: usize = 32;
const MAX_RECYCLED_CAP: usize = 4096;

/// Soft cap at which [`LatestMap`] prunes expired (non-live) class-1 keys.
pub(crate) const LATEST_SOFT_CAP: usize = 8_192;
/// Hard ceiling for [`LatestMap`] under adversarial single-window bursts.
pub(crate) const LATEST_HARD_CAP: usize = 65_536;
/// Target size after a hard-cap batch eviction (25% headroom -> O(1) amortized work per insert).
pub(crate) const LATEST_HARD_TARGET: usize = LATEST_HARD_CAP - LATEST_HARD_CAP / 4;
/// Retention horizon for inactive class-1 keys before eviction.
pub(crate) const LATEST_TTL: Duration = Duration::from_secs(60);

/// Inline 2048-bit sliding dedup window (256 bytes, zero heap allocations, wraparound-safe).
pub(crate) struct SeenWindow {
    bits: [u64; SEEN_WORDS],
}

impl SeenWindow {
    pub(crate) const fn new() -> Self {
        Self { bits: [0; SEEN_WORDS] }
    }

    #[inline]
    pub(crate) fn contains(&self, seq: u32) -> bool {
        let idx = (seq as usize) & SEEN_MASK;
        self.bits.get(idx >> 6).is_some_and(|&w| (w & (1_u64 << (idx & 63))) != 0)
    }

    #[inline]
    pub(crate) fn insert(&mut self, seq: u32) {
        let idx = (seq as usize) & SEEN_MASK;
        if let Some(w) = self.bits.get_mut(idx >> 6) {
            *w |= 1_u64 << (idx & 63);
        }
    }

    #[inline]
    fn clear_bit(&mut self, seq: u32) {
        let idx = (seq as usize) & SEEN_MASK;
        if let Some(w) = self.bits.get_mut(idx >> 6) {
            *w &= !(1_u64 << (idx & 63));
        }
    }

    /// Clears newly entered slots when `highest` advances from `old_highest` to `new_highest`.
    #[inline]
    pub(crate) fn advance(&mut self, old_highest: u32, new_highest: u32) {
        let delta = new_highest.wrapping_sub(old_highest);
        if delta > DEDUP_WINDOW {
            self.bits.fill(0);
            return;
        }
        if delta == 1 {
            self.clear_bit(new_highest);
            return;
        }
        for i in 1..=delta {
            self.clear_bit(old_highest.wrapping_add(i));
        }
    }
}

#[derive(Default)]
struct RecentSlot {
    seq: u32,
    present: bool,
    data: Vec<u8>,
}

/// Direct-mapped 256-slot ring of recently received DATA datagrams for FEC recovery.
/// Lazily allocated on first insert; reuses each slot's `Vec<u8>` buffer in steady state.
#[derive(Default)]
pub(crate) struct RecentRing {
    slots: Vec<RecentSlot>,
}

impl RecentRing {
    #[inline]
    pub(crate) fn get(&self, seq: u32) -> Option<&[u8]> {
        self.slots
            .get((seq as usize) & RECENT_MASK)
            .filter(|slot| slot.present && slot.seq == seq)
            .map(|slot| slot.data.as_slice())
    }

    #[inline]
    pub(crate) fn insert(&mut self, seq: u32, datagram: &[u8]) {
        if self.slots.is_empty() {
            self.slots.resize_with(RECENT_SEQS, RecentSlot::default);
        }
        if let Some(slot) = self.slots.get_mut((seq as usize) & RECENT_MASK) {
            // Never let a late older arrival overwrite a newer packet needed by active PARITY groups.
            if slot.present && seq_lt(seq, slot.seq) {
                return;
            }
            slot.seq = seq;
            slot.present = true;
            slot.data.clear();
            slot.data.extend_from_slice(datagram);
        }
    }
}

pub(crate) struct Sent {
    pub(crate) at: Instant,
    pub(crate) datagram: Vec<u8>,
    /// The class-1 tags it carried, and whether it carried anything else.
    pub(crate) tags: Vec<(u32, u32)>,
    pub(crate) untagged: bool,
}

/// Contiguous O(1) FIFO ring of recently transmitted DATA datagrams with buffer recycling.
///
/// Sequences are strictly consecutive modulo 2^32 (`base`, `base + 1`, ..., `base + len - 1`),
/// so lookup is direct indexing via `seq.wrapping_sub(base)` and expiry is O(1) `pop_front`.
#[derive(Default)]
pub(crate) struct SentRing {
    base: u32,
    entries: VecDeque<Sent>,
    bytes: usize,
    free_bufs: Vec<Vec<u8>>,
}

impl SentRing {
    #[inline]
    pub(crate) fn take_buf(&mut self, min_cap: usize) -> Vec<u8> {
        match self.free_bufs.pop() {
            Some(mut buf) => {
                buf.clear();
                buf
            }
            None => Vec::with_capacity(min_cap),
        }
    }

    #[inline]
    pub(crate) fn recycle_buf(&mut self, mut buf: Vec<u8>) {
        if self.free_bufs.len() < MAX_FREE_BUFS && buf.capacity() <= MAX_RECYCLED_CAP {
            buf.clear();
            self.free_bufs.push(buf);
        }
    }

    #[inline]
    pub(crate) fn push(&mut self, seq: u32, sent: Sent) {
        if self.entries.is_empty() {
            self.base = seq;
        }
        self.bytes = self.bytes.saturating_add(sent.datagram.len());
        self.entries.push_back(sent);
    }

    #[inline]
    pub(crate) fn back_datagram(&self) -> Option<&[u8]> {
        self.entries.back().map(|sent| sent.datagram.as_slice())
    }

    #[inline]
    pub(crate) fn get(&self, seq: u32) -> Option<&Sent> {
        if self.entries.is_empty() {
            return None;
        }
        let offset = seq.wrapping_sub(self.base) as usize;
        self.entries.get(offset)
    }

    pub(crate) fn collect_tag_keys(&self, out: &mut HashSet<u32>) {
        for sent in &self.entries {
            for &(key, _) in &sent.tags {
                out.insert(key);
            }
        }
    }

    #[inline]
    pub(crate) fn expire(&mut self, now: Instant, keep: Duration, max_bytes: usize) {
        while let Some(front) = self.entries.front() {
            if now.saturating_duration_since(front.at) > keep || self.bytes > max_bytes {
                if let Some(old) = self.entries.pop_front() {
                    self.bytes = self.bytes.saturating_sub(old.datagram.len());
                    self.base = self.base.wrapping_add(1);
                    self.recycle_buf(old.datagram);
                }
            } else {
                break;
            }
        }
    }
}

/// Safe 8-byte word-wide XOR of `src` into `dst` (auto-vectorizes to NEON/SSE2/AVX2).
#[inline]
pub(crate) fn xor_slice_into(dst: &mut [u8], src: &[u8]) {
    let len = dst.len().min(src.len());
    let (Some(d), Some(s)) = (dst.get_mut(..len), src.get(..len)) else { return };
    let (d_chunks, d_rem) = d.as_chunks_mut::<8>();
    let (s_chunks, s_rem) = s.as_chunks::<8>();
    for (dc, sc) in d_chunks.iter_mut().zip(s_chunks.iter()) {
        let x = u64::from_ne_bytes(*dc) ^ u64::from_ne_bytes(*sc);
        *dc = x.to_ne_bytes();
    }
    for (db, sb) in d_rem.iter_mut().zip(s_rem.iter()) {
        *db ^= *sb;
    }
}

/// Incremental running XOR parity accumulator.
///
/// Accumulates XOR directly into a pre-headered buffer as DATA packets leave,
/// avoiding cloning every DATA packet into a group vector and eliminating the
/// second allocation on `close_group`.
#[derive(Default)]
pub(crate) struct ParityAcc {
    first: u32,
    count: u8,
    len_xor: u16,
    buf: Vec<u8>,
}

impl ParityAcc {
    #[inline]
    pub(crate) const fn is_empty(&self) -> bool {
        self.count == 0
    }

    #[inline]
    pub(crate) const fn len(&self) -> usize {
        self.count as usize
    }

    #[inline]
    pub(crate) fn clear(&mut self) {
        self.count = 0;
        self.len_xor = 0;
        self.buf.clear();
    }

    pub(crate) fn push(&mut self, seq: u32, datagram: &[u8]) {
        if self.count == 0 {
            self.first = seq;
            self.len_xor = 0;
            self.buf.clear();
            self.buf.resize(PARITY_HEADER_LEN, 0);
        }
        self.count = self.count.saturating_add(1);
        self.len_xor ^= u16::try_from(datagram.len()).unwrap_or(u16::MAX);
        let needed = PARITY_HEADER_LEN.saturating_add(datagram.len());
        if self.buf.len() < needed {
            self.buf.resize(needed, 0);
        }
        if let Some(payload) = self.buf.get_mut(PARITY_HEADER_LEN..) {
            xor_slice_into(payload, datagram);
        }
    }

    pub(crate) fn finish(&mut self, next_buf: Vec<u8>) -> Option<Vec<u8>> {
        if self.count == 0 {
            return None;
        }
        let [f0, f1, f2, f3] = self.first.to_be_bytes();
        let [l0, l1] = self.len_xor.to_be_bytes();
        let header = [MAGIC, T_PARITY, f0, f1, f2, f3, self.count, l0, l1];
        if let Some(slot) = self.buf.get_mut(..PARITY_HEADER_LEN) {
            slot.copy_from_slice(&header);
        }
        self.count = 0;
        self.len_xor = 0;
        let out = std::mem::replace(&mut self.buf, next_buf);
        self.buf.clear();
        Some(out)
    }
}

/// Lifetime-aware bounded map of highest class-1 `key_seq` per key.
///
/// Retains every recently seen key for at least [`LATEST_TTL`] (and any key still
/// queued or in the sent repair buffer indefinitely) so delayed/reordered class-1
/// records never bypass R5 superseding, while pruning expired keys over multi-day
/// uptime and enforcing [`LATEST_HARD_CAP`] against adversarial bursts.
#[derive(Default)]
pub(crate) struct LatestMap {
    entries: HashMap<u32, (u32, Instant)>,
    next_prune: Option<Instant>,
}

impl LatestMap {
    #[inline]
    pub(crate) fn get(&self, key: u32) -> Option<u32> {
        self.entries.get(&key).map(|&(seq, _)| seq)
    }

    #[inline]
    pub(crate) fn insert(&mut self, key: u32, seq: u32, now: Instant) {
        self.entries.insert(key, (seq, now));
    }

    #[inline]
    pub(crate) fn needs_prune(&self, now: Instant) -> bool {
        self.entries.len() > LATEST_HARD_CAP
            || (self.entries.len() > LATEST_SOFT_CAP && self.next_prune.is_none_or(|at| now >= at))
    }

    pub(crate) fn prune(&mut self, now: Instant, live_keys: &HashSet<u32>) {
        self.entries.retain(|key, &mut (_, seen_at)| {
            now.saturating_duration_since(seen_at) < LATEST_TTL || live_keys.contains(key)
        });
        let half_ttl = LATEST_TTL.checked_div(2).unwrap_or(Duration::ZERO);
        self.next_prune = Some(now.checked_add(half_ttl).unwrap_or(now));
        if self.entries.len() > LATEST_HARD_CAP {
            let excess = self.entries.len().saturating_sub(LATEST_HARD_TARGET);
            let mut evictable: Vec<(Instant, u32)> = self
                .entries
                .iter()
                .filter(|&(key, _)| !live_keys.contains(key))
                .map(|(&key, &(_, seen_at))| (seen_at, key))
                .collect();
            if evictable.len() > excess {
                evictable.select_nth_unstable_by_key(excess, |&(at, _)| at);
            }
            for &(_, key) in evictable.iter().take(excess) {
                self.entries.remove(&key);
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }
}
