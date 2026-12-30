//! Process-wide environment lock and RAII restorer for consolidated env-mutating test binaries.
//!
//! Env-mutating tests in `stand_in_env_tests` and `deny_env_tests` acquire [`lock`] (async) or
//! [`lock_blocking`] (sync) as their first local (exclusive write lock) so it is held until all
//! other locals drop. Non-mutating sibling tests in the same binary may acquire [`read`] (async)
//! or [`read_blocking`] (sync) (shared read lock) so they run concurrently with each other while
//! never observing an env mutation from a sibling test.
//! Mutations go through [`set`] and [`remove`], which record the prior value once per key
//! and restore every touched variable in reverse order in [`Drop`] before releasing the lock.

#![allow(dead_code)]

use std::ffi::{OsStr, OsString};
use std::sync::Mutex as StdMutex;
use tokio::sync::{
    RwLock as AsyncRwLock, RwLockReadGuard as AsyncRwLockReadGuard,
    RwLockWriteGuard as AsyncRwLockWriteGuard,
};

static ENV_LOCK: AsyncRwLock<()> = AsyncRwLock::const_new(());
static SAVED: StdMutex<Vec<(OsString, Option<OsString>)>> = StdMutex::new(Vec::new());

pub struct EnvReadGuard {
    _lock: AsyncRwLockReadGuard<'static, ()>,
}

pub struct EnvGuard {
    _lock: AsyncRwLockWriteGuard<'static, ()>,
}

pub async fn read() -> EnvReadGuard {
    let lock = ENV_LOCK.read().await;
    EnvReadGuard { _lock: lock }
}

pub fn read_blocking() -> EnvReadGuard {
    let lock = ENV_LOCK.blocking_read();
    EnvReadGuard { _lock: lock }
}

pub async fn lock() -> EnvGuard {
    let lock = ENV_LOCK.write().await;
    EnvGuard { _lock: lock }
}

pub fn lock_blocking() -> EnvGuard {
    let lock = ENV_LOCK.blocking_write();
    EnvGuard { _lock: lock }
}

fn remember(key: &OsStr) {
    debug_assert!(
        ENV_LOCK.try_read().is_err(),
        "env_guard::lock() (write lock) must be held before mutating env"
    );
    let mut saved = SAVED.lock().unwrap_or_else(|e| e.into_inner());
    if !saved.iter().any(|(k, _)| k.as_os_str() == key) {
        saved.push((key.to_os_string(), std::env::var_os(key)));
    }
}

pub fn set(key: impl AsRef<OsStr>, value: impl AsRef<OsStr>) {
    let key = key.as_ref();
    remember(key);
    // SAFETY: serialized across every test in this binary via `ENV_LOCK`.
    unsafe { std::env::set_var(key, value) };
}

pub fn remove(key: impl AsRef<OsStr>) {
    let key = key.as_ref();
    remember(key);
    // SAFETY: serialized across every test in this binary via `ENV_LOCK`.
    unsafe { std::env::remove_var(key) };
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        let entries: Vec<_> = {
            let mut saved = SAVED.lock().unwrap_or_else(|e| e.into_inner());
            saved.drain(..).collect()
        };
        for (key, prev) in entries.into_iter().rev() {
            // SAFETY: `_lock` is still held until after `Drop::drop` finishes.
            unsafe {
                match prev {
                    Some(val) => std::env::set_var(&key, val),
                    None => std::env::remove_var(&key),
                }
            }
        }
    }
}
