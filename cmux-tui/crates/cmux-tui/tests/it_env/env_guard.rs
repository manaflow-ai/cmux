//! Process-wide environment lock and RAII restorer for consolidated env-mutating test binaries.

#![allow(dead_code)]

use std::ffi::{OsStr, OsString};
use std::sync::Mutex as StdMutex;
use tokio::sync::{Mutex as AsyncMutex, MutexGuard as AsyncMutexGuard};

static ENV_LOCK: AsyncMutex<()> = AsyncMutex::const_new(());
static SAVED: StdMutex<Vec<(OsString, Option<OsString>)>> = StdMutex::new(Vec::new());

pub struct EnvGuard {
    _lock: AsyncMutexGuard<'static, ()>,
}

pub async fn lock() -> EnvGuard {
    let lock = ENV_LOCK.lock().await;
    EnvGuard { _lock: lock }
}

pub fn lock_blocking() -> EnvGuard {
    let lock = ENV_LOCK.blocking_lock();
    EnvGuard { _lock: lock }
}

fn remember(key: &OsStr) {
    debug_assert!(
        ENV_LOCK.try_lock().is_err(),
        "env_guard::lock() must be held before mutating env"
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
