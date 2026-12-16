//! Cache-line-padded lock-free SPSC ring buffer for hosted terminal frames.

use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::sync::atomic::{AtomicUsize, Ordering};

use std::collections::VecDeque;
use std::sync::atomic::AtomicBool;
use std::sync::{Condvar, Mutex};

use super::{HostFrame, QUEUED_BYTES_BUDGET, queued_cost};
use crate::panic_free::RecoverPoison;
use crate::terminal_host_protocol::Frame;
use crate::terminal_host_protocol::MessageKind;
use crate::terminal_host_runtime::ControlResponses;

/// Power-of-2 slot count for the lock-free SPSC fast-path ring.
///
/// 128 slots (~6 KiB) absorbs bursts up to the full 8 MiB budget of 64 KiB
/// output frames without touching the cold mutex, while keeping idle links
/// small. Floods of >128 tiny frames spill in strict FIFO order to
/// `QueueState::overflow` while still honoring `QUEUED_BYTES_BUDGET`.
pub(super) const SPSC_RING_CAPACITY: usize = 128;
const SPSC_RING_MASK: usize = SPSC_RING_CAPACITY - 1;

/// 128-byte cache-line padding eliminates false sharing between the socket
/// reader (producer) and surface parser (consumer) on both Apple Silicon
/// (128-byte L2 lines) and x86-64 (64-byte lines).
#[repr(align(128))]
pub(super) struct CachePadded<T>(pub(super) T);

struct ProducerCursor {
    tail: AtomicUsize,
    cached_head: AtomicUsize,
}

struct ConsumerCursor {
    head: AtomicUsize,
    cached_tail: AtomicUsize,
}

pub(super) enum PopIf {
    Empty,
    Rejected,
    Popped(Frame),
}

pub(super) struct SpscFrameRing {
    producer: CachePadded<ProducerCursor>,
    consumer: CachePadded<ConsumerCursor>,
    slots: Box<[UnsafeCell<MaybeUninit<Frame>>]>,
}

// SAFETY: `Frame` is `Send`. SPSC ownership guarantees only the producer writes
// to `slots[tail & MASK]` while `tail - head < CAPACITY`, and only the consumer
// reads from `slots[head & MASK]` while `head != tail` (or the producer drains
// residual slots exclusively under `Queue::state` after `abandon`).
unsafe impl Sync for SpscFrameRing {}

impl SpscFrameRing {
    pub(super) fn new() -> Self {
        let mut slots = Vec::with_capacity(SPSC_RING_CAPACITY);
        for _ in 0..SPSC_RING_CAPACITY {
            slots.push(UnsafeCell::new(MaybeUninit::uninit()));
        }
        Self {
            producer: CachePadded(ProducerCursor {
                tail: AtomicUsize::new(0),
                cached_head: AtomicUsize::new(0),
            }),
            consumer: CachePadded(ConsumerCursor {
                head: AtomicUsize::new(0),
                cached_tail: AtomicUsize::new(0),
            }),
            slots: slots.into_boxed_slice(),
        }
    }

    /// The slot a cursor position maps to. The mask keeps it under
    /// `SPSC_RING_CAPACITY`, the length `new` gives `slots`, so it is always found.
    #[inline]
    fn slot(&self, position: usize) -> Option<&UnsafeCell<MaybeUninit<Frame>>> {
        self.slots.get(position & SPSC_RING_MASK)
    }

    #[inline]
    pub(super) fn try_push(&self, frame: Frame) -> Result<(), Frame> {
        let tail = self.producer.0.tail.load(Ordering::Relaxed);
        let mut head = self.producer.0.cached_head.load(Ordering::Relaxed);
        if tail.wrapping_sub(head) >= SPSC_RING_CAPACITY {
            head = self.consumer.0.head.load(Ordering::Acquire);
            self.producer.0.cached_head.store(head, Ordering::Relaxed);
            if tail.wrapping_sub(head) >= SPSC_RING_CAPACITY {
                return Err(frame);
            }
        }
        let Some(slot) = self.slot(tail) else {
            return Err(frame);
        };
        // SAFETY: `tail - head < SPSC_RING_CAPACITY` guarantees the consumer
        // cannot access this slot until `tail` advances.
        unsafe { (*slot.get()).write(frame) };
        // SeqCst orders publication of `tail` against consumer Dekker checks
        // (`consumer_waiting`, `has_parked_consumer`, and `abandoned`).
        self.producer.0.tail.store(tail.wrapping_add(1), Ordering::SeqCst);
        Ok(())
    }

    #[inline]
    pub(super) fn try_pop(&self) -> Option<Frame> {
        let head = self.consumer.0.head.load(Ordering::Relaxed);
        let mut tail = self.consumer.0.cached_tail.load(Ordering::Relaxed);
        if head == tail {
            tail = self.producer.0.tail.load(Ordering::Acquire);
            self.consumer.0.cached_tail.store(tail, Ordering::Relaxed);
            if head == tail {
                return None;
            }
        }
        let slot = self.slot(head)?;
        // SAFETY: `head != tail` observed with Acquire on `tail` ensures the
        // producer wrote this slot before publishing `tail`.
        let frame = unsafe { (*slot.get()).assume_init_read() };
        self.consumer.0.head.store(head.wrapping_add(1), Ordering::Release);
        Some(frame)
    }

    #[inline]
    pub(super) fn try_pop_if(&self, admit: impl FnOnce(&Frame) -> bool) -> PopIf {
        let head = self.consumer.0.head.load(Ordering::Relaxed);
        let mut tail = self.consumer.0.cached_tail.load(Ordering::Relaxed);
        if head == tail {
            tail = self.producer.0.tail.load(Ordering::Acquire);
            self.consumer.0.cached_tail.store(tail, Ordering::Relaxed);
            if head == tail {
                return PopIf::Empty;
            }
        }
        let Some(slot) = self.slot(head) else {
            return PopIf::Empty;
        };
        // SAFETY: Only the consumer advances `head`, so the slot stays valid
        // for the shared borrow across `admit` and the subsequent read.
        let admitted = unsafe { admit((*slot.get()).assume_init_ref()) };
        if !admitted {
            return PopIf::Rejected;
        }
        let frame = unsafe { (*slot.get()).assume_init_read() };
        self.consumer.0.head.store(head.wrapping_add(1), Ordering::Release);
        PopIf::Popped(frame)
    }

    #[inline]
    pub(super) fn is_empty_seq_cst(&self) -> bool {
        self.consumer.0.head.load(Ordering::SeqCst) == self.producer.0.tail.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    #[inline]
    pub(super) fn len(&self) -> usize {
        self.producer
            .0
            .tail
            .load(Ordering::Acquire)
            .wrapping_sub(self.consumer.0.head.load(Ordering::Acquire))
    }
}

impl Drop for SpscFrameRing {
    fn drop(&mut self) {
        let mut head = *self.consumer.0.head.get_mut();
        let tail = *self.producer.0.tail.get_mut();
        while head != tail {
            let Some(slot) = self.slot(head) else {
                break;
            };
            // SAFETY: Every slot in `head..tail` was initialized by `try_push`.
            unsafe { (*slot.get()).assume_init_drop() };
            head = head.wrapping_add(1);
        }
    }
}

#[derive(Default)]
pub(super) struct QueueState {
    /// Overflow frames queued only when `SpscFrameRing` is full (>128 frames
    /// ahead of the consumer). Drained in strict FIFO order after the ring.
    pub(super) overflow: VecDeque<HostFrame>,
    pub(super) ended: bool,
    /// The surface's reader no longer reads this queue (`abandon` or drop).
    pub(super) abandoned: bool,
    /// The demultiplexer was dropped with replies still owed: the thread
    /// ends once no waiter it resolves is left, or at this deadline.
    pub(super) draining: Option<std::time::Instant>,
    /// The link's reader is parked on the shared poller.
    pub(super) link_parked: bool,
    /// Its place there, while parked.
    #[cfg(unix)]
    pub(super) parked_link: Option<super::super::idle_links::ParkedLink>,
    /// The surface's reader, parked until the next frame or the end.
    pub(super) consumer: Option<Box<dyn FnOnce() + Send>>,
    /// Tests: how many times the reader thread waited for room in the queue.
    #[cfg(test)]
    pub(super) budget_waits: usize,
}

pub(super) struct Queue {
    pub(super) ring: SpscFrameRing,
    /// Total [`queued_cost`] of frames across `ring` and `state.overflow`.
    pub(super) queued_bytes: CachePadded<AtomicUsize>,
    /// True while `state.overflow` may be non-empty; producer routes to
    /// `state.overflow` until the consumer empties it so FIFO order holds.
    pub(super) has_overflow: AtomicBool,
    /// True once `Drop` sets a drain deadline (avoids locking on every frame).
    pub(super) draining_active: AtomicBool,
    /// Mirrors `state.abandoned` for lock-free producer checks.
    pub(super) abandoned: AtomicBool,
    /// True while the consumer is sleeping inside `recv_slow`.
    pub(super) consumer_waiting: AtomicBool,
    /// True while `state.consumer` holds a parked resume closure.
    pub(super) has_parked_consumer: AtomicBool,
    /// True while the producer is waiting on [`QUEUED_BYTES_BUDGET`].
    pub(super) producer_waiting: AtomicBool,
    pub(super) state: Mutex<QueueState>,
    pub(super) changed: Condvar,
}

impl Queue {
    pub(super) fn new() -> Self {
        Self {
            ring: SpscFrameRing::new(),
            queued_bytes: CachePadded(AtomicUsize::new(0)),
            has_overflow: AtomicBool::new(false),
            draining_active: AtomicBool::new(false),
            abandoned: AtomicBool::new(false),
            consumer_waiting: AtomicBool::new(false),
            has_parked_consumer: AtomicBool::new(false),
            producer_waiting: AtomicBool::new(false),
            state: Mutex::new(QueueState::default()),
            changed: Condvar::new(),
        }
    }

    #[inline]
    pub(super) fn recv(&self) -> HostFrame {
        // Lock-free SPSC fast path: zero mutex locks and zero spurious wakeups.
        if let Some(frame) = self.ring.try_pop() {
            self.release_bytes(queued_cost(&frame));
            return HostFrame::Frame(frame);
        }
        self.recv_slow()
    }

    fn recv_slow(&self) -> HostFrame {
        let mut state = self.state.lock().recover_poison();
        loop {
            if let Some(frame) = self.ring.try_pop() {
                self.consumer_waiting.store(false, Ordering::Relaxed);
                drop(state);
                self.release_bytes(queued_cost(&frame));
                return HostFrame::Frame(frame);
            }
            if let Some(frame) = state.overflow.pop_front() {
                if state.overflow.is_empty() {
                    self.has_overflow.store(false, Ordering::Release);
                }
                self.consumer_waiting.store(false, Ordering::Relaxed);
                if let HostFrame::Frame(ref f) = frame {
                    self.queued_bytes.0.fetch_sub(queued_cost(f), Ordering::SeqCst);
                    if self.producer_waiting.load(Ordering::SeqCst) {
                        self.changed.notify_all();
                    }
                }
                return frame;
            }
            if state.ended {
                self.consumer_waiting.store(false, Ordering::Relaxed);
                return HostFrame::End;
            }
            if state.link_parked {
                self.consumer_waiting.store(false, Ordering::Relaxed);
                return HostFrame::Idle;
            }
            // Dekker protocol: publish `consumer_waiting` (SeqCst) then
            // re-check the lock-free ring before sleeping on the condvar.
            self.consumer_waiting.store(true, Ordering::SeqCst);
            if !self.ring.is_empty_seq_cst() {
                self.consumer_waiting.store(false, Ordering::Relaxed);
                continue;
            }
            state = self.changed.wait(state).recover_poison();
            self.consumer_waiting.store(false, Ordering::Relaxed);
        }
    }

    #[inline]
    pub(super) fn try_recv_if(&self, admit: impl FnOnce(&Frame) -> bool) -> Option<Frame> {
        let mut admit = Some(admit);
        match self.ring.try_pop_if(|front| admit.take().is_some_and(|f| f(front))) {
            PopIf::Popped(frame) => {
                self.release_bytes(queued_cost(&frame));
                return Some(frame);
            }
            PopIf::Rejected => return None,
            PopIf::Empty => {}
        }
        if !self.has_overflow.load(Ordering::Acquire) {
            return None;
        }
        let mut state = self.state.lock().recover_poison();
        let HostFrame::Frame(front) = state.overflow.front()? else { return None };
        if !admit.take().is_some_and(|f| f(front)) {
            return None;
        }
        let HostFrame::Frame(frame) = state.overflow.pop_front()? else { return None };
        if state.overflow.is_empty() {
            self.has_overflow.store(false, Ordering::Release);
        }
        self.queued_bytes.0.fetch_sub(queued_cost(&frame), Ordering::SeqCst);
        if self.producer_waiting.load(Ordering::SeqCst) {
            self.changed.notify_all();
        }
        Some(frame)
    }

    #[inline]
    pub(super) fn release_bytes(&self, cost: usize) {
        self.queued_bytes.0.fetch_sub(cost, Ordering::SeqCst);
        if self.producer_waiting.load(Ordering::SeqCst) {
            let _state = self.state.lock().recover_poison();
            self.changed.notify_all();
        }
    }

    /// Drain any frames left in `ring` and `state.overflow`, resolving queued
    /// `ClearHistoryAck` responses. Caller must hold `state` with `abandoned`
    /// set so no concurrent consumer accesses `ring`.
    pub(super) fn drain_abandoned_locked(
        &self,
        state: &mut QueueState,
        control_responses: &ControlResponses,
    ) {
        while let Some(frame) = self.ring.try_pop() {
            if frame.kind == MessageKind::ClearHistoryAck {
                control_responses.resolve_after(&frame, || {});
            }
        }
        for frame in std::mem::take(&mut state.overflow) {
            if let HostFrame::Frame(frame) = frame
                && frame.kind == MessageKind::ClearHistoryAck
            {
                control_responses.resolve_after(&frame, || {});
            }
        }
        self.has_overflow.store(false, Ordering::Release);
        self.queued_bytes.0.store(0, Ordering::SeqCst);
    }

    #[cfg(test)]
    pub(super) fn queued_len_for_test(&self) -> usize {
        let state = self.state.lock().recover_poison();
        self.ring.len() + state.overflow.len()
    }

    #[cfg(test)]
    pub(super) fn queued_bytes_for_test(&self) -> usize {
        self.queued_bytes.0.load(Ordering::Acquire)
    }

    #[cfg(test)]
    pub(super) fn mark_abandoned_for_test(&self) {
        let mut state = self.state.lock().recover_poison();
        state.abandoned = true;
        self.abandoned.store(true, Ordering::SeqCst);
        self.changed.notify_all();
    }

    #[cfg(test)]
    pub(super) fn pop_for_test(&self) -> Option<HostFrame> {
        if let Some(frame) = self.ring.try_pop() {
            self.release_bytes(queued_cost(&frame));
            return Some(HostFrame::Frame(frame));
        }
        let mut state = self.state.lock().recover_poison();
        let frame = state.overflow.pop_front()?;
        if state.overflow.is_empty() {
            self.has_overflow.store(false, Ordering::Release);
        }
        if let HostFrame::Frame(ref f) = frame {
            self.queued_bytes.0.fetch_sub(queued_cost(f), Ordering::SeqCst);
            if self.producer_waiting.load(Ordering::SeqCst) {
                self.changed.notify_all();
            }
        }
        Some(frame)
    }
}

/// Cold path for `read_frames`: handles budget backpressure, >128-frame FIFO
/// overflow, and concurrent abandonment.
pub(super) fn push_frame_slow(
    queue: &Queue,
    control_responses: &ControlResponses,
    frame: Frame,
    cost: usize,
) {
    let mut state = queue.state.lock().recover_poison();
    loop {
        if state.abandoned || queue.abandoned.load(Ordering::Acquire) {
            state.abandoned = true;
            queue.abandoned.store(true, Ordering::SeqCst);
            if frame.kind == MessageKind::ClearHistoryAck {
                drop(state);
                control_responses.resolve_after(&frame, || {});
            }
            return;
        }
        let current = queue.queued_bytes.0.load(Ordering::Acquire);
        let empty = queue.ring.is_empty_seq_cst() && state.overflow.is_empty();
        if empty || current.saturating_add(cost) <= QUEUED_BYTES_BUDGET {
            break;
        }
        // Dekker against consumer's `release_bytes`: publish `producer_waiting`
        // (SeqCst) then re-check budget before blocking on the condvar.
        queue.producer_waiting.store(true, Ordering::SeqCst);
        let recheck = queue.queued_bytes.0.load(Ordering::SeqCst);
        let empty_recheck = queue.ring.is_empty_seq_cst() && state.overflow.is_empty();
        if empty_recheck || recheck.saturating_add(cost) <= QUEUED_BYTES_BUDGET {
            queue.producer_waiting.store(false, Ordering::Relaxed);
            break;
        }
        #[cfg(test)]
        {
            state.budget_waits += 1;
            queue.changed.notify_all();
        }
        state = queue.changed.wait(state).recover_poison();
        queue.producer_waiting.store(false, Ordering::Relaxed);
    }
    queue.queued_bytes.0.fetch_add(cost, Ordering::AcqRel);
    if state.overflow.is_empty() {
        match queue.ring.try_push(frame) {
            Ok(()) => {}
            Err(frame) => {
                queue.has_overflow.store(true, Ordering::Release);
                state.overflow.push_back(HostFrame::Frame(frame));
            }
        }
    } else {
        queue.has_overflow.store(true, Ordering::Release);
        state.overflow.push_back(HostFrame::Frame(frame));
    }
    queue.changed.notify_all();
    let consumer = state.consumer.take();
    if consumer.is_some() {
        queue.has_parked_consumer.store(false, Ordering::Release);
    }
    drop(state);
    if let Some(resume) = consumer {
        resume();
    }
}
