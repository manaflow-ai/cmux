use crate::error::{DecodeError, Reader};

/// Largest UTF-8 text in one [`InputEvent::Text`].
pub const MAX_TEXT_BYTES: usize = 256;

/// Largest payload of one [`InputEvent::Service`]: a single event fills one
/// input packet of the smallest session datagram (1136 bytes of payload minus
/// the 5-byte packet prefix and the 4-byte event header).
pub const MAX_SERVICE_BYTES: usize = 1127;

/// [`InputEvent::Service`] flag bits on the wire.
pub mod service_flags {
    /// Repeat until acknowledged, like a key release (a key-up inside the
    /// service's opaque bytes must never be lost).
    pub const MUST_DELIVER: u8 = 0b0000_0001;
}

/// AppKit `NSEvent.Phase` bits, as [`InputEvent::ScrollPhased`] carries them in `phase` (the
/// gesture) and `momentum` (its inertia after the fingers lift). A decoder refuses other bits.
pub mod scroll_phase {
    /// `NSEvent.Phase.began`: fingers touched and moved; a new gesture.
    pub const BEGAN: u8 = 1;
    /// `NSEvent.Phase.stationary`: fingers rest without moving.
    pub const STATIONARY: u8 = 2;
    /// `NSEvent.Phase.changed`: the gesture (or its momentum) moved.
    pub const CHANGED: u8 = 4;
    /// `NSEvent.Phase.ended`: fingers lifted (or the momentum ran out).
    pub const ENDED: u8 = 8;
    /// `NSEvent.Phase.cancelled`: the system cancelled the gesture.
    pub const CANCELLED: u8 = 16;
    /// `NSEvent.Phase.mayBegin`: fingers touched without moving yet (stops a running momentum).
    pub const MAY_BEGIN: u8 = 32;
    /// Every defined bit.
    pub const ALL: u8 = BEGAN | STATIONARY | CHANGED | ENDED | CANCELLED | MAY_BEGIN;
}

/// One viewer input event. Keys use USB HID usages (page << 16 | id), so the
/// meaning does not depend on the viewer's keyboard layout; committed IME text
/// travels as [`InputEvent::Text`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InputEvent {
    Key {
        usage: u32,
        down: bool,
    },
    /// Absolute pointer position in the stream's pixels.
    Pointer {
        x: i32,
        y: i32,
    },
    Button {
        button: u8,
        down: bool,
    },
    /// Scroll in hundredths of a line (or of a point with `precise`).
    Scroll {
        dx: i32,
        dy: i32,
        precise: bool,
    },
    Text(String),
    /// A trackpad scroll with its gesture phases (tag 6): `dx`, `dy` and `precise` as in
    /// [`InputEvent::Scroll`]; `phase` and `momentum` the AppKit phase bits ([`scroll_phase`])
    /// of the gesture and of its momentum, 0 for a wheel. The host posts the begin, end and
    /// momentum events apps need to rubber-band and to stop or carry inertia, so an event may
    /// carry zero deltas (a phase change alone). Sent only when both sides list the
    /// `input.scroll_phase` cap; otherwise the viewer sends [`InputEvent::Scroll`].
    ScrollPhased {
        dx: i32,
        dy: i32,
        precise: bool,
        phase: u8,
        momentum: u8,
    },
    /// A service-defined event (rd change C2, tag 0x80): opaque bytes the
    /// session's service (for example `rb/1`) interprets, applied in order
    /// and exactly once like every event. Sent only when both sides list the
    /// `input.service` cap.
    Service {
        must_deliver: bool,
        bytes: Vec<u8>,
    },
}

/// Input events with consecutive sequence numbers starting at `first_seq`.
/// The viewer repeats unacknowledged events in later packets; the host applies
/// each sequence number once and in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputPacket {
    pub first_seq: u32,
    pub events: Vec<InputEvent>,
}

const TAG_KEY: u8 = 1;
const TAG_POINTER: u8 = 2;
const TAG_BUTTON: u8 = 3;
const TAG_SCROLL: u8 = 4;
const TAG_TEXT: u8 = 5;
const TAG_SCROLL_PHASED: u8 = 6;
const TAG_SERVICE: u8 = 0x80;

impl InputEvent {
    /// Bytes this event takes in an [`InputPacket`] payload.
    #[inline]
    pub fn encoded_len(&self) -> usize {
        match self {
            Self::Key { .. } => 6,
            Self::Pointer { .. } => 9,
            Self::Button { .. } => 3,
            Self::Scroll { .. } => 10,
            Self::ScrollPhased { .. } => 12,
            Self::Text(text) => 3usize.saturating_add(truncate_utf8(text, MAX_TEXT_BYTES).len()),
            Self::Service { bytes, .. } => {
                4usize.saturating_add(bytes.len().min(MAX_SERVICE_BYTES))
            }
        }
    }

    #[inline]
    fn encode_into(&self, out: &mut Vec<u8>) {
        match self {
            Self::Key { usage, down } => {
                let [u0, u1, u2, u3] = usage.to_le_bytes();
                out.extend_from_slice(&[TAG_KEY, u0, u1, u2, u3, u8::from(*down)]);
            }
            Self::Pointer { x, y } => {
                let [x0, x1, x2, x3] = x.to_le_bytes();
                let [y0, y1, y2, y3] = y.to_le_bytes();
                out.extend_from_slice(&[TAG_POINTER, x0, x1, x2, x3, y0, y1, y2, y3]);
            }
            Self::Button { button, down } => {
                out.extend_from_slice(&[TAG_BUTTON, *button, u8::from(*down)]);
            }
            Self::Scroll { dx, dy, precise } => {
                let [x0, x1, x2, x3] = dx.to_le_bytes();
                let [y0, y1, y2, y3] = dy.to_le_bytes();
                out.extend_from_slice(&[
                    TAG_SCROLL,
                    x0,
                    x1,
                    x2,
                    x3,
                    y0,
                    y1,
                    y2,
                    y3,
                    u8::from(*precise),
                ]);
            }
            Self::ScrollPhased { dx, dy, precise, phase, momentum } => {
                let [x0, x1, x2, x3] = dx.to_le_bytes();
                let [y0, y1, y2, y3] = dy.to_le_bytes();
                out.extend_from_slice(&[
                    TAG_SCROLL_PHASED,
                    x0,
                    x1,
                    x2,
                    x3,
                    y0,
                    y1,
                    y2,
                    y3,
                    u8::from(*precise),
                    *phase,
                    *momentum,
                ]);
            }
            Self::Text(text) => {
                let bytes = truncate_utf8(text, MAX_TEXT_BYTES);
                let [l0, l1] = u16::try_from(bytes.len()).unwrap_or(u16::MAX).to_le_bytes();
                out.extend_from_slice(&[TAG_TEXT, l0, l1]);
                out.extend_from_slice(bytes);
            }
            Self::Service { must_deliver, bytes } => {
                let flags = if *must_deliver { service_flags::MUST_DELIVER } else { 0 };
                let bytes = bytes.get(..MAX_SERVICE_BYTES).unwrap_or(bytes);
                let [l0, l1] = u16::try_from(bytes.len()).unwrap_or(u16::MAX).to_le_bytes();
                out.extend_from_slice(&[TAG_SERVICE, flags, l0, l1]);
                out.extend_from_slice(bytes);
            }
        }
    }

    #[inline]
    fn decode(r: &mut Reader<'_>) -> Result<Self, DecodeError> {
        Ok(match r.u8()? {
            TAG_KEY => {
                let [u0, u1, u2, u3, down] = r.array::<5>()?;
                Self::Key { usage: u32::from_le_bytes([u0, u1, u2, u3]), down: bool_byte(down)? }
            }
            TAG_POINTER => {
                let [x0, x1, x2, x3, y0, y1, y2, y3] = r.array::<8>()?;
                Self::Pointer {
                    x: i32::from_le_bytes([x0, x1, x2, x3]),
                    y: i32::from_le_bytes([y0, y1, y2, y3]),
                }
            }
            TAG_BUTTON => {
                let [button, down] = r.array::<2>()?;
                Self::Button { button, down: bool_byte(down)? }
            }
            TAG_SCROLL => {
                let [x0, x1, x2, x3, y0, y1, y2, y3, precise] = r.array::<9>()?;
                Self::Scroll {
                    dx: i32::from_le_bytes([x0, x1, x2, x3]),
                    dy: i32::from_le_bytes([y0, y1, y2, y3]),
                    precise: bool_byte(precise)?,
                }
            }
            TAG_SCROLL_PHASED => {
                let [x0, x1, x2, x3, y0, y1, y2, y3, precise, phase, momentum] = r.array::<11>()?;
                Self::ScrollPhased {
                    dx: i32::from_le_bytes([x0, x1, x2, x3]),
                    dy: i32::from_le_bytes([y0, y1, y2, y3]),
                    precise: bool_byte(precise)?,
                    phase: phase_byte(phase)?,
                    momentum: phase_byte(momentum)?,
                }
            }
            TAG_TEXT => {
                let len = usize::from(r.u16()?);
                if len > MAX_TEXT_BYTES {
                    return Err(DecodeError::Invalid("text length"));
                }
                let text = std::str::from_utf8(r.take(len)?)
                    .map_err(|_| DecodeError::Invalid("utf-8 text"))?;
                Self::Text(text.to_owned())
            }
            TAG_SERVICE => {
                let [flags, l0, l1] = r.array::<3>()?;
                if flags & !service_flags::MUST_DELIVER != 0 {
                    return Err(DecodeError::Invalid("service event flags"));
                }
                let len = usize::from(u16::from_le_bytes([l0, l1]));
                if len > MAX_SERVICE_BYTES {
                    return Err(DecodeError::Invalid("service event length"));
                }
                Self::Service {
                    must_deliver: flags & service_flags::MUST_DELIVER != 0,
                    bytes: r.take(len)?.to_vec(),
                }
            }
            other => return Err(DecodeError::InputTag(other)),
        })
    }
}

#[inline]
fn bool_byte(b: u8) -> Result<bool, DecodeError> {
    match b {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(DecodeError::Invalid("bool")),
    }
}

/// A phase byte of [`InputEvent::ScrollPhased`]: only [`scroll_phase::ALL`] bits.
#[inline]
fn phase_byte(b: u8) -> Result<u8, DecodeError> {
    if b & !scroll_phase::ALL != 0 {
        return Err(DecodeError::Invalid("scroll phase"));
    }
    Ok(b)
}

/// The longest prefix of `text` that fits `max` bytes and ends on a character boundary.
#[inline]
fn truncate_utf8(text: &str, max: usize) -> &[u8] {
    if text.len() <= max {
        return text.as_bytes();
    }
    let end = (0..=max).rev().find(|&end| text.is_char_boundary(end)).unwrap_or(0);
    text.as_bytes().get(..end).unwrap_or_default()
}

/// Size of the [`InputPacket`] payload prefix: `u32 first_seq`, `u8 n`.
pub const INPUT_PACKET_PREFIX_LEN: usize = 5;

impl InputPacket {
    /// Serializes the packet payload: `u32 first_seq`, `u8 n`, then `n` events.
    pub fn encode(&self) -> Vec<u8> {
        let events = self.events.get(..usize::from(u8::MAX)).unwrap_or(&self.events);
        let cap = INPUT_PACKET_PREFIX_LEN
            .saturating_add(events.iter().map(InputEvent::encoded_len).sum::<usize>());
        let mut out = Vec::with_capacity(cap);
        let [s0, s1, s2, s3] = self.first_seq.to_le_bytes();
        out.extend_from_slice(&[s0, s1, s2, s3, u8::try_from(events.len()).unwrap_or(u8::MAX)]);
        for event in events {
            event.encode_into(&mut out);
        }
        out
    }

    /// Parses a packet payload.
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let mut r = Reader::new(bytes);
        let [s0, s1, s2, s3, n_byte] = r.array::<INPUT_PACKET_PREFIX_LEN>()?;
        let first_seq = u32::from_le_bytes([s0, s1, s2, s3]);
        let n = usize::from(n_byte);
        let mut events = Vec::with_capacity(n);
        for _ in 0..n {
            events.push(InputEvent::decode(&mut r)?);
        }
        if !r.is_empty() {
            return Err(DecodeError::Invalid("trailing bytes"));
        }
        Ok(Self { first_seq, events })
    }
}
