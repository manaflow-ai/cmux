//! Typestate ordering primitives for `compat_v12`:
//! - `OrderedLock<'a, ReadOnly | Mutating>` enforces canonical lock order (`kernel -> meta`)
//!   at compile time, eliminating AB-BA deadlocks and torn `(kernel, meta)` reads.
//! - `TreeCommitToken` can only be minted when a strictly monotonic tree revision has been
//!   published on the loss-free `watch::Sender<u64>`.
//! - `TreeSubscription` enforces monotonic per-connection `tree-changed` delivery.

use crate::compat_v12::tree::{V12Meta, build_daemon_tree_locked};
use crate::runtime::{DaemonRuntime, KernelStore};
use cmuxd_kernel::{KernelCommand, KernelState};
use cmuxd_proto::{ErrorEnvelope, EventRecord};
use serde_json::{Value, json};
use std::marker::PhantomData;
use std::sync::{Mutex, MutexGuard};

/// Read-only capability marker for `OrderedLock`.
pub struct ReadOnly;

/// Mutating capability marker for `OrderedLock`.
pub struct Mutating;

/// Sealed proof that a strictly monotonic tree revision was published after an atomic
/// `(kernel -> meta)` update.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TreeCommitToken {
    rev: u64,
}

impl TreeCommitToken {
    pub fn rev(self) -> u64 {
        self.rev
    }
}

/// Compile-time lock-order guard always acquiring `rt.kernel` BEFORE `meta`.
pub struct OrderedLock<'a, Mode> {
    kernel: MutexGuard<'a, KernelStore>,
    meta: MutexGuard<'a, V12Meta>,
    pending_events: Vec<EventRecord>,
    _mode: PhantomData<Mode>,
}

impl<'a, Mode> OrderedLock<'a, Mode> {
    pub fn state(&self) -> &KernelState {
        &self.kernel.state
    }

    pub fn meta(&self) -> &V12Meta {
        &self.meta
    }

    pub fn tree_rev(&self) -> u64 {
        self.meta.effective_tree_rev(self.kernel.state.head_seq.0)
    }
}

impl<'a> OrderedLock<'a, ReadOnly> {
    pub fn read(rt: &'a DaemonRuntime, meta: &'a Mutex<V12Meta>) -> Self {
        let kernel = rt.lock_kernel();
        let meta = V12Meta::lock(meta);
        Self {
            kernel,
            meta,
            pending_events: Vec::new(),
            _mode: PhantomData,
        }
    }
}

impl<'a> OrderedLock<'a, Mutating> {
    pub fn begin(rt: &'a DaemonRuntime, meta: &'a Mutex<V12Meta>) -> Self {
        let kernel = rt.lock_kernel();
        let meta = V12Meta::lock(meta);
        Self {
            kernel,
            meta,
            pending_events: Vec::new(),
            _mode: PhantomData,
        }
    }

    pub fn meta_mut(&mut self) -> &mut V12Meta {
        &mut self.meta
    }

    /// Execute a kernel command while holding both `(kernel -> meta)` locks atomically.
    pub fn apply_kernel(&mut self, cmd: KernelCommand) -> Result<Vec<EventRecord>, ErrorEnvelope> {
        let records = self.kernel.apply_locked(cmd)?;
        self.pending_events.extend(records.iter().cloned());
        Ok(records)
    }

    /// Persist dirty metadata, publish a strictly monotonic tree revision, release locks in
    /// reverse order (`meta`, then `kernel`), and broadcast queued kernel events.
    pub fn commit(mut self, rt: &DaemonRuntime, persist_meta: bool) -> TreeCommitToken {
        if persist_meta {
            self.meta.persist_meta();
        }
        let rev = self.meta.publish_tree_rev(self.kernel.state.head_seq.0);
        let pending = std::mem::take(&mut self.pending_events);
        drop(self.meta);
        drop(self.kernel);
        if !pending.is_empty() {
            rt.broadcast_events(&pending);
        }
        TreeCommitToken { rev }
    }
}

/// Publish a strictly monotonic tree revision for a mutation that already committed kernel state.
pub fn publish_tree_commit(rt: &DaemonRuntime, meta: &Mutex<V12Meta>) -> TreeCommitToken {
    OrderedLock::<Mutating>::begin(rt, meta).commit(rt, false)
}

/// Read the current monotonic tree revision (`max(kernel.head_seq, meta.meta_rev)`).
pub fn current_tree_rev(rt: &DaemonRuntime, meta: &Mutex<V12Meta>) -> u64 {
    OrderedLock::<ReadOnly>::read(rt, meta).tree_rev()
}

/// Per-connection typestate enforcing strictly monotonic, duplicate-free `tree-changed` delivery.
#[derive(Debug, Default)]
pub enum TreeSubscription {
    #[default]
    Unsubscribed,
    Subscribed {
        last_sent_rev: u64,
    },
}

impl TreeSubscription {
    pub fn is_subscribed(&self) -> bool {
        matches!(self, Self::Subscribed { .. })
    }

    pub fn subscribe(&mut self, initial_rev: u64) {
        match self {
            Self::Unsubscribed => {
                *self = Self::Subscribed {
                    last_sent_rev: initial_rev,
                };
            }
            Self::Subscribed { last_sent_rev } => {
                *last_sent_rev = (*last_sent_rev).max(initial_rev);
            }
        }
    }

    /// Snapshot `(kernel -> meta)` atomically and build a `tree-changed` event only when the
    /// daemon's monotonic tree revision has strictly advanced beyond `last_sent_rev`.
    pub fn prepare_if_newer(&mut self, rt: &DaemonRuntime, meta: &Mutex<V12Meta>) -> Option<Value> {
        let Self::Subscribed { last_sent_rev } = self else {
            return None;
        };
        let lock = OrderedLock::<ReadOnly>::read(rt, meta);
        let rev = lock.tree_rev();
        if rev <= *last_sent_rev {
            return None;
        }
        let tree = build_daemon_tree_locked(rt, &lock);
        *last_sent_rev = rev;
        Some(json!({ "event": "tree-changed", "tree": tree }))
    }
}
