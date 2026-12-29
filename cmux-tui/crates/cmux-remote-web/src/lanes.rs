//! Per-lane reliable delivery, the browser's half of `cmux_remote::session::ReliableSession`.
//!
//! Each lane counts its own frames from 1. A frame stays held until the daemon acknowledges it, so
//! a reconnect sends again exactly what the daemon did not get. The tunnel lane is the exception:
//! its bytes may have acted already, so it starts over with each connection.

use std::collections::{BTreeMap, VecDeque};

use cmux_remote_protocol::{FrameFlags, Lane, SessionId, WireFrame};

use crate::RemoteWebError;

/// Unacknowledged frames and bytes one lane may have in flight: the daemon's own limits
/// (`session.rs` DEFAULT_DELIVERY_*), past which it would reset the stream.
const WINDOW_FRAMES: usize = 1_024;
const WINDOW_BYTES: usize = 7 * 1024 * 1024;
/// Bytes one lane may hold behind a full window before a send is refused.
const MAX_WAITING_BYTES: usize = 32 * 1024 * 1024;

/// The order frames leave in: keys before replies, and bulk last.
const SEND_ORDER: [Lane; 4] = [Lane::Interactive, Lane::Control, Lane::Tunnel, Lane::Bulk];

struct Waiting {
    stream: u64,
    flags: FrameFlags,
    payload: Vec<u8>,
}

struct LaneState {
    next_sequence: u64,
    /// The last frame received in order.
    contiguous: u64,
    /// The last of our frames the daemon acknowledged.
    acknowledged: u64,
    /// Sent and not acknowledged.
    in_flight: VecDeque<WireFrame>,
    in_flight_bytes: usize,
    /// How many frames of `in_flight`, from its front, the new connection has still to repeat.
    replay_from: Option<usize>,
    waiting: VecDeque<Waiting>,
    waiting_bytes: usize,
    ack_due: bool,
}

impl Default for LaneState {
    fn default() -> Self {
        Self {
            next_sequence: 1,
            contiguous: 0,
            acknowledged: 0,
            in_flight: VecDeque::new(),
            in_flight_bytes: 0,
            replay_from: None,
            waiting: VecDeque::new(),
            waiting_bytes: 0,
            ack_due: false,
        }
    }
}

impl LaneState {
    fn acknowledge(&mut self, lane: Lane, acknowledgement: u64) -> Result<(), RemoteWebError> {
        if acknowledgement >= self.next_sequence {
            return Err(RemoteWebError::Protocol(format!(
                "{lane} acknowledgement {acknowledgement} is past the last frame sent"
            )));
        }
        self.acknowledged = self.acknowledged.max(acknowledgement);
        while self.in_flight.front().is_some_and(|frame| frame.sequence <= acknowledgement) {
            let Some(frame) = self.in_flight.pop_front() else { break };
            self.in_flight_bytes = self.in_flight_bytes.saturating_sub(frame.payload.len());
            self.replay_from = self.replay_from.map(|next| next.saturating_sub(1));
        }
        Ok(())
    }

    fn next(&mut self, session: SessionId, generation: u64, lane: Lane) -> Option<WireFrame> {
        if let Some(next) = self.replay_from {
            if let Some(held) = self.in_flight.get(next) {
                self.replay_from = Some(next.saturating_add(1));
                self.ack_due = false;
                return Some(WireFrame {
                    generation,
                    flags: held.flags.union(FrameFlags::REPLAY),
                    acknowledgement: self.contiguous,
                    ..held.clone()
                });
            }
            self.replay_from = None;
        }
        if self.in_flight.len() < WINDOW_FRAMES
            && self.in_flight_bytes < WINDOW_BYTES
            && let Some(waiting) = self.waiting.pop_front()
        {
            self.waiting_bytes = self.waiting_bytes.saturating_sub(waiting.payload.len());
            let frame = WireFrame {
                session,
                generation,
                lane,
                flags: waiting.flags.union(FrameFlags::RELIABLE),
                sequence: self.next_sequence,
                acknowledgement: self.contiguous,
                stream: waiting.stream,
                payload: waiting.payload,
            };
            self.next_sequence = self.next_sequence.saturating_add(1);
            self.in_flight_bytes = self.in_flight_bytes.saturating_add(frame.payload.len());
            self.in_flight.push_back(frame.clone());
            self.ack_due = false;
            return Some(frame);
        }
        None
    }
}

/// The delivery state of one logical session, across its connections.
#[derive(Default)]
pub(crate) struct Lanes {
    interactive: LaneState,
    control: LaneState,
    bulk: LaneState,
    tunnel: LaneState,
}

impl Lanes {
    fn get(&self, lane: Lane) -> &LaneState {
        match lane {
            Lane::Interactive => &self.interactive,
            Lane::Control => &self.control,
            Lane::Bulk => &self.bulk,
            Lane::Tunnel => &self.tunnel,
        }
    }

    fn get_mut(&mut self, lane: Lane) -> &mut LaneState {
        match lane {
            Lane::Interactive => &mut self.interactive,
            Lane::Control => &mut self.control,
            Lane::Bulk => &mut self.bulk,
            Lane::Tunnel => &mut self.tunnel,
        }
    }

    /// The last frame received on each lane, as the hello reports it.
    pub(crate) fn cursors(&self) -> BTreeMap<Lane, u64> {
        Lane::ALL
            .into_iter()
            .map(|lane| {
                let cursor =
                    if lane.replays_across_generations() { self.get(lane).contiguous } else { 0 };
                (lane, cursor)
            })
            .collect()
    }

    pub(crate) fn queue(
        &mut self,
        lane: Lane,
        stream: u64,
        flags: FrameFlags,
        payload: Vec<u8>,
    ) -> Result<(), RemoteWebError> {
        let state = self.get_mut(lane);
        let held = state.waiting_bytes.saturating_add(payload.len());
        if held > MAX_WAITING_BYTES {
            return Err(RemoteWebError::Backpressure);
        }
        state.waiting_bytes = held;
        state.waiting.push_back(Waiting { stream, flags, payload });
        Ok(())
    }

    /// The next frame to put on the wire. An acknowledgement goes alone only when nothing else
    /// is leaving, since every frame carries its lane's.
    pub(crate) fn next(&mut self, session: SessionId, generation: u64) -> Option<WireFrame> {
        if let Some(frame) = SEND_ORDER
            .into_iter()
            .find_map(|lane| self.get_mut(lane).next(session, generation, lane))
        {
            return Some(frame);
        }
        SEND_ORDER.into_iter().find_map(|lane| {
            let state = self.get_mut(lane);
            std::mem::take(&mut state.ack_due).then(|| WireFrame {
                session,
                generation,
                lane,
                flags: FrameFlags::ACK_ONLY,
                sequence: 0,
                acknowledgement: state.contiguous,
                stream: 0,
                payload: Vec::new(),
            })
        })
    }

    /// Whether `frame` is new and its payload is to be read. A repeat is acknowledged and dropped;
    /// a gap ends the session, because the bytes between are lost.
    pub(crate) fn admit(&mut self, frame: &WireFrame) -> Result<bool, RemoteWebError> {
        let state = self.get_mut(frame.lane);
        state.acknowledge(frame.lane, frame.acknowledgement)?;
        if frame.flags.contains(FrameFlags::ACK_ONLY) {
            return Ok(false);
        }
        let expected = state.contiguous.saturating_add(1);
        if frame.sequence == 0 || frame.sequence > expected {
            return Err(RemoteWebError::Protocol(format!(
                "{} frame {} does not follow {}",
                frame.lane, frame.sequence, state.contiguous
            )));
        }
        state.ack_due = true;
        if frame.sequence < expected {
            return Ok(false);
        }
        state.contiguous = frame.sequence;
        Ok(true)
    }

    /// The connection is gone: tunnel streams end with it.
    pub(crate) fn disconnected(&mut self) {
        self.tunnel = LaneState::default();
    }

    /// A new connection of the same session is up and the daemon holds our frames up to `resume`.
    pub(crate) fn resume(&mut self, resume: &BTreeMap<Lane, u64>) -> Result<(), RemoteWebError> {
        for lane in Lane::ALL.into_iter().filter(|lane| lane.replays_across_generations()) {
            let cursor = resume.get(&lane).copied().unwrap_or(0);
            let state = self.get_mut(lane);
            if cursor < state.acknowledged {
                return Err(RemoteWebError::Protocol(format!(
                    "the daemon lost {lane} frames it had acknowledged"
                )));
            }
            state.acknowledge(lane, cursor)?;
            state.replay_from = Some(0);
        }
        Ok(())
    }
}
