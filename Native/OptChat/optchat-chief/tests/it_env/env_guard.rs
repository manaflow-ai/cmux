//! Process-wide environment lock and RAII restorer for `it_env`.
//!
//! Every `#[test]` in `it_env` acquires [`lock`] so env-mutating tests never
//! race with sibling tests in the same binary, and every variable written or
//! removed via [`EnvGuard`] is restored to its prior value on drop (including
//! on panic) before the mutex is released.

use std::ffi::{OsStr, OsString};
use std::sync::{Mutex, MutexGuard};

static ENV_LOCK: Mutex<()> = Mutex::new(());

pub struct EnvGuard {
    _lock: MutexGuard<'static, ()>,
    saved: Vec<(OsString, Option<OsString>)>,
}

pub fn lock() -> EnvGuard {
    let guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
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
        // SAFETY: every test in `it_env` holds `ENV_LOCK` for its entire run.
        unsafe { std::env::set_var(key, value) };
    }

    pub fn remove(&mut self, key: impl AsRef<OsStr>) {
        let key = key.as_ref();
        self.remember(key);
        // SAFETY: every test in `it_env` holds `ENV_LOCK` for its entire run.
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
