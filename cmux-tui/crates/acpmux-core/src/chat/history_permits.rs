//! Fair FIFO permits limiting concurrent history backfill reads.
//!
//! Waiting actors park in `Condvar::wait` at 0 Hz (instead of polling every
//! 50 ms) and wake immediately when either a permit is released or `notify_stop`
//! signals that a waiting actor was stopped.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};

/// The permits an actor reading history takes, one per chunk (the design doc's "Migration"
/// step 1): an actor that has had no `at_end` since it started is reading history. Two
/// permits, given first come first served, so at most two chats read history at once, they
/// take turns by the chunk, and a live chat's short gap waits for at most one chunk of each.
pub struct HistoryPermits {
    state: Mutex<Permits>,
    turn: Condvar,
    /// The most permits held at once, for tests and gates.
    held_max: AtomicU64,
}

struct Permits {
    free: usize,
    held: usize,
    /// Tickets of the actors waiting, in the order they came.
    waiting: VecDeque<u64>,
    next: u64,
}

/// One chunk's permit; given back when dropped.
pub struct HistoryPermit {
    permits: Arc<HistoryPermits>,
}

impl Drop for HistoryPermit {
    fn drop(&mut self) {
        let mut state = self.permits.lock();
        state.free = state.free.saturating_add(1);
        state.held = state.held.saturating_sub(1);
        drop(state);
        self.permits.turn.notify_all();
    }
}

impl HistoryPermits {
    pub fn new(permits: usize) -> Self {
        Self {
            state: Mutex::new(Permits {
                free: permits,
                held: 0,
                waiting: VecDeque::new(),
                next: 0,
            }),
            turn: Condvar::new(),
            held_max: AtomicU64::new(0),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Permits> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Wakes waiters after setting their `stop` flag. Synchronizes on `self.state`
    /// so a waiter that checked `stop` just before entering `Condvar::wait` can
    /// never miss the wakeup.
    pub fn notify_stop(&self) {
        let state = self.lock();
        drop(state);
        self.turn.notify_all();
    }

    /// Waits for a permit in turn; None once `stop` is set (a close, a purge), so a stop never
    /// waits behind another chat's chunk. Callers flipping `stop` must call [`Self::notify_stop`]
    /// afterwards so blocked waiters wake immediately at 0 Hz.
    pub fn acquire(self: &Arc<Self>, stop: &AtomicBool) -> Option<HistoryPermit> {
        let mut state = self.lock();
        let ticket = state.next;
        state.next = state.next.wrapping_add(1);
        state.waiting.push_back(ticket);
        loop {
            if stop.load(Ordering::Acquire) {
                state.waiting.retain(|waiting| *waiting != ticket);
                drop(state);
                self.turn.notify_all();
                return None;
            }
            if state.free > 0 && state.waiting.front() == Some(&ticket) {
                state.waiting.pop_front();
                state.free = state.free.saturating_sub(1);
                state.held = state.held.saturating_add(1);
                let held_u64 = u64::try_from(state.held).unwrap_or(u64::MAX);
                self.held_max.fetch_max(held_u64, Ordering::Relaxed);
                drop(state);
                // The next in line may take the other permit.
                self.turn.notify_all();
                return Some(HistoryPermit { permits: self.clone() });
            }
            state = self.turn.wait(state).unwrap_or_else(std::sync::PoisonError::into_inner);
        }
    }

    pub fn held(&self) -> usize {
        self.lock().held
    }

    pub fn held_max(&self) -> u64 {
        self.held_max.load(Ordering::Relaxed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    #[test]
    fn blocked_waiter_wakes_immediately_on_notify_stop_and_leaves_queue_clean() {
        let permits = Arc::new(HistoryPermits::new(1));
        let go = AtomicBool::new(false);
        let held = permits.acquire(&go);
        assert!(held.is_some());

        let stop = Arc::new(AtomicBool::new(false));
        let (entered_tx, entered_rx) = mpsc::channel();
        let (done_tx, done_rx) = mpsc::channel();
        let waiter_permits = permits.clone();
        let waiter_stop = stop.clone();
        let waiter = std::thread::spawn(move || {
            let _ = entered_tx.send(());
            let got = waiter_permits.acquire(&waiter_stop);
            let _ = done_tx.send(got.is_some());
        });

        assert!(entered_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        // Wait until the waiter has enqueued its ticket and parked on the condvar.
        let wait_limit =
            Instant::now().checked_add(Duration::from_secs(2)).unwrap_or_else(Instant::now);
        while permits.lock().waiting.is_empty() && Instant::now() < wait_limit {
            std::thread::yield_now();
        }
        assert_eq!(permits.lock().waiting.len(), 1);

        let started = Instant::now();
        stop.store(true, Ordering::Release);
        permits.notify_stop();

        assert_eq!(done_rx.recv_timeout(Duration::from_secs(2)), Ok(false));
        assert!(started.elapsed() < Duration::from_secs(1));
        let _ = waiter.join();
        assert!(permits.lock().waiting.is_empty());

        drop(held);
        assert!(permits.acquire(&go).is_some());
    }
}
