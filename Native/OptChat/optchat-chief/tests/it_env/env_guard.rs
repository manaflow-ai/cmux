//! Process-wide environment lock and RAII restorer for `it_env`.
//!
//! Env-mutating tests acquire [`lock`] (exclusive write lock) and restore any
//! environment variables they change on drop (including on panic) before the
//! lock is released. Non-mutating tests in the same binary acquire [`read`]
//! (shared read lock) so they can run in parallel with each other while never
//! observing an env mutation from a sibling test.

use std::ffi::{OsStr, OsString};
use std::sync::{RwLock, RwLockReadGuard, RwLockWriteGuard};

static ENV_LOCK: RwLock<()> = RwLock::new(());

pub struct EnvReadGuard {
    _lock: RwLockReadGuard<'static, ()>,
}

pub struct EnvGuard {
    _lock: RwLockWriteGuard<'static, ()>,
    saved: Vec<(OsString, Option<OsString>)>,
}

pub fn read() -> EnvReadGuard {
    let guard = ENV_LOCK.read().unwrap_or_else(|e| e.into_inner());
    EnvReadGuard { _lock: guard }
}

pub fn lock() -> EnvGuard {
    let guard = ENV_LOCK.write().unwrap_or_else(|e| e.into_inner());
    EnvGuard {
        _lock: guard,
        saved: Vec::new(),
    }
}

impl EnvGuard {
    fn remember(&mut self, key: &OsStr) {
        if !self.saved.iter().any(|(k, _)| k.as_os_str() == key) {
            self.saved.push((key.to_os_string(), std::env::var_os(key)));
        }
    }

    pub fn set(&mut self, key: impl AsRef<OsStr>, value: impl AsRef<OsStr>) {
        let key = key.as_ref();
        self.remember(key);
        // SAFETY: every test in `it_env` holds `ENV_LOCK` (write for mutators,
        // read for non-mutators) for its entire run.
        unsafe { std::env::set_var(key, value) };
    }

    pub fn remove(&mut self, key: impl AsRef<OsStr>) {
        let key = key.as_ref();
        self.remember(key);
        // SAFETY: every test in `it_env` holds `ENV_LOCK` (write for mutators,
        // read for non-mutators) for its entire run.
        unsafe { std::env::remove_var(key) };
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        for (key, prev) in self.saved.drain(..).rev() {
            // SAFETY: `_lock` is still held until after `Drop::drop` returns.
            unsafe {
                match prev {
                    Some(val) => std::env::set_var(&key, val),
                    None => std::env::remove_var(&key),
                }
            }
        }
    }
}
