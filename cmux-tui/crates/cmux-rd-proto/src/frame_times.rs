//! One frame's host times for the stage ledger (screen-share-under-100ms.md
//! decision D8; cap `ledger`). The host sends them in a
//! [`crate::DatagramKind::FrameTimes`] datagram after the frame's last shard,
//! because the send times are known only then; the datagram header names the
//! stream and frame. A viewer that did not offer `ledger` never gets one.

use crate::datagram::{DatagramHeader, DatagramKind};
use crate::error::DecodeError;

/// Size of a [`FrameTimes`] payload.
pub const FRAME_TIMES_LEN: usize = 40;

/// Host monotonic microseconds (the protocol clock); 0 when the host does not
/// know the time (a capture backend without a display time).
///
/// Layout: `u64 display_us`, `u64 encode_start_us`, `u64 encoded_us`,
/// `u64 first_sent_us`, `u64 last_sent_us`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FrameTimes {
    /// When the display showed the picture (ScreenCaptureKit's display time).
    pub display_us: u64,
    /// When the encoder was handed the picture.
    pub encode_start_us: u64,
    /// When the bitstream was ready.
    pub encoded_us: u64,
    /// When the frame's first datagram was handed to the carrier.
    pub first_sent_us: u64,
    /// When its last datagram was handed to the carrier.
    pub last_sent_us: u64,
}

impl FrameTimes {
    #[inline]
    pub fn encode(&self) -> [u8; FRAME_TIMES_LEN] {
        let [a0, a1, a2, a3, a4, a5, a6, a7] = self.display_us.to_le_bytes();
        let [b0, b1, b2, b3, b4, b5, b6, b7] = self.encode_start_us.to_le_bytes();
        let [c0, c1, c2, c3, c4, c5, c6, c7] = self.encoded_us.to_le_bytes();
        let [d0, d1, d2, d3, d4, d5, d6, d7] = self.first_sent_us.to_le_bytes();
        let [e0, e1, e2, e3, e4, e5, e6, e7] = self.last_sent_us.to_le_bytes();
        [
            a0, a1, a2, a3, a4, a5, a6, a7, b0, b1, b2, b3, b4, b5, b6, b7, c0, c1, c2, c3, c4, c5,
            c6, c7, d0, d1, d2, d3, d4, d5, d6, d7, e0, e1, e2, e3, e4, e5, e6, e7,
        ]
    }

    /// Parses a payload. Longer payloads are accepted (a later version may
    /// append fields); shorter ones are refused.
    #[inline]
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((
            &[
                a0,
                a1,
                a2,
                a3,
                a4,
                a5,
                a6,
                a7,
                b0,
                b1,
                b2,
                b3,
                b4,
                b5,
                b6,
                b7,
                c0,
                c1,
                c2,
                c3,
                c4,
                c5,
                c6,
                c7,
                d0,
                d1,
                d2,
                d3,
                d4,
                d5,
                d6,
                d7,
                e0,
                e1,
                e2,
                e3,
                e4,
                e5,
                e6,
                e7,
            ],
            _,
        )) = bytes.split_first_chunk::<FRAME_TIMES_LEN>()
        else {
            return Err(DecodeError::Truncated { need: FRAME_TIMES_LEN, have: bytes.len() });
        };
        Ok(Self {
            display_us: u64::from_le_bytes([a0, a1, a2, a3, a4, a5, a6, a7]),
            encode_start_us: u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]),
            encoded_us: u64::from_le_bytes([c0, c1, c2, c3, c4, c5, c6, c7]),
            first_sent_us: u64::from_le_bytes([d0, d1, d2, d3, d4, d5, d6, d7]),
            last_sent_us: u64::from_le_bytes([e0, e1, e2, e3, e4, e5, e6, e7]),
        })
    }

    /// The whole datagram for frame `frame` of display stream `stream`.
    pub fn datagram(&self, stream: u16, frame: u32) -> Vec<u8> {
        let mut out = Vec::with_capacity(crate::HEADER_LEN.saturating_add(FRAME_TIMES_LEN));
        DatagramHeader {
            flags: 0,
            kind: DatagramKind::FrameTimes,
            stream,
            frame,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        }
        .encode_into(&mut out);
        out.extend_from_slice(&self.encode());
        out
    }
}

#[cfg(test)]
#[path = "frame_times_tests.rs"]
mod tests;
