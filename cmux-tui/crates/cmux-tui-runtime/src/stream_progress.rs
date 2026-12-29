//! Terminal stream progress: the revision counter and waiters that tell
//! clear-history and resource waits when terminal output, geometry or
//! reconnects changed the stream.

#[cfg(any(test, feature = "test-support"))]
use std::sync::atomic::AtomicBool;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

use crate::panic_free::RecoverPoison;
use crate::resource_wait_wake::ResourceWaitWake;

pub struct TerminalStreamProgress {
    revision: AtomicU64,
    /// Active condvar waiters + active resource waiters + latched clear-history wait.
    /// When zero, `notify()` completes lock-free with a single atomic increment + load.
    slow_waiters: AtomicUsize,
    resource_waiter_count: AtomicUsize,
    next_resource_waiter_id: AtomicU64,
    state: Mutex<TerminalStreamProgressState>,
    changed: Condvar,
    #[cfg(any(test, feature = "test-support"))]
    has_before_notify_hook: AtomicBool,
    #[cfg(any(test, feature = "test-support"))]
    test_before_notify: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

#[derive(Default)]
struct TerminalStreamProgressState {
    waiters: usize,
    resource_waiters: Vec<(u64, Weak<ResourceWaitWake>)>,
    #[cfg(any(test, feature = "test-support"))]
    resource_subscriptions: u64,
    clear_history_wait: Option<ClearHistoryWaitState>,
}

struct ClearHistoryWaitState {
    deadline: Instant,
    revision: u64,
    // Timed-out waits leave this state latched at zero only while the stream
    // revision is unchanged. Queued repeats then fail without restarting the
    // full timeout, while concurrent callers share one deadline.
    waiters: usize,
}

pub struct ClearHistoryWaitLease<'a> {
    progress: &'a TerminalStreamProgress,
    deadline: Instant,
    timed_out: bool,
}

/// One-shot terminal-stream wakeup. Registering before reading the viewport
/// closes the read/wait race, while cancellation and writer shutdown can wake
/// the same blocking primitive without a polling deadline.
pub struct TerminalStreamSubscription<'a> {
    progress: &'a TerminalStreamProgress,
    waiter_id: u64,
    wake: Arc<ResourceWaitWake>,
}

impl ClearHistoryWaitLease<'_> {
    pub fn deadline(&self) -> Instant {
        self.deadline
    }

    pub fn mark_timed_out(&mut self) {
        self.timed_out = true;
    }
}

impl Drop for ClearHistoryWaitLease<'_> {
    fn drop(&mut self) {
        self.progress.finish_clear_history_wait(self.timed_out);
    }
}

impl Default for TerminalStreamProgress {
    fn default() -> Self {
        Self {
            revision: AtomicU64::new(0),
            slow_waiters: AtomicUsize::new(0),
            resource_waiter_count: AtomicUsize::new(0),
            next_resource_waiter_id: AtomicU64::new(1),
            state: Mutex::new(TerminalStreamProgressState::default()),
            changed: Condvar::new(),
            #[cfg(any(test, feature = "test-support"))]
            has_before_notify_hook: AtomicBool::new(false),
            #[cfg(any(test, feature = "test-support"))]
            test_before_notify: Mutex::new(None),
        }
    }
}

impl TerminalStreamProgress {
    #[inline]
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }

    #[inline]
    pub fn notify(&self) {
        #[cfg(any(test, feature = "test-support"))]
        if self.has_before_notify_hook.load(Ordering::Acquire)
            && let Some(hook) = self.test_before_notify.lock().recover_poison().clone()
        {
            hook();
        }
        // SeqCst pairs with `slow_waiters.fetch_add(1, SeqCst)` before reading `revision`
        // in waiters/subscribers, so no waiter can miss a notification on the lock-free path.
        self.revision.fetch_add(1, Ordering::SeqCst);
        if self.slow_waiters.load(Ordering::SeqCst) == 0 {
            return;
        }
        self.notify_slow();
    }

    #[cold]
    fn notify_slow(&self) {
        let mut state = self.state.lock().recover_poison();
        // An expired budget is retained only while the stream is unchanged.
        // Active waiters keep their original deadline across fragmented output.
        if state.clear_history_wait.as_ref().is_some_and(|wait| wait.waiters == 0) {
            state.clear_history_wait = None;
            self.slow_waiters.fetch_sub(1, Ordering::SeqCst);
        }
        if state.waiters > 0 {
            self.changed.notify_all();
        }
        if state.resource_waiters.is_empty() {
            return;
        }
        let drained = state.resource_waiters.len();
        self.resource_waiter_count.fetch_sub(drained, Ordering::Release);
        self.slow_waiters.fetch_sub(drained, Ordering::SeqCst);

        // Fast inline path for the common case (1..=4 waiters) avoids heap allocation
        // and preserves `state.resource_waiters` capacity for future subscriptions.
        if drained <= 4 {
            let mut inline: [Option<Arc<ResourceWaitWake>>; 4] = [None, None, None, None];
            let mut count = 0usize;
            for (_, weak) in state.resource_waiters.drain(..) {
                if let Some(wake) = weak.upgrade()
                    && let Some(slot) = inline.get_mut(count)
                {
                    *slot = Some(wake);
                    count = count.saturating_add(1);
                }
            }
            drop(state);
            for wake in inline.into_iter().flatten() {
                wake.notify();
            }
            return;
        }

        let wakes: Vec<Arc<ResourceWaitWake>> =
            state.resource_waiters.drain(..).filter_map(|(_, waiter)| waiter.upgrade()).collect();
        drop(state);
        for wake in wakes {
            wake.notify();
        }
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_before_notify_hook(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        let mut guard = self.test_before_notify.lock().recover_poison();
        self.has_before_notify_hook.store(hook.is_some(), Ordering::Release);
        *guard = hook;
    }

    pub fn notify_reconnect(&self) {
        self.notify();
    }

    pub fn subscribe(&self) -> TerminalStreamSubscription<'_> {
        let waiter_id = self.next_resource_waiter_id.fetch_add(1, Ordering::Relaxed);
        let wake = Arc::new(ResourceWaitWake::default());
        let mut state = self.state.lock().recover_poison();
        self.slow_waiters.fetch_add(1, Ordering::SeqCst);
        self.resource_waiter_count.fetch_add(1, Ordering::Release);
        state.resource_waiters.push((waiter_id, Arc::downgrade(&wake)));
        #[cfg(any(test, feature = "test-support"))]
        {
            state.resource_subscriptions = state.resource_subscriptions.wrapping_add(1);
        }
        TerminalStreamSubscription { progress: self, waiter_id, wake }
    }

    pub fn begin_clear_history_wait(&self, timeout: Duration) -> ClearHistoryWaitLease<'_> {
        let mut state = self.state.lock().recover_poison();
        let revision = self.revision.load(Ordering::SeqCst);
        let installed = state.clear_history_wait.is_none();
        let wait = state.clear_history_wait.get_or_insert_with(|| ClearHistoryWaitState {
            deadline: Instant::now().checked_add(timeout).unwrap_or_else(Instant::now),
            revision,
            waiters: 0,
        });
        if installed {
            self.slow_waiters.fetch_add(1, Ordering::SeqCst);
        }
        wait.waiters = wait.waiters.saturating_add(1);
        ClearHistoryWaitLease { progress: self, deadline: wait.deadline, timed_out: false }
    }

    fn finish_clear_history_wait(&self, timed_out: bool) {
        let mut state = self.state.lock().recover_poison();
        let current_revision = self.revision.load(Ordering::SeqCst);
        let clear_wait = {
            let Some(wait) = state.clear_history_wait.as_mut() else {
                return;
            };
            debug_assert!(wait.waiters > 0);
            wait.waiters = wait.waiters.saturating_sub(1);
            wait.waiters == 0 && (!timed_out || wait.revision != current_revision)
        };
        if clear_wait {
            state.clear_history_wait = None;
            self.slow_waiters.fetch_sub(1, Ordering::SeqCst);
        }
    }

    pub fn wait_for_change(&self, observed: u64, deadline: Instant) -> Option<u64> {
        self.wait_for_change_until(observed, Some(deadline))
    }

    pub fn wait_for_change_until(&self, observed: u64, deadline: Option<Instant>) -> Option<u64> {
        let current = self.revision.load(Ordering::Acquire);
        if current != observed {
            return Some(current);
        }
        let mut state = self.state.lock().recover_poison();
        self.slow_waiters.fetch_add(1, Ordering::SeqCst);
        state.waiters = state.waiters.saturating_add(1);
        let result = loop {
            let current = self.revision.load(Ordering::SeqCst);
            if current != observed {
                break Some(current);
            }
            match deadline {
                Some(deadline) => {
                    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                        break None;
                    };
                    let (next, timeout) =
                        self.changed.wait_timeout(state, remaining).recover_poison();
                    state = next;
                    let after = self.revision.load(Ordering::SeqCst);
                    if after != observed {
                        break Some(after);
                    }
                    if timeout.timed_out() {
                        break None;
                    }
                }
                None => state = self.changed.wait(state).recover_poison(),
            }
        };
        state.waiters = state.waiters.saturating_sub(1);
        self.slow_waiters.fetch_sub(1, Ordering::SeqCst);
        result
    }

    /// A resource subscriber waits on this terminal now.
    #[inline]
    pub fn has_resource_waiters(&self) -> bool {
        self.resource_waiter_count.load(Ordering::Acquire) > 0
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn waiter_count(&self) -> usize {
        let state = self.state.lock().recover_poison();
        state.waiters.saturating_add(state.resource_waiters.len())
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn resource_subscription_count(&self) -> u64 {
        self.state.lock().recover_poison().resource_subscriptions
    }
}

impl TerminalStreamSubscription<'_> {
    pub fn wake(&self) -> Arc<ResourceWaitWake> {
        self.wake.clone()
    }

    pub fn wait_until(&self, deadline: Option<Instant>) -> bool {
        self.wake.wait_until(deadline)
    }
}

impl Drop for TerminalStreamSubscription<'_> {
    fn drop(&mut self) {
        // Fast check: if `notify_slow` already drained all waiters, skip locking.
        if self.progress.resource_waiter_count.load(Ordering::Acquire) == 0 {
            return;
        }
        let mut state = self.progress.state.lock().recover_poison();
        if let Some(pos) = state.resource_waiters.iter().position(|(id, _)| *id == self.waiter_id) {
            state.resource_waiters.swap_remove(pos);
            self.progress.resource_waiter_count.fetch_sub(1, Ordering::Release);
            self.progress.slow_waiters.fetch_sub(1, Ordering::SeqCst);
        }
    }
}
