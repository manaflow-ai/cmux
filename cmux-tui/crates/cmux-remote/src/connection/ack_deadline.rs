//! The in-band ack deadline: a send the path never answers is a dead path.
//!
//! The heartbeat finds a silent path only on its own schedule (a probe every 2 s, answered
//! within 4 s: 4 to 6 s on an idle link). A person who acts on a silent path needs it found
//! from the action: their input expects an answer, since the peer acknowledges each frame its
//! application takes (the session's ack actor) and a terminal takes input at once. Other
//! traffic may wait on the peer's application (a stream nobody accepted yet), which says
//! nothing about the path. So each send on the Interactive lane starts a deadline of two round
//! trips (the smoothed time sends took to be answered,
//! measured here) and [`ANSWER_SLACK`], and any frame the link reads after the latest send
//! (an ack, a reply, any data) answers it. A deadline that passes with none recovers the
//! link, as the heartbeat's own verdict does: the silent link carries nothing, so nothing is
//! lost by leaving it, and its unacknowledged frames replay on the new one.
//!
//! The count is the link's own ([`crate::link::FrameLink::inbound_frames`]), taken where its
//! reader takes frames off the carrier: an application that reads nothing does not make a
//! live path look silent. A link with no count gets no deadline.
//!
//! No timer runs while nothing is unanswered: the deadline exists only between a send and its
//! answer.
//!
//! Each step is its own type: [`Quiet`] (nothing unanswered), [`Awaiting`] (a send and its
//! deadline) and [`Silent`] (the deadline passed with no answer); each transition consumes the
//! one before, so a deadline is never acted on twice and never outlives its answer.

use super::*;

/// What an answer may take beyond two measured round trips: the peer's scheduler, its ack
/// actor and a carrier's queue.
const ANSWER_SLACK: Duration = Duration::from_secs(1);

/// The connection's sends and its round-trip estimate.
#[derive(Default)]
pub(super) struct AckClock {
    /// Bumped by each application send (heartbeats are not sends).
    sends: watch::Sender<u64>,
    /// The smoothed time from a send to the first frame after it, in microseconds (0: none
    /// measured yet). Measured in-band, from the same answers the deadline waits for.
    rtt_micros: AtomicU64,
}

impl AckClock {
    pub(super) fn sent(&self) {
        self.sends.send_modify(|count| *count = count.wrapping_add(1));
    }

    /// One send's answer time: smoothed by 1/8 per sample.
    fn measured(&self, sample: Duration) {
        let sample = u64::try_from(sample.as_micros()).unwrap_or(u64::MAX);
        let _ = self.rtt_micros.fetch_update(Ordering::AcqRel, Ordering::Acquire, |old| {
            Some(if old == 0 {
                sample
            } else {
                (old / 8).saturating_mul(7).saturating_add(sample / 8)
            })
        });
    }

    fn budget(&self) -> Duration {
        let rtt = Duration::from_micros(self.rtt_micros.load(Ordering::Acquire));
        ANSWER_SLACK.saturating_add(rtt.saturating_mul(2))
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
    /// The first unanswered send.
    sent: tokio::time::Instant,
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
    /// Waits for the next application send on a link that counts what it reads; `None` once
    /// the connection ends.
    async fn next_send(
        self,
        weak: &Weak<ClientConnection>,
        sends: &mut watch::Receiver<u64>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Option<Awaiting> {
        loop {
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
            let Some(mut inbound) = session.inbound_frames() else { continue };
            let mark = *inbound.borrow_and_update();
            let sent = tokio::time::Instant::now();
            let Some(deadline) = sent.checked_add(connection.ack_clock.budget()) else { continue };
            return Some(Awaiting {
                generation: session.generation(),
                sent,
                inbound,
                mark,
                deadline,
            });
        }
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
                    if let Some(connection) = weak.upgrade() {
                        connection.ack_clock.measured(self.sent.elapsed());
                    }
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
    /// Recovers the link while the path is still silent. The new generation starts with
    /// nothing unanswered.
    async fn act(self, weak: &Weak<ClientConnection>) -> Quiet {
        let Some(connection) = weak.upgrade() else { return Quiet };
        if connection.closed.load(Ordering::Acquire)
            || connection.session_unavailable()
            || connection.deferred_receive_held()
        {
            // A receive the application holds back is local backpressure, not a dead path.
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
