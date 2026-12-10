//! The in-band ack deadline: a send the path never answers is a dead path.
//!
//! The heartbeat finds a silent path only on its own schedule (a probe every 2 s, answered
//! within 4 s: 4 to 6 s on an idle link). A person who acts on a silent path needs it found
//! from the action, whatever the pane: a terminal key, a chat message, a browser tab's request.
//! So a send starts a deadline of two round trips (the smoothed time sends took to be answered,
//! measured here) and [`ANSWER_SLACK`], and any frame the link reads after the latest send (an
//! ack, a reply, any data) answers it. A deadline that passes with none recovers the link, as
//! the heartbeat's own verdict does: the silent link carries nothing, so nothing is lost by
//! leaving it, and its unacknowledged frames replay on the new one.
//!
//! The peer acknowledges a frame only once its application takes it, and a stream nobody
//! accepted yet is not taken, so an unanswered send alone says nothing about the path. When the
//! link answers probes (`link-probe-v1`, `crate::link_probe`), a send still unanswered after
//! [`PROBE_QUIET`] past one round trip sends one probe on its lane, which the peer's link reader
//! answers itself: every send on every lane may start the deadline. A link that does not answer
//! probes (an older peer) keeps the deadline to the Interactive lane, whose frames a terminal
//! takes at once, and the heartbeat for the rest.
//!
//! The count is the link's own ([`crate::link::FrameLink::inbound_frames`]), taken where its
//! reader takes frames off the carrier: an application that reads nothing does not make a
//! live path look silent. A link with no count gets no deadline.
//!
//! No timer runs and no probe is sent while nothing is unanswered: the deadline exists only
//! between a send and its answer, and an idle link carries nothing extra.
//!
//! Each step is its own type: [`Quiet`] (nothing unanswered), [`Awaiting`] (a send, its
//! deadline and its probe's state), [`Probing`] (the probe is due) and [`Silent`] (the
//! deadline passed with no answer); each transition consumes the one before, so a deadline is
//! never acted on twice, a probe is sent at most once per deadline, and neither outlives its
//! answer.

use super::*;

/// What an answer may take beyond two measured round trips: the peer's scheduler, its ack
/// actor and a carrier's queue.
const ANSWER_SLACK: Duration = Duration::from_secs(1);

/// How long past one round trip a send waits for its answer before it probes the carrier: an
/// ack or a reply usually comes within it, so a live, busy link is rarely probed.
const PROBE_QUIET: Duration = Duration::from_millis(250);

/// The connection's sends and its round-trip estimate.
#[derive(Default)]
pub(super) struct AckClock {
    /// The lane of the latest application send, replaced (and so signalled) by each one
    /// (heartbeats are not sends).
    sends: watch::Sender<Option<Lane>>,
    /// The smoothed time from a send to the first frame after it, in microseconds (0: none
    /// measured yet). Measured in-band, from the same answers the deadline waits for.
    rtt_micros: AtomicU64,
}

impl AckClock {
    pub(super) fn sent(&self, lane: Lane) {
        self.sends.send_replace(Some(lane));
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

    fn rtt(&self) -> Duration {
        Duration::from_micros(self.rtt_micros.load(Ordering::Acquire))
    }

    fn budget(&self) -> Duration {
        ANSWER_SLACK.saturating_add(self.rtt().saturating_mul(2))
    }
}

/// Whether a send on `lane` starts (or moves) the deadline on a link that does or does not
/// answer probes.
fn arms(lane: Option<Lane>, probes: bool) -> bool {
    probes || lane == Some(Lane::Interactive)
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
                Step::Probe(probing) => match probing.send(&weak, &mut close_state).await {
                    Some(probed) => awaiting = probed,
                    None => return,
                },
                Step::Silent(silent) => break silent.act(&weak).await,
            }
        };
    }
}

/// Nothing the connection sent is unanswered.
struct Quiet;

/// Where an unanswered send's probe stands.
#[derive(Clone, Copy)]
enum Probe {
    /// The link does not answer probes.
    Off,
    /// Sent on `lane`'s carrier at `at` if nothing answers first.
    Due { at: tokio::time::Instant, lane: Lane },
    /// Sent at this instant; its answer times one round trip.
    Sent(tokio::time::Instant),
}

/// A send with no answer yet.
struct Awaiting {
    generation: u64,
    /// The first unanswered send.
    sent: tokio::time::Instant,
    inbound: watch::Receiver<u64>,
    /// The inbound count at the latest send: a higher one answers every send.
    mark: u64,
    deadline: tokio::time::Instant,
    /// The link answers probes: a send on any lane moves the mark.
    probes: bool,
    probe: Probe,
}

/// A send still unanswered when its probe fell due.
struct Probing {
    awaiting: Awaiting,
    lane: Lane,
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
    Probe(Probing),
    Silent(Silent),
}

impl Quiet {
    /// Waits for the next send that starts a deadline on a link that counts what it reads;
    /// `None` once the connection ends.
    async fn next_send(
        self,
        weak: &Weak<ClientConnection>,
        sends: &mut watch::Receiver<Option<Lane>>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Option<Awaiting> {
        loop {
            tokio::select! {
                biased;
                _ = close_state.changed() => return None,
                changed = sends.changed() => changed.ok()?,
            }
            let lane = *sends.borrow_and_update();
            let connection = weak.upgrade()?;
            if connection.closed.load(Ordering::Acquire) {
                return None;
            }
            let session = connection.session.read().await.clone();
            let probes = session.answers_probes();
            let Some(lane) = lane.filter(|_| arms(lane, probes)) else { continue };
            let Some(mut inbound) = session.inbound_frames() else { continue };
            let mark = *inbound.borrow_and_update();
            let sent = tokio::time::Instant::now();
            let Some(deadline) = sent.checked_add(connection.ack_clock.budget()) else { continue };
            let probe = match connection.ack_clock.rtt().checked_add(PROBE_QUIET) {
                Some(quiet) if probes => Probe::Due {
                    at: sent.checked_add(quiet).unwrap_or(deadline).min(deadline),
                    lane,
                },
                _ => Probe::Off,
            };
            return Some(Awaiting {
                generation: session.generation(),
                sent,
                inbound,
                mark,
                deadline,
                probes,
                probe,
            });
        }
    }
}

impl Awaiting {
    async fn step(
        mut self,
        weak: &Weak<ClientConnection>,
        sends: &mut watch::Receiver<Option<Lane>>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Step {
        let Some(connection) = weak.upgrade() else { return Step::Closed };
        let mut generation = connection.generation.subscribe();
        drop(connection);
        if *generation.borrow_and_update() != self.generation {
            // Another path recovered meanwhile: the new link starts with nothing unanswered.
            return Step::Answered(Quiet);
        }
        let due = match self.probe {
            Probe::Due { at, lane } => Some((at, lane)),
            Probe::Off | Probe::Sent(_) => None,
        };
        let probe_at = due.map_or(self.deadline, |(at, _)| at);
        tokio::select! {
            biased;
            _ = close_state.changed() => Step::Closed,
            changed = self.inbound.changed() => {
                if changed.is_err() {
                    return Step::Answered(Quiet);
                }
                if *self.inbound.borrow_and_update() > self.mark {
                    // A probe's answer times the round trip from the probe, not from the send
                    // that waited for it.
                    let from = match self.probe {
                        Probe::Sent(at) => at,
                        Probe::Off | Probe::Due { .. } => self.sent,
                    };
                    if let Some(connection) = weak.upgrade() {
                        connection.ack_clock.measured(from.elapsed());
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
                // A later send needs an answer after it; the deadline stays the first's. On a
                // link that does not answer probes, only the sends that start a deadline count.
                if arms(*sends.borrow_and_update(), self.probes) {
                    self.mark = *self.inbound.borrow();
                }
                Step::Waiting(self)
            }
            () = tokio::time::sleep_until(probe_at), if due.is_some() => match due {
                Some((_, lane)) => Step::Probe(Probing { awaiting: self, lane }),
                None => Step::Waiting(self),
            },
            () = tokio::time::sleep_until(self.deadline) => {
                let Self { generation, inbound, mark, .. } = self;
                Step::Silent(Silent { generation, inbound, mark })
            }
        }
    }
}

impl Probing {
    /// Sends the probe on its lane's carrier, waiting no longer than the deadline: a carrier
    /// that takes no more bytes is as silent as one that answers nothing. `None` once the
    /// connection ends.
    async fn send(
        self,
        weak: &Weak<ClientConnection>,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Option<Awaiting> {
        let Self { mut awaiting, lane } = self;
        let connection = weak.upgrade()?;
        let session = connection.session.read().await.clone();
        drop(connection);
        let at = tokio::time::Instant::now();
        awaiting.probe = Probe::Sent(at);
        if session.generation() != awaiting.generation {
            // The next step sees the new generation and ends this deadline.
            return Some(awaiting);
        }
        tokio::select! {
            biased;
            _ = close_state.changed() => return None,
            // A failed send fails the link; the deadline or the link's owner recovers it.
            _ = session.send_probe(lane) => {}
            () = tokio::time::sleep_until(awaiting.deadline) => {}
        }
        Some(awaiting)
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
