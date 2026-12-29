//! A cap on `blob:none` ("lazy") fetches per repo, and a wall-clock bound that surfaces one
//! that runs too long.
//!
//! A blobless clone fetches history it lacks on demand (`git -c fetch.negotiationAlgorithm=noop
//! fetch --filter=blob:none --stdin`), and an app checking out several worktrees from one starts
//! one such fetch per worktree. Each client git holds hundreds of MB while its pack streams in;
//! five or six at once on one repo ran for hours and filled swap. Every client's fetch passes
//! this proxy, so the cap lives here: the first `cap` lazy fetches of a repo run, the rest wait
//! their turn (queued, never refused). A fetch running past `bound` is logged once, counted in
//! `lazyFetchesOverBound`, and gives its slot back so the queue behind it moves.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use tokio::sync::{OwnedSemaphorePermit, Semaphore};

/// Lazy fetches of one repo that run at once; the rest queue.
pub const LAZY_PER_REPO: usize = 2;
/// A lazy fetch running longer than this is surfaced and stops holding its slot.
pub const LAZY_SURFACE: Duration = Duration::from_secs(20 * 60);
/// How often a queued fetch looks for a slot holder past its bound.
const RECHECK: Duration = Duration::from_secs(30);

struct Entry {
    key: String,
    queued_at: Instant,
    started: Option<Instant>,
    permit: Option<OwnedSemaphorePermit>,
    surfaced: bool,
}

#[derive(Default)]
struct Inner {
    repos: HashMap<String, Arc<Semaphore>>,
    live: HashMap<u64, Entry>,
    next: u64,
    over_bound: u64,
}

/// The lazy fetches in flight, per repo.
#[derive(Clone)]
pub struct LazyFetches {
    inner: Arc<Mutex<Inner>>,
    cap: usize,
    bound: Duration,
}

impl Default for LazyFetches {
    fn default() -> Self {
        Self::new(LAZY_PER_REPO, LAZY_SURFACE)
    }
}

/// One lazy fetch's place: queued, then running. Dropping it (the response sent, or the
/// client gone) frees its slot.
pub struct Guard {
    inner: Arc<Mutex<Inner>>,
    id: u64,
}

impl Drop for Guard {
    fn drop(&mut self) {
        lock(&self.inner).live.remove(&self.id);
    }
}

fn lock(inner: &Mutex<Inner>) -> MutexGuard<'_, Inner> {
    inner.lock().unwrap_or_else(|e| e.into_inner())
}

impl LazyFetches {
    pub fn new(cap: usize, bound: Duration) -> Self {
        Self { inner: Arc::default(), cap: cap.max(1), bound }
    }

    /// Waits for one of `key`'s slots. Registered before it waits, so a client that gives up
    /// while queued leaves nothing behind.
    pub async fn enter(&self, key: &str) -> Guard {
        let (sem, id) = {
            let mut i = lock(&self.inner);
            let sem = i
                .repos
                .entry(key.to_owned())
                .or_insert_with(|| Arc::new(Semaphore::new(self.cap)))
                .clone();
            let id = i.next;
            i.next = i.next.saturating_add(1);
            i.live.insert(
                id,
                Entry {
                    key: key.to_owned(),
                    queued_at: Instant::now(),
                    started: None,
                    permit: None,
                    surfaced: false,
                },
            );
            (sem, id)
        };
        let guard = Guard { inner: self.inner.clone(), id };
        let queued_at = Instant::now();
        let mut acquire = std::pin::pin!(sem.acquire_owned());
        let permit = loop {
            match tokio::time::timeout(RECHECK, &mut acquire).await {
                Ok(permit) => break permit.ok(),
                Err(_) => {
                    self.surface();
                }
            }
        };
        let waited = queued_at.elapsed();
        if let Some(e) = lock(&self.inner).live.get_mut(&id) {
            e.started = Some(Instant::now());
            e.permit = permit;
        }
        if waited >= Duration::from_secs(1) {
            eprintln!(
                "git-cache: {key} lazy fetch queued {:.1} s behind {} running (cap {})",
                waited.as_secs_f64(),
                self.cap,
                self.cap
            );
        }
        guard
    }

    /// Logs each running fetch past its bound once, counts it, and hands its slot to the
    /// queue. Returns how many it surfaced now.
    pub fn surface(&self) -> usize {
        let mut i = lock(&self.inner);
        let mut n = 0usize;
        for e in i.live.values_mut() {
            let Some(started) = e.started else { continue };
            let ran = started.elapsed();
            if e.surfaced || ran < self.bound {
                continue;
            }
            e.surfaced = true;
            e.permit = None;
            n = n.saturating_add(1);
            eprintln!(
                "git-cache: {} lazy fetch running {} min, past its {} min bound: its slot goes to the queue (a client fetching history it lacks; see the handbook page blobless-mirror-hangs-in-a-lazy-fetch-of-history)",
                e.key,
                ran.as_secs() / 60,
                self.bound.as_secs() / 60
            );
        }
        i.over_bound = i.over_bound.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
        n
    }

    /// Fields for stats.json and the health endpoint (the NOW `lazy-fetches` detector).
    pub fn json(&self) -> serde_json::Value {
        self.surface();
        let i = lock(&self.inner);
        let now = Instant::now();
        let running = i.live.values().filter(|e| e.started.is_some());
        let queued = i.live.values().filter(|e| e.started.is_none());
        let oldest = |it: &mut dyn Iterator<Item = Instant>| {
            it.map(|t| now.saturating_duration_since(t).as_secs()).max().unwrap_or(0)
        };
        serde_json::json!({
            "lazyFetchesRunning": running.clone().count(),
            "lazyFetchesQueued": queued.clone().count(),
            "lazyFetchOldestRunningS": oldest(&mut running.filter_map(|e| e.started)),
            "lazyFetchOldestQueuedS": oldest(&mut queued.map(|e| e.queued_at)),
            "lazyFetchesOverBound": i.over_bound,
            "lazyFetchCap": self.cap,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn field(l: &LazyFetches, name: &str) -> u64 {
        l.json()[name].as_u64().unwrap()
    }

    #[tokio::test]
    async fn third_fetch_of_a_repo_queues_while_another_repo_runs() {
        let l = LazyFetches::new(2, Duration::from_secs(3600));
        let a = l.enter("o/r").await;
        let _b = l.enter("o/r").await;
        let mut third = std::pin::pin!(l.enter("o/r"));
        assert!(tokio::time::timeout(Duration::from_millis(100), &mut third).await.is_err());
        assert_eq!(field(&l, "lazyFetchesQueued"), 1);
        let _other = tokio::time::timeout(Duration::from_secs(5), l.enter("o/s"))
            .await
            .expect("another repo is not held up");
        assert_eq!(field(&l, "lazyFetchesRunning"), 3);
        drop(a);
        let _c = tokio::time::timeout(Duration::from_secs(5), &mut third)
            .await
            .expect("a finished fetch admits the next");
        assert_eq!(field(&l, "lazyFetchesRunning"), 3);
        assert_eq!(field(&l, "lazyFetchesQueued"), 0);
    }

    #[tokio::test]
    async fn a_waiter_that_gives_up_leaves_nothing() {
        let l = LazyFetches::new(1, Duration::from_secs(3600));
        let a = l.enter("o/r").await;
        assert!(tokio::time::timeout(Duration::from_millis(50), l.enter("o/r")).await.is_err());
        assert_eq!(field(&l, "lazyFetchesQueued"), 0);
        drop(a);
        assert_eq!(field(&l, "lazyFetchesRunning"), 0);
        let _b = tokio::time::timeout(Duration::from_secs(5), l.enter("o/r"))
            .await
            .expect("the slot is free again");
    }

    #[tokio::test]
    async fn a_fetch_past_its_bound_is_surfaced_once_and_frees_its_slot() {
        let l = LazyFetches::new(1, Duration::from_millis(20));
        let _a = l.enter("o/r").await;
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(l.surface(), 1);
        assert_eq!(l.surface(), 0);
        assert_eq!(field(&l, "lazyFetchesOverBound"), 1);
        assert!(field(&l, "lazyFetchOldestRunningS") < 5);
        let _b = tokio::time::timeout(Duration::from_secs(5), l.enter("o/r"))
            .await
            .expect("a surfaced fetch no longer holds the queue");
    }
}
