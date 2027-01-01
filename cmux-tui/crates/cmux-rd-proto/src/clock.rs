//! Session clock probes (rd change C8): the viewer pings, the host answers
//! with its receive and send times, and the viewer estimates the offset of
//! the host clock from its own (NTP style, minimum-RTT sample). Each ping
//! carries the viewer's current estimate, so the host's sources know it too
//! (remote-tab-r2.md B3.4: viewer vsync times converted to host time).

use crate::error::DecodeError;

/// The offset of the host's monotonic clock from the viewer's
/// (`host = viewer + offset_us`) and the round trip of the best sample.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClockEstimate {
    pub offset_us: i64,
    pub rtt_us: u32,
}

/// `DatagramKind::ClockPing` payload: `u32 seq`, `u64 t_viewer_us`, `u8
/// has_estimate`, `i64 offset_us`, `u32 rtt_us`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClockPing {
    pub seq: u32,
    pub t_viewer_us: u64,
    pub estimate: Option<ClockEstimate>,
}

/// `DatagramKind::ClockPong` payload: `u32 seq`, `u64 t_viewer_us` (echoed),
/// `u64 t_host_rx_us`, `u64 t_host_tx_us`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClockPong {
    pub seq: u32,
    pub t_viewer_us: u64,
    pub t_host_rx_us: u64,
    pub t_host_tx_us: u64,
}

const CLOCK_PING_LEN: usize = 25;
const CLOCK_PONG_LEN: usize = 28;

impl ClockPing {
    #[inline]
    pub fn encode(&self) -> Vec<u8> {
        let [s0, s1, s2, s3] = self.seq.to_le_bytes();
        let [v0, v1, v2, v3, v4, v5, v6, v7] = self.t_viewer_us.to_le_bytes();
        let e = self.estimate.unwrap_or(ClockEstimate { offset_us: 0, rtt_us: 0 });
        let has = u8::from(self.estimate.is_some());
        let [o0, o1, o2, o3, o4, o5, o6, o7] = e.offset_us.to_le_bytes();
        let [r0, r1, r2, r3] = e.rtt_us.to_le_bytes();
        vec![
            s0, s1, s2, s3, v0, v1, v2, v3, v4, v5, v6, v7, has, o0, o1, o2, o3, o4, o5, o6, o7,
            r0, r1, r2, r3,
        ]
    }

    #[inline]
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((
            &[
                s0,
                s1,
                s2,
                s3,
                v0,
                v1,
                v2,
                v3,
                v4,
                v5,
                v6,
                v7,
                has,
                o0,
                o1,
                o2,
                o3,
                o4,
                o5,
                o6,
                o7,
                r0,
                r1,
                r2,
                r3,
            ],
            rest,
        )) = bytes.split_first_chunk::<CLOCK_PING_LEN>()
        else {
            return Err(DecodeError::Truncated { need: CLOCK_PING_LEN, have: bytes.len() });
        };
        if !rest.is_empty() || has > 1 {
            return Err(DecodeError::Invalid("clock ping"));
        }
        let seq = u32::from_le_bytes([s0, s1, s2, s3]);
        let t_viewer_us = u64::from_le_bytes([v0, v1, v2, v3, v4, v5, v6, v7]);
        let offset_us = i64::from_le_bytes([o0, o1, o2, o3, o4, o5, o6, o7]);
        let rtt_us = u32::from_le_bytes([r0, r1, r2, r3]);
        let estimate = (has == 1).then_some(ClockEstimate { offset_us, rtt_us });
        Ok(Self { seq, t_viewer_us, estimate })
    }
}

impl ClockPong {
    #[inline]
    pub fn encode(&self) -> Vec<u8> {
        let [s0, s1, s2, s3] = self.seq.to_le_bytes();
        let [v0, v1, v2, v3, v4, v5, v6, v7] = self.t_viewer_us.to_le_bytes();
        let [r0, r1, r2, r3, r4, r5, r6, r7] = self.t_host_rx_us.to_le_bytes();
        let [t0, t1, t2, t3, t4, t5, t6, t7] = self.t_host_tx_us.to_le_bytes();
        vec![
            s0, s1, s2, s3, v0, v1, v2, v3, v4, v5, v6, v7, r0, r1, r2, r3, r4, r5, r6, r7, t0, t1,
            t2, t3, t4, t5, t6, t7,
        ]
    }

    #[inline]
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((
            &[
                s0,
                s1,
                s2,
                s3,
                v0,
                v1,
                v2,
                v3,
                v4,
                v5,
                v6,
                v7,
                r0,
                r1,
                r2,
                r3,
                r4,
                r5,
                r6,
                r7,
                t0,
                t1,
                t2,
                t3,
                t4,
                t5,
                t6,
                t7,
            ],
            rest,
        )) = bytes.split_first_chunk::<CLOCK_PONG_LEN>()
        else {
            return Err(DecodeError::Truncated { need: CLOCK_PONG_LEN, have: bytes.len() });
        };
        if !rest.is_empty() {
            return Err(DecodeError::Invalid("clock pong"));
        }
        Ok(Self {
            seq: u32::from_le_bytes([s0, s1, s2, s3]),
            t_viewer_us: u64::from_le_bytes([v0, v1, v2, v3, v4, v5, v6, v7]),
            t_host_rx_us: u64::from_le_bytes([r0, r1, r2, r3, r4, r5, r6, r7]),
            t_host_tx_us: u64::from_le_bytes([t0, t1, t2, t3, t4, t5, t6, t7]),
        })
    }
}
