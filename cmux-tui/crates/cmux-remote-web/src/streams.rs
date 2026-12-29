//! The two services a browser opens, each as whole lines of JSON.
//!
//! `mux-control` is the session daemon's protocol: the sidebar, the panes and every terminal. Its
//! lines cross three lanes in packets (`cmux_remote::mux_codec`). `acpmux` is the agent chats, a
//! plain byte stream of lines on the tunnel lane.

use std::collections::{BTreeMap, VecDeque};

use cmux_remote_protocol::{
    FrameFlags, Lane, MAX_FRAME_PAYLOAD, MUX_LINE_MAGIC, REMOTE_CLIENT_MESSAGE_MAX_BYTES,
    REMOTE_SESSION_MESSAGE_MAX_BYTES, Service, ServiceControl, WireFrame,
};

use crate::RemoteWebError;

const PACKET_HEADER_BYTES: usize = 4 + 8 + 4 + 4;
const PACKET_BYTES: usize = MAX_FRAME_PAYLOAD - PACKET_HEADER_BYTES;
/// The line and its newline.
const MAX_DOWNLOAD_BYTES: usize = REMOTE_SESSION_MESSAGE_MAX_BYTES + 1;
const MAX_PARTS: usize = MAX_DOWNLOAD_BYTES.div_ceil(PACKET_BYTES);
const MAX_PARTIAL_LINES: usize = 256;
const MAX_PARTIAL_BYTES: usize = MAX_DOWNLOAD_BYTES * 2;
/// acpmux's own limit (`cmux_remote::acpmux_bridge::MAX_LINE_BYTES`).
const MAX_ACPMUX_LINE_BYTES: usize = 16 * 1024 * 1024;

/// What the daemon answered to an open, and how the stream ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Phase {
    Opening,
    Open,
    Closed(String),
}

/// One frame to queue: its lane and payload.
pub(crate) type Outgoing = (Lane, Vec<u8>);

fn malformed(message: &str) -> RemoteWebError {
    RemoteWebError::Protocol(message.to_owned())
}

/// The daemon's answer to an open: `Ok(None)` when it opened, `Ok(Some(reason))` when it refused.
fn answer(payload: &[u8], expected: Service) -> Result<Option<String>, RemoteWebError> {
    match serde_json::from_slice::<ServiceControl>(payload)? {
        ServiceControl::Opened { service } if service == expected => Ok(None),
        ServiceControl::Rejected { code, message } => Ok(Some(format!("{code}: {message}"))),
        _ => Err(malformed("the daemon answered an open with something else")),
    }
}

fn one_line(line: &[u8], maximum: usize) -> Result<Vec<u8>, RemoteWebError> {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    if line.contains(&b'\n') {
        return Err(RemoteWebError::InvalidMessage("a message must be one line".into()));
    }
    if line.len() > maximum {
        return Err(RemoteWebError::MessageTooLarge(line.len()));
    }
    let mut whole = Vec::with_capacity(line.len().saturating_add(1));
    whole.extend_from_slice(line);
    whole.push(b'\n');
    Ok(whole)
}

struct PartialLine {
    lane: Lane,
    parts: Vec<Option<Vec<u8>>>,
    received: usize,
    bytes: usize,
}

/// Joins `CMXL` packets into lines. Every size a packet declares is checked before it is used.
#[derive(Default)]
struct Assembler {
    lines: BTreeMap<u64, PartialLine>,
    bytes: usize,
}

impl Assembler {
    fn push(&mut self, lane: Lane, packet: &[u8]) -> Result<Option<Vec<u8>>, RemoteWebError> {
        let invalid = || malformed("invalid mux-control packet");
        let (magic, rest) = packet.split_first_chunk::<4>().ok_or_else(invalid)?;
        let (message, rest) = rest.split_first_chunk::<8>().ok_or_else(invalid)?;
        let (part, rest) = rest.split_first_chunk::<4>().ok_or_else(invalid)?;
        let (parts, payload) = rest.split_first_chunk::<4>().ok_or_else(invalid)?;
        let message = u64::from_be_bytes(*message);
        let part = usize::try_from(u32::from_be_bytes(*part)).map_err(|_| invalid())?;
        let parts = usize::try_from(u32::from_be_bytes(*parts)).map_err(|_| invalid())?;
        if *magic != MUX_LINE_MAGIC || parts == 0 || part >= parts || parts > MAX_PARTS {
            return Err(invalid());
        }
        if !self.lines.contains_key(&message) && self.lines.len() >= MAX_PARTIAL_LINES {
            return Err(malformed("too many unfinished mux-control lines"));
        }
        let line = self.lines.entry(message).or_insert_with(|| PartialLine {
            lane,
            parts: vec![None; parts],
            received: 0,
            bytes: 0,
        });
        if line.lane != lane || line.parts.len() != parts {
            return Err(invalid());
        }
        let line_bytes = line.bytes.saturating_add(payload.len());
        let all_bytes = self.bytes.saturating_add(payload.len());
        if line_bytes > MAX_DOWNLOAD_BYTES || all_bytes > MAX_PARTIAL_BYTES {
            return Err(RemoteWebError::MessageTooLarge(line_bytes));
        }
        let slot = line.parts.get_mut(part).filter(|slot| slot.is_none()).ok_or_else(invalid)?;
        *slot = Some(payload.to_vec());
        line.bytes = line_bytes;
        line.received = line.received.saturating_add(1);
        self.bytes = all_bytes;
        if line.received != parts {
            return Ok(None);
        }
        let line = self.lines.remove(&message).ok_or_else(invalid)?;
        self.bytes = self.bytes.saturating_sub(line.bytes);
        let mut joined = line.parts.into_iter().flatten().collect::<Vec<_>>().concat();
        if joined.last() == Some(&b'\n') {
            joined.pop();
        }
        Ok(Some(joined))
    }
}

fn packets(message: u64, line: &[u8]) -> Result<Vec<Vec<u8>>, RemoteWebError> {
    let parts = u32::try_from(line.len().max(1).div_ceil(PACKET_BYTES))
        .map_err(|_| RemoteWebError::MessageTooLarge(line.len()))?;
    Ok(line
        .chunks(PACKET_BYTES)
        .zip(0_u32..)
        .map(|(chunk, part)| {
            let mut packet = Vec::with_capacity(PACKET_HEADER_BYTES.saturating_add(chunk.len()));
            packet.extend_from_slice(&MUX_LINE_MAGIC);
            packet.extend_from_slice(&message.to_be_bytes());
            packet.extend_from_slice(&part.to_be_bytes());
            packet.extend_from_slice(&parts.to_be_bytes());
            packet.extend_from_slice(chunk);
            packet
        })
        .collect())
}

/// The lanes of a `mux-control` stream; the daemon answers the open on each.
fn control_lane_bit(lane: Lane) -> Option<u8> {
    match lane {
        Lane::Interactive => Some(0b001),
        Lane::Control => Some(0b010),
        Lane::Bulk => Some(0b100),
        Lane::Tunnel => None,
    }
}
const EVERY_CONTROL_LANE: u8 = 0b111;

/// The session daemon's stream.
pub(crate) struct ControlStream {
    pub(crate) id: u64,
    phase: Phase,
    opened: u8,
    finished: u8,
    next_message: u64,
    /// Lines given before the daemon answered the open.
    early: Vec<Vec<u8>>,
    assembler: Assembler,
    lines: VecDeque<Vec<u8>>,
}

impl ControlStream {
    pub(crate) fn new(id: u64) -> Self {
        Self {
            id,
            phase: Phase::Opening,
            opened: 0,
            finished: 0,
            next_message: 1,
            early: Vec::new(),
            assembler: Assembler::default(),
            lines: VecDeque::new(),
        }
    }

    pub(crate) fn phase(&self) -> &Phase {
        &self.phase
    }

    pub(crate) fn next_line(&mut self) -> Option<Vec<u8>> {
        self.lines.pop_front()
    }

    /// Everything goes on the interactive lane. Splitting requests over lanes keeps a large one
    /// from delaying keys on separate connections; a browser has one connection, and one lane
    /// also keeps a request from overtaking the one before it.
    pub(crate) fn send(&mut self, line: &[u8]) -> Result<Vec<Outgoing>, RemoteWebError> {
        let line = one_line(line, REMOTE_CLIENT_MESSAGE_MAX_BYTES)?;
        match &self.phase {
            Phase::Closed(reason) => Err(RemoteWebError::StreamClosed(reason.clone())),
            Phase::Opening => {
                self.early.push(line);
                Ok(Vec::new())
            }
            Phase::Open => self.encode(&line),
        }
    }

    fn encode(&mut self, line: &[u8]) -> Result<Vec<Outgoing>, RemoteWebError> {
        let packets = packets(self.next_message, line)?;
        self.next_message = self.next_message.saturating_add(1);
        Ok(packets.into_iter().map(|packet| (Lane::Interactive, packet)).collect())
    }

    /// Read one frame of this stream; what it returns is to be sent.
    pub(crate) fn receive(&mut self, frame: &WireFrame) -> Result<Vec<Outgoing>, RemoteWebError> {
        if matches!(self.phase, Phase::Closed(_)) {
            return Ok(Vec::new());
        }
        let bit = control_lane_bit(frame.lane)
            .ok_or_else(|| malformed("a mux-control frame came on the tunnel lane"))?;
        if frame.flags.contains(FrameFlags::RESET) {
            self.phase = Phase::Closed("the daemon ended the stream".into());
            return Ok(Vec::new());
        }
        let mut out = Vec::new();
        if !frame.payload.is_empty() {
            if self.opened & bit == 0 {
                if let Some(refusal) = answer(&frame.payload, Service::MuxControl)? {
                    self.phase = Phase::Closed(refusal);
                    return Ok(Vec::new());
                }
                self.opened |= bit;
                if self.opened == EVERY_CONTROL_LANE {
                    self.phase = Phase::Open;
                    for line in std::mem::take(&mut self.early) {
                        out.extend(self.encode(&line)?);
                    }
                }
            } else if let Some(line) = self.assembler.push(frame.lane, &frame.payload)? {
                self.lines.push_back(line);
            }
        }
        if frame.flags.contains(FrameFlags::FIN) {
            self.finished |= bit;
            if self.finished == EVERY_CONTROL_LANE {
                self.phase = Phase::Closed("the daemon closed the stream".into());
            }
        }
        Ok(out)
    }
}

/// The agent chats' stream.
pub(crate) struct AcpmuxStream {
    pub(crate) id: u64,
    phase: Phase,
    early: Vec<Vec<u8>>,
    partial: Vec<u8>,
    lines: VecDeque<Vec<u8>>,
}

impl AcpmuxStream {
    pub(crate) fn new(id: u64) -> Self {
        Self {
            id,
            phase: Phase::Opening,
            early: Vec::new(),
            partial: Vec::new(),
            lines: VecDeque::new(),
        }
    }

    pub(crate) fn phase(&self) -> &Phase {
        &self.phase
    }

    pub(crate) fn next_line(&mut self) -> Option<Vec<u8>> {
        self.lines.pop_front()
    }

    /// The connection under the stream is gone, and a tunnel stream does not outlive it.
    pub(crate) fn disconnected(&mut self) {
        if !matches!(self.phase, Phase::Closed(_)) {
            self.phase = Phase::Closed("the connection was replaced".into());
        }
    }

    fn encode(line: &[u8]) -> impl Iterator<Item = Outgoing> + '_ {
        line.chunks(MAX_FRAME_PAYLOAD).map(|chunk| (Lane::Tunnel, chunk.to_vec()))
    }

    pub(crate) fn send(&mut self, line: &[u8]) -> Result<Vec<Outgoing>, RemoteWebError> {
        let line = one_line(line, MAX_ACPMUX_LINE_BYTES)?;
        match &self.phase {
            Phase::Closed(reason) => Err(RemoteWebError::StreamClosed(reason.clone())),
            Phase::Opening => {
                self.early.push(line);
                Ok(Vec::new())
            }
            Phase::Open => Ok(Self::encode(&line).collect()),
        }
    }

    pub(crate) fn receive(&mut self, frame: &WireFrame) -> Result<Vec<Outgoing>, RemoteWebError> {
        if matches!(self.phase, Phase::Closed(_)) {
            return Ok(Vec::new());
        }
        if frame.lane != Lane::Tunnel {
            return Err(malformed("an acpmux frame left the tunnel lane"));
        }
        if frame.flags.contains(FrameFlags::RESET) {
            self.phase = Phase::Closed("the daemon ended the stream".into());
            return Ok(Vec::new());
        }
        let mut out = Vec::new();
        if self.phase == Phase::Opening && !frame.payload.is_empty() {
            if let Some(refusal) = answer(&frame.payload, Service::Acpmux)? {
                self.phase = Phase::Closed(refusal);
                return Ok(Vec::new());
            }
            self.phase = Phase::Open;
            for line in std::mem::take(&mut self.early) {
                out.extend(Self::encode(&line));
            }
        } else {
            let mut rest = frame.payload.as_slice();
            while let Some(end) = rest.iter().position(|byte| *byte == b'\n') {
                let (head, tail) = rest.split_at(end);
                let mut line = std::mem::take(&mut self.partial);
                line.extend_from_slice(head);
                self.lines.push_back(line);
                rest = tail.get(1..).unwrap_or_default();
            }
            if self.partial.len().saturating_add(rest.len()) > MAX_ACPMUX_LINE_BYTES {
                return Err(RemoteWebError::MessageTooLarge(self.partial.len()));
            }
            self.partial.extend_from_slice(rest);
        }
        if frame.flags.contains(FrameFlags::FIN) {
            self.phase = Phase::Closed("the daemon closed the stream".into());
        }
        Ok(out)
    }
}
