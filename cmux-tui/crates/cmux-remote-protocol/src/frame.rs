use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};

pub const REMOTE_PROTOCOL_VERSION: u8 = 5;
pub const MAX_FRAME_PAYLOAD: usize = 48 * 1024;
const MAGIC: [u8; 4] = *b"CMXR";
const HEADER_BYTES: usize = 60;
pub const MAX_WIRE_FRAME_BYTES: usize = HEADER_BYTES + MAX_FRAME_PAYLOAD;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
#[repr(u8)]
pub enum Lane {
    Interactive = 0,
    Control = 1,
    Bulk = 2,
    Tunnel = 3,
}

impl Lane {
    pub const ALL: [Self; 4] = [Self::Interactive, Self::Control, Self::Bulk, Self::Tunnel];

    pub const fn priority(self) -> u8 {
        match self {
            Self::Interactive => 0,
            Self::Control => 1,
            Self::Tunnel => 2,
            Self::Bulk => 3,
        }
    }

    /// Whether frames on this lane may cross a physical-connection generation.
    /// Tunnel traffic can have external side effects and is therefore reliable
    /// only within one generation. Reconnect starts a fresh tunnel sequence
    /// epoch and closes every tunnel stream instead of replaying ambiguous bytes.
    pub const fn replays_across_generations(self) -> bool {
        !matches!(self, Self::Tunnel)
    }

    /// The Braid class this lane's frames belong to (RFD 0164 B5).
    pub const fn braid_class(self) -> cmux_braid_class::Class {
        use cmux_braid_class::Class;
        match self {
            Self::Interactive => Class::Input,
            Self::Control | Self::Tunnel => Class::Ordered,
            Self::Bulk => Class::Bulk,
        }
    }

    fn from_wire(value: u8) -> Result<Self, FrameDecodeError> {
        match value {
            0 => Ok(Self::Interactive),
            1 => Ok(Self::Control),
            2 => Ok(Self::Bulk),
            3 => Ok(Self::Tunnel),
            other => Err(FrameDecodeError::UnknownLane(other)),
        }
    }
}

impl fmt::Display for Lane {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Interactive => "interactive",
            Self::Control => "control",
            Self::Bulk => "bulk",
            Self::Tunnel => "tunnel",
        })
    }
}

impl FromStr for Lane {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "interactive" => Ok(Self::Interactive),
            "control" => Ok(Self::Control),
            "bulk" => Ok(Self::Bulk),
            "tunnel" => Ok(Self::Tunnel),
            _ => Err(format!("unknown lane {value:?}")),
        }
    }
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum LanePolicy {
    Single,
    Isolated,
    #[default]
    Auto,
}

impl fmt::Display for LanePolicy {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Single => "single",
            Self::Isolated => "isolated",
            Self::Auto => "auto",
        })
    }
}

impl FromStr for LanePolicy {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "single" => Ok(Self::Single),
            "isolated" => Ok(Self::Isolated),
            "auto" => Ok(Self::Auto),
            _ => Err(format!("lane policy must be single, isolated, or auto, got {value:?}")),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionId(pub [u8; 16]);

impl SessionId {
    pub const ZERO: Self = Self([0; 16]);

    pub fn from_hex(value: &str) -> Result<Self, String> {
        if value.len() != 32 {
            return Err("session ID must contain exactly 32 hexadecimal characters".into());
        }
        if !value.is_ascii() {
            return Err("session ID contains a non-hexadecimal character".into());
        }
        let mut bytes = [0_u8; 16];
        for (index, byte) in bytes.iter_mut().enumerate() {
            // ASCII was checked above, so every two-byte range is a str.
            *byte = value
                .get(index * 2..index * 2 + 2)
                .and_then(|encoded| u8::from_str_radix(encoded, 16).ok())
                .ok_or_else(|| "session ID contains a non-hexadecimal character".to_string())?;
        }
        Ok(Self(bytes))
    }

    pub fn to_hex(self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut output = String::with_capacity(self.0.len() * 2);
        for byte in self.0 {
            for nibble in [byte >> 4, byte & 0x0f] {
                output.push(char::from(HEX.get(usize::from(nibble)).copied().unwrap_or(b'0')));
            }
        }
        output
    }
}

impl fmt::Debug for SessionId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in self.0 {
            write!(formatter, "{byte:02x}")?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FrameFlags(u16);

impl FrameFlags {
    pub const RELIABLE: Self = Self(1 << 0);
    pub const OPEN: Self = Self(1 << 1);
    pub const FIN: Self = Self(1 << 2);
    pub const RESET: Self = Self(1 << 3);
    pub const ACK_ONLY: Self = Self(1 << 4);
    pub const REPLAY: Self = Self(1 << 5);
    /// Authenticated terminal close for the entire logical client session.
    ///
    /// This is distinct from `FIN`, which closes one service stream. A session
    /// close always travels on the control lane with stream zero and no payload.
    pub const SESSION_CLOSE: Self = Self(1 << 6);
    /// Client liveness probe on the control lane, stream zero.
    pub const HEARTBEAT_REQUEST: Self = Self(1 << 7);
    /// Daemon response to a liveness probe on the control lane, stream zero.
    pub const HEARTBEAT_RESPONSE: Self = Self(1 << 8);
    /// A tunnel stream's receive window (`tunnel-resume-v1`): the payload is the stream's
    /// consumed byte count, eight bytes big-endian, and the sender may have at most the
    /// stream's window beyond it in flight. Tunnel lane, a stream other than zero, no other
    /// flag but `reliable` and `replay`. Sent only to a peer that negotiated tunnel resume.
    pub const WINDOW: Self = Self(1 << 9);
    /// A link-level liveness probe (`link-probe-v1`): the peer's link reader answers it with
    /// [`Self::LINK_PROBE_ANSWER`] on the same carrier, never its application. Any lane, stream
    /// zero, sequence zero, no payload and no other flag. Sent only to a peer that negotiated it.
    pub const LINK_PROBE: Self = Self(1 << 10);
    /// The answer to a [`Self::LINK_PROBE`], with the probe's lane; the same shape.
    pub const LINK_PROBE_ANSWER: Self = Self(1 << 11);

    /// Every flag the decoder accepts, with its stable name for wire diagnostics.
    pub const NAMED: &'static [(&'static str, Self)] = &[
        ("reliable", Self::RELIABLE),
        ("open", Self::OPEN),
        ("fin", Self::FIN),
        ("reset", Self::RESET),
        ("ack-only", Self::ACK_ONLY),
        ("replay", Self::REPLAY),
        ("session-close", Self::SESSION_CLOSE),
        ("heartbeat-request", Self::HEARTBEAT_REQUEST),
        ("heartbeat-response", Self::HEARTBEAT_RESPONSE),
        ("window", Self::WINDOW),
        ("link-probe", Self::LINK_PROBE),
        ("link-probe-answer", Self::LINK_PROBE_ANSWER),
    ];

    #[allow(
        clippy::indexing_slicing,
        reason = "const fn loop: i < NAMED.len() bounds the index, and iterators are not const"
    )]
    const KNOWN: u16 = {
        let mut mask = 0;
        let mut i = 0;
        while i < Self::NAMED.len() {
            mask |= Self::NAMED[i].1.0;
            i += 1;
        }
        mask
    };

    pub const fn empty() -> Self {
        Self(0)
    }

    pub const fn bits(self) -> u16 {
        self.0
    }

    pub const fn contains(self, flag: Self) -> bool {
        self.0 & flag.0 == flag.0
    }

    pub const fn union(self, flag: Self) -> Self {
        Self(self.0 | flag.0)
    }

    fn from_wire(bits: u16) -> Result<Self, FrameDecodeError> {
        if bits & !Self::KNOWN != 0 {
            return Err(FrameDecodeError::UnknownFlags(bits & !Self::KNOWN));
        }
        Ok(Self(bits))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireFrame {
    pub session: SessionId,
    pub generation: u64,
    pub lane: Lane,
    pub flags: FrameFlags,
    pub sequence: u64,
    pub acknowledgement: u64,
    pub stream: u64,
    pub payload: Vec<u8>,
}

impl WireFrame {
    /// Encodes at this build's newest version. A link that negotiated a version (hq RFD 0224)
    /// encodes with [`WireFrame::encode_at`] instead.
    pub fn encode(&self) -> Result<Vec<u8>, FrameDecodeError> {
        self.encode_at(REMOTE_PROTOCOL_VERSION)
    }

    /// Encodes at `version`, the one the link negotiated; any version this build speaks.
    pub fn encode_at(&self, version: u8) -> Result<Vec<u8>, FrameDecodeError> {
        if !crate::ProtocolRange::ours().contains(version) {
            return Err(FrameDecodeError::UnsupportedVersion(version));
        }
        if self.payload.len() > MAX_FRAME_PAYLOAD {
            return Err(FrameDecodeError::PayloadTooLarge(self.payload.len()));
        }
        if self.flags.contains(FrameFlags::ACK_ONLY) && !self.payload.is_empty() {
            return Err(FrameDecodeError::AckHasPayload);
        }
        validate_session_close(self.lane, self.flags, self.stream, self.payload.len())?;
        validate_heartbeat(self.lane, self.flags, self.stream, self.payload.len())?;
        validate_window(self.lane, self.flags, self.stream, self.payload.len())?;
        validate_link_probe(self.flags, self.stream, self.sequence, self.payload.len())?;

        let mut encoded = Vec::with_capacity(HEADER_BYTES + self.payload.len());
        encoded.extend_from_slice(&MAGIC);
        encoded.push(version);
        encoded.push(self.lane as u8);
        encoded.extend_from_slice(&self.flags.bits().to_be_bytes());
        encoded.extend_from_slice(&self.session.0);
        encoded.extend_from_slice(&self.generation.to_be_bytes());
        encoded.extend_from_slice(&self.sequence.to_be_bytes());
        encoded.extend_from_slice(&self.acknowledgement.to_be_bytes());
        encoded.extend_from_slice(&self.stream.to_be_bytes());
        encoded.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        encoded.extend_from_slice(&self.payload);
        Ok(encoded)
    }

    pub fn decode(encoded: &[u8]) -> Result<Self, FrameDecodeError> {
        let Some((header, payload)) = encoded.split_first_chunk::<HEADER_BYTES>() else {
            return Err(FrameDecodeError::Truncated {
                expected: HEADER_BYTES,
                actual: encoded.len(),
            });
        };
        let mut fields = HeaderFields(header);
        let magic: [u8; 4] = fields.take();
        if magic != MAGIC {
            return Err(FrameDecodeError::BadMagic);
        }
        let [version]: [u8; 1] = fields.take();
        if !crate::ProtocolRange::ours().contains(version) {
            return Err(FrameDecodeError::UnsupportedVersion(version));
        }

        let [lane_byte]: [u8; 1] = fields.take();
        let lane = Lane::from_wire(lane_byte)?;
        let flags = FrameFlags::from_wire(u16::from_be_bytes(fields.take()))?;
        let session: [u8; 16] = fields.take();
        let generation = u64::from_be_bytes(fields.take());
        let sequence = u64::from_be_bytes(fields.take());
        let acknowledgement = u64::from_be_bytes(fields.take());
        let stream = u64::from_be_bytes(fields.take());
        let wire_payload_len = u32::from_be_bytes(fields.take());
        let payload_len = usize::try_from(wire_payload_len).unwrap_or(usize::MAX);
        if payload_len > MAX_FRAME_PAYLOAD {
            return Err(FrameDecodeError::PayloadTooLarge(payload_len));
        }
        let expected = HEADER_BYTES.saturating_add(payload_len);
        if encoded.len() != expected {
            return Err(FrameDecodeError::LengthMismatch { expected, actual: encoded.len() });
        }
        if flags.contains(FrameFlags::ACK_ONLY) && payload_len != 0 {
            return Err(FrameDecodeError::AckHasPayload);
        }
        validate_session_close(lane, flags, stream, payload_len)?;
        validate_heartbeat(lane, flags, stream, payload_len)?;
        validate_window(lane, flags, stream, payload_len)?;
        validate_link_probe(flags, stream, sequence, payload_len)?;

        Ok(Self {
            session: SessionId(session),
            generation,
            lane,
            flags,
            sequence,
            acknowledgement,
            stream,
            payload: payload.to_vec(),
        })
    }
}

fn validate_session_close(
    lane: Lane,
    flags: FrameFlags,
    stream: u64,
    payload_len: usize,
) -> Result<(), FrameDecodeError> {
    if !flags.contains(FrameFlags::SESSION_CLOSE) {
        return Ok(());
    }
    let incompatible = flags.contains(FrameFlags::OPEN)
        || flags.contains(FrameFlags::FIN)
        || flags.contains(FrameFlags::RESET)
        || flags.contains(FrameFlags::ACK_ONLY)
        || !flags.contains(FrameFlags::RELIABLE);
    if lane != Lane::Control || stream != 0 || payload_len != 0 || incompatible {
        return Err(FrameDecodeError::InvalidSessionClose);
    }
    Ok(())
}

fn validate_heartbeat(
    lane: Lane,
    flags: FrameFlags,
    stream: u64,
    payload_len: usize,
) -> Result<(), FrameDecodeError> {
    let request = flags.contains(FrameFlags::HEARTBEAT_REQUEST);
    let response = flags.contains(FrameFlags::HEARTBEAT_RESPONSE);
    if !request && !response {
        return Ok(());
    }
    let incompatible = request == response
        || flags.contains(FrameFlags::OPEN)
        || flags.contains(FrameFlags::FIN)
        || flags.contains(FrameFlags::RESET)
        || flags.contains(FrameFlags::ACK_ONLY)
        || flags.contains(FrameFlags::SESSION_CLOSE);
    if lane != Lane::Control || stream != 0 || payload_len != 0 || incompatible {
        return Err(FrameDecodeError::InvalidHeartbeat);
    }
    Ok(())
}

/// The byte length of a [`FrameFlags::WINDOW`] payload.
pub const WINDOW_PAYLOAD_BYTES: usize = 8;

fn validate_window(
    lane: Lane,
    flags: FrameFlags,
    stream: u64,
    payload_len: usize,
) -> Result<(), FrameDecodeError> {
    if !flags.contains(FrameFlags::WINDOW) {
        return Ok(());
    }
    let allowed = FrameFlags::WINDOW.union(FrameFlags::RELIABLE).union(FrameFlags::REPLAY);
    let incompatible = flags.bits() & !allowed.bits() != 0;
    if lane != Lane::Tunnel || stream == 0 || payload_len != WINDOW_PAYLOAD_BYTES || incompatible {
        return Err(FrameDecodeError::InvalidWindow);
    }
    Ok(())
}

fn validate_link_probe(
    flags: FrameFlags,
    stream: u64,
    sequence: u64,
    payload_len: usize,
) -> Result<(), FrameDecodeError> {
    let probe = flags.contains(FrameFlags::LINK_PROBE);
    let answer = flags.contains(FrameFlags::LINK_PROBE_ANSWER);
    if !probe && !answer {
        return Ok(());
    }
    let only = if probe { FrameFlags::LINK_PROBE } else { FrameFlags::LINK_PROBE_ANSWER };
    if flags != only || stream != 0 || sequence != 0 || payload_len != 0 {
        return Err(FrameDecodeError::InvalidLinkProbe);
    }
    Ok(())
}

/// Reads the fixed header fields in wire order. The field widths add up to
/// `HEADER_BYTES`, so a read past the end cannot happen; it would yield zeros.
struct HeaderFields<'a>(&'a [u8]);

impl HeaderFields<'_> {
    fn take<const N: usize>(&mut self) -> [u8; N] {
        match self.0.split_first_chunk::<N>() {
            Some((field, rest)) => {
                self.0 = rest;
                *field
            }
            None => [0; N],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameDecodeError {
    Truncated { expected: usize, actual: usize },
    BadMagic,
    UnsupportedVersion(u8),
    UnknownLane(u8),
    UnknownFlags(u16),
    PayloadTooLarge(usize),
    LengthMismatch { expected: usize, actual: usize },
    AckHasPayload,
    InvalidSessionClose,
    InvalidHeartbeat,
    InvalidWindow,
    InvalidLinkProbe,
}

impl FrameDecodeError {
    /// The typed kind of a decode failure a peer should see: [`crate::VERSION_INCOMPATIBLE`] for a
    /// frame whose version is outside this build's range, `None` for a malformed frame.
    pub fn error_kind(&self) -> Option<&'static str> {
        matches!(self, Self::UnsupportedVersion(_)).then_some(crate::VERSION_INCOMPATIBLE)
    }
}

impl fmt::Display for FrameDecodeError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Truncated { expected, actual } => {
                write!(formatter, "frame needs at least {expected} bytes, got {actual}")
            }
            Self::BadMagic => formatter.write_str("frame has invalid magic"),
            Self::UnsupportedVersion(version) => write!(
                formatter,
                "{}",
                crate::ProtocolRange::ours()
                    .negotiate(crate::ProtocolRange::exactly(*version))
                    .err()
                    .map_or_else(
                        || format!("unsupported remote protocol version {version}"),
                        |refusal| format!(
                            "{}: {}",
                            refusal.code(),
                            refusal.message("the frame's sender", "this build")
                        ),
                    )
            ),
            Self::UnknownLane(lane) => write!(formatter, "frame has unknown lane {lane}"),
            Self::UnknownFlags(flags) => write!(formatter, "frame has unknown flags 0x{flags:04x}"),
            Self::PayloadTooLarge(size) => {
                write!(formatter, "frame payload is {size} bytes, maximum is {MAX_FRAME_PAYLOAD}")
            }
            Self::LengthMismatch { expected, actual } => {
                write!(formatter, "frame length is {actual} bytes, header declares {expected}")
            }
            Self::AckHasPayload => formatter.write_str("ack-only frame cannot contain a payload"),
            Self::InvalidSessionClose => formatter.write_str(
                "session-close frame must be empty control-lane stream zero without stream flags",
            ),
            Self::InvalidHeartbeat => formatter.write_str(
                "heartbeat frame must have one heartbeat flag on empty control-lane stream zero",
            ),
            Self::InvalidWindow => formatter.write_str(
                "window frame must carry an 8-byte count on a tunnel-lane stream, without stream flags",
            ),
            Self::InvalidLinkProbe => formatter.write_str(
                "link probe frame must be empty, unsequenced stream zero with one probe flag only",
            ),
        }
    }
}

impl std::error::Error for FrameDecodeError {}

#[cfg(test)]
#[path = "frame_tests.rs"]
mod tests;
