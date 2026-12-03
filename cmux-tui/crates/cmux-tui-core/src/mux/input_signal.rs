//! `terminal.input` (`cmux-app-host/schema/v2/events.json`): a throttled "the person typed in
//! terminal X" signal for extensions, with counts and never the keys or text, so an extension that
//! reacts to typing (a combo counter, a focus timer) stops polling `terminal.output_read`.
//!
//! Only a person's input counts: [`Mux::note_terminal_input`] calls [`InputSignal::note`] on the
//! same branches that note the person's input time for the activity stream (a client attached to
//! the terminal, or a connection that speaks for the person), so an extension's input, or an
//! agent's or a script's one-shot `send` that never attached, never fires it.
//!
//! Cost: with no app listening a key reads one atomic and returns. An app's subscription arms the
//! signal ([`InputSignal::arm`], from the supervisor); a key then adds one to its terminal's count
//! under a short lock. One worker thread, started at the first arm, sleeps on a condition variable
//! while nothing is pending (no timer, no poll), and publishes at most one event per terminal per
//! [`WINDOW`]. A window whose events no app heard (every subscriber left, its grant was revoked)
//! disarms the signal until the next subscription.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// The app stream (`cmux.events.on("terminal.input", …)`).
pub(crate) const STREAM: &str = "terminal.input";

/// The shortest time between two events of one terminal: 20 a second while the person types.
pub(crate) const WINDOW: Duration = Duration::from_millis(50);

/// Publishes one event body to the stream's readable subscribers; true when at least one heard it.
pub(crate) type Publish = Box<dyn Fn(Value) -> bool + Send + Sync>;

#[derive(Default)]
pub(crate) struct InputSignal {
    shared: Arc<Shared>,
}

#[derive(Default)]
struct Shared {
    /// An app may hear the stream. Written under `pending`'s lock; a key reads it without one.
    armed: AtomicBool,
    pending: Mutex<Pending>,
    wake: Condvar,
}

#[derive(Default)]
struct Pending {
    /// Inputs per terminal public id since its last event, in first-typed order.
    counts: Vec<(String, u64)>,
    /// Arms so far: a window that no app heard disarms only when no arm came meanwhile.
    arms: u64,
    worker: bool,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Pending> {
        self.pending.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl InputSignal {
    /// A person's input reached terminal `terminal` (its public id).
    pub(crate) fn note(&self, terminal: Option<&str>) {
        if !self.shared.armed.load(Ordering::Relaxed) {
            return;
        }
        let Some(terminal) = terminal else { return };
        let mut pending = self.shared.lock();
        let first = pending.counts.is_empty();
        match pending.counts.iter_mut().find(|(id, _)| id == terminal) {
            Some((_, count)) => *count += 1,
            None => pending.counts.push((terminal.to_owned(), 1)),
        }
        drop(pending);
        if first {
            self.shared.wake.notify_one();
        }
    }

    /// An app subscribed to [`STREAM`]: count inputs from now on. The first arm starts the worker
    /// with `publish` (later arms drop theirs: the supervisor's publish is the same function).
    pub(crate) fn arm(&self, publish: impl FnOnce() -> Publish) {
        let mut pending = self.shared.lock();
        pending.arms += 1;
        self.shared.armed.store(true, Ordering::Relaxed);
        if pending.worker {
            return;
        }
        let shared = Arc::clone(&self.shared);
        let publish = publish();
        let started = std::thread::Builder::new()
            .name("cmux-terminal-input".into())
            .spawn(move || run(&shared, &publish));
        pending.worker = started.is_ok();
        if !pending.worker {
            self.shared.armed.store(false, Ordering::Relaxed);
        }
    }
}

impl InputSignal {
    /// Whether a key counts now.
    #[cfg(test)]
    pub(crate) fn is_armed(&self) -> bool {
        self.shared.armed.load(Ordering::Relaxed)
    }
}

/// The body of one terminal's event: its public id and the inputs since its last event.
pub(crate) fn body(terminal: &str, count: u64) -> Value {
    json!({ "terminal": terminal, "count": count })
}

fn run(shared: &Shared, publish: &Publish) {
    let mut last: Option<Instant> = None;
    loop {
        let mut pending = shared.lock();
        while pending.counts.is_empty() {
            pending = shared.wake.wait(pending).unwrap_or_else(PoisonError::into_inner);
        }
        // The throttle: the window after the last event collects every key typed in it.
        if let Some(due) = last.map(|last| last + WINDOW) {
            loop {
                let now = Instant::now();
                if now >= due {
                    break;
                }
                pending = shared
                    .wake
                    .wait_timeout(pending, due - now)
                    .unwrap_or_else(PoisonError::into_inner)
                    .0;
            }
        }
        let batch = std::mem::take(&mut pending.counts);
        let arms = pending.arms;
        drop(pending);
        last = Some(Instant::now());
        let mut heard = false;
        for (terminal, count) in batch {
            heard |= publish(body(&terminal, count));
        }
        if !heard {
            let pending = shared.lock();
            if pending.arms == arms {
                shared.armed.store(false, Ordering::Relaxed);
            }
        }
    }
}
