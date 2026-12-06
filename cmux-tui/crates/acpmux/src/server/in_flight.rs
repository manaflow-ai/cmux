//! A connection's requests in flight, by id: what a client's `$/cancel_request` finds
//! (`request_cancel.rs`).
//!
//! Each entry holds its request's work slot. A cancel takes the entry, which frees the slot at
//! once, answers the request with the cancelled error and drops the future that serves it; that
//! future's own answer, if it still comes, finds no entry and is dropped. Whichever of the two
//! takes the entry first answers, so a request is answered exactly once.
//!
//! An answer sent from inside its request (a list reply, `list_reply.rs`) takes the entry as it
//! is queued, under the connection's outbound lock ([`InFlight::claim`]): a cancel read after
//! that finds nothing, and one read before it leaves the answer unsent.
//!
//! At the daemon's stop the table is drained ([`InFlight::drain_at_shutdown`], `shutdown_drain.rs`):
//! every entry is taken as a cancel takes it, and the caller answers each with the typed restart
//! error. From then on a new request is refused at its start ([`Ticket::refused`]).
//!
//! A client asks which of its requests are still running ([`InFlight::states`],
//! `_acpmux/request_state`): its proof, per request, that a slow answer is still being worked on.
//! The ids answered lately are kept too ([`ANSWERED_KEPT`]): a request whose answer was taken but
//! is not yet queued (a turn's answer waits for its updates, `fanout::Flush`) is answered, not
//! lost. An id in neither list was never read here: the client gives its connection up
//! (webviews `direct.ts` `checkRequests`).

use crate::rpc::Id;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{OwnedSemaphorePermit, oneshot};

struct Entry {
    /// The request's own id, for an answer sent from outside it (the shutdown's drain).
    id: Id,
    generation: u64,
    method: String,
    /// When it was read: a request running longer than a restart waits is a long one (a wait,
    /// a stream), [`InFlight::recent_methods`].
    began: std::time::Instant,
    /// Its key among requests sent on two paths (`dual_requests.rs`): a cancel stops whichever
    /// copy runs.
    dual: Option<super::dual_requests::Key>,
    cancel: oneshot::Sender<()>,
    _slot: Option<OwnedSemaphorePermit>,
}

#[derive(Default)]
pub(crate) struct InFlight {
    next: AtomicU64,
    by_id: Mutex<HashMap<String, Entry>>,
    /// The daemon's stop drained this table: no request starts on it any more. Set and read under
    /// `by_id`'s lock, so a request begun before the drain is drained, and one after is refused.
    drained: AtomicBool,
    /// Entries of every connection of the hub together (`Hub::requests_in_flight`).
    gauge: Arc<AtomicUsize>,
    /// The ids answered lately, oldest first, at most [`ANSWERED_KEPT`] ([`InFlight::states`]).
    answered: Mutex<VecDeque<Id>>,
    /// Tickets alive: requests whose task has not ended, so whose answer may not be queued yet
    /// although [`Self::finish`] took it off the map ([`Self::owed`]).
    owed: Arc<AtomicUsize>,
}

/// How many answered ids a connection keeps for `_acpmux/request_state`: far more than a client
/// asks about between two of its checks (a page sends at most 64 work requests at once).
pub(crate) const ANSWERED_KEPT: usize = 256;

/// One request's part in [`InFlight`]: what its task finishes with.
pub(crate) struct Ticket {
    /// Its claim on its entry; None when its id was already in flight (a client that reused
    /// one), so it is not cancellable and keeps its slot itself.
    claim: Option<Claim>,
    pub cancel: oneshot::Receiver<()>,
    _slot: Option<OwnedSemaphorePermit>,
    /// Begun after the stop drained its table: the request answers the restart error at once.
    refused: bool,
    _owed: Owed,
}

/// One request whose task still runs: counted in [`InFlight::owed`] until its ticket drops,
/// after the task queued the answer.
struct Owed(Arc<AtomicUsize>);

impl Owed {
    fn new(count: &Arc<AtomicUsize>) -> Self {
        count.fetch_add(1, Ordering::SeqCst);
        Self(count.clone())
    }
}

impl Drop for Owed {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

/// What takes a request's entry for its own answer ([`InFlight::claim`]): its key and
/// generation, and whether it took it already.
#[derive(Clone)]
pub(crate) struct Claim {
    key: String,
    generation: u64,
    won: Arc<AtomicBool>,
}

impl Ticket {
    /// Its claim, for an answer sent before its request ends (`list_reply.rs`).
    pub(crate) fn claim(&self) -> Option<Claim> {
        self.claim.clone()
    }

    /// Begun after the daemon's stop drained its connection's table ([`InFlight::drain_at_shutdown`]):
    /// it is not served, and answers `shutdown_drain::restarting_error`.
    pub(crate) fn refused(&self) -> bool {
        self.refused
    }
}

impl InFlight {
    /// A connection's table, counted in the hub's `gauge`.
    pub(crate) fn counted(gauge: Arc<AtomicUsize>) -> Self {
        Self {
            next: AtomicU64::new(0),
            by_id: Mutex::default(),
            drained: AtomicBool::new(false),
            gauge,
            answered: Mutex::default(),
            owed: Arc::default(),
        }
    }

    /// Whether this table counts into `gauge` (`Hub::requests_in_flight`): it is that hub's.
    pub(crate) fn counts_into(&self, gauge: &Arc<AtomicUsize>) -> bool {
        Arc::ptr_eq(&self.gauge, gauge)
    }

    fn map(&self) -> std::sync::MutexGuard<'_, HashMap<String, Entry>> {
        self.by_id.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn remove(&self, map: &mut HashMap<String, Entry>, key: &str) -> Option<Entry> {
        let entry = map.remove(key)?;
        self.gauge.fetch_sub(1, Ordering::Relaxed);
        let mut answered = self.answered.lock().unwrap_or_else(|e| e.into_inner());
        if answered.len() == ANSWERED_KEPT {
            answered.pop_front();
        }
        answered.push_back(entry.id.clone());
        Some(entry)
    }

    /// The ids of this connection's requests still running, and of those answered lately
    /// (`_acpmux/request_state`). Read in order with the connection's requests, so every request
    /// read before the question is in one of the two, unless it was answered long ago.
    pub(crate) fn states(&self) -> (Vec<Id>, Vec<Id>) {
        let map = self.map();
        let running = map.values().map(|entry| entry.id.clone()).collect();
        let answered =
            self.answered.lock().unwrap_or_else(|e| e.into_inner()).iter().cloned().collect();
        (running, answered)
    }

    /// Request `id` of `method` starts, holding `slot`; `dual` is its key when it is one copy of
    /// a request sent on two paths.
    pub(crate) fn begin(
        &self,
        id: &Id,
        method: &str,
        slot: Option<OwnedSemaphorePermit>,
        dual: Option<super::dual_requests::Key>,
    ) -> Ticket {
        let (tx, rx) = oneshot::channel();
        let key = id.to_string();
        let mut map = self.map();
        if self.drained.load(Ordering::SeqCst) {
            return Ticket {
                claim: None,
                cancel: rx,
                _slot: slot,
                refused: true,
                _owed: Owed::new(&self.owed),
            };
        }
        if id.is_null() || map.contains_key(&key) {
            return Ticket {
                claim: None,
                cancel: rx,
                _slot: slot,
                refused: false,
                _owed: Owed::new(&self.owed),
            };
        }
        let generation = self.next.fetch_add(1, Ordering::Relaxed);
        map.insert(
            key.clone(),
            Entry {
                id: id.clone(),
                generation,
                method: method.to_owned(),
                began: std::time::Instant::now(),
                dual,
                cancel: tx,
                _slot: slot,
            },
        );
        self.gauge.fetch_add(1, Ordering::Relaxed);
        let won = Arc::default();
        Ticket {
            claim: Some(Claim { key, generation, won }),
            cancel: rx,
            _slot: None,
            refused: false,
            _owed: Owed::new(&self.owed),
        }
    }

    /// The methods of this connection's requests in flight that began less than `within` ago,
    /// but `except` (`shutdown_drain::holding_a_restart`).
    pub(crate) fn recent_methods(
        &self,
        within: std::time::Duration,
        except: &[&str],
    ) -> Vec<String> {
        let map = self.map();
        map.values()
            .filter(|entry| {
                entry.began.elapsed() < within && !except.contains(&entry.method.as_str())
            })
            .map(|entry| entry.method.clone())
            .collect()
    }

    /// The daemon stops: take every request in flight as a cancel takes it (its slot freed, its
    /// task told to stop, a late answer of its own dropped), and refuse every later one. Returns
    /// each taken request's id, method and dual key; the caller answers each, so every request is
    /// answered exactly once.
    pub(crate) fn drain_at_shutdown(&self) -> Vec<(Id, String, Option<super::dual_requests::Key>)> {
        let mut map = self.map();
        self.drained.store(true, Ordering::SeqCst);
        let taken: Vec<Entry> = map.drain().map(|(_, entry)| entry).collect();
        self.gauge.fetch_sub(taken.len(), Ordering::Relaxed);
        drop(map);
        taken
            .into_iter()
            .map(|entry| {
                let _ = entry.cancel.send(());
                (entry.id, entry.method, entry.dual)
            })
            .collect()
    }

    /// The client cancelled request `id`: its method and dual key when it was in flight. Its
    /// slot is free and its task told to stop; the caller answers it.
    pub(crate) fn cancel(&self, id: &Id) -> Option<(String, Option<super::dual_requests::Key>)> {
        let mut map = self.map();
        let entry = self.remove(&mut map, &id.to_string())?;
        drop(map);
        let _ = entry.cancel.send(());
        Some((entry.method, entry.dual))
    }

    /// The request takes its entry for its own answer: true when it owns the answer (now, or by
    /// an earlier claim), false when a cancel answered the request already. A cancel read after
    /// it finds nothing.
    pub(crate) fn claim(&self, claim: &Claim) -> bool {
        if claim.won.load(Ordering::SeqCst) {
            return true;
        }
        let mut map = self.map();
        match map.get(&claim.key) {
            Some(entry) if entry.generation == claim.generation => {
                self.remove(&mut map, &claim.key);
                claim.won.store(true, Ordering::SeqCst);
                true
            }
            _ => false,
        }
    }

    /// The request's task has its answer: true when it still owns it and sends it (or sent it
    /// already, [`Self::claim`]), false when a cancel answered the request already.
    pub(crate) fn finish(&self, ticket: &Ticket) -> bool {
        ticket.claim.as_ref().is_none_or(|claim| self.claim(claim))
    }

    /// How many requests' tasks still run: each holds its ticket until its answer is queued, so
    /// one [`Self::finish`] took off the map counts here until then (`prompt_carry::settled`).
    pub(crate) fn owed(&self) -> usize {
        self.owed.load(Ordering::SeqCst)
    }

    /// Whether no request is in flight.
    pub(crate) fn is_idle(&self) -> bool {
        self.map().is_empty()
    }

    /// How many requests are in flight now.
    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.map().len()
    }
}

impl Drop for InFlight {
    /// The connection ended: its requests still in flight leave the hub's count with it.
    fn drop(&mut self) {
        let left = self.map().len();
        self.gauge.fetch_sub(left, Ordering::Relaxed);
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "in_flight_tests.rs"]
mod tests;
