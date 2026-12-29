//! Event-driven stop signals for blocking stream loops.
//!
//! Long-lived stream threads used to wake every 100 ms (and session streams
//! every second) only to re-check whether their connection, stream or
//! attachment had closed. A `StreamInterrupt` makes that close an event: the
//! loop registers one interrupt with every close source it depends on (the
//! connection writer, the outbound stream, the attach lifecycle) and with the
//! queue it blocks on. Firing any source wakes the blocked receive, which
//! then returns so the loop re-checks its conditions and exits.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{RecvTimeoutError, TryRecvError, TrySendError};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, Instant};

type Waker = Box<dyn Fn() + Send + Sync>;

#[inline]
fn lock_unpoisoned<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A one-shot stop signal for one blocking loop.
#[derive(Default)]
pub struct StreamInterrupt {
    fired: AtomicBool,
    wakers: Mutex<Vec<Waker>>,
}

impl StreamInterrupt {
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn is_fired(&self) -> bool {
        self.fired.load(Ordering::Acquire)
    }

    pub fn fire(&self) {
        if self.fired.swap(true, Ordering::AcqRel) {
            return;
        }
        let wakers = std::mem::take(&mut *lock_unpoisoned(&self.wakers));
        for waker in wakers {
            waker();
        }
    }

    /// Runs `waker` when the interrupt fires (now, if it already has). A
    /// waker must take the lock its receiver waits under before notifying,
    /// so a receiver that checked `is_fired` and is about to wait cannot miss
    /// the notification.
    pub fn on_fire(&self, waker: impl Fn() + Send + Sync + 'static) {
        if self.is_fired() {
            waker();
            return;
        }
        let mut wakers = lock_unpoisoned(&self.wakers);
        if self.is_fired() {
            drop(wakers);
            waker();
        } else {
            wakers.push(Box::new(waker));
        }
    }
}

/// The interrupts to fire when one close source closes. Clones share the
/// set; it latches, so a registration after the close fires at once.
#[derive(Clone, Default)]
pub struct InterruptSet {
    inner: Arc<InterruptSetInner>,
}

#[derive(Default)]
struct InterruptSetInner {
    fired: AtomicBool,
    state: Mutex<InterruptSetState>,
}

#[derive(Default)]
struct InterruptSetState {
    fired: bool,
    members: Vec<Weak<StreamInterrupt>>,
}

impl InterruptSet {
    pub fn register(&self, interrupt: &Arc<StreamInterrupt>) {
        if self.inner.fired.load(Ordering::Acquire) {
            interrupt.fire();
            return;
        }
        let mut state = lock_unpoisoned(&self.inner.state);
        if state.fired {
            drop(state);
            interrupt.fire();
            return;
        }
        state.members.retain(|member| member.strong_count() > 0);
        state.members.push(Arc::downgrade(interrupt));
    }

    pub fn fire(&self) {
        if self.inner.fired.swap(true, Ordering::AcqRel) {
            return;
        }
        let members = {
            let mut state = lock_unpoisoned(&self.inner.state);
            state.fired = true;
            std::mem::take(&mut state.members)
        };
        for member in members.iter().filter_map(Weak::upgrade) {
            member.fire();
        }
    }
}

/// Wakes `changed` under `lock` when `interrupt` fires, holding both weakly.
pub(crate) fn wake_condvar_on<T: Send + 'static>(
    interrupt: &StreamInterrupt,
    lock: Weak<(Mutex<T>, Condvar)>,
) {
    interrupt.on_fire(move || {
        if let Some(pair) = lock.upgrade() {
            let _guard = pair.0.lock().unwrap_or_else(|error| error.into_inner());
            pair.1.notify_all();
        }
    });
}

/// A capacity-one "something changed" signal (a coalescing wake), like
/// `sync_channel::<()>(1)`, whose receiver can also be woken by a
/// `StreamInterrupt`.
pub fn signal() -> (SignalSender, SignalReceiver) {
    let state = Arc::new((
        Mutex::new(SignalState { pending: false, sender_alive: true, receiver_alive: true }),
        Condvar::new(),
    ));
    (SignalSender { state: state.clone() }, SignalReceiver { state })
}

struct SignalState {
    pending: bool,
    sender_alive: bool,
    receiver_alive: bool,
}

pub struct SignalSender {
    state: Arc<(Mutex<SignalState>, Condvar)>,
}

impl SignalSender {
    pub fn try_send(&self, (): ()) -> Result<(), TrySendError<()>> {
        let mut state = lock_unpoisoned(&self.state.0);
        if !state.receiver_alive {
            return Err(TrySendError::Disconnected(()));
        }
        if state.pending {
            return Err(TrySendError::Full(()));
        }
        state.pending = true;
        drop(state);
        self.state.1.notify_all();
        Ok(())
    }
}

impl Drop for SignalSender {
    fn drop(&mut self) {
        lock_unpoisoned(&self.state.0).sender_alive = false;
        self.state.1.notify_all();
    }
}

pub struct SignalReceiver {
    state: Arc<(Mutex<SignalState>, Condvar)>,
}

impl SignalReceiver {
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn try_recv(&self) -> Result<(), TryRecvError> {
        let mut state = lock_unpoisoned(&self.state.0);
        if std::mem::take(&mut state.pending) {
            Ok(())
        } else if state.sender_alive {
            Err(TryRecvError::Empty)
        } else {
            Err(TryRecvError::Disconnected)
        }
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub fn recv_timeout(&self, timeout: Duration) -> Result<(), RecvTimeoutError> {
        let deadline = Instant::now().checked_add(timeout);
        let mut state = lock_unpoisoned(&self.state.0);
        loop {
            if std::mem::take(&mut state.pending) {
                return Ok(());
            }
            if !state.sender_alive {
                return Err(RecvTimeoutError::Disconnected);
            }
            state = match deadline {
                Some(deadline) => {
                    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                        return Err(RecvTimeoutError::Timeout);
                    };
                    self.state
                        .1
                        .wait_timeout(state, remaining)
                        .unwrap_or_else(PoisonError::into_inner)
                        .0
                }
                None => self.state.1.wait(state).unwrap_or_else(PoisonError::into_inner),
            };
        }
    }

    /// Wakes a blocked `recv_until_interrupted` when `interrupt` fires.
    pub fn wake_on(&self, interrupt: &StreamInterrupt) {
        wake_condvar_on(interrupt, Arc::downgrade(&self.state));
    }

    /// Blocks for a signal. Returns `Timeout` once `interrupt` has fired
    /// and no signal is pending, `Disconnected` when the sender is gone.
    pub fn recv_until_interrupted(
        &self,
        interrupt: &StreamInterrupt,
    ) -> Result<(), RecvTimeoutError> {
        let mut state = lock_unpoisoned(&self.state.0);
        loop {
            if std::mem::take(&mut state.pending) {
                return Ok(());
            }
            if !state.sender_alive {
                return Err(RecvTimeoutError::Disconnected);
            }
            if interrupt.is_fired() {
                return Err(RecvTimeoutError::Timeout);
            }
            state = self.state.1.wait(state).unwrap_or_else(PoisonError::into_inner);
        }
    }
}

impl Drop for SignalReceiver {
    fn drop(&mut self) {
        lock_unpoisoned(&self.state.0).receiver_alive = false;
    }
}

#[cfg(test)]
#[path = "stream_interrupt_tests.rs"]
mod tests;
