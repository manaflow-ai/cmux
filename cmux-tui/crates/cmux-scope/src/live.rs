//! Per-scope live task table and fast monotonic-u64 hashing.

use std::collections::HashMap;
use std::fmt;
use std::hash::{BuildHasher, Hasher};
use std::panic::Location;
use std::sync::{Arc, Mutex, PoisonError};

use tokio::task::AbortHandle;

/// Fast non-cryptographic hasher for monotonic `u64` task ids.
#[derive(Default)]
pub(crate) struct U64Hasher(u64);

impl Hasher for U64Hasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        for &byte in bytes {
            self.0 = self.0.wrapping_mul(0x517c_c1b7_2722_0a95).wrapping_add(u64::from(byte));
        }
    }

    #[inline]
    fn write_u64(&mut self, value: u64) {
        self.0 = value.wrapping_mul(0x517c_c1b7_2722_0a95);
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.0 ^ (self.0 >> 32)
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct U64BuildHasher;

impl BuildHasher for U64BuildHasher {
    type Hasher = U64Hasher;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        U64Hasher::default()
    }
}

/// The tasks still running, by id: what each is called and how to abort it.
#[derive(Default)]
pub(crate) struct Live(Mutex<LiveTable>);

/// One live table, under one lock: a task's row and its abort handle, and whether the owner's
/// close is past its wait (`aborting`). A spawn fills in its handle under the same lock, so a
/// task a close could not abort yet (its handle was not in) is aborted by its own spawn.
#[derive(Default)]
pub(crate) struct LiveTable {
    pub(crate) tasks: HashMap<u64, (TaskName, Option<AbortHandle>), U64BuildHasher>,
    pub(crate) aborting: bool,
}

impl Live {
    #[inline]
    pub(crate) fn lock(&self) -> std::sync::MutexGuard<'_, LiveTable> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Fill in task `id`'s abort handle; abort it now when this table's close is past its wait.
    /// A task that already ended removed its row: nothing to fill in.
    #[cfg(test)]
    pub(crate) fn fill_in(&self, id: u64, abort: &AbortHandle) {
        self.fill_in_owned(id, abort.clone());
    }

    pub(crate) fn fill_in_owned(&self, id: u64, abort: AbortHandle) {
        let mut table = self.lock();
        let aborting = table.aborting;
        if let Some((_, slot)) = table.tasks.get_mut(&id) {
            if aborting {
                abort.abort();
            } else {
                *slot = Some(abort);
            }
        }
    }

    /// The close's end: from now on every task of this table, and every one whose spawn has not
    /// filled in its handle yet, is aborted. The names of the ones still running, sorted.
    pub(crate) fn abort_all(&self) -> Vec<String> {
        let mut table = self.lock();
        table.aborting = true;
        if table.tasks.is_empty() {
            return Vec::new();
        }
        let mut names: Vec<String> = table
            .tasks
            .values()
            .map(|(name, abort)| {
                if let Some(abort) = abort {
                    abort.abort();
                }
                name.to_string()
            })
            .collect();
        names.sort();
        names
    }
}

/// Shared list of live tables for a scope and its ancestors, inline for root scopes.
#[derive(Clone)]
pub(crate) enum LiveList {
    One(Arc<Live>),
    Many(Arc<[Arc<Live>]>),
}

impl LiveList {
    #[inline]
    pub(crate) fn as_slice(&self) -> &[Arc<Live>] {
        match self {
            Self::One(live) => std::slice::from_ref(live),
            Self::Many(list) => list,
        }
    }

    pub(crate) fn insert_all(&self, id: u64, name: TaskName) {
        for table in self.as_slice() {
            table.lock().tasks.insert(id, (name, None));
        }
    }

    pub(crate) fn fill_in_all(&self, id: u64, abort: AbortHandle) {
        match self {
            Self::One(live) => live.fill_in_owned(id, abort),
            Self::Many(list) => {
                if let Some((last, rest)) = list.split_last() {
                    for table in rest {
                        table.fill_in_owned(id, abort.clone());
                    }
                    last.fill_in_owned(id, abort);
                }
            }
        }
    }

    pub(crate) fn remove_all(&self, id: u64) {
        for table in self.as_slice() {
            table.lock().tasks.remove(&id);
        }
    }
}

/// What a task is called in a report: its name, or where it was spawned.
#[derive(Clone, Copy, Debug)]
pub(crate) enum TaskName {
    Named(&'static str),
    At(&'static Location<'static>),
}

impl fmt::Display for TaskName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Named(name) => f.write_str(name),
            Self::At(at) => write!(f, "{}:{}", at.file(), at.line()),
        }
    }
}
