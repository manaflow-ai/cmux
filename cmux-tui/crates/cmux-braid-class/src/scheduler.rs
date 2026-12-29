//! Priority class scheduler with each class's drop rule.

use std::collections::hash_map::RandomState;
use std::collections::{HashMap, VecDeque};
use std::hash::{BuildHasher, Hasher};

use crate::{Class, DropRule};

/// What [`Scheduler::offer`] did with an item.
#[derive(Debug, PartialEq, Eq)]
pub enum Offer<T> {
    /// Queued at the back of its class.
    Queued,
    /// Replaced an older queued item for the same stream (`DropRule::LatestWins`).
    Replaced(T),
    /// Queued after dropping older items to stay within the class byte bound (`DropRule::DropOldest`).
    DroppedOldest(Vec<T>),
    /// The class is full: the item is handed back, nothing was queued.
    Refused(T),
}

/// Switch [`Class::State`] latest-wins lookup from linear scan to O(1) hash indexing once
/// the queue holds more than this many distinct streams, avoiding heap allocation for small
/// queues while eliminating O(N) scans for large multi-stream workloads.
const STATE_INDEX_THRESHOLD: usize = 8;

/// Per-scheduler seeded multiplicative mixer for `u64` stream keys.
#[derive(Clone)]
struct StreamBuildHasher(u64);

impl StreamBuildHasher {
    fn new() -> Self {
        Self(RandomState::new().hash_one(0u64))
    }
}

struct StreamHasher(u64);

impl BuildHasher for StreamBuildHasher {
    type Hasher = StreamHasher;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        StreamHasher(self.0)
    }
}

impl Hasher for StreamHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = self.0;
        for &b in bytes {
            h = (h ^ u64::from(b)).wrapping_mul(0x517c_c1b7_2722_0a95);
        }
        self.0 = h;
    }

    #[inline]
    fn write_u64(&mut self, i: u64) {
        let mixed = (self.0 ^ i).wrapping_mul(0x517c_c1b7_2722_0a95);
        self.0 = mixed ^ (mixed >> 32);
    }
}

struct Queue<T> {
    items: VecDeque<(u64, usize, T)>,
    /// Exact byte total across all queued items (`u128` prevents saturation drift if a
    /// `LatestWins` replacement grows an item past `usize::MAX - bytes`).
    bytes: u128,
    limit: u128,
}

#[inline]
fn to_u128(value: usize) -> u128 {
    u128::try_from(value).unwrap_or(u128::MAX)
}

/// Items of type `T` queued by [`Class`]. `stream` keys latest-wins for [`Class::State`];
/// other classes ignore it.
///
/// A class holds at most its byte bound, with two exceptions, both on purpose:
/// - an empty class takes one item past its bound, so an oversized item still moves;
/// - a state replacement always goes in, even when it is bigger than the state it
///   replaces. Refusing it would leave the stale screen queued, which latest-wins exists to
///   prevent. The excess is at most one item's growth per stream, and drains on `pop`.
pub struct Scheduler<T> {
    queues: [Queue<T>; 4],
    /// Bit `class.rank()` is set iff that class's queue is non-empty.
    non_empty_mask: u8,
    /// Monotonic sequence number of the front element in the [`Class::State`] queue.
    state_head_seq: u64,
    /// Maps `stream -> seq` for [`Class::State`] when `state_indexed` is true.
    /// Current `VecDeque` index is `seq.wrapping_sub(state_head_seq)`.
    state_index: HashMap<u64, u64, StreamBuildHasher>,
    state_indexed: bool,
}

impl<T> Scheduler<T> {
    /// `limits` are the byte bounds per class, in [`Class::ALL`] order.
    pub fn new(limits: [usize; 4]) -> Self {
        Self {
            queues: limits.map(|limit| Queue {
                items: VecDeque::new(),
                bytes: 0,
                limit: to_u128(limit),
            }),
            non_empty_mask: 0,
            state_head_seq: 0,
            state_index: HashMap::with_hasher(StreamBuildHasher::new()),
            state_indexed: false,
        }
    }

    #[inline]
    fn class_bit(class: Class) -> u8 {
        1u8 << class.rank()
    }

    #[inline]
    fn queue(&self, class: Class) -> &Queue<T> {
        let [input, state, ordered, bulk] = &self.queues;
        match class {
            Class::Input => input,
            Class::State => state,
            Class::Ordered => ordered,
            Class::Bulk => bulk,
        }
    }

    #[inline]
    fn queue_mut(&mut self, class: Class) -> &mut Queue<T> {
        let [input, state, ordered, bulk] = &mut self.queues;
        match class {
            Class::Input => input,
            Class::State => state,
            Class::Ordered => ordered,
            Class::Bulk => bulk,
        }
    }

    fn offer_state(&mut self, stream: u64, len: usize, item: T) -> Offer<T> {
        let [_, queue, _, _] = &mut self.queues;

        if self.state_indexed {
            if let Some(&seq) = self.state_index.get(&stream)
                && let Ok(idx) = usize::try_from(seq.wrapping_sub(self.state_head_seq))
                && let Some(slot) = queue.items.get_mut(idx)
            {
                let (_, old_len, old) = std::mem::replace(slot, (stream, len, item));
                queue.bytes =
                    queue.bytes.saturating_sub(to_u128(old_len)).saturating_add(to_u128(len));
                return Offer::Replaced(old);
            }
        } else if let Some(slot) = queue.items.iter_mut().find(|(s, _, _)| *s == stream) {
            let (_, old_len, old) = std::mem::replace(slot, (stream, len, item));
            queue.bytes = queue.bytes.saturating_sub(to_u128(old_len)).saturating_add(to_u128(len));
            return Offer::Replaced(old);
        }

        if queue.bytes.saturating_add(to_u128(len)) > queue.limit && !queue.items.is_empty() {
            return Offer::Refused(item);
        }

        let pos = queue.items.len();
        queue.bytes = queue.bytes.saturating_add(to_u128(len));
        queue.items.push_back((stream, len, item));
        self.non_empty_mask |= Self::class_bit(Class::State);

        if self.state_indexed {
            if let Ok(offset) = u64::try_from(pos) {
                self.state_index.insert(stream, self.state_head_seq.wrapping_add(offset));
            }
        } else if queue.items.len() > STATE_INDEX_THRESHOLD {
            self.state_index.clear();
            self.state_index.reserve(queue.items.len());
            for (idx, (s, _, _)) in queue.items.iter().enumerate() {
                if let Ok(offset) = u64::try_from(idx) {
                    self.state_index.insert(*s, self.state_head_seq.wrapping_add(offset));
                }
            }
            self.state_indexed = true;
        }

        Offer::Queued
    }

    pub fn offer(&mut self, class: Class, stream: u64, len: usize, item: T) -> Offer<T> {
        match class.drop_rule() {
            DropRule::LatestWins => self.offer_state(stream, len, item),
            DropRule::RefuseNewest => {
                let queue = self.queue_mut(class);
                if queue.bytes.saturating_add(to_u128(len)) > queue.limit && !queue.items.is_empty()
                {
                    return Offer::Refused(item);
                }
                queue.bytes = queue.bytes.saturating_add(to_u128(len));
                queue.items.push_back((stream, len, item));
                self.non_empty_mask |= Self::class_bit(class);
                Offer::Queued
            }
            DropRule::DropOldest => {
                let queue = self.queue_mut(class);
                let mut dropped = Vec::new();
                while queue.bytes.saturating_add(to_u128(len)) > queue.limit
                    && let Some((_, old_len, old)) = queue.items.pop_front()
                {
                    queue.bytes = queue.bytes.saturating_sub(to_u128(old_len));
                    dropped.push(old);
                }
                queue.bytes = queue.bytes.saturating_add(to_u128(len));
                queue.items.push_back((stream, len, item));
                self.non_empty_mask |= Self::class_bit(class);
                if dropped.is_empty() { Offer::Queued } else { Offer::DroppedOldest(dropped) }
            }
        }
    }

    /// The next item to send: the highest class with anything queued, oldest first.
    pub fn pop(&mut self) -> Option<(Class, T)> {
        if self.non_empty_mask == 0 {
            return None;
        }
        let class = match self.non_empty_mask.trailing_zeros() {
            0 => Class::Input,
            1 => Class::State,
            2 => Class::Ordered,
            _ => Class::Bulk,
        };
        let queue = self.queue_mut(class);
        let (stream, len, item) = queue.items.pop_front()?;
        queue.bytes = queue.bytes.saturating_sub(to_u128(len));
        let became_empty = queue.items.is_empty();
        if became_empty {
            self.non_empty_mask &= !Self::class_bit(class);
        }
        if class == Class::State {
            self.state_head_seq = self.state_head_seq.wrapping_add(1);
            if self.state_indexed {
                self.state_index.remove(&stream);
                if became_empty {
                    self.state_indexed = false;
                }
            }
        }
        Some((class, item))
    }

    pub fn queued_bytes(&self, class: Class) -> usize {
        usize::try_from(self.queue(class).bytes).unwrap_or(usize::MAX)
    }

    pub fn is_empty(&self) -> bool {
        self.non_empty_mask == 0
    }
}

#[cfg(test)]
#[path = "scheduler_tests.rs"]
mod tests;
