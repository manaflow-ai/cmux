//! The Chief send outbox (cmux-next-ios T23): what a message the person sent
//! to their Mac's Chief shows while the link drops and comes back, and when it
//! goes out again. The phone's glue (CmuxMobileChief `ChiefSendOutbox`) passes
//! the clock in, does the sends and draws the rows; every decision is here.
//!
//! # Why
//!
//! Aziz, 2026-12-05 (iPhone on 5G, the link over TURN): "sometimes Chief
//! messages I send on iOS end up not delivered, then get sent a few seconds
//! later or get sent on second attempt". A send that met a link on its way
//! down (the phone's probe had failed and the link waited beside a redial, or
//! the channel had closed) waited out the 15 s reply deadline and turned Not
//! Delivered, though the link was often back seconds later. When the Mac had
//! the message after all, its event or the next page turned the same bubble
//! Delivered ("a few seconds later"); when it had not, only Try Again sent it
//! ("on second attempt"). Each new link also made a new conversation store,
//! which put the bubble's text back in the composer: sent again from there it
//! got a new key, so a message that had landed was posted twice.
//!
//! # Rules
//!
//! - Every attempt of a message carries its client id as the idempotency key
//!   (`conversation-op`'s `idempotency_key` is its `client_msg_id`): the Mac's
//!   op ledger answers a repeat with the first result, so no attempt posts the
//!   message twice. The outbox never makes a new id.
//! - A failure that can pass ([`SendFailureKind::Passing`]: the link's reply
//!   timeout, a closed channel, no link, Chief offline) leaves the message
//!   waiting ("Waiting for <Mac>…"), never Not Delivered. It goes out again
//!   when the conversation connects, or, with the link up (a lost reply), after
//!   a backoff ([`retry_delay_ms`]); the Mac replays it if it had it.
//! - Not Delivered only for a refusal (the Mac answered no), or once the
//!   message waited [`WAIT_LIMIT_MS`] (10 minutes) since it was sent. Try Again
//!   sends it again under the same key and starts the wait over.
//! - One attempt at a time per message; resends go oldest first.

use std::sync::{Arc, Mutex, PoisonError};

/// How long a message waits for its Mac before it is Not Delivered: 10 minutes
/// from its send (or its Try Again). Phones on the move lose the link for a
/// minute or two at a time (84 s on 2026-12-05); a Mac asleep longer than this
/// is a reason the person should see.
pub const WAIT_LIMIT_MS: u64 = 10 * 60 * 1000;

/// What a failed attempt said, as the phone saw it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendFailure {
    /// Where the error came from: `link` (the link or its channel: `LinkError`),
    /// `backend` (the conversation backend: `ConversationBackendError`),
    /// `network` (`URLError`), `cancelled`, or `other`.
    pub domain: String,
    /// The link error's code (`reply_timeout`, `closed`, ...) or the backend
    /// error's number (`-1`, `-32000`, ...).
    pub code: String,
    /// The error's own words (the refusal's reason).
    pub message: String,
}

/// Whether a failure can pass by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SendFailureKind {
    /// The link or the network: the message waits and goes out again.
    Passing,
    /// The Mac (or the phone's own rules) said no: Not Delivered now.
    Refusal,
}

/// Whether `failure` can pass by itself (see the module rules).
#[uniffi::export]
pub fn send_failure_kind(failure: SendFailure) -> SendFailureKind {
    match failure.domain.as_str() {
        // Every link error is the link's: a reply that never came, a channel
        // or link that closed, a write that could not finish, no link at all.
        "link" | "network" | "cancelled" => SendFailureKind::Passing,
        // -1: Chief has no link now (ChiefOfflineBackend, a replica with no
        // socket). -4: the Mac answered without the message; the same key
        // replays it.
        "backend" if matches!(failure.code.as_str(), "-1" | "-4") => SendFailureKind::Passing,
        // -32000 is the Mac's `ok: false`; -2 Chief not started; -32601 not
        // supported; -32700 a reply the phone could not read; anything else
        // unknown: honest Not Delivered.
        _ => SendFailureKind::Refusal,
    }
}

/// The wait before resending a message whose attempt failed while the link
/// looked up (its reply was lost): 2, 4, 8, 16 s, then every 30 s.
#[uniffi::export]
pub fn retry_delay_ms(failures: u32) -> u64 {
    if failures >= 5 { 30_000 } else { 1_000 << failures.max(1) }
}

/// What a message's row shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum OutboxRow {
    /// On its way now (no status under the bubble).
    Sending,
    /// Waiting for the Mac: "Waiting for <Mac>…".
    Waiting,
    /// Not Delivered: the Mac refused it, with its reason.
    Refused { message: String },
    /// Not Delivered: it waited [`WAIT_LIMIT_MS`] and the Mac never took it.
    TimedOut,
}

/// One row whose state changed.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OutboxChange {
    pub client_id: String,
    pub row: OutboxRow,
}

/// What to do after an event.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct OutboxPlan {
    /// Messages to send again now, oldest first, each under its own client id.
    pub send: Vec<String>,
    /// Rows whose state changed, in the outbox's order.
    pub changes: Vec<OutboxChange>,
    /// When to call `tick` next (the caller's clock, ms), if anything waits on time.
    pub wake_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    /// An attempt is out; its answer is awaited.
    InFlight,
    Waiting,
    NotDelivered,
}

#[derive(Debug, Clone)]
struct Entry {
    client_id: String,
    /// When the wait began: the send, or its last Try Again.
    since_ms: u64,
    state: State,
    /// Failed attempts since the wait began.
    failures: u32,
    /// When to resend a lost reply while connected.
    retry_at_ms: Option<u64>,
    /// Not Delivered because the Mac said no: its words.
    refusal: Option<String>,
}

/// The outbox's state, without the lock. [`SendOutbox`] is the shared object.
#[derive(Debug, Clone)]
pub struct Outbox {
    entries: Vec<Entry>,
    connected: bool,
    limit_ms: u64,
}

impl Outbox {
    pub fn new(limit_ms: u64) -> Self {
        Self { entries: Vec::new(), connected: false, limit_ms }
    }

    fn index(&self, client_id: &str) -> Option<usize> {
        self.entries.iter().position(|entry| entry.client_id == client_id)
    }

    /// `client_id` goes out now: a new message, its Try Again, or a resend.
    /// A message already in flight is not sent twice.
    pub fn sending(&mut self, client_id: &str, now_ms: u64) -> OutboxPlan {
        let mut plan = OutboxPlan::default();
        match self.index(client_id) {
            Some(index) => {
                let entry = &mut self.entries[index];
                match entry.state {
                    State::InFlight => {}
                    State::Waiting => {
                        entry.state = State::InFlight;
                        entry.retry_at_ms = None;
                        plan.changes.push(change(entry, OutboxRow::Sending));
                    }
                    // Try Again: the wait starts over.
                    State::NotDelivered => {
                        entry.state = State::InFlight;
                        entry.since_ms = now_ms;
                        entry.failures = 0;
                        entry.retry_at_ms = None;
                        entry.refusal = None;
                        plan.changes.push(change(entry, OutboxRow::Sending));
                    }
                }
            }
            None => self.entries.push(Entry {
                client_id: client_id.to_owned(),
                since_ms: now_ms,
                state: State::InFlight,
                failures: 0,
                retry_at_ms: None,
                refusal: None,
            }),
        }
        plan.wake_at_ms = self.wake_at();
        plan
    }

    /// The attempt of `client_id` failed. A refusal is Not Delivered now; a
    /// failure that can pass waits (and, connected, resends after a backoff).
    /// An answer for a message that is not in flight is an attempt the outbox
    /// already gave up on (its link went down): only a refusal still counts.
    /// A message the outbox let go (delivered, dropped) stays gone.
    pub fn failed(&mut self, client_id: &str, failure: &SendFailure, now_ms: u64) -> OutboxPlan {
        let kind = send_failure_kind(failure.clone());
        let Some(index) = self.index(client_id) else {
            return OutboxPlan { wake_at_ms: self.wake_at(), ..OutboxPlan::default() };
        };
        let connected = self.connected;
        let limit_ms = self.limit_ms;
        let entry = &mut self.entries[index];
        let mut plan = OutboxPlan::default();
        match (kind, entry.state) {
            (_, State::NotDelivered) => {}
            (SendFailureKind::Refusal, _) => {
                entry.state = State::NotDelivered;
                entry.retry_at_ms = None;
                entry.refusal = Some(failure.message.clone());
                plan.changes.push(change(entry, OutboxRow::Refused { message: failure.message.clone() }));
            }
            (SendFailureKind::Passing, State::Waiting) => {}
            (SendFailureKind::Passing, State::InFlight) => {
                entry.failures += 1;
                if now_ms.saturating_sub(entry.since_ms) >= limit_ms {
                    entry.state = State::NotDelivered;
                    entry.retry_at_ms = None;
                    plan.changes.push(change(entry, OutboxRow::TimedOut));
                } else {
                    entry.state = State::Waiting;
                    entry.retry_at_ms = connected.then(|| now_ms + retry_delay_ms(entry.failures));
                    plan.changes.push(change(entry, OutboxRow::Waiting));
                }
            }
        }
        plan.wake_at_ms = self.wake_at();
        plan
    }

    /// The Mac has `client_id` (its answer, an event or a page named it): it
    /// leaves the outbox.
    pub fn delivered(&mut self, client_id: &str) {
        self.entries.retain(|entry| entry.client_id != client_id);
    }

    /// Deleted for me before it was delivered: never sent again.
    pub fn dropped(&mut self, client_id: &str) {
        self.delivered(client_id);
    }

    /// The conversation connected (`up`) or lost its link. Up: every waiting
    /// message goes out again, oldest first (past the limit: Not Delivered).
    /// Down: the attempts in flight went with the link; they wait (an answer
    /// that still comes counts: delivered, or a refusal).
    pub fn connected(&mut self, up: bool, now_ms: u64) -> OutboxPlan {
        self.connected = up;
        let limit_ms = self.limit_ms;
        let mut plan = OutboxPlan::default();
        for entry in &mut self.entries {
            match (up, entry.state) {
                (true, State::Waiting) => {
                    if now_ms.saturating_sub(entry.since_ms) >= limit_ms {
                        entry.state = State::NotDelivered;
                        plan.changes.push(change(entry, OutboxRow::TimedOut));
                    } else {
                        entry.state = State::InFlight;
                        plan.send.push(entry.client_id.clone());
                        plan.changes.push(change(entry, OutboxRow::Sending));
                    }
                    entry.retry_at_ms = None;
                }
                (false, State::InFlight) => {
                    entry.state = State::Waiting;
                    entry.retry_at_ms = None;
                    plan.changes.push(change(entry, OutboxRow::Waiting));
                }
                (false, State::Waiting) => entry.retry_at_ms = None,
                _ => {}
            }
        }
        plan.wake_at_ms = self.wake_at();
        plan
    }

    /// Time passed: a message past the limit is Not Delivered; connected, a
    /// lost reply whose backoff ran out goes out again.
    pub fn tick(&mut self, now_ms: u64) -> OutboxPlan {
        let connected = self.connected;
        let limit_ms = self.limit_ms;
        let mut plan = OutboxPlan::default();
        for entry in &mut self.entries {
            if entry.state != State::Waiting {
                continue;
            }
            if now_ms.saturating_sub(entry.since_ms) >= limit_ms {
                entry.state = State::NotDelivered;
                entry.retry_at_ms = None;
                plan.changes.push(change(entry, OutboxRow::TimedOut));
            } else if connected && entry.retry_at_ms.is_some_and(|due| due <= now_ms) {
                entry.state = State::InFlight;
                entry.retry_at_ms = None;
                plan.send.push(entry.client_id.clone());
                plan.changes.push(change(entry, OutboxRow::Sending));
            }
        }
        plan.wake_at_ms = self.wake_at();
        plan
    }

    /// The row `client_id` shows now; nil once it left the outbox.
    pub fn row(&self, client_id: &str) -> Option<OutboxRow> {
        self.index(client_id).map(|index| {
            let entry = &self.entries[index];
            match (entry.state, &entry.refusal) {
                (State::InFlight, _) => OutboxRow::Sending,
                (State::Waiting, _) => OutboxRow::Waiting,
                (State::NotDelivered, Some(message)) => OutboxRow::Refused { message: message.clone() },
                (State::NotDelivered, None) => OutboxRow::TimedOut,
            }
        })
    }

    /// Messages waiting or in flight, oldest first.
    pub fn pending(&self) -> Vec<String> {
        self.entries
            .iter()
            .filter(|entry| entry.state != State::NotDelivered)
            .map(|entry| entry.client_id.clone())
            .collect()
    }

    /// The next time something waiting needs a look: its limit, or (connected)
    /// its resend.
    fn wake_at(&self) -> Option<u64> {
        self.entries
            .iter()
            .filter(|entry| entry.state == State::Waiting)
            .flat_map(|entry| {
                let limit = entry.since_ms.saturating_add(self.limit_ms);
                [Some(limit), entry.retry_at_ms.filter(|_| self.connected)]
            })
            .flatten()
            .min()
    }
}

fn change(entry: &Entry, row: OutboxRow) -> OutboxChange {
    OutboxChange { client_id: entry.client_id.clone(), row }
}

/// The outbox the phone holds for one Chief, across the conversation stores
/// each new link makes. Calls come from the main thread; the lock only makes
/// the object shareable.
#[derive(uniffi::Object)]
pub struct SendOutbox {
    inner: Mutex<Outbox>,
}

impl SendOutbox {
    fn with<T>(&self, body: impl FnOnce(&mut Outbox) -> T) -> T {
        body(&mut self.inner.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

#[uniffi::export]
impl SendOutbox {
    /// An empty outbox whose messages wait [`WAIT_LIMIT_MS`].
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Self::with_limit(WAIT_LIMIT_MS)
    }

    /// An empty outbox whose messages wait `limit_ms` (tests, drills).
    #[uniffi::constructor]
    pub fn with_limit(limit_ms: u64) -> Arc<Self> {
        Arc::new(Self { inner: Mutex::new(Outbox::new(limit_ms)) })
    }

    /// See [`Outbox::sending`].
    pub fn sending(&self, client_id: String, now_ms: u64) -> OutboxPlan {
        self.with(|outbox| outbox.sending(&client_id, now_ms))
    }

    /// See [`Outbox::failed`].
    pub fn failed(&self, client_id: String, failure: SendFailure, now_ms: u64) -> OutboxPlan {
        self.with(|outbox| outbox.failed(&client_id, &failure, now_ms))
    }

    /// See [`Outbox::delivered`].
    pub fn delivered(&self, client_id: String) {
        self.with(|outbox| outbox.delivered(&client_id));
    }

    /// See [`Outbox::dropped`].
    pub fn dropped(&self, client_id: String) {
        self.with(|outbox| outbox.dropped(&client_id));
    }

    /// See [`Outbox::connected`].
    pub fn connected(&self, up: bool, now_ms: u64) -> OutboxPlan {
        self.with(|outbox| outbox.connected(up, now_ms))
    }

    /// See [`Outbox::tick`].
    pub fn tick(&self, now_ms: u64) -> OutboxPlan {
        self.with(|outbox| outbox.tick(now_ms))
    }

    /// See [`Outbox::row`].
    pub fn row(&self, client_id: String) -> Option<OutboxRow> {
        self.with(|outbox| outbox.row(&client_id))
    }

    /// See [`Outbox::pending`].
    pub fn pending(&self) -> Vec<String> {
        self.with(|outbox| outbox.pending())
    }
}

#[cfg(test)]
#[path = "send_outbox_tests.rs"]
mod tests;
