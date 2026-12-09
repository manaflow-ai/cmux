//! The in-band ack deadline: a send the path never answers is a dead path.
//!
//! The heartbeat finds a silent path only on its own schedule (a probe every 2 s, answered
//! within 4 s: 4 to 6 s on an idle link). A person who acts on a silent path needs it found
//! from the action: their send expects an answer, since the peer acknowledges every
//! delivered frame at once (the session's ack actor) and echoes most. So each application
//! send starts a deadline of one round trip and [`ANSWER_SLACK`], and any frame of the
//! session read after the latest send (an ack, a reply, any data) answers it. A deadline that
//! passes with none races a new link beside the silent one (make before break, the
//! heartbeat's own [`ClientConnection::race_ahead`]), and recovers when no race can run.
//!
//! No timer runs while nothing is unanswered: the deadline exists only between a send and its
//! answer, and the wait is on the session's inbound count ([`ReliableSession::subscribe_inbound`]).
//!
//! Each step is its own type: [`Quiet`] (nothing unanswered), [`Awaiting`] (a send and its
//! deadline) and [`Silent`] (the deadline passed with no answer); each transition consumes the
//! one before, so a deadline is never acted on twice and never outlives its answer.

use super::*;

/// What one round trip may take beyond the measured one: the peer's scheduler, its ack actor
/// and a carrier's queue.
const ANSWER_SLACK: Duration = Duration::from_secs(1);

/// The connection's sends and its round-trip estimate.
#[derive(Default)]
pub(super) struct AckClock {
    /// Bumped by each application send (heartbeats are not sends).
    sends: watch::Sender<u64>,
    /// The smoothed round trip in microseconds (0: none measured yet).
    rtt_micros: AtomicU64,
}

impl AckClock {
    pub(super) fn sent(&self) {
        self.sends.send_modify(|count| *count = count.wrapping_add(1));
    }

    /// One answered heartbeat's round trip: smoothed by 1/8 per sample.
    pub(super) fn measured(&self, sample: Duration) {
        let sample = u64::try_from(sample.as_micros()).unwrap_or(u64::MAX);
        let _ = self.rtt_micros.fetch_update(Ordering::AcqRel, Ordering::Acquire, |old| {
            Some(if old == 0 { sample } else { old - old / 8 + sample / 8 })
        });
    }

    fn budget(&self) -> Duration {
        ANSWER_SLACK + Duration::from_micros(self.rtt_micros.load(Ordering::Acquire))
    }
}

pub(super) async fn run_ack_deadline(weak: Weak<ClientConnection>) {
    let Some(initial) = weak.upgrade() else { return };
    let mut close_state = initial.close_state.subscribe();
    if initial.closed.load(Ordering::Acquire) {
        return;
    }
    let mut sends = initial.ack_clock.sends.subscribe();
    sends.borrow_and_update();
    drop(initial);
    let mut quiet = Quiet;
    loop {
        let Some(mut awaiting) = quiet.next_send(&weak, &mut sends, &mut close_state).await else {
            return;
        };
        quiet = loop {
            match awaiting.step(&weak, &mut sends, &mut close_state).await {
                Step::Closed => return,
                Step::Answered(quiet) => break quiet,
                Step::Waiting(still) => awaiting = still,
                Step::Silent(silent) => break silent.act(&weak).await,
            }
        };
    }
}

/// Nothing the connection sent is unanswered.
struct Quiet;

/// A send with no answer yet.
struct Awaiting {
    generation: u64,
    inbound: watch::Receiver<u64>,
    /// The inbound count at the latest send: a higher one answers every send.
    mark: u64,
    deadline: tokio::time::Instant,
}

/// The deadline passed and the path said nothing since the send.
struct Silent {
    generation: u64,
    inbound: watch::Receiver<u64>,
    mark: u64,
}

enum Step {
    Closed,
    Answered(Quiet),
    Waiting(Awaiting),
    Silent(Silent),
}

impl Quiet {
    /// Waits for the next application send; `None` once the connection ends.
    async fn next_send(
        self,
        weak: &Weak<ClientConnection>,
        sends: &mut watch::Receiver<u64>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Option<Awaiting> {
        tokio::select! {
            biased;
            _ = close_state.changed() => return None,
            changed = sends.changed() => changed.ok()?,
        }
        sends.borrow_and_update();
        let connection = weak.upgrade()?;
        if connection.closed.load(Ordering::Acquire) {
            return None;
        }
        let session = connection.session.read().await.clone();
        let mut inbound = session.subscribe_inbound();
        let mark = *inbound.borrow_and_update();
        let deadline = tokio::time::Instant::now() + connection.ack_clock.budget();
        Some(Awaiting { generation: session.generation(), inbound, mark, deadline })
    }
}

impl Awaiting {
    async fn step(
        mut self,
        weak: &Weak<ClientConnection>,
        sends: &mut watch::Receiver<u64>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Step {
        let Some(connection) = weak.upgrade() else { return Step::Closed };
        let mut generation = connection.generation.subscribe();
        drop(connection);
        if *generation.borrow_and_update() != self.generation {
            // Another path recovered meanwhile: the new link starts with nothing unanswered.
            return Step::Answered(Quiet);
        }
        tokio::select! {
            biased;
            _ = close_state.changed() => Step::Closed,
            changed = self.inbound.changed() => {
                if changed.is_err() {
                    return Step::Answered(Quiet);
                }
                if *self.inbound.borrow_and_update() > self.mark {
                    Step::Answered(Quiet)
                } else {
                    Step::Waiting(self)
                }
            }
            _ = generation.changed() => Step::Answered(Quiet),
            changed = sends.changed() => {
                if changed.is_err() {
                    return Step::Closed;
                }
                // A later send needs an answer after it; the deadline stays the first's.
                sends.borrow_and_update();
                self.mark = *self.inbound.borrow();
                Step::Waiting(self)
            }
            () = tokio::time::sleep_until(self.deadline) => {
                let Self { generation, inbound, mark, .. } = self;
                Step::Silent(Silent { generation, inbound, mark })
            }
        }
    }
}

impl Silent {
    /// Races a new link beside the silent one; recovers when no race ran and the path is
    /// still silent. The answer of either is a new generation, so nothing is left unanswered.
    async fn act(self, weak: &Weak<ClientConnection>) -> Quiet {
        let Some(connection) = weak.upgrade() else { return Quiet };
        if connection.closed.load(Ordering::Acquire)
            || connection.session_unavailable()
            || connection.deferred_receive_held()
        {
            // A receive the application holds back is local backpressure, not a dead path.
            return Quiet;
        }
        if connection.race_ahead(self.generation).await {
            return Quiet;
        }
        let still_silent = *self.inbound.borrow() <= self.mark
            && connection.session.read().await.generation() == self.generation;
        if still_silent {
            let _ = connection.recover(self.generation).await;
        }
        Quiet
    }
}

impl ClientConnection {
    fn deferred_receive_held(&self) -> bool {
        self.deferred_receive.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some()
    }
}
