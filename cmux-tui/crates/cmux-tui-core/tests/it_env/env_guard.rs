//! Process-wide environment lock and RAII restorer for consolidated env-mutating test binaries.
//!
//! Every test in `it_env` acquires [`lock`] as its first local so the lock is held until all
//! other locals drop. Mutations go through [`set`], [`remove`], and [`prepend_path`], which
//! record each key's prior value once and restore every touched variable in reverse order in
//! [`Drop`] before releasing the lock.

#![allow(dead_code)]

use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::sync::{Mutex, MutexGuard};

static ENV_LOCK: Mutex<()> = Mutex::new(());
static SAVED: Mutex<Vec<(OsString, Option<OsString>)>> = Mutex::new(Vec::new());

pub struct EnvGuard {
    _lock: MutexGuard<'static, ()>,
}

pub fn lock() -> EnvGuard {
    let lock = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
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

pub fn prepend_path(dir: &Path) {
    let mut path = dir.as_os_str().to_os_string();
    if let Some(old) = std::env::var_os("PATH") {
        path.push(":");
        path.push(old);
    }
    set("PATH", path);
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
