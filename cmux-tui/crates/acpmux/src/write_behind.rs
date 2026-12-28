//! A durable write kept off the caller's path: the caller queues what changed and goes on,
//! and one thread per writer does the disk work (a read, a temp file, an fsync, a rename).
//!
//! A game client never touches the disk on its input or connect path: an fsync on a busy disk
//! takes seconds, and a dial or a link coming up that waits on one stalls for no reason
//! (cmuxterm-hq#37116 F2). The memories this serves (the last good route of a daemon or a peer)
//! cost the next launch only the candidates' own order when a write is lost, so they need no
//! write before the caller goes on.
//!
//! Changes queued while a write runs are handed to the next write together, so a flapping
//! link makes one write per disk round, not one per change. Writes run in queue order, one at
//! a time, so the last change queued is the last one on disk.

use cmux_scope::ThreadBuilderExt as _;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

type Write<T> = dyn Fn(Vec<T>) + Send + Sync;

/// One writer: [`WriteBehind::push`] queues a change, a background thread writes.
pub struct WriteBehind<T: Send + 'static> {
    shared: Arc<Shared<T>>,
}

struct Shared<T> {
    state: Mutex<State<T>>,
    /// Signalled when the queue empties and no write runs.
    idle: Condvar,
    write: Box<Write<T>>,
}

struct State<T> {
    pending: Vec<T>,
    /// A thread is writing (or about to take the queue).
    running: bool,
}

impl<T: Send + 'static> std::fmt::Debug for WriteBehind<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WriteBehind").finish_non_exhaustive()
    }
}

impl<T: Send + 'static> WriteBehind<T> {
    /// A writer that hands each batch of queued changes, oldest first, to `write`.
    pub fn new(write: impl Fn(Vec<T>) + Send + Sync + 'static) -> Self {
        Self {
            shared: Arc::new(Shared {
                state: Mutex::new(State { pending: Vec::new(), running: false }),
                idle: Condvar::new(),
                write: Box::new(write),
            }),
        }
    }

    /// Queue `change`; returns at once. A write starts on a thread unless one already runs (it
    /// takes this change on its next round).
    pub fn push(&self, change: T) {
        {
            let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
            state.pending.push(change);
            if state.running {
                return;
            }
            state.running = true;
        }
        let shared = self.shared.clone();
        let spawned = std::thread::Builder::new()
            .name("write-behind".into())
            .spawn_erased(move || drain(&shared));
        if spawned.is_err() {
            // No thread to be had: write here, as before, rather than lose the change.
            drain(&self.shared);
        }
    }

    /// Wait until every change queued so far is written, at most `bound`. Whether it was.
    pub fn flush(&self, bound: Duration) -> bool {
        let deadline = Instant::now() + bound;
        let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
        while state.running || !state.pending.is_empty() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            state = self.shared.idle.wait_timeout(state, left).unwrap_or_else(|e| e.into_inner()).0;
        }
        true
    }
}

/// Write batches until the queue is empty, then mark the writer idle.
fn drain<T>(shared: &Shared<T>) {
    loop {
        let batch = {
            let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
            if state.pending.is_empty() {
                state.running = false;
                shared.idle.notify_all();
                return;
            }
            std::mem::take(&mut state.pending)
        };
        // A panicking write must not leave the writer marked running forever.
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| (shared.write)(batch)));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "write_behind_tests.rs"]
mod tests;
