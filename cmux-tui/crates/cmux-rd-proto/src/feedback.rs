use crate::error::{DecodeError, Reader};

/// Most arrivals in one feedback; with the other limits a feedback payload
/// stays under 1,100 bytes, inside every session's `max_datagram`.
pub const MAX_ARRIVALS: usize = 128;
/// The most LTR tokens one feedback payload acknowledges.
pub const MAX_LTR_TOKENS: usize = 16;
/// Most frames with NACKs in one feedback.
pub const MAX_NACK_FRAMES: usize = 4;
/// Most shard indexes per NACKed frame.
pub const MAX_NACK_INDEXES: usize = 32;

/// Arrival of one datagram at the viewer, by transport sequence number.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Arrival {
    pub transport_seq: u16,
    /// Viewer monotonic time in microseconds (wraps; only differences matter).
    pub arrival_us: u32,
}

/// A request to resend missing shards of one frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Nack {
    pub frame: u32,
    pub indexes: Vec<u16>,
}

/// Viewer-to-host feedback, sent once per frame and at least every 50 ms
/// while streaming.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Feedback {
    /// Newest frame the viewer completed and could decode (0 = none yet).
    pub acked_frame: u32,
    /// Median decode time in microseconds since the previous feedback.
    pub decode_us: u32,
    /// The viewer could not decode from `acked_frame` on and asks for recovery.
    pub need_recovery: bool,
    /// VideoToolbox LTR tokens for frames the viewer has fully received.
    pub acked_ltr_tokens: Vec<u64>,
    pub arrivals: Vec<Arrival>,
    pub nacks: Vec<Nack>,
}

impl Feedback {
    /// Serializes the payload.
    pub fn encode(&self) -> Vec<u8> {
        let arrivals = self.arrivals.get(..MAX_ARRIVALS).unwrap_or(&self.arrivals);
        let nacks = self.nacks.get(..MAX_NACK_FRAMES).unwrap_or(&self.nacks);
        let tokens = self.acked_ltr_tokens.get(..MAX_LTR_TOKENS).unwrap_or(&self.acked_ltr_tokens);
        let nacks_bytes: usize = nacks
            .iter()
            .map(|n| 5usize.saturating_add(n.indexes.len().min(MAX_NACK_INDEXES).saturating_mul(2)))
            .sum();
        let token_bytes = if tokens.is_empty() {
            0
        } else {
            1usize.saturating_add(tokens.len().saturating_mul(8))
        };
        let cap = 12usize
            .saturating_add(arrivals.len().saturating_mul(6))
            .saturating_add(nacks_bytes)
            .saturating_add(token_bytes);
        let mut out = Vec::with_capacity(cap);
        let [af0, af1, af2, af3] = self.acked_frame.to_le_bytes();
        let [du0, du1, du2, du3] = self.decode_us.to_le_bytes();
        let [na0, na1] = u16::try_from(arrivals.len()).unwrap_or(u16::MAX).to_le_bytes();
        out.extend_from_slice(&[
            af0,
            af1,
            af2,
            af3,
            du0,
            du1,
            du2,
            du3,
            u8::from(self.need_recovery),
            na0,
            na1,
        ]);
        for a in arrivals {
            let [s0, s1] = a.transport_seq.to_le_bytes();
            let [t0, t1, t2, t3] = a.arrival_us.to_le_bytes();
            out.extend_from_slice(&[s0, s1, t0, t1, t2, t3]);
        }
        out.push(u8::try_from(nacks.len()).unwrap_or(u8::MAX));
        for nack in nacks {
            let [f0, f1, f2, f3] = nack.frame.to_le_bytes();
            let idx = nack.indexes.get(..MAX_NACK_INDEXES).unwrap_or(&nack.indexes);
            out.extend_from_slice(&[f0, f1, f2, f3, u8::try_from(idx.len()).unwrap_or(u8::MAX)]);
            for i in idx {
                out.extend_from_slice(&i.to_le_bytes());
            }
        }
        // LTR tokens ride in an optional tail after the NACKs, so a payload without them is
        // byte-for-byte the version-1 layout. A viewer only acknowledges tokens a host sent,
        // and only an LTR-aware host sends them, so an older host never sees the tail.
        if !tokens.is_empty() {
            out.push(u8::try_from(tokens.len()).unwrap_or(u8::MAX));
            for token in tokens {
                out.extend_from_slice(&token.to_le_bytes());
            }
        }
        out
    }

    /// Parses a payload.
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let mut r = Reader::new(bytes);
        let [af0, af1, af2, af3, du0, du1, du2, du3, rec, na0, na1] = r.array::<11>()?;
        let acked_frame = u32::from_le_bytes([af0, af1, af2, af3]);
        let decode_us = u32::from_le_bytes([du0, du1, du2, du3]);
        let need_recovery = match rec {
            0 => false,
            1 => true,
            _ => return Err(DecodeError::Invalid("bool")),
        };
        let n_arrivals = usize::from(u16::from_le_bytes([na0, na1]));
        let arr_bytes = r.take(n_arrivals.saturating_mul(6))?;
        let mut arrivals = Vec::with_capacity(n_arrivals);
        for chunk in arr_bytes.chunks_exact(6) {
            let [s0, s1, t0, t1, t2, t3] = *chunk else { continue };
            arrivals.push(Arrival {
                transport_seq: u16::from_le_bytes([s0, s1]),
                arrival_us: u32::from_le_bytes([t0, t1, t2, t3]),
            });
        }
        let n_nacks = usize::from(r.u8()?);
        let mut nacks = Vec::with_capacity(n_nacks);
        for _ in 0..n_nacks {
            let [f0, f1, f2, f3, n_byte] = r.array::<5>()?;
            let frame = u32::from_le_bytes([f0, f1, f2, f3]);
            let n = usize::from(n_byte);
            let idx_bytes = r.take(n.saturating_mul(2))?;
            let mut indexes = Vec::with_capacity(n);
            for chunk in idx_bytes.chunks_exact(2) {
                let [i0, i1] = *chunk else { continue };
                indexes.push(u16::from_le_bytes([i0, i1]));
            }
            nacks.push(Nack { frame, indexes });
        }
        let mut acked_ltr_tokens = Vec::new();
        if !r.is_empty() {
            let n_tokens = usize::from(r.u8()?);
            if n_tokens == 0 || n_tokens > MAX_LTR_TOKENS {
                return Err(DecodeError::Invalid("ltr token count"));
            }
            let tok_bytes = r.take(n_tokens.saturating_mul(8))?;
            acked_ltr_tokens.reserve(n_tokens);
            for chunk in tok_bytes.chunks_exact(8) {
                let [t0, t1, t2, t3, t4, t5, t6, t7] = *chunk else { continue };
                acked_ltr_tokens.push(u64::from_le_bytes([t0, t1, t2, t3, t4, t5, t6, t7]));
            }
        }
        if !r.is_empty() {
            return Err(DecodeError::Invalid("trailing bytes"));
        }
        Ok(Self { acked_frame, decode_us, need_recovery, acked_ltr_tokens, arrivals, nacks })
    }
}
