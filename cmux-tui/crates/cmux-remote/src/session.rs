use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use cmux_remote_protocol::{
    FrameDecodeError, FrameFlags, Lane, MAX_FRAME_PAYLOAD, MAX_WIRE_FRAME_BYTES, SessionId,
    WireFrame,
};
use tokio::sync::{mpsc, oneshot};

use crate::link::{FrameLink, LinkError};
use crate::per_lane::PerLane;
use crate::switch_duplicate::{DuplicatingLink, PumpedLink};
use crate::tunnel_pacing::TunnelPacer;

const RECONNECT_CLEANUP_TIMEOUT: Duration = Duration::from_secs(2);

/// Unacknowledged frames one lane may have in flight by default.
const DEFAULT_DELIVERY_FRAMES_PER_LANE: usize = 1_024;
/// Unacknowledged encoded bytes one lane may have in flight by default.
///
/// This window caps one lane's throughput at window / RTT, so it must cover the
/// bandwidth-delay product of a slow link: 256 KiB held `cmux remote cp` to
/// about 1.6 MiB/s at 100 ms RTT, where kernel TCP did 26.6 MiB/s. 7 MiB
/// allows about 50 MiB/s of base64 file data at 100 ms and 8 MiB/s at 600 ms.
///
/// The peer acknowledges a frame once it leaves the link's ingress queue, and
/// that queue holds `INGRESS_BYTES_PER_LANE`, counting each frame as at least
/// `INGRESS_ACCOUNTING_FLOOR_BYTES`. A full window therefore always fits, so one
/// lane's window never makes the peer stop reading the shared transport.
const DEFAULT_DELIVERY_BYTES_PER_LANE: usize = 7 * 1024 * 1024;
const _: () = assert!(
    DEFAULT_DELIVERY_BYTES_PER_LANE
        + DEFAULT_DELIVERY_FRAMES_PER_LANE * crate::link::INGRESS_ACCOUNTING_FLOOR_BYTES
        <= crate::link::INGRESS_BYTES_PER_LANE
);

#[derive(Debug, Clone, Copy)]
pub struct SessionLimits {
    pub replay_frames_per_lane: usize,
    pub replay_bytes_per_lane: usize,
    pub delivery_frames_per_lane: usize,
    pub delivery_bytes_per_lane: usize,
    pub queued_frames_per_lane: usize,
    pub queued_bytes_per_lane: usize,
}

impl Default for SessionLimits {
    fn default() -> Self {
        Self {
            replay_frames_per_lane: 4_096,
            replay_bytes_per_lane: 16 * 1024 * 1024,
            delivery_frames_per_lane: DEFAULT_DELIVERY_FRAMES_PER_LANE,
            delivery_bytes_per_lane: DEFAULT_DELIVERY_BYTES_PER_LANE,
            queued_frames_per_lane: 256,
            queued_bytes_per_lane: 8 * 1024 * 1024,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceivedFrame {
    pub generation: u64,
    pub lane: Lane,
    pub stream: u64,
    pub sequence: u64,
    pub flags: FrameFlags,
    pub payload: Bytes,
}

#[derive(Clone)]
pub struct ReliableSession {
    shared: Arc<SharedState>,
    link: Arc<dyn FrameLink>,
    scheduler: ScheduledSender,
    ack_senders: PerLane<mpsc::Sender<()>>,
    closed: Arc<AtomicBool>,
    generation: u64,
    /// RFD 0164 A5, only with `CMUX_REMOTE_DUPLICATE_MS`: this session's own carrier,
    /// which a switch retires (stops reading) instead of closing at once.
    pumped: Option<Arc<PumpedLink>>,
    /// RFD 0164 A5: the carriers this session reads during its switch's window.
    duplicate: Option<Arc<DuplicatingLink>>,
}

struct CloseUncommittedLink(Option<Arc<dyn FrameLink>>);

impl CloseUncommittedLink {
    fn disarm(mut self) {
        self.0.take();
    }
}

impl Drop for CloseUncommittedLink {
    fn drop(&mut self) {
        let Some(link) = self.0.take() else { return };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        runtime.spawn(async move {
            let _ = tokio::time::timeout(RECONNECT_CLEANUP_TIMEOUT, link.close()).await;
        });
    }
}

/// A reconnect whose transport replay is complete but whose shared reliability
/// state has not been committed yet.
///
/// The transition write guard stays with the transaction while the owning
/// connection coordinates its publication with shutdown. Dropping this value
/// before [`Self::commit`] leaves the old session untouched and closes the
/// candidate link through `CloseUncommittedLink`.
pub(crate) struct PreparedReconnect {
    shared: Arc<SharedState>,
    transition: Option<tokio::sync::OwnedRwLockWriteGuard<()>>,
    staged: ReliabilityState,
    reconnected: ReliableSession,
    close_uncommitted: CloseUncommittedLink,
    original_generation: u64,
}

impl PreparedReconnect {
    /// Atomically commit the staged reliability state and return its session.
    /// There are no await points after the state write, so a caller can hold a
    /// higher-level publication gate across this method without exposing a
    /// half-published generation to cancellation.
    pub(crate) fn commit(self) -> Result<ReliableSession, SessionError> {
        let PreparedReconnect {
            shared,
            mut transition,
            staged,
            reconnected,
            close_uncommitted,
            original_generation,
        } = self;
        let mut state = shared.lock_state();
        state.require_generation(original_generation)?;
        *state = staged;
        drop(state);
        for progress in shared.outbound_progress.iter() {
            progress.notify_waiters();
        }
        close_uncommitted.disarm();
        drop(transition.take());
        Ok(reconnected)
    }
}

impl fmt::Debug for ReliableSession {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ReliableSession")
            .field("session", &self.shared.session)
            .field("generation", &self.generation)
            .field("link", &self.link.description())
            .finish_non_exhaustive()
    }
}

/// Whether the tunnel lane replays across a carrier change, fixed for a session's whole life:
/// both ends must agree, so the handshake settles it before either end makes its session
/// (`tunnel-resume-v1`). Off, a generation change resets the tunnel lane and its streams.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TunnelReplay {
    #[default]
    Off,
    On,
}

impl ReliableSession {
    pub fn new(session: SessionId, link: Arc<dyn FrameLink>, limits: SessionLimits) -> Self {
        Self::with_tunnel_replay(session, link, limits, TunnelReplay::Off)
    }

    pub fn with_tunnel_replay(
        session: SessionId,
        link: Arc<dyn FrameLink>,
        limits: SessionLimits,
        tunnel: TunnelReplay,
    ) -> Self {
        let shared = Arc::new(SharedState {
            session,
            limits,
            tunnel,
            transition: Arc::new(tokio::sync::RwLock::new(())),
            lane_sends: PerLane::from_fn(|_| tokio::sync::Mutex::new(())),
            outbound_progress: PerLane::from_fn(|_| tokio::sync::Notify::new()),
            state: Mutex::new(ReliabilityState::new()),
        });
        let pumped = crate::switch_duplicate::window().map(|_| PumpedLink::new(link.clone()));
        let link = match &pumped {
            Some(pumped) => pumped.clone() as Arc<dyn FrameLink>,
            None => link,
        };
        Self::from_parts(shared, link, 0, pumped, None)
    }

    fn from_parts(
        shared: Arc<SharedState>,
        link: Arc<dyn FrameLink>,
        generation: u64,
        pumped: Option<Arc<PumpedLink>>,
        duplicate: Option<Arc<DuplicatingLink>>,
    ) -> Self {
        let scheduler = ScheduledSender::spawn(link.clone(), shared.limits);
        let ack_senders = PerLane::from_fn(|lane| {
            let (sender, receiver) = mpsc::channel(1);
            tokio::spawn(run_ack_sender(
                shared.clone(),
                scheduler.clone(),
                generation,
                lane,
                link.clone(),
                receiver,
            ));
            sender
        });
        Self {
            shared,
            link,
            scheduler,
            ack_senders,
            closed: Arc::new(AtomicBool::new(false)),
            generation,
            pumped,
            duplicate,
        }
    }

    /// RFD 0164 A5: stop this (replaced) session's reader without closing its carrier, which
    /// its successor reads until the duplicate window ends. `false`: no duplication, close it.
    pub(crate) fn retire_reader(&self) -> bool {
        match &self.pumped {
            Some(pumped) => {
                pumped.retire();
                true
            }
            None => false,
        }
    }

    /// RFD 0164 A5: how long this session still reads its predecessor's carrier too, which
    /// stays open until then. `None`: the predecessor closes now.
    pub(crate) fn duplicate_window_left(&self) -> Option<Duration> {
        let until = self.duplicate.as_ref()?.until();
        Some(until.saturating_duration_since(tokio::time::Instant::now()))
    }

    async fn receive_encoded(&self) -> Result<Option<(Bytes, bool)>, LinkError> {
        match &self.duplicate {
            Some(duplicate) => duplicate.receive_tagged().await,
            None => Ok(self.link.receive().await?.map(|encoded| (encoded, false))),
        }
    }

    pub fn session_id(&self) -> SessionId {
        self.shared.session
    }

    pub fn tunnel_replay(&self) -> TunnelReplay {
        self.shared.tunnel
    }

    /// Whether `lane`'s frames cross a carrier change: every lane but the tunnel's, and the
    /// tunnel's too in a session with [`TunnelReplay::On`].
    pub fn lane_replays(&self, lane: Lane) -> bool {
        self.shared.replays(lane)
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn resume_cursors(&self) -> BTreeMap<Lane, u64> {
        let state = self.shared.lock_state();
        Lane::ALL
            .into_iter()
            .map(|lane| {
                let cursor =
                    if self.shared.replays(lane) { state.inbound(lane).contiguous } else { 0 };
                (lane, cursor)
            })
            .collect()
    }

    /// The Control lane's unacknowledged frames as a reconnect at `generation` would replay
    /// them, oldest first and at most `max_bytes` encoded: an IK link's early data
    /// (`cmux_braid_session::may_send_early`). Encoding them leaves the session unchanged; the
    /// reconnect's own replay sends the same frames again, and the peer's dedupe keeps one copy.
    pub(crate) fn early_replay(&self, generation: u64, max_bytes: usize) -> Vec<Bytes> {
        let lane = Lane::Control;
        let state = self.shared.lock_state();
        let acknowledgement = state.inbound(lane).contiguous;
        let mut early = Vec::new();
        let mut total = 0_usize;
        for entry in &state.outbound(lane).replay {
            let mut frame = entry.frame.clone();
            frame.generation = generation;
            frame.acknowledgement = acknowledgement;
            frame.flags = frame.flags.union(FrameFlags::REPLAY);
            let Ok(encoded) = frame.encode_at(self.link.frame_version()) else { break };
            total = total.saturating_add(encoded.len());
            if total > max_bytes {
                break;
            }
            early.push(Bytes::from(encoded));
        }
        early
    }

    pub fn outstanding_reliable_frames(&self, lane: Lane) -> usize {
        self.shared.lock_state().outbound(lane).replay.len()
    }

    pub fn next_outbound_sequence(&self, lane: Lane) -> u64 {
        self.shared.lock_state().outbound(lane).next_sequence
    }

    /// Compatibility hook for callers that reserved a sequence before an
    /// unscheduled failure. `send` already performs this rollback for queue
    /// admission failures; reconnectable failures stay in replay.
    pub fn rollback_unscheduled(&self, lane: Lane, sequence: u64) -> bool {
        let Ok(_lane_send) = self.shared.lane_sends.get(lane).try_lock() else {
            return false;
        };
        let Ok(_transition) = self.shared.transition.try_read() else {
            return false;
        };
        let mut state = self.shared.lock_state();
        if state.generation != self.generation {
            return false;
        }
        let rolled_back = state.rollback_unscheduled(lane, sequence, self.shared.replays(lane));
        drop(state);
        if rolled_back {
            self.shared.outbound_progress.get(lane).notify_waiters();
        }
        rolled_back
    }

    pub async fn send(
        &self,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, SessionError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(SessionError::Link(LinkError::Closed));
        }
        if payload.len() > MAX_FRAME_PAYLOAD {
            return Err(SessionError::PayloadTooLarge(payload.len()));
        }
        let _lane_send = self.shared.lane_sends.get(lane).lock().await;
        let _transition = self.shared.transition.read().await;
        if self.closed.load(Ordering::Acquire) {
            return Err(SessionError::Link(LinkError::Closed));
        }
        let (sequence, encoded) = {
            let mut state = self.shared.lock_state();
            state.require_generation(self.generation)?;
            let acknowledgement = state.inbound(lane).contiguous;
            let outbound = state.outbound_mut(lane);
            let sequence = outbound.next_sequence;
            let next_sequence =
                sequence.checked_add(1).ok_or(SessionError::SequenceExhausted(lane))?;
            let frame = WireFrame {
                session: self.shared.session,
                generation: self.generation,
                lane,
                flags: flags.union(FrameFlags::RELIABLE),
                sequence,
                acknowledgement,
                stream,
                payload: payload.to_vec(),
            };
            let encoded = Bytes::from(
                frame.encode_at(self.link.frame_version()).map_err(SessionError::Frame)?,
            );
            let replays = self.shared.replays(lane);
            outbound.push(frame, encoded.len(), self.shared.limits, replays)?;
            outbound.next_sequence = next_sequence;
            (sequence, encoded)
        };
        match self.scheduler.send(lane, encoded).await {
            Ok(()) => Ok(sequence),
            Err(error) => {
                if error.is_definitely_unscheduled() {
                    let mut state = self.shared.lock_state();
                    if state.generation == self.generation {
                        let replays = self.shared.replays(lane);
                        let rolled_back = state.rollback_unscheduled(lane, sequence, replays);
                        debug_assert!(rolled_back);
                        drop(state);
                        if rolled_back {
                            self.shared.outbound_progress.get(lane).notify_waiters();
                        }
                    }
                }
                Err(error.into_session_error())
            }
        }
    }

    /// Apply acknowledgement-based flow control without turning a temporary
    /// delivery or replay window limit into a service-stream failure.
    pub(crate) async fn send_with_backpressure(
        &self,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, SessionError> {
        let frame_overhead = MAX_WIRE_FRAME_BYTES - MAX_FRAME_PAYLOAD;
        loop {
            let progress = self.shared.outbound_progress.get(lane).notified();
            tokio::pin!(progress);
            progress.as_mut().enable();
            match self.send(lane, stream, payload.clone(), flags).await {
                Err(error)
                    if self.can_wait_for_outbound_capacity(
                        lane,
                        &payload,
                        frame_overhead,
                        &error,
                    ) =>
                {
                    progress.await;
                }
                result => return result,
            }
        }
    }

    fn can_wait_for_outbound_capacity(
        &self,
        lane: Lane,
        payload: &Bytes,
        frame_overhead: usize,
        error: &SessionError,
    ) -> bool {
        let encoded_bytes = payload.len().checked_add(frame_overhead);
        match error {
            SessionError::DeliveryWindowFull(full_lane) if *full_lane == lane => {
                self.shared.limits.delivery_frames_per_lane > 0
                    && encoded_bytes
                        .is_some_and(|bytes| bytes <= self.shared.limits.delivery_bytes_per_lane)
            }
            SessionError::ReplayFull(full_lane) if *full_lane == lane => {
                self.shared.replays(lane)
                    && self.shared.limits.replay_frames_per_lane > 0
                    && encoded_bytes
                        .is_some_and(|bytes| bytes <= self.shared.limits.replay_bytes_per_lane)
            }
            _ => false,
        }
    }

    pub async fn receive(&self) -> Result<Option<ReceivedFrame>, SessionError> {
        loop {
            let received = match self.receive_encoded().await {
                Ok(received) => received,
                // A5: replaced, its carrier now read by the successor.
                Err(LinkError::Closed) if self.pumped.as_ref().is_some_and(|p| p.is_retired()) => {
                    let actual = self.shared.lock_state().generation;
                    return Err(SessionError::StaleGeneration {
                        expected: self.generation,
                        actual,
                    });
                }
                Err(error) => return Err(SessionError::Link(error)),
            };
            let Some((encoded, from_old_carrier)) = received else {
                return Ok(None);
            };
            let frame = WireFrame::decode(&encoded).map_err(SessionError::Frame)?;
            if frame.session != self.shared.session {
                return Err(SessionError::WrongSession);
            }
            if frame.generation != self.generation {
                return Err(SessionError::StaleGeneration {
                    expected: self.generation,
                    actual: frame.generation,
                });
            }
            // A link that answers probes keeps them below the session (`crate::link_probe`);
            // one that reached here carries no sequence or acknowledgement to apply.
            if frame.flags.contains(FrameFlags::LINK_PROBE)
                || frame.flags.contains(FrameFlags::LINK_PROBE_ANSWER)
            {
                continue;
            }

            let _transition = self.shared.transition.read().await;
            let deliver = {
                let mut state = self.shared.lock_state();
                state.require_generation(self.generation)?;
                if state.apply_ack(frame.lane, frame.acknowledgement)? {
                    self.shared.outbound_progress.get(frame.lane).notify_waiters();
                }
                if frame.flags.contains(FrameFlags::ACK_ONLY) {
                    false
                } else {
                    let inbound = state.inbound_mut(frame.lane);
                    if frame.sequence == 0 {
                        return Err(SessionError::ZeroSequence);
                    }
                    let expected = inbound.contiguous.saturating_add(1);
                    if frame.sequence < expected {
                        false
                    } else if frame.sequence > expected && from_old_carrier {
                        // A5: a copy on the old carrier overtook the new one's replay;
                        // the new carrier brings it in order.
                        continue;
                    } else if frame.sequence > expected {
                        return Err(SessionError::SequenceGap {
                            lane: frame.lane,
                            expected,
                            actual: frame.sequence,
                        });
                    } else {
                        inbound.contiguous = frame.sequence;
                        true
                    }
                }
            };

            if frame.flags.contains(FrameFlags::ACK_ONLY) {
                continue;
            }
            if !deliver && from_old_carrier {
                // A5: the other carrier's copy was delivered and acknowledged.
                continue;
            }
            if !deliver {
                // A duplicate remains safe to suppress only after its
                // acknowledgement is physically accepted. Otherwise surface
                // the transport failure so the caller starts recovery.
                if let Err(error) = self.send_ack(frame.lane).await {
                    let terminal_ack_failure = matches!(
                        &error,
                        SessionError::Link(_)
                            | SessionError::LinkMessage(_)
                            | SessionError::SchedulerClosed
                    );
                    if frame.lane != Lane::Control
                        || !frame.flags.contains(FrameFlags::REPLAY)
                        || !terminal_ack_failure
                        || !self.link.terminal_control_drain_active()
                    {
                        return Err(error);
                    }
                }
                continue;
            }
            // Sequence state is committed above. Once that happens, suppressing
            // a newly delivered payload because the reverse-direction ACK write
            // failed loses application data. Return the frame now; the next
            // receive or outbound send observes the failed carrier and drives
            // reconnect. This is also what makes authenticated session-close
            // reliable when the sender closes immediately after writing it.
            // ACK production is coalesced on a dedicated lane actor. Delivering
            // application bytes does not wait for the reverse socket write,
            // which keeps terminal input latency independent of ACK flushing.
            let _ = self.ack_senders.get(frame.lane).try_send(());
            return Ok(Some(ReceivedFrame {
                generation: frame.generation,
                lane: frame.lane,
                stream: frame.stream,
                sequence: frame.sequence,
                flags: frame.flags,
                payload: Bytes::from(frame.payload),
            }));
        }
    }

    /// The count of frames this session's link reads off its carriers
    /// ([`FrameLink::inbound_frames`]).
    pub(crate) fn inbound_frames(&self) -> Option<tokio::sync::watch::Receiver<u64>> {
        self.link.inbound_frames()
    }

    /// The peer's link reader answers link probes on this session's link (`crate::link_probe`).
    pub(crate) fn answers_probes(&self) -> bool {
        self.link.answers_probes()
    }

    /// Sends a link probe on `lane`'s carrier (`crate::link_probe`). It takes no sequence and
    /// replays nowhere: the answer, or its absence, is about this carrier only.
    pub(crate) async fn send_probe(&self, lane: Lane) -> Result<(), SessionError> {
        let probe = crate::link_probe::probe(self.shared.session, self.generation, lane);
        let encoded = probe.encode_at(self.link.frame_version()).map_err(SessionError::Frame)?;
        self.scheduler
            .send(lane, Bytes::from(encoded))
            .await
            .map_err(ScheduleError::into_session_error)
    }

    async fn send_ack(&self, lane: Lane) -> Result<(), SessionError> {
        let encoded = encode_ack(&self.shared, self.generation, lane, self.link.frame_version())?;
        self.scheduler.send(lane, encoded).await.map_err(ScheduleError::into_session_error)
    }

    /// Attach the reliability state to a freshly authenticated physical link.
    ///
    /// `peer_resume` is the last contiguous sequence the peer reports for
    /// each lane. Acknowledged frames are discarded and later frames replay
    /// in order with a new connection generation.
    pub async fn reconnect(
        &self,
        link: Arc<dyn FrameLink>,
        peer_resume: &BTreeMap<Lane, u64>,
    ) -> Result<Self, SessionError> {
        let generation = self.generation.checked_add(1).ok_or(SessionError::GenerationExhausted)?;
        self.reconnect_to(link, peer_resume, generation).await
    }

    /// Reattach at a caller-allocated generation. Generations are monotonic,
    /// but need not be contiguous: a cancelled connection attempt burns its
    /// generation so a later attempt cannot collide with a daemon that already
    /// committed the cancelled attempt.
    pub(crate) async fn prepare_reconnect_to(
        &self,
        link: Arc<dyn FrameLink>,
        peer_resume: &BTreeMap<Lane, u64>,
        generation: u64,
    ) -> Result<PreparedReconnect, SessionError> {
        // Replays go out on the new link, at the version its handshake chose.
        let frame_version = link.frame_version();
        let transition = self.shared.transition.clone().write_owned().await;
        let (staged, replay) = {
            let state = self.shared.lock_state();
            state.require_generation(self.generation)?;
            if generation <= self.generation {
                return Err(SessionError::StaleGeneration {
                    expected: self.generation.saturating_add(1),
                    actual: generation,
                });
            }
            let mut staged = state.clone();
            staged.generation = generation;
            let mut replay = Vec::new();
            for lane in lane_priority_order() {
                if !self.shared.replays(lane) {
                    staged.reset_lane_for_generation(lane);
                    continue;
                }
                let acknowledgement = staged.inbound(lane).contiguous;
                staged.apply_ack(lane, peer_resume.get(&lane).copied().unwrap_or(0))?;
                let outbound = staged.outbound_mut(lane);
                for entry in &mut outbound.replay {
                    entry.frame.generation = generation;
                    entry.frame.acknowledgement = acknowledgement;
                    entry.frame.flags = entry.frame.flags.union(FrameFlags::REPLAY);
                    let encoded = Bytes::from(
                        entry.frame.encode_at(frame_version).map_err(SessionError::Frame)?,
                    );
                    entry.bytes = encoded.len();
                    replay.push((lane, encoded));
                }
                outbound.replay_bytes = outbound.replay.iter().map(|entry| entry.bytes).sum();
                // A new carrier has its own RTT; its replay is sent from now.
                outbound.pacer = TunnelPacer::default();
                let now = tokio::time::Instant::now();
                outbound.delivery.iter_mut().for_each(|entry| entry.pushed = now);
            }
            (staged, replay)
        };

        let close_uncommitted = CloseUncommittedLink(Some(link.clone()));
        let (link, pumped, duplicate) = match crate::switch_duplicate::window() {
            None => (link, None, None),
            Some(window) => {
                let pumped = PumpedLink::new(link);
                match &self.pumped {
                    Some(old) => {
                        let duplicate =
                            DuplicatingLink::new(pumped.clone(), old.clone(), generation, window);
                        (duplicate.clone() as Arc<dyn FrameLink>, Some(pumped), Some(duplicate))
                    }
                    None => (pumped.clone() as Arc<dyn FrameLink>, Some(pumped), None),
                }
            }
        };
        let reconnected =
            Self::from_parts(self.shared.clone(), link, generation, pumped, duplicate);
        for (lane, frame) in replay {
            reconnected
                .scheduler
                .send(lane, frame)
                .await
                .map_err(ScheduleError::into_session_error)?;
        }
        Ok(PreparedReconnect {
            shared: self.shared.clone(),
            transition: Some(transition),
            staged,
            reconnected,
            close_uncommitted,
            original_generation: self.generation,
        })
    }

    pub(crate) async fn reconnect_to(
        &self,
        link: Arc<dyn FrameLink>,
        peer_resume: &BTreeMap<Lane, u64>,
        generation: u64,
    ) -> Result<Self, SessionError> {
        self.prepare_reconnect_to(link, peer_resume, generation).await?.commit()
    }

    pub async fn close(&self) -> Result<(), SessionError> {
        self.closed.store(true, Ordering::Release);
        for progress in self.shared.outbound_progress.iter() {
            progress.notify_waiters();
        }
        self.link.close().await.map_err(SessionError::Link)
    }
}

fn encode_ack(
    shared: &SharedState,
    generation: u64,
    lane: Lane,
    frame_version: u8,
) -> Result<Bytes, SessionError> {
    let acknowledgement = {
        let state = shared.lock_state();
        state.require_generation(generation)?;
        state.inbound(lane).contiguous
    };
    let frame = WireFrame {
        session: shared.session,
        generation,
        lane,
        flags: FrameFlags::ACK_ONLY,
        sequence: 0,
        acknowledgement,
        stream: 0,
        payload: Vec::new(),
    };
    Ok(Bytes::from(frame.encode_at(frame_version).map_err(SessionError::Frame)?))
}

async fn run_ack_sender(
    shared: Arc<SharedState>,
    scheduler: ScheduledSender,
    generation: u64,
    lane: Lane,
    // Read per ACK: a pipelined link learns its version (hq RFD 0224) from the welcome, which
    // can arrive after the session starts.
    link: Arc<dyn FrameLink>,
    mut requested: mpsc::Receiver<()>,
) {
    while requested.recv().await.is_some() {
        while requested.try_recv().is_ok() {}
        let Ok(encoded) = encode_ack(&shared, generation, lane, link.frame_version()) else {
            return;
        };
        if scheduler.send(lane, encoded).await.is_err() {
            return;
        }
    }
}

struct SharedState {
    session: SessionId,
    limits: SessionLimits,
    tunnel: TunnelReplay,
    transition: Arc<tokio::sync::RwLock<()>>,
    lane_sends: PerLane<tokio::sync::Mutex<()>>,
    outbound_progress: PerLane<tokio::sync::Notify>,
    state: Mutex<ReliabilityState>,
}

impl SharedState {
    /// The reliability state. A poisoned lock only means another thread
    /// panicked while holding it; the state stays usable.
    fn lock_state(&self) -> MutexGuard<'_, ReliabilityState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn replays(&self, lane: Lane) -> bool {
        lane.replays_across_generations() || self.tunnel == TunnelReplay::On
    }
}

#[derive(Clone)]
struct ReliabilityState {
    generation: u64,
    outbound: PerLane<OutboundLane>,
    inbound: PerLane<InboundLane>,
}

impl ReliabilityState {
    fn new() -> Self {
        Self { generation: 0, outbound: PerLane::default(), inbound: PerLane::default() }
    }

    fn require_generation(&self, generation: u64) -> Result<(), SessionError> {
        if self.generation == generation {
            Ok(())
        } else {
            Err(SessionError::StaleGeneration { expected: self.generation, actual: generation })
        }
    }

    fn outbound(&self, lane: Lane) -> &OutboundLane {
        self.outbound.get(lane)
    }

    fn outbound_mut(&mut self, lane: Lane) -> &mut OutboundLane {
        self.outbound.get_mut(lane)
    }

    fn inbound(&self, lane: Lane) -> &InboundLane {
        self.inbound.get(lane)
    }

    fn inbound_mut(&mut self, lane: Lane) -> &mut InboundLane {
        self.inbound.get_mut(lane)
    }

    fn apply_ack(&mut self, lane: Lane, acknowledgement: u64) -> Result<bool, SessionError> {
        let outbound = self.outbound_mut(lane);
        if acknowledgement >= outbound.next_sequence {
            return Err(SessionError::InvalidAcknowledgement {
                lane,
                acknowledgement,
                next_sequence: outbound.next_sequence,
            });
        }
        let delivery_len = outbound.delivery.len();
        let in_flight = outbound.delivery_bytes;
        let mut newest = None;
        while outbound.delivery.front().is_some_and(|entry| entry.sequence <= acknowledgement) {
            let Some(entry) = outbound.delivery.pop_front() else { break };
            outbound.delivery_bytes = outbound.delivery_bytes.saturating_sub(entry.bytes);
            newest = Some(entry.pushed);
        }
        if lane == Lane::Tunnel
            && let Some(pushed) = newest
        {
            let last_sent = outbound.next_sequence.saturating_sub(1);
            outbound.pacer.on_ack(pushed.elapsed(), in_flight, acknowledgement, last_sent);
        }
        while outbound.replay.front().is_some_and(|entry| entry.frame.sequence <= acknowledgement) {
            let Some(entry) = outbound.replay.pop_front() else { break };
            outbound.replay_bytes = outbound.replay_bytes.saturating_sub(entry.bytes);
        }
        Ok(outbound.delivery.len() != delivery_len)
    }

    fn reset_lane_for_generation(&mut self, lane: Lane) {
        *self.outbound.get_mut(lane) = OutboundLane::default();
        *self.inbound.get_mut(lane) = InboundLane::default();
    }

    fn rollback_unscheduled(&mut self, lane: Lane, sequence: u64, replays: bool) -> bool {
        let outbound = self.outbound_mut(lane);
        if outbound.next_sequence != sequence.saturating_add(1) {
            return false;
        }
        if outbound.delivery.back().map(|entry| entry.sequence) != Some(sequence) {
            return false;
        }
        if replays && outbound.replay.back().map(|entry| entry.frame.sequence) != Some(sequence) {
            return false;
        }
        // Both back entries were checked above.
        if let Some(delivery) = outbound.delivery.pop_back() {
            outbound.delivery_bytes = outbound.delivery_bytes.saturating_sub(delivery.bytes);
        }
        if replays && let Some(entry) = outbound.replay.pop_back() {
            outbound.replay_bytes = outbound.replay_bytes.saturating_sub(entry.bytes);
        }
        outbound.next_sequence = sequence;
        true
    }
}

/// The early frames (an IK link's first message, `ReliableSession::early_replay`) a daemon keeps
/// for a reconnect's link group, to read ahead of the group's link once it commits: each must be a
/// reliable Control frame of `session` at `generation`, or the link is refused. Frames the session
/// already holds (at or below `contiguous`) and any after a gap are dropped, so what is kept
/// always applies in order; the client's replay after the commit brings the rest.
pub(crate) fn admit_early_frames(
    frames: &[Bytes],
    session: SessionId,
    generation: u64,
    contiguous: u64,
) -> Result<Vec<Bytes>, String> {
    let mut kept = Vec::new();
    let mut expected = contiguous.saturating_add(1);
    for encoded in frames {
        let frame = WireFrame::decode(encoded).map_err(|error| format!("early frame: {error}"))?;
        if frame.session != session || frame.generation != generation {
            return Err("an early frame names another session or generation".into());
        }
        if frame.lane != Lane::Control
            || frame.sequence == 0
            || frame.flags.contains(FrameFlags::ACK_ONLY)
        {
            return Err("early data carries reliable Control frames only".into());
        }
        if frame.sequence < expected {
            continue;
        }
        if frame.sequence > expected {
            break;
        }
        kept.push(encoded.clone());
        expected = expected.saturating_add(1);
    }
    Ok(kept)
}

#[derive(Clone)]
struct OutboundLane {
    next_sequence: u64,
    delivery: VecDeque<DeliveryEntry>,
    delivery_bytes: usize,
    replay: VecDeque<ReplayEntry>,
    replay_bytes: usize,
    pacer: TunnelPacer,
}

impl OutboundLane {
    fn push(
        &mut self,
        frame: WireFrame,
        bytes: usize,
        limits: SessionLimits,
        replays: bool,
    ) -> Result<(), SessionError> {
        // Tunnel bytes also wait for the pacer (`tunnel_pacing`); one frame always goes.
        let window = match frame.lane {
            Lane::Tunnel if !self.delivery.is_empty() => {
                limits.delivery_bytes_per_lane.min(self.pacer.window())
            }
            _ => limits.delivery_bytes_per_lane,
        };
        if self.delivery.len() >= limits.delivery_frames_per_lane
            || self.delivery_bytes.saturating_add(bytes) > window
        {
            return Err(SessionError::DeliveryWindowFull(frame.lane));
        }
        if replays
            && (self.replay.len() >= limits.replay_frames_per_lane
                || self.replay_bytes.saturating_add(bytes) > limits.replay_bytes_per_lane)
        {
            return Err(SessionError::ReplayFull(frame.lane));
        }
        self.delivery_bytes += bytes;
        let pushed = tokio::time::Instant::now();
        self.delivery.push_back(DeliveryEntry { sequence: frame.sequence, bytes, pushed });
        if replays {
            self.replay_bytes += bytes;
            self.replay.push_back(ReplayEntry { frame, bytes });
        }
        Ok(())
    }
}

impl Default for ReliabilityState {
    fn default() -> Self {
        Self::new()
    }
}

impl Default for OutboundLane {
    fn default() -> Self {
        Self {
            next_sequence: 1,
            delivery: VecDeque::new(),
            delivery_bytes: 0,
            replay: VecDeque::new(),
            replay_bytes: 0,
            pacer: TunnelPacer::default(),
        }
    }
}

#[derive(Clone, Default)]
struct InboundLane {
    contiguous: u64,
}

#[derive(Clone)]
struct ReplayEntry {
    frame: WireFrame,
    bytes: usize,
}

#[derive(Clone)]
struct DeliveryEntry {
    sequence: u64,
    bytes: usize,
    pushed: tokio::time::Instant,
}

#[derive(Clone)]
struct ScheduledSender {
    queues: Arc<QueueSenders>,
    budgets: Arc<PerLane<AtomicUsize>>,
    limits: SessionLimits,
}

impl ScheduledSender {
    fn spawn(link: Arc<dyn FrameLink>, limits: SessionLimits) -> Self {
        let (interactive_tx, interactive_rx) = mpsc::channel(limits.queued_frames_per_lane);
        let (control_tx, control_rx) = mpsc::channel(limits.queued_frames_per_lane);
        let (bulk_tx, bulk_rx) = mpsc::channel(limits.queued_frames_per_lane);
        let (tunnel_tx, tunnel_rx) = mpsc::channel(limits.queued_frames_per_lane);
        let queues = Arc::new(QueueSenders {
            interactive: interactive_tx,
            control: control_tx,
            bulk: bulk_tx,
            tunnel: tunnel_tx,
        });
        let budgets = Arc::new(PerLane::from_fn(|_| AtomicUsize::new(0)));
        let (failed_tx, failed_rx) = tokio::sync::watch::channel(false);
        // Each lane owns an independent physical send loop. LaneMuxLink can
        // therefore progress dedicated carriers concurrently; a FrameLink
        // backed by one writer may still serialize inside its implementation.
        for (lane, receiver) in [
            (Lane::Interactive, interactive_rx),
            (Lane::Control, control_rx),
            (Lane::Bulk, bulk_rx),
            (Lane::Tunnel, tunnel_rx),
        ] {
            tokio::spawn(run_lane_sender(
                link.clone(),
                lane,
                receiver,
                budgets.clone(),
                failed_tx.clone(),
                failed_rx.clone(),
            ));
        }
        Self { queues, budgets, limits }
    }

    async fn send(&self, lane: Lane, frame: Bytes) -> Result<(), ScheduleError> {
        let budget = self.budgets.get(lane);
        budget
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |current| {
                current
                    .checked_add(frame.len())
                    .filter(|next| *next <= self.limits.queued_bytes_per_lane)
            })
            .map_err(|_| ScheduleError::Unscheduled(SessionError::QueueFull(lane)))?;
        let bytes = frame.len();
        let (completion, result) = oneshot::channel();
        if self.queues.get(lane).send(ScheduledFrame { lane, frame, completion }).await.is_err() {
            budget.fetch_sub(bytes, Ordering::AcqRel);
            return Err(ScheduleError::Ambiguous(SessionError::SchedulerClosed));
        }
        match result.await {
            Ok(Ok(())) => Ok(()),
            Ok(Err(message)) => Err(ScheduleError::Ambiguous(SessionError::LinkMessage(message))),
            Err(_) => Err(ScheduleError::Ambiguous(SessionError::SchedulerClosed)),
        }
    }
}

async fn run_lane_sender(
    link: Arc<dyn FrameLink>,
    lane: Lane,
    mut receiver: mpsc::Receiver<ScheduledFrame>,
    budgets: Arc<PerLane<AtomicUsize>>,
    failed_tx: tokio::sync::watch::Sender<bool>,
    mut failed_rx: tokio::sync::watch::Receiver<bool>,
) {
    loop {
        let scheduled = tokio::select! {
            biased;
            changed = failed_rx.changed() => {
                if changed.is_ok() && *failed_rx.borrow() {
                    fail_pending(&mut receiver, &budgets, "physical link failed");
                    return;
                }
                continue;
            }
            scheduled = receiver.recv() => {
                let Some(scheduled) = scheduled else { return; };
                scheduled
            }
        };
        debug_assert_eq!(scheduled.lane, lane);
        budgets.get(lane).fetch_sub(scheduled.frame.len(), Ordering::AcqRel);
        let result = link.send(scheduled.frame).await.map_err(|error| error.to_string());
        let failed = result.is_err();
        let _ = scheduled.completion.send(result);
        if failed {
            failed_tx.send_replace(true);
            fail_pending(&mut receiver, &budgets, "physical link failed");
            return;
        }
    }
}

fn fail_pending(
    receiver: &mut mpsc::Receiver<ScheduledFrame>,
    budgets: &PerLane<AtomicUsize>,
    message: &str,
) {
    while let Ok(frame) = receiver.try_recv() {
        budgets.get(frame.lane).fetch_sub(frame.frame.len(), Ordering::AcqRel);
        let _ = frame.completion.send(Err(message.into()));
    }
}

enum ScheduleError {
    Unscheduled(SessionError),
    Ambiguous(SessionError),
}

impl ScheduleError {
    fn is_definitely_unscheduled(&self) -> bool {
        matches!(self, Self::Unscheduled(_))
    }

    fn into_session_error(self) -> SessionError {
        match self {
            Self::Unscheduled(error) | Self::Ambiguous(error) => error,
        }
    }
}

struct QueueSenders {
    interactive: mpsc::Sender<ScheduledFrame>,
    control: mpsc::Sender<ScheduledFrame>,
    bulk: mpsc::Sender<ScheduledFrame>,
    tunnel: mpsc::Sender<ScheduledFrame>,
}

impl QueueSenders {
    fn get(&self, lane: Lane) -> &mpsc::Sender<ScheduledFrame> {
        match lane {
            Lane::Interactive => &self.interactive,
            Lane::Control => &self.control,
            Lane::Bulk => &self.bulk,
            Lane::Tunnel => &self.tunnel,
        }
    }
}

struct ScheduledFrame {
    lane: Lane,
    frame: Bytes,
    completion: oneshot::Sender<Result<(), String>>,
}

fn lane_priority_order() -> [Lane; 4] {
    [Lane::Interactive, Lane::Control, Lane::Tunnel, Lane::Bulk]
}

#[derive(Debug)]
pub enum SessionError {
    Link(LinkError),
    LinkMessage(String),
    Frame(FrameDecodeError),
    PayloadTooLarge(usize),
    DeliveryWindowFull(Lane),
    ReplayFull(Lane),
    QueueFull(Lane),
    SchedulerClosed,
    SequenceExhausted(Lane),
    GenerationExhausted,
    WrongSession,
    StaleGeneration { expected: u64, actual: u64 },
    ZeroSequence,
    SequenceGap { lane: Lane, expected: u64, actual: u64 },
    InvalidAcknowledgement { lane: Lane, acknowledgement: u64, next_sequence: u64 },
}

impl fmt::Display for SessionError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Link(error) => write!(formatter, "{error}"),
            Self::LinkMessage(message) => write!(formatter, "link failed: {message}"),
            Self::Frame(error) => write!(formatter, "invalid session frame: {error}"),
            Self::PayloadTooLarge(size) => {
                write!(formatter, "session payload is {size} bytes, maximum is {MAX_FRAME_PAYLOAD}")
            }
            Self::DeliveryWindowFull(lane) => {
                write!(formatter, "{lane} delivery window is full")
            }
            Self::ReplayFull(lane) => write!(formatter, "{lane} replay buffer is full"),
            Self::QueueFull(lane) => write!(formatter, "{lane} outbound queue is full"),
            Self::SchedulerClosed => formatter.write_str("outbound scheduler closed"),
            Self::SequenceExhausted(lane) => write!(formatter, "{lane} sequence exhausted"),
            Self::GenerationExhausted => formatter.write_str("connection generation exhausted"),
            Self::WrongSession => formatter.write_str("frame belongs to another session"),
            Self::StaleGeneration { expected, actual } => {
                write!(formatter, "stale connection generation {actual}, current is {expected}")
            }
            Self::ZeroSequence => formatter.write_str("data frame has sequence zero"),
            Self::SequenceGap { lane, expected, actual } => {
                write!(formatter, "{lane} sequence gap: expected {expected}, got {actual}")
            }
            Self::InvalidAcknowledgement { lane, acknowledgement, next_sequence } => write!(
                formatter,
                "{lane} acknowledgement {acknowledgement} exceeds last sent sequence {}",
                next_sequence.saturating_sub(1)
            ),
        }
    }
}

impl std::error::Error for SessionError {}

#[cfg(test)]
#[path = "session_window_tests.rs"]
mod window_tests;
