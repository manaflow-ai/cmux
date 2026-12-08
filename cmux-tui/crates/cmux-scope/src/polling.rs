//! What each thread is polling now, by name, readable from another thread while the poll runs.
//!
//! A stalled tokio runtime is a worker stuck inside one poll: a blocking read, a std lock, a page
//! fault under swap. The stall watch (acpmux `daemon/runtime_stall.rs`) saw the stall but could not
//! say whose poll it was: a release build is stripped, so its `sample` capture of a 17 s freeze on
//! 2026-12-04 listed `??? (in cmux)` addresses only, and `sample` itself took 8.6 s to start on a
//! Mac whose swap was full, so it caught the runtime after the stall had ended. Leo: "how can we
//! prevent the daemon from getting stuck".
//!
//! So a task names itself while it is polled: [`named`] puts its name and the poll's start in the
//! polling thread's slot and takes them out when the poll returns (a nested name wins while the
//! inner future is polled, then the outer one is put back). [`polling_now`] reads every thread's
//! slot from any thread, without waiting on any of them: a poll that has run for seconds is the
//! task that holds the runtime, by name, with no symbols and no capture. Every [`crate::Scope`]
//! task is named this way (its name, or where it was spawned).

use std::future::Future;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

/// One thread's slot: what it polls now, and since when.
struct Slot {
    thread: String,
    now: Mutex<Option<(Arc<str>, Instant)>>,
}

/// Every thread's slot that polled a named task; a thread that ended drops its own.
static SLOTS: Mutex<Vec<Weak<Slot>>> = Mutex::new(Vec::new());

thread_local! {
    static MINE: Arc<Slot> = register();
}

fn register() -> Arc<Slot> {
    let slot = Arc::new(Slot {
        thread: std::thread::current().name().unwrap_or("?").to_owned(),
        now: Mutex::new(None),
    });
    let mut slots = SLOTS.lock().unwrap_or_else(PoisonError::into_inner);
    // The blocking pool's threads come and go: the slots of the ended ones go here, so the list
    // stays the size of the live threads.
    slots.retain(|s| s.strong_count() > 0);
    slots.push(Arc::downgrade(&slot));
    slot
}

/// One poll still running on a thread.
#[derive(Clone, Debug)]
pub struct Polled {
    /// The polling thread's name.
    pub thread: String,
    /// The task's name.
    pub name: Arc<str>,
    /// How long this one poll has run.
    pub for_: Duration,
}

/// Polls `future`, its `name` in this thread's slot while each poll runs.
pub async fn named<F: Future>(name: Arc<str>, future: F) -> F::Output {
    let mut future = std::pin::pin!(future);
    std::future::poll_fn(move |cx| {
        // A thread whose locals are being torn down polls with no name.
        let Ok(slot) = MINE.try_with(Arc::clone) else {
            return future.as_mut().poll(cx);
        };
        let outer = slot
            .now
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .replace((name.clone(), Instant::now()));
        let out = future.as_mut().poll(cx);
        *slot.now.lock().unwrap_or_else(PoisonError::into_inner) = outer;
        out
    })
    .await
}

/// Every named poll running now, the longest first. A slot being written this instant is passed
/// over rather than waited on: the caller is a watch that must not block.
pub fn polling_now() -> Vec<Polled> {
    let slots: Vec<Arc<Slot>> = SLOTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .filter_map(Weak::upgrade)
        .collect();
    let mut out: Vec<Polled> = slots
        .iter()
        .filter_map(|slot| {
            let now = slot.now.try_lock().ok()?;
            let (name, from) = now.as_ref()?;
            Some(Polled { thread: slot.thread.clone(), name: name.clone(), for_: from.elapsed() })
        })
        .collect();
    out.sort_by_key(|p| std::cmp::Reverse(p.for_));
    out
}
