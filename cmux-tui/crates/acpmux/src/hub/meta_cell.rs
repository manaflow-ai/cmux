//! A chat's metadata behind its lock, shared as a snapshot instead of copied.
//!
//! A row build read the whole `SessionMeta` as a clone (titles, names, pull requests, the last
//! turn's JSON): with 25 chats streaming that clone was over a third of building their rows.
//! [`MetaCell::shared`] hands out the held `Arc` instead; a change through the lock copies the
//! metadata only while such a snapshot is still out ([`Arc::make_mut`]), never otherwise.

use std::ops::{Deref, DerefMut};
use std::sync::{Arc, LockResult, Mutex, MutexGuard, PoisonError};

use crate::store::SessionMeta;

pub struct MetaCell(Mutex<Arc<SessionMeta>>);

/// The locked metadata: reads see it in place, a write copies it first only when a snapshot
/// of it is still held elsewhere.
pub struct MetaGuard<'a>(MutexGuard<'a, Arc<SessionMeta>>);

impl MetaCell {
    pub fn new(meta: SessionMeta) -> Self {
        Self(Mutex::new(Arc::new(meta)))
    }

    /// As [`Mutex::lock`]: a poisoned lock still hands back its guard in the error.
    pub fn lock(&self) -> LockResult<MetaGuard<'_>> {
        match self.0.lock() {
            Ok(guard) => Ok(MetaGuard(guard)),
            Err(poisoned) => Err(PoisonError::new(MetaGuard(poisoned.into_inner()))),
        }
    }

    /// As [`crate::no_panic::LockExt::lock_or_recover`].
    pub fn lock_or_recover(&self) -> MetaGuard<'_> {
        self.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Never wait for a metadata writer under the turn lock.
    pub(in crate::hub) fn at_revision(&self, expected: u64) -> bool {
        self.0.try_lock().is_ok_and(|m| m.last_seq == expected)
    }

    /// The metadata as it is now, without copying it: later changes leave this snapshot as is.
    pub fn shared(&self) -> Arc<SessionMeta> {
        Arc::clone(&self.lock_or_recover().0)
    }
}

impl From<SessionMeta> for MetaCell {
    fn from(meta: SessionMeta) -> Self {
        Self::new(meta)
    }
}

impl Deref for MetaGuard<'_> {
    type Target = SessionMeta;
    fn deref(&self) -> &SessionMeta {
        &self.0
    }
}

impl DerefMut for MetaGuard<'_> {
    fn deref_mut(&mut self) -> &mut SessionMeta {
        Arc::make_mut(&mut self.0)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    fn meta(title: &str) -> SessionMeta {
        serde_json::from_value(serde_json::json!({
            "schema": crate::store::META_SCHEMA, "id": "s", "name": "s", "harness": "codex",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2, "title": title,
        }))
        .unwrap()
    }

    /// A snapshot shares the held metadata (no copy), and keeps what it saw when the metadata
    /// changes after it; a change with no snapshot out changes it in place.
    #[test]
    fn a_snapshot_shares_the_metadata_and_keeps_what_it_saw() {
        let cell = MetaCell::new(meta("a"));
        let first = cell.shared();
        let second = cell.shared();
        assert!(Arc::ptr_eq(&first, &second), "a snapshot is the held metadata, not a copy");
        cell.lock().unwrap().title = Some("b".to_owned());
        assert_eq!(first.title.as_deref(), Some("a"));
        assert_eq!(cell.shared().title.as_deref(), Some("b"));
        drop((first, second));
        let held = Arc::as_ptr(&cell.shared());
        cell.lock_or_recover().title = Some("c".to_owned());
        assert_eq!(Arc::as_ptr(&cell.shared()), held, "no snapshot out: changed in place");
        assert_eq!(cell.lock_or_recover().title.as_deref(), Some("c"));
    }

    /// A panic while the lock was held leaves its metadata readable, as a poisoned `Mutex` does.
    #[test]
    fn a_poisoned_lock_still_reads_and_writes() {
        let cell = Arc::new(MetaCell::new(meta("a")));
        let held = Arc::clone(&cell);
        let _ = std::thread::spawn(move || {
            let _guard = held.lock().unwrap();
            panic!("poison it");
        })
        .join();
        assert!(cell.lock().is_err());
        cell.lock().unwrap_or_else(PoisonError::into_inner).title = Some("b".to_owned());
        assert_eq!(cell.shared().title.as_deref(), Some("b"));
    }
}
