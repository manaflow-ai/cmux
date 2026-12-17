//! Immediate-write requests to the launch snapshot writer
//! (`flush-launch-snapshot`, `launch-snapshot-flush-v1`) and their answers.
//! The Mux holds one while the writer (server/launch_snapshot.rs) runs. It
//! sits below `server` so the Mux names no server type for it (RFD 0174
//! slice 5: breaking cmux-tui-core's dependency cycle at `server`).

use crate::MuxEventReceiver;
use crate::panic_free::RecoverPoison;
use std::collections::HashSet;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// Requests for an immediate write (`flush-launch-snapshot`) and their
/// answers. The Mux holds it while the writer runs.
pub(crate) struct LaunchSnapshotFlush {
    /// The writer's events, to wake it (replaced in place when it resubscribes).
    events: Arc<Mutex<MuxEventReceiver>>,
    state: Mutex<FlushState>,
    answered: Condvar,
}

#[derive(Default)]
struct FlushState {
    /// The newest request, and the newest one a write pass answered.
    requested: u64,
    answered: u64,
    /// Whether that pass left the file holding the current snapshot.
    current: bool,
    /// The writer stopped: nothing answers a later request.
    stopped: bool,
    /// Open connections that wrote a native frontend projection.
    writers: HashSet<u64>,
}

impl LaunchSnapshotFlush {
    pub(crate) fn new(events: Arc<Mutex<MuxEventReceiver>>) -> Self {
        Self { events, state: Mutex::new(FlushState::default()), answered: Condvar::new() }
    }

    /// Asks the writer to write now and waits up to `wait` for it. True once
    /// the file holds the snapshot as of this request (written now, or
    /// already the same); false when the write failed, the writer stopped or
    /// `wait` passed.
    pub(crate) fn flush(&self, wait: Duration) -> bool {
        let Some(ticket) = self.request() else { return false };
        let deadline = Instant::now() + wait;
        let mut state = self.state.lock().recover_poison();
        while state.answered < ticket && !state.stopped {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                return false;
            };
            state = self.answered.wait_timeout(state, remaining).recover_poison().0;
        }
        state.answered >= ticket && state.current
    }

    /// [`flush`](Self::flush) with no deadline, for a test's setup write: it
    /// waits for the writer's own answer, not the request's bound. A test's
    /// first request also starts the writer and writes a fresh Mux's first
    /// snapshot, which a loaded runner can take past that bound.
    #[cfg(test)]
    pub(crate) fn flush_answered(&self) -> bool {
        let Some(ticket) = self.request() else { return false };
        let mut state = self.state.lock().recover_poison();
        while state.answered < ticket && !state.stopped {
            state = self.answered.wait(state).recover_poison();
        }
        state.answered >= ticket && state.current
    }

    /// Waits, with no deadline, for the writer to answer every request made
    /// so far (a test's `flush-launch-snapshot` whose reply came after its
    /// bound, or a connection close's request): true once the file holds
    /// the snapshot as of the newest one.
    #[cfg(test)]
    pub(crate) fn answered_so_far(&self) -> bool {
        let mut state = self.state.lock().recover_poison();
        let ticket = state.requested;
        while state.answered < ticket && !state.stopped {
            state = self.answered.wait(state).recover_poison();
        }
        state.answered >= ticket && state.current
    }

    /// Asks for an immediate write and wakes the writer; its ticket, or None
    /// once the writer stopped.
    fn request(&self) -> Option<u64> {
        let ticket = {
            let mut state = self.state.lock().recover_poison();
            if state.stopped {
                return None;
            }
            state.requested += 1;
            state.requested
        };
        self.events.lock().recover_poison().wake();
        Some(ticket)
    }

    /// `client` wrote a native frontend projection (`put-frontend-projection`):
    /// it is the frontend whose window records the snapshot carries.
    pub(crate) fn projection_writer(&self, client: u64) {
        self.state.lock().recover_poison().writers.insert(client);
    }

    /// A connection closed. When it wrote a native frontend projection (the
    /// app quit, was force quit, crashed or was killed: each closes its
    /// socket), the writer writes at once, as on `flush-launch-snapshot`,
    /// so a relaunch draws the records it saved last. Nothing waits for it.
    pub(crate) fn client_left(&self, client: u64) {
        let wrote = self.state.lock().recover_poison().writers.remove(&client);
        if wrote {
            let _ = self.request();
        }
    }

    /// The newest unanswered request, if any.
    pub(crate) fn pending(&self) -> Option<u64> {
        let state = self.state.lock().recover_poison();
        (state.requested > state.answered).then_some(state.requested)
    }

    pub(crate) fn answer(&self, ticket: u64, current: bool) {
        let mut state = self.state.lock().recover_poison();
        state.answered = state.answered.max(ticket);
        state.current = current;
        self.answered.notify_all();
    }

    pub(crate) fn stop(&self) {
        self.state.lock().recover_poison().stopped = true;
        self.answered.notify_all();
    }
}
