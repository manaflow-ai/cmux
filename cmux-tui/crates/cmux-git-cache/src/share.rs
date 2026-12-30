//! One upstream answer for identical requests.
//!
//! Every request the mirror cannot answer goes to github.com, and before this each one went on
//! its own: N agents fetching the same repository at once made N identical upstream requests
//! (ref advertisements, `ls-refs`, the same fetch), each as slow as the slowest of them under
//! load, so a busy machine's fetches were slower through the cache than without it. Here the
//! first such request (the leader) goes upstream; identical requests that arrive while it runs
//! wait for its answer, and identical requests shortly after it get the kept answer, so the
//! upstream cost is one request however many callers there are.
//!
//! "Identical" is a key the caller builds (`key`) from everything that shapes the answer,
//! including the caller's credential hash: one caller's answer never reaches another caller.
//! Only a whole 200 answer is shared; a refusal, an error, an answer cut short or one over the
//! entry cap is "unshared", and whoever waited on it asks upstream itself, as before.
//!
//! Memory is bounded: an answer over `ENTRY_CAP` is never buffered past it, and kept answers
//! together stay under `TOTAL_CAP` (the oldest kept answer goes first).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use bytes::Bytes;
use sha2::{Digest, Sha256};
use tokio::sync::watch;

/// The largest answer shared (a fetch's pack, a ref advertisement).
pub const ENTRY_CAP: usize = 16 << 20;
/// All kept answers together.
pub const TOTAL_CAP: usize = 128 << 20;
/// How long an identical request waits on the leader before it asks upstream itself.
pub const FOLLOW_WAIT: Duration = Duration::from_secs(120);
/// How long a ref answer (`info/refs`, `ls-refs`, `want-ref`) is reused: refs move, so only
/// requests that arrive together share one.
pub const REFS_FRESH: Duration = Duration::from_secs(1);
/// How long a fetch's answer is reused. A fetch names its wants and haves by object id, and
/// objects never change, so the same request gets the same objects later too.
pub const FETCH_FRESH: Duration = Duration::from_secs(120);

pub type Key = [u8; 32];

/// A whole upstream answer.
#[derive(Debug)]
pub struct Answer {
    pub status: u16,
    pub headers: Vec<(String, Bytes)>,
    pub body: Bytes,
}

#[derive(Clone)]
enum Outcome {
    Pending,
    Ready(Arc<Answer>),
    Unshared,
}

enum Slot {
    Running { id: u64, rx: watch::Receiver<Outcome> },
    Kept { answer: Arc<Answer>, until: Instant, id: u64 },
}

struct Inner {
    slots: HashMap<Key, Slot>,
    kept_bytes: usize,
    next: u64,
}

pub struct Shared {
    inner: Mutex<Inner>,
    entry_cap: usize,
    total_cap: usize,
}

/// What a request does: ask upstream and publish (`Lead`), wait for the leader (`Follow`),
/// or answer now (`Ready`).
pub enum Turn {
    Lead(Leader),
    Follow(Follower),
    Ready(Arc<Answer>),
}

impl Shared {
    pub fn new(entry_cap: usize, total_cap: usize) -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Inner { slots: HashMap::new(), kept_bytes: 0, next: 0 }),
            entry_cap,
            total_cap,
        })
    }

    /// The key of a request: each part length-prefixed, so no two part lists collide.
    pub fn key(parts: &[&[u8]]) -> Key {
        let mut h = Sha256::new();
        for part in parts {
            h.update((part.len() as u64).to_be_bytes());
            h.update(part);
        }
        h.finalize().into()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// This request's turn. A `Lead` keeps its answer for `fresh` once it publishes it.
    pub fn turn(self: &Arc<Self>, key: Key, fresh: Duration) -> Turn {
        let mut inner = self.lock();
        let now = Instant::now();
        match inner.slots.get(&key) {
            Some(Slot::Kept { answer, until, .. }) if *until > now => {
                return Turn::Ready(answer.clone());
            }
            Some(Slot::Running { rx, .. }) => return Turn::Follow(Follower(rx.clone())),
            Some(Slot::Kept { .. }) | None => {}
        }
        drop_kept(&mut inner, &key);
        let (tx, rx) = watch::channel(Outcome::Pending);
        let id = inner.next;
        inner.next = inner.next.saturating_add(1);
        inner.slots.insert(key, Slot::Running { id, rx });
        Turn::Lead(Leader {
            shared: self.clone(),
            key,
            id,
            fresh,
            tx: Some(tx),
            body: Vec::new(),
            over: false,
        })
    }

    /// Bytes of the answers kept now.
    pub fn kept_bytes(&self) -> usize {
        self.lock().kept_bytes
    }

    /// Ends the leader `id`'s slot: kept for its freshness when `answer` is, else gone.
    fn end(&self, key: Key, id: u64, answer: Option<(Arc<Answer>, Duration)>) {
        let mut inner = self.lock();
        if !matches!(inner.slots.get(&key), Some(Slot::Running { id: running, .. }) if *running == id)
        {
            return;
        }
        inner.slots.remove(&key);
        let Some((answer, fresh)) = answer else { return };
        let len = answer.body.len();
        if fresh.is_zero() || len > self.total_cap {
            return;
        }
        let now = Instant::now();
        let expired: Vec<Key> = inner
            .slots
            .iter()
            .filter(|(_, s)| matches!(s, Slot::Kept { until, .. } if *until <= now))
            .map(|(k, _)| *k)
            .collect();
        for k in expired {
            drop_kept(&mut inner, &k);
        }
        while inner.kept_bytes.saturating_add(len) > self.total_cap {
            let oldest = inner
                .slots
                .iter()
                .filter_map(|(k, s)| match s {
                    Slot::Kept { id, .. } => Some((*id, *k)),
                    Slot::Running { .. } => None,
                })
                .min();
            let Some((_, k)) = oldest else { break };
            drop_kept(&mut inner, &k);
        }
        inner.kept_bytes = inner.kept_bytes.saturating_add(len);
        let until = now.checked_add(fresh).unwrap_or(now);
        inner.slots.insert(key, Slot::Kept { answer, until, id });
    }
}

fn drop_kept(inner: &mut Inner, key: &Key) {
    if let Some(Slot::Kept { answer, .. }) = inner.slots.remove(key) {
        inner.kept_bytes = inner.kept_bytes.saturating_sub(answer.body.len());
    }
}

/// The one request that goes upstream: it buffers its answer as it streams to its own caller
/// (`push`), then hands it to everyone waiting (`publish`). Dropped before that (its caller
/// hung up, the stream failed), it unshares: the waiters ask upstream themselves.
pub struct Leader {
    shared: Arc<Shared>,
    key: Key,
    id: u64,
    fresh: Duration,
    tx: Option<watch::Sender<Outcome>>,
    body: Vec<u8>,
    over: bool,
}

impl Leader {
    /// A chunk of the answer as it goes by. Past the entry cap, the waiters are let go at once.
    pub fn push(&mut self, chunk: &[u8]) {
        if self.over {
            return;
        }
        if self.body.len().saturating_add(chunk.len()) > self.shared.entry_cap {
            self.over = true;
            self.body = Vec::new();
            self.unshare();
            return;
        }
        self.body.extend_from_slice(chunk);
    }

    /// The whole answer is in: a 200 goes to the waiters and is kept; anything else unshares.
    pub fn publish(mut self, status: u16, headers: Vec<(String, Bytes)>) {
        if status != 200 || self.over {
            self.unshare();
            return;
        }
        let answer =
            Arc::new(Answer { status, headers, body: Bytes::from(std::mem::take(&mut self.body)) });
        self.shared.end(self.key, self.id, Some((answer.clone(), self.fresh)));
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Outcome::Ready(answer));
        }
    }

    fn unshare(&mut self) {
        if let Some(tx) = self.tx.take() {
            self.shared.end(self.key, self.id, None);
            let _ = tx.send(Outcome::Unshared);
        }
    }
}

impl Drop for Leader {
    fn drop(&mut self) {
        self.unshare();
    }
}

/// A request identical to a running one.
pub struct Follower(watch::Receiver<Outcome>);

impl Follower {
    /// The leader's answer, or `None` when it was unshared or did not come within `bound`.
    pub async fn wait(mut self, bound: Duration) -> Option<Arc<Answer>> {
        let outcome =
            tokio::time::timeout(bound, self.0.wait_for(|o| !matches!(o, Outcome::Pending)))
                .await
                .ok()?
                .ok()?
                .clone();
        match outcome {
            Outcome::Ready(answer) => Some(answer),
            Outcome::Pending | Outcome::Unshared => None,
        }
    }
}

#[cfg(test)]
#[path = "share_tests.rs"]
mod tests;
