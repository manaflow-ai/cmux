//! One class scheduler: strict priority across classes, each class bounded by bytes and
//! full by its own [`DropRule`].

use std::collections::{HashMap, VecDeque};

use crate::{Class, DropRule};

/// What [`Scheduler::offer`] did with an item.
#[derive(Debug, PartialEq, Eq)]
pub enum Offer<T> {
    /// Queued.
    Queued,
    /// Queued; it replaced the older state for its stream, returned here (latest wins).
    Replaced(T),
    /// Queued; the oldest bulk items made room and are returned here, oldest first.
    DroppedOldest(Vec<T>),
    /// The class is full: the item is handed back, nothing was queued.
    Refused(T),
}

struct Queue<T> {
    items: VecDeque<(u64, usize, T)>,
    bytes: usize,
    limit: usize,
}

const INLINE_STATE_STREAMS: usize = 8;

/// Maps queued `Class::State` stream ids to their monotonic logical slot in the ring.
/// Stays inline and allocation-free for up to 8 concurrent streams, spilling to a map
/// above that so replacement stays O(1) at any queue depth.
enum StateIndex {
    Inline { entries: [(u64, u64); INLINE_STATE_STREAMS], len: usize },
    Map(HashMap<u64, u64>),
}

impl StateIndex {
    const fn new() -> Self {
        Self::Inline { entries: [(0, 0); INLINE_STATE_STREAMS], len: 0 }
    }

    fn get(&self, stream: u64) -> Option<u64> {
        match self {
            Self::Inline { entries, len } => {
                entries.iter().take(*len).find(|(s, _)| *s == stream).map(|(_, pos)| *pos)
            }
            Self::Map(map) => map.get(&stream).copied(),
        }
    }

    fn insert(&mut self, stream: u64, pos: u64) {
        match self {
            Self::Inline { entries, len } => {
                if let Some(slot) = entries.get_mut(*len) {
                    *slot = (stream, pos);
                    *len = len.saturating_add(1);
                    return;
                }
                let mut map = HashMap::with_capacity(INLINE_STATE_STREAMS.saturating_mul(2));
                for &(s, p) in entries.iter().take(*len) {
                    map.insert(s, p);
                }
                map.insert(stream, pos);
                *self = Self::Map(map);
            }
            Self::Map(map) => {
                map.insert(stream, pos);
            }
        }
    }

    fn remove(&mut self, stream: u64) {
        match self {
            Self::Inline { entries, len } => {
                if let Some(idx) = entries.iter().take(*len).position(|(s, _)| *s == stream) {
                    let last = len.saturating_sub(1);
                    if idx != last
                        && let Some(&tail) = entries.get(last)
                        && let Some(dst) = entries.get_mut(idx)
                    {
                        *dst = tail;
                    }
                    *len = last;
                }
            }
            Self::Map(map) => {
                map.remove(&stream);
            }
        }
    }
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
    non_empty_mask: u8,
    state_head: u64,
    state_index: StateIndex,
}

impl<T> Scheduler<T> {
    /// `limits` are the byte bounds per class, in [`Class::ALL`] order.
    pub fn new(limits: [usize; 4]) -> Self {
        Self {
            queues: limits.map(|limit| Queue { items: VecDeque::new(), bytes: 0, limit }),
            non_empty_mask: 0,
            state_head: 0,
            state_index: StateIndex::new(),
        }
    }

    pub fn offer(&mut self, class: Class, stream: u64, len: usize, item: T) -> Offer<T> {
        let rank = usize::from(class.rank());
        let Some(queue) = self.queues.get_mut(rank) else {
            return Offer::Refused(item);
        };
        let bit = 1_u8 << class.rank();
        match class.drop_rule() {
            DropRule::LatestWins => {
                if let Some(pos) = self.state_index.get(stream)
                    && let Ok(idx) = usize::try_from(pos.wrapping_sub(self.state_head))
                    && let Some(slot) = queue.items.get_mut(idx)
                {
                    let (_, old_len, old) = std::mem::replace(slot, (stream, len, item));
                    queue.bytes = queue.bytes.saturating_sub(old_len).saturating_add(len);
                    return Offer::Replaced(old);
                }
                if queue.bytes.saturating_add(len) > queue.limit && !queue.items.is_empty() {
                    return Offer::Refused(item);
                }
                let pos = self.state_head.wrapping_add(queue.items.len() as u64);
                self.state_index.insert(stream, pos);
            }
            DropRule::RefuseNewest => {
                if queue.bytes.saturating_add(len) > queue.limit && !queue.items.is_empty() {
                    return Offer::Refused(item);
                }
            }
            DropRule::DropOldest => {
                let mut dropped = Vec::new();
                while queue.bytes.saturating_add(len) > queue.limit
                    && let Some((_, old_len, old)) = queue.items.pop_front()
                {
                    queue.bytes = queue.bytes.saturating_sub(old_len);
                    dropped.push(old);
                }
                if !dropped.is_empty() {
                    queue.bytes = queue.bytes.saturating_add(len);
                    queue.items.push_back((stream, len, item));
                    self.non_empty_mask |= bit;
                    return Offer::DroppedOldest(dropped);
                }
            }
        }
        queue.bytes = queue.bytes.saturating_add(len);
        queue.items.push_back((stream, len, item));
        self.non_empty_mask |= bit;
        Offer::Queued
    }

    /// The next item to send: the highest class with anything queued, oldest first.
    pub fn pop(&mut self) -> Option<(Class, T)> {
        if self.non_empty_mask == 0 {
            return None;
        }
        let rank = self.non_empty_mask.trailing_zeros() as usize;
        let class = *Class::ALL.get(rank)?;
        let queue = self.queues.get_mut(rank)?;
        let (stream, len, item) = queue.items.pop_front()?;
        queue.bytes = queue.bytes.saturating_sub(len);
        if queue.items.is_empty() {
            self.non_empty_mask &= !(1_u8 << class.rank());
        }
        if class == Class::State {
            self.state_head = self.state_head.wrapping_add(1);
            self.state_index.remove(stream);
        }
        Some((class, item))
    }

    pub fn queued_bytes(&self, class: Class) -> usize {
        self.queues.get(usize::from(class.rank())).map_or(0, |q| q.bytes)
    }

    pub fn is_empty(&self) -> bool {
        self.non_empty_mask == 0
    }
}

#[cfg(test)]
#[path = "scheduler_tests.rs"]
mod tests;
