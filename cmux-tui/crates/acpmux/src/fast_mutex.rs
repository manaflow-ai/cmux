//! Inline, zero-heap-allocation mutex backed by `parking_lot::Mutex` with a
//! `std::sync::Mutex`-compatible API.
//!
//! On macOS, `std::sync::Mutex` lazily heap-allocates a 64-byte `Box<pthread_mutex_t>` on
//! first lock and takes 16 bytes inline (pointer + poison flag + padding). `Session` holds
//! ~100 sync mutexes per loaded chat; across 1,700 chats that creates ~28,000 heap-allocated
//! `pthread_mutex_t` objects and >1.5 KB of inline lock overhead per `Session`.
//!
//! `parking_lot::Mutex` stores its lock word in a single inline byte (`AtomicU8`) with zero
//! heap allocation on lock. Keeping `lock()` / `try_lock()` / `lock_or_recover()` signatures
//! compatible with `std::sync::Mutex` lets callers keep using `clippy::await_holding_lock`
//! (which recognizes `parking_lot::MutexGuard`) with zero call-site churn.

use std::fmt;
use std::sync::{LockResult, TryLockError, TryLockResult};

/// A non-poisoning, 1-byte-inline mutex backed by `parking_lot::Mutex`.
#[derive(Default)]
pub(crate) struct FastMutex<T: ?Sized>(parking_lot::Mutex<T>);

impl<T> FastMutex<T> {
    /// Creates a new unlocked mutex containing `value`.
    pub(crate) const fn new(value: T) -> Self {
        Self(parking_lot::const_mutex(value))
    }

    /// Consumes the mutex, returning the inner value.
    #[allow(dead_code)]
    pub(crate) fn into_inner(self) -> LockResult<T> {
        Ok(self.0.into_inner())
    }
}

impl<T: ?Sized> FastMutex<T> {
    /// Acquires the mutex, returning a `std::sync::Mutex`-compatible `LockResult`.
    /// `parking_lot::Mutex` never poisons, so this always returns `Ok`.
    #[inline]
    pub(crate) fn lock(&self) -> LockResult<parking_lot::MutexGuard<'_, T>> {
        Ok(self.0.lock())
    }

    /// Acquires the mutex directly without a `Result` wrapper (mirrors `LockExt::lock_or_recover`).
    #[inline]
    pub(crate) fn lock_or_recover(&self) -> parking_lot::MutexGuard<'_, T> {
        self.0.lock()
    }

    /// Attempts to acquire the mutex without blocking.
    #[inline]
    pub(crate) fn try_lock(&self) -> TryLockResult<parking_lot::MutexGuard<'_, T>> {
        self.0.try_lock().ok_or(TryLockError::WouldBlock)
    }

    /// Returns a mutable reference to the underlying data.
    #[inline]
    #[allow(dead_code)]
    pub(crate) fn get_mut(&mut self) -> LockResult<&mut T> {
        Ok(self.0.get_mut())
    }
}

impl<T: ?Sized + fmt::Debug> fmt::Debug for FastMutex<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&self.0, f)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn fast_mutex_is_one_byte_inline_and_shrinks_fields() {
        assert_eq!(std::mem::size_of::<FastMutex<()>>(), 1);
        assert!(
            std::mem::size_of::<FastMutex<()>>() < std::mem::size_of::<std::sync::Mutex<()>>(),
            "FastMutex<()> ({} B) must be smaller than std::sync::Mutex<()> ({} B)",
            std::mem::size_of::<FastMutex<()>>(),
            std::mem::size_of::<std::sync::Mutex<()>>()
        );
        assert_eq!(std::mem::size_of::<FastMutex<bool>>(), 2);
        assert!(
            std::mem::size_of::<FastMutex<bool>>() < std::mem::size_of::<std::sync::Mutex<bool>>(),
            "FastMutex<bool> ({} B) must be smaller than std::sync::Mutex<bool> ({} B)",
            std::mem::size_of::<FastMutex<bool>>(),
            std::mem::size_of::<std::sync::Mutex<bool>>()
        );
        assert!(
            std::mem::size_of::<FastMutex<Option<String>>>()
                <= std::mem::size_of::<std::sync::Mutex<Option<String>>>(),
            "FastMutex<Option<String>> ({} B) must not exceed std::sync::Mutex<Option<String>> ({} B)",
            std::mem::size_of::<FastMutex<Option<String>>>(),
            std::mem::size_of::<std::sync::Mutex<Option<String>>>()
        );
        #[cfg(target_os = "macos")]
        assert!(
            std::mem::size_of::<FastMutex<Option<String>>>()
                < std::mem::size_of::<std::sync::Mutex<Option<String>>>(),
            "on macOS FastMutex<Option<String>> ({} B) must shrink below std::sync::Mutex<Option<String>> ({} B)",
            std::mem::size_of::<FastMutex<Option<String>>>(),
            std::mem::size_of::<std::sync::Mutex<Option<String>>>()
        );
        // Log Session inline size for diagnostic visibility in test output.
        let session_size = std::mem::size_of::<crate::hub::Session>();
        eprintln!(
            "MEASURED size_of::<Session>() = {session_size} B, FastMutex<()> = {} B, std::sync::Mutex<()> = {} B",
            std::mem::size_of::<FastMutex<()>>(),
            std::mem::size_of::<std::sync::Mutex<()>>()
        );
        assert!(session_size > 0);
    }

    #[test]
    fn fast_mutex_lock_try_lock_and_unwind_recovery_work() {
        let m = Arc::new(FastMutex::new(1u64));
        {
            let mut g = m.lock().unwrap_or_else(|e| e.into_inner());
            assert!(matches!(m.try_lock(), Err(TryLockError::WouldBlock)));
            *g = 2;
        }
        assert_eq!(*m.lock_or_recover(), 2);

        let m2 = Arc::clone(&m);
        let _ = std::thread::spawn(move || {
            let mut g = m2.lock_or_recover();
            *g = 3;
            panic!("unwind while holding FastMutex");
        })
        .join();
        assert_eq!(*m.lock().unwrap(), 3);
    }
}
