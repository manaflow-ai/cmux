//! A std mutex whose waiters never park a tokio worker.
//!
//! A sync lock that async code takes is a trap under load. A holder that is slow for any
//! reason (a write and sync, a clone of a large book, page faults on a swapping Mac) holds
//! every waiter, and on a worker each waiter is a whole worker gone. Leo's daemon, 2026-11-22
//! (load 73 on 15 cores): its workers sat in `__psynch_mutexwait` on the outbox's book
//! (`Hub::status`, `deliver`, a peer journal restore), and `ls` and every hello found no
//! worker to run on. Here a take tries the lock first. Only a wait for another holder runs off
//! the runtime's workers ([`crate::qos::off_worker`]): the worker hands its other tasks to a
//! new one, and only this task waits. A thread outside the runtime waits in place.
//!
//! [`RwLock`] is the same for a std RwLock, which on macOS queues every new reader behind a
//! waiting writer: Leo's second sample, 6 min later, had 16 workers waiting to read
//! `ForkView::dropping` (every chat's log read) behind one fork's meta save, itself behind a
//! long read.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{LockResult, MutexGuard, RwLockReadGuard, RwLockWriteGuard, TryLockError};

#[derive(Default, Debug)]
pub(crate) struct Mutex<T>(std::sync::Mutex<T>);

impl<T> Mutex<T> {
    #[cfg(test)]
    pub(crate) const fn new(value: T) -> Self {
        Self(std::sync::Mutex::new(value))
    }

    /// The lock if no one holds it now (a poisoned one too), else None. Never waits.
    pub(crate) fn try_lock(&self) -> Option<MutexGuard<'_, T>> {
        match self.0.try_lock() {
            Ok(guard) => Some(guard),
            Err(TryLockError::Poisoned(poisoned)) => Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }

    /// [`std::sync::Mutex::lock`], but a wait for another holder leaves the runtime's workers.
    pub(crate) fn lock(&self) -> LockResult<MutexGuard<'_, T>> {
        match self.0.try_lock() {
            Ok(guard) => Ok(guard),
            Err(TryLockError::Poisoned(poisoned)) => Err(poisoned),
            Err(TryLockError::WouldBlock) => crate::qos::off_worker(|| self.0.lock()),
        }
    }
}

/// A std RwLock whose waits leave the runtime's workers, as [`Mutex`]'s do, with how many
/// background reads ([`Self::read_held`]) hold or wait for it now.
#[derive(Default, Debug)]
pub(crate) struct RwLock<T>(std::sync::RwLock<T>, AtomicUsize);

/// How long [`RwLock::write_unless_slow`] stays out of the lock's queue while a background read
/// holds it. A background checkpoint's scan of cold segments held a read for minutes on Leo's
/// NIGHTLY (2026-12-09 04Z, attach p50 15 s).
// timeout: not a deadline; past it the writer queues as `write` does.
const SLOW_READ_PATIENCE: std::time::Duration = std::time::Duration::from_secs(30);

/// A read hold of [`RwLock`] from [`RwLock::read_held`], counted while it lives when background
/// work took it.
pub(crate) struct ReadHold<'a, T> {
    _guard: RwLockReadGuard<'a, T>,
    background: Option<&'a AtomicUsize>,
}

impl<T> Drop for ReadHold<'_, T> {
    fn drop(&mut self) {
        if let Some(count) = self.background {
            count.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

impl<T> RwLock<T> {
    #[cfg(test)]
    pub(crate) const fn new(value: T) -> Self {
        Self(std::sync::RwLock::new(value), AtomicUsize::new(0))
    }

    /// [`Self::read`] (a poisoned lock's too), counted while it lives when this thread runs
    /// background work (`qos::background`): [`Self::write_unless_slow`] then stays out of the
    /// queue. Counted before the wait, so a writer that comes meanwhile does not queue in front.
    pub(crate) fn read_held(&self) -> ReadHold<'_, T> {
        let background = crate::qos::in_background().then_some(&self.1);
        if let Some(count) = background {
            count.fetch_add(1, Ordering::SeqCst);
        }
        ReadHold { _guard: self.read().unwrap_or_else(|e| e.into_inner()), background }
    }

    /// [`std::sync::RwLock::read`], but a wait leaves the runtime's workers.
    pub(crate) fn read(&self) -> LockResult<RwLockReadGuard<'_, T>> {
        match self.0.try_read() {
            Ok(guard) => Ok(guard),
            Err(TryLockError::Poisoned(poisoned)) => Err(poisoned),
            Err(TryLockError::WouldBlock) => crate::qos::off_worker(|| self.0.read()),
        }
    }

    /// [`std::sync::RwLock::write`], but a wait leaves the runtime's workers (tests: production
    /// writers take [`Self::write_unless`]).
    #[cfg(test)]
    pub(crate) fn write(&self) -> LockResult<RwLockWriteGuard<'_, T>> {
        match self.0.try_write() {
            Ok(guard) => Ok(guard),
            Err(TryLockError::Poisoned(poisoned)) => Err(poisoned),
            Err(TryLockError::WouldBlock) => crate::qos::off_worker(|| self.0.write()),
        }
    }

    /// The write lock, but while `slow_holder()` says a long read holds the lock (background
    /// work's scan of cold segments), it does not stand in the lock's queue: it tries again after
    /// waits that grow from 1 ms to 50 ms, for at most `patience`. Otherwise, and past `patience`,
    /// it waits in the queue as a plain `write` does. A queued writer holds every new reader
    /// behind it (module docs), so a writer queued behind one long read stalls every other read
    /// for the rest of it: Leo's NIGHTLY, 2026-12-09 04Z, a chat's stop (`ForkView::delete`)
    /// queued behind a background checkpoint's scan, and every chat's log read,
    /// `prompt_stop_set` and list row queued behind that stop (attach p50 15 s). Behind short
    /// reads only, it queues at once, so reads that keep overlapping never starve it. The waits
    /// leave the runtime's workers, as a plain `write`'s does.
    pub(crate) fn write_unless(
        &self,
        slow_holder: impl Fn() -> bool,
        patience: std::time::Duration,
    ) -> LockResult<RwLockWriteGuard<'_, T>> {
        match self.0.try_write() {
            Ok(guard) => return Ok(guard),
            Err(TryLockError::Poisoned(poisoned)) => return Err(poisoned),
            Err(TryLockError::WouldBlock) => {}
        }
        crate::qos::off_worker(|| {
            use cmux_tui_util::retry::{Attempt, Patience};
            Patience::new("a long read of this lock to end", patience)
                .quiet()
                .spaced(std::time::Duration::from_millis(1), std::time::Duration::from_millis(50))
                .run(|| {
                    if !slow_holder() {
                        return Ok(self.0.write());
                    }
                    match self.0.try_write() {
                        Ok(guard) => Ok(Ok(guard)),
                        Err(TryLockError::Poisoned(poisoned)) => Ok(Err(poisoned)),
                        Err(TryLockError::WouldBlock) => Err(Attempt::Retry(())),
                    }
                })
                .unwrap_or_else(|()| self.0.write())
        })
    }

    /// [`Self::write_unless`] while a background read ([`Self::read_held`]) holds the lock, for
    /// [`SLOW_READ_PATIENCE`].
    pub(crate) fn write_unless_slow(&self) -> LockResult<RwLockWriteGuard<'_, T>> {
        self.write_unless(|| self.1.load(Ordering::SeqCst) > 0, SLOW_READ_PATIENCE)
    }

    /// The write lock if no one holds the lock now (a poisoned one too), else None. Never
    /// waits, so it never stands in the queue that every new reader joins behind a waiting
    /// writer (module docs): what can be done on a later pass takes this.
    pub(crate) fn try_write(&self) -> Option<RwLockWriteGuard<'_, T>> {
        match self.0.try_write() {
            Ok(guard) => Some(guard),
            Err(TryLockError::Poisoned(poisoned)) => Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }

    /// Whether a write would wait now (tests: a note before the wait).
    #[cfg(test)]
    pub(crate) fn write_would_wait(&self) -> bool {
        matches!(self.0.try_write(), Err(TryLockError::WouldBlock))
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "worker_lock_tests.rs"]
mod tests;
