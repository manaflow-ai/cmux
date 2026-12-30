use crate::error::DecodeError;

/// Size of the prefix in front of the access unit in a [`FrameBody`].
pub const FRAME_PREFIX_LEN: usize = 16;
pub const FRAME_LTR_PREFIX_LEN: usize = 24;

/// `ref_frame` value of a frame that references no earlier frame (a keyframe).
pub const REF_NONE: u32 = u32::MAX;

/// The bit of the `au_len` field that says an LTR token follows `ref_frame`. An access unit is
/// never 2 GiB, so a tokenless frame never sets it and keeps the version-1 layout byte for byte.
const TOKEN_FLAG: u32 = 1 << 31;

/// One encoded video frame before it is split into shards.
///
/// Layout: `u32 au_len`, `u64 t_capture_us` (host monotonic microseconds),
/// `u32 ref_frame`, a `u64` LTR token only when `au_len`'s top bit is set, then
/// `au_len` (top bit cleared) bytes of H.264 or HEVC access unit. The
/// shards of a frame carry this body; the last data shard is zero-padded,
/// unless it is the frame's only shard and the frame has no parity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrameBody {
    /// Host monotonic time when the frame's pixels were read back.
    pub t_capture_us: u64,
    /// The frame this frame predicts from, or [`REF_NONE`]. A normal P-frame
    /// names the previous frame; a recovery frame names an acknowledged one.
    pub ref_frame: u32,
    /// VideoToolbox's long-term-reference acknowledgement token, when present.
    pub ltr_token: Option<u64>,
    /// The access unit (Annex-B).
    pub access_unit: Vec<u8>,
}

impl FrameBody {
    /// The length of [`Self::encode`]'s output, without serializing.
    #[inline]
    pub fn encoded_len(&self) -> usize {
        let prefix = if self.ltr_token.is_some() { FRAME_LTR_PREFIX_LEN } else { FRAME_PREFIX_LEN };
        prefix.saturating_add(self.access_unit.len())
    }

    /// Serializes the body.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.encoded_len());
        let mut len = u32::try_from(self.access_unit.len()).unwrap_or(u32::MAX).min(!TOKEN_FLAG);
        if self.ltr_token.is_some() {
            len |= TOKEN_FLAG;
        }
        let [l0, l1, l2, l3] = len.to_le_bytes();
        let [c0, c1, c2, c3, c4, c5, c6, c7] = self.t_capture_us.to_le_bytes();
        let [r0, r1, r2, r3] = self.ref_frame.to_le_bytes();
        if let Some(token) = self.ltr_token {
            let [t0, t1, t2, t3, t4, t5, t6, t7] = token.to_le_bytes();
            out.extend_from_slice(&[
                l0, l1, l2, l3, c0, c1, c2, c3, c4, c5, c6, c7, r0, r1, r2, r3, t0, t1, t2, t3, t4,
                t5, t6, t7,
            ]);
        } else {
            out.extend_from_slice(&[
                l0, l1, l2, l3, c0, c1, c2, c3, c4, c5, c6, c7, r0, r1, r2, r3,
            ]);
        }
        out.extend_from_slice(&self.access_unit);
        out
    }

    /// Parses a body; trailing zero padding after the access unit is ignored.
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((&[l0, l1, l2, l3, c0, c1, c2, c3, c4, c5, c6, c7, r0, r1, r2, r3], after_base)) =
            bytes.split_first_chunk::<FRAME_PREFIX_LEN>()
        else {
            return Err(DecodeError::Truncated { need: FRAME_PREFIX_LEN, have: bytes.len() });
        };
        let raw_len = u32::from_le_bytes([l0, l1, l2, l3]);
        let len = usize::try_from(raw_len & !TOKEN_FLAG).unwrap_or(usize::MAX);
        let t_capture_us = u64::from_le_bytes([c0, c1, c2, c3, c4, c5, c6, c7]);
        let ref_frame = u32::from_le_bytes([r0, r1, r2, r3]);
        let (ltr_token, rest) = if raw_len & TOKEN_FLAG != 0 {
            let Some((tok, rest)) = after_base.split_first_chunk::<8>() else {
                return Err(DecodeError::Truncated {
                    need: FRAME_LTR_PREFIX_LEN,
                    have: bytes.len(),
                });
            };
            (Some(u64::from_le_bytes(*tok)), rest)
        } else {
            (None, after_base)
        };
        let access_unit =
            rest.get(..len).ok_or(DecodeError::Truncated { need: len, have: rest.len() })?.to_vec();
        Ok(Self { t_capture_us, ref_frame, ltr_token, access_unit })
    }
}
