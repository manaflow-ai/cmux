//! Bounded lock-free Vyukov MPSC ring buffer for non-blocking action recording.
//!
//! Producers call [`LockFreeRing::push`] with zero mutex acquisitions and zero
//! syscalls. A single consumer drains ready slots via [`LockFreeRing::drain_into`].
//! If the ring is full, [`LockFreeRing::push`] drops the record and increments
//! [`LockFreeRing::dropped`] rather than blocking the caller.

use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

/// Must be a power of two.
pub const RING_CAPACITY: usize = 4096;
const RING_MASK: usize = RING_CAPACITY - 1;

struct Slot<T> {
    sequence: AtomicUsize,
    value: UnsafeCell<Option<T>>,
}

/// Lock-free bounded multi-producer, single-consumer ring buffer.
pub struct LockFreeRing<T> {
    slots: Box<[Slot<T>]>,
    tail: AtomicUsize,
    head: AtomicUsize,
    dropped: AtomicU64,
}

// SAFETY: `Slot::value` is exclusively accessed by the producer that wins the
// CAS on `tail` (while `sequence == pos`) and later by the single consumer once
// `sequence == pos + 1` with Acquire/Release synchronization.
unsafe impl<T: Send> Send for LockFreeRing<T> {}
unsafe impl<T: Send> Sync for LockFreeRing<T> {}

impl<T> LockFreeRing<T> {
    pub fn new() -> Self {
        let mut slots = Vec::with_capacity(RING_CAPACITY);
        for index in 0..RING_CAPACITY {
            slots.push(Slot { sequence: AtomicUsize::new(index), value: UnsafeCell::new(None) });
        }
        Self {
            slots: slots.into_boxed_slice(),
            tail: AtomicUsize::new(0),
            head: AtomicUsize::new(0),
            dropped: AtomicU64::new(0),
        }
    }

    /// Enqueues `item` without blocking. Returns `true` if accepted, `false` if full.
    pub fn push(&self, item: T) -> bool {
        let mut pos = self.tail.load(Ordering::Relaxed);
        loop {
            let Some(slot) = self.slots.get(pos & RING_MASK) else {
                self.dropped.fetch_add(1, Ordering::Relaxed);
                return false;
            };
            let seq = slot.sequence.load(Ordering::Acquire);
            let diff = seq.wrapping_sub(pos) as isize;
            if diff == 0 {
                match self.tail.compare_exchange_weak(
                    pos,
                    pos.wrapping_add(1),
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => {
                        // SAFETY: This producer exclusively owns `slot` until
                        // `sequence` is stored as `pos + 1` with Release ordering.
                        unsafe {
                            *slot.value.get() = Some(item);
                        }
                        slot.sequence.store(pos.wrapping_add(1), Ordering::Release);
                        return true;
                    }
                    Err(next) => pos = next,
                }
            } else if diff < 0 {
                self.dropped.fetch_add(1, Ordering::Relaxed);
                return false;
            } else {
                pos = self.tail.load(Ordering::Relaxed);
            }
        }
    }

    /// Drains all currently published items in FIFO order. Must be called by
    /// one consumer at a time.
    pub fn drain_into(&self, out: &mut Vec<T>) -> usize {
        let mut count = 0;
        let mut pos = self.head.load(Ordering::Relaxed);
        loop {
            let Some(slot) = self.slots.get(pos & RING_MASK) else {
                break;
            };
            let seq = slot.sequence.load(Ordering::Acquire);
            let diff = seq.wrapping_sub(pos.wrapping_add(1)) as isize;
            if diff != 0 {
                break;
            }
            // SAFETY: The producer finished writing before releasing `pos + 1`,
            // and only the single consumer reads here before releasing `pos + RING_CAPACITY`.
            let item = unsafe { (*slot.value.get()).take() };
            slot.sequence.store(pos.wrapping_add(RING_CAPACITY), Ordering::Release);
            pos = pos.wrapping_add(1);
            if let Some(item) = item {
                out.push(item);
                count += 1;
            }
        }
        if count > 0 {
            self.head.store(pos, Ordering::Release);
        }
        count
    }

    pub fn has_pending(&self) -> bool {
        let pos = self.head.load(Ordering::Acquire);
        let Some(slot) = self.slots.get(pos & RING_MASK) else {
            return false;
        };
        let seq = slot.sequence.load(Ordering::Acquire);
        seq.wrapping_sub(pos.wrapping_add(1)) as isize == 0
    }

    pub fn dropped(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }
}

impl<T> Default for LockFreeRing<T> {
    fn default() -> Self {
        Self::new()
    }
}
