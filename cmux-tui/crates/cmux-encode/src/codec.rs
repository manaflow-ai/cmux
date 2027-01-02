//! The codec seam: one encoder trait, one decoder trait and one framing per
//! codec, so a source or a bench picks H.264, VP9 or AV1 by value instead of
//! by code fork. cmux.rd/1 carries an access unit as opaque bytes (the
//! packetizer shards and protects it the same way for every codec); what
//! differs per codec is the bitstream framing the encoder emits, which
//! [`Codec::is_keyframe`] reads, and the name `stream_open` announces.
//!
//! Framing per codec:
//! - H.264: Annex-B (start codes, then NAL units); an IDR slice is a keyframe.
//! - VP9: one frame or superframe as libvpx emits it (the VP8/VP9 RTP payload
//!   minus its descriptor); a keyframe has frame_type 0 in the first frame's
//!   uncompressed header.
//! - AV1: one temporal unit in the low-overhead bitstream format (AV1 spec
//!   section 5, `obu_has_size_field` set); a keyframe carries a sequence
//!   header and a frame header with frame_type KEY_FRAME.

use crate::{I420, Res};

/// A codec cmux.rd can carry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Codec {
    H264,
    Vp9,
    Av1,
}

impl Codec {
    pub const ALL: [Codec; 3] = [Codec::H264, Codec::Vp9, Codec::Av1];

    /// The name `stream_open` and the flags use (`h264`, `vp9`, `av1`).
    pub fn wire_name(self) -> &'static str {
        match self {
            Codec::H264 => "h264",
            Codec::Vp9 => "vp9",
            Codec::Av1 => "av1",
        }
    }

    pub fn parse(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|c| c.wire_name() == name)
    }

    /// True when `au`, one access unit in this codec's framing, decodes on
    /// its own (an H.264 IDR, a VP9 or AV1 key frame).
    pub fn is_keyframe(self, au: &[u8]) -> bool {
        match self {
            Codec::H264 => h264_is_idr(au),
            Codec::Vp9 => vp9_is_keyframe(au),
            Codec::Av1 => av1_is_keyframe(au),
        }
    }
}

/// One in-process low-latency video encoder producing access units in its
/// codec's framing (module docs).
pub trait VideoEncoder: Send {
    /// Encodes one picture into `out` (empty when the encoder skipped the frame).
    /// `pts` is the capture time in microseconds. Returns true for a keyframe.
    fn encode(&mut self, pic: &I420, force_idr: bool, pts: i64, out: &mut Vec<u8>) -> Res<bool>;
    /// Retargets the bitrate (congestion control); small changes may be ignored.
    fn set_bitrate(&mut self, kbps: u32);
    fn kbps(&self) -> u32;
    fn name(&self) -> String;
    /// Supplies tokens the receiver has confirmed as fully received.
    fn set_acknowledged_ltr_tokens(&mut self, _tokens: &[u64]) {}
    /// Requests a long-term-reference refresh on the next encode.
    fn set_force_ltr_refresh(&mut self, _refresh: bool) {}
    /// Token emitted for the most recent long-term-reference frame.
    fn ltr_token(&self) -> Option<u64> {
        None
    }
    /// Whether every stream it makes is Constrained Baseline whatever profile it was asked for
    /// (OpenH264 has no other), so a `h264.baseline` viewer can take it as it is.
    fn constrained_baseline(&self) -> bool {
        false
    }
    /// The codec of the access units [`VideoEncoder::encode`] emits.
    fn codec(&self) -> Codec {
        Codec::H264
    }
    /// The capture time (`pts`) of the picture the last [`VideoEncoder::encode`]
    /// returned, when the encoder holds pictures back (lookahead); `None` means
    /// the picture just given.
    fn output_pts(&self) -> Option<i64> {
        None
    }
    /// Why the last [`VideoEncoder::encode`] returned a keyframe nobody asked for
    /// (`scene_change`, `usage_switch`, `resize`, `warmup`); `None` when it was asked for, was not a
    /// keyframe, or the encoder cannot say.
    fn idr_cause(&self) -> Option<&'static str> {
        None
    }
    /// Re-warm after an idle gap, for a measurement only (VideoToolbox's
    /// `CMUX_RD_VT_REWARM_IDLE_MS`): called while no picture comes, it re-encodes the last
    /// picture as a repeat frame into `out` when that picture is older than the encoder's idle
    /// threshold, and returns true. The repeat is a real frame of the stream (the next frame
    /// references it), so the caller sends it. false: nothing encoded (off, not idle yet, or the
    /// encoder cannot).
    fn rewarm_if_idle(&mut self, _out: &mut Vec<u8>) -> Res<bool> {
        Ok(false)
    }
}

/// One video decoder for access units in its codec's framing.
pub trait VideoDecoder {
    /// Decodes one access unit. Returns true and fills `out` (resized to the
    /// stream's size) when a picture came out; false when the decoder holds
    /// it or the unit carried no picture.
    fn decode(&mut self, au: &[u8], out: &mut I420) -> Res<bool>;
    fn codec(&self) -> Codec;
    fn name(&self) -> String;
    /// How the pictures `decode` returns convert to RGB: what the stream's tag says
    /// (H.264: the last SPS's VUI), else what the hosts send.
    fn color(&self) -> crate::color::Yuv {
        crate::color::Yuv::SCREEN
    }
}

/// SWAR mask with bit 7 set in every byte lane of `w` that equals `0x01` (may also set bit 7 on
/// a `0x00` byte immediately following `0x01` due to borrow; callers always confirm `[0, 0, 1]`).
#[inline(always)]
fn mask_byte_01(w: u64) -> u64 {
    const ONE: u64 = 0x0101_0101_0101_0101;
    const HIGH: u64 = 0x8080_8080_8080_8080;
    let x = w ^ ONE;
    x.wrapping_sub(ONE) & !x & HIGH
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn find_start_code_avx2(data: &[u8], hay: &[u8]) -> (Option<usize>, usize) {
    use std::arch::x86_64::*;

    let v_one = _mm256_set1_epi8(1);
    let mut base = 0usize;
    let (blocks, _) = hay.as_chunks::<64>();
    for block in blocks {
        let ptr = block.as_ptr();
        // SAFETY: `block` is `&[u8; 64]`.
        let v0 = unsafe { _mm256_loadu_si256(ptr.cast::<__m256i>()) };
        // SAFETY: `ptr.add(32)` is within `&[u8; 64]`.
        let v1 = unsafe { _mm256_loadu_si256(ptr.add(32).cast::<__m256i>()) };
        let m0 = _mm256_movemask_epi8(_mm256_cmpeq_epi8(v0, v_one)).cast_unsigned();
        let m1 = _mm256_movemask_epi8(_mm256_cmpeq_epi8(v1, v_one)).cast_unsigned();
        if (m0 | m1) != 0 {
            let mut m = m0;
            while m != 0 {
                let lane = usize::try_from(m.trailing_zeros()).unwrap_or(0);
                let off = base.saturating_add(lane);
                if data.get(off..off.saturating_add(3)) == Some([0, 0, 1].as_slice()) {
                    return (Some(off), base);
                }
                m &= m.wrapping_sub(1);
            }
            let mut m = m1;
            while m != 0 {
                let lane = usize::try_from(m.trailing_zeros()).unwrap_or(0);
                let off = base.saturating_add(32).saturating_add(lane);
                if data.get(off..off.saturating_add(3)) == Some([0, 0, 1].as_slice()) {
                    return (Some(off), base);
                }
                m &= m.wrapping_sub(1);
            }
        }
        base = base.saturating_add(64);
    }
    (None, base)
}

/// Finds the offset `i` of the first `[0, 0, 1]` start code in `data`, or `None`.
/// Uses AVX2 64-byte/iter scanning when available, falling back to 32-byte SWAR.
#[inline]
fn find_start_code(data: &[u8]) -> Option<usize> {
    let hay = data.get(2..)?;
    let mut base = 0usize;
    #[cfg(target_arch = "x86_64")]
    if hay.len() >= 64 && std::arch::is_x86_feature_detected!("avx2") {
        // SAFETY: runtime AVX2 feature verified above.
        let (found, scanned) = unsafe { find_start_code_avx2(data, hay) };
        if found.is_some() {
            return found;
        }
        base = scanned;
    }
    let rem_hay = hay.get(base..).unwrap_or(&[]);
    let (blocks, rem) = rem_hay.as_chunks::<32>();
    for block in blocks {
        let (words, _) = block.as_chunks::<8>();
        if let [c0, c1, c2, c3] = words {
            let m0 = mask_byte_01(u64::from_le_bytes(*c0));
            let m1 = mask_byte_01(u64::from_le_bytes(*c1));
            let m2 = mask_byte_01(u64::from_le_bytes(*c2));
            let m3 = mask_byte_01(u64::from_le_bytes(*c3));
            if (m0 | m1 | m2 | m3) != 0 {
                for (wi, mut m) in [m0, m1, m2, m3].into_iter().enumerate() {
                    while m != 0 {
                        let lane = usize::try_from(m.trailing_zeros() >> 3).unwrap_or(0);
                        let off = base.saturating_add(wi.saturating_mul(8)).saturating_add(lane);
                        if data.get(off..off.saturating_add(3)) == Some([0, 0, 1].as_slice()) {
                            return Some(off);
                        }
                        m &= m.wrapping_sub(1);
                    }
                }
            }
        }
        base = base.saturating_add(32);
    }
    let (words, tail) = rem.as_chunks::<8>();
    for word in words {
        let mut m = mask_byte_01(u64::from_le_bytes(*word));
        while m != 0 {
            let lane = usize::try_from(m.trailing_zeros() >> 3).unwrap_or(0);
            let off = base.saturating_add(lane);
            if data.get(off..off.saturating_add(3)) == Some([0, 0, 1].as_slice()) {
                return Some(off);
            }
            m &= m.wrapping_sub(1);
        }
        base = base.saturating_add(8);
    }
    for (i, &b) in tail.iter().enumerate() {
        if b == 1 {
            let off = base.saturating_add(i);
            if data.get(off..off.saturating_add(2)) == Some([0, 0].as_slice()) {
                return Some(off);
            }
        }
    }
    None
}

/// Zero-allocation lazy iterator over Annex-B NAL units.
struct AnnexBNals<'a> {
    au: &'a [u8],
    /// Next NAL payload start (`None` before first search or once exhausted).
    next_start: Option<usize>,
    started: bool,
}

impl<'a> Iterator for AnnexBNals<'a> {
    type Item = &'a [u8];

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        let start = if self.started {
            self.next_start?
        } else {
            self.started = true;
            let first = find_start_code(self.au)?;
            first.saturating_add(3)
        };
        let rest = self.au.get(start..)?;
        if let Some(rel) = find_start_code(rest) {
            let code_pos = start.saturating_add(rel);
            let end = if code_pos > 0 && self.au.get(code_pos.saturating_sub(1)) == Some(&0) {
                code_pos.saturating_sub(1)
            } else {
                code_pos
            };
            self.next_start = Some(code_pos.saturating_add(3));
            self.au.get(start..end.max(start))
        } else {
            self.next_start = None;
            Some(rest)
        }
    }
}

/// Annex-B NAL units of `au` (start codes 00 00 01 or 00 00 00 01).
pub fn annexb_nals(au: &[u8]) -> impl Iterator<Item = &[u8]> {
    AnnexBNals { au, next_start: None, started: false }
}

fn h264_is_idr(au: &[u8]) -> bool {
    // Check each NAL header immediately at its start code without scanning past an IDR slice:
    // an empty NAL only occurs when the next start code begins at `start` (`00 00 01`) or
    // `start + 1` with `au[start] == 0` (`00 00 00 01`), in which case `au[start] == 0` so
    // `au[start] & 0x1f != 5`.
    let mut pos = 0usize;
    while let Some(rel) = find_start_code(au.get(pos..).unwrap_or(&[])) {
        let start = pos.saturating_add(rel).saturating_add(3);
        if au.get(start).is_some_and(|&b| b & 0x1f == 5) {
            return true;
        }
        pos = start;
    }
    false
}

fn vp9_is_keyframe(au: &[u8]) -> bool {
    // Uncompressed header: frame_marker(2) = 2, profile_low_bit, profile_high_bit,
    // [reserved_zero for profile 3], show_existing_frame, frame_type (0 = key).
    let Some(&b) = au.first() else { return false };
    if b >> 6 != 2 {
        return false;
    }
    let profile = ((b >> 5) & 1) | (((b >> 4) & 1) << 1);
    let bit = if profile == 3 { 3u8 } else { 4u8 };
    let show_existing = (b >> bit.saturating_sub(1)) & 1;
    if show_existing == 1 {
        return false;
    }
    (b >> bit.saturating_sub(2)) & 1 == 0
}

/// Reads one LEB128 value from `data` at `*pos`.
fn leb128(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut value = 0u64;
    for i in 0u32..8 {
        let byte = *data.get(*pos)?;
        *pos = pos.saturating_add(1);
        value |= u64::from(byte & 0x7f) << i.saturating_mul(7);
        if byte & 0x80 == 0 {
            return Some(value);
        }
    }
    None
}

/// AV1 OBUs of a low-overhead temporal unit: (obu_type, payload).
pub fn av1_obus(au: &[u8]) -> impl Iterator<Item = (u8, &[u8])> {
    let mut pos = 0usize;
    std::iter::from_fn(move || {
        let header = *au.get(pos)?;
        let obu_type = (header >> 3) & 0x0f;
        let has_extension = header & 0x04 != 0;
        let has_size = header & 0x02 != 0;
        pos = pos.saturating_add(1usize.saturating_add(usize::from(has_extension)));
        let size = if has_size {
            usize::try_from(leb128(au, &mut pos)?).ok()?
        } else {
            au.len().checked_sub(pos)?
        };
        let payload = au.get(pos..pos.checked_add(size)?)?;
        pos = pos.saturating_add(size);
        Some((obu_type, payload))
    })
}

const OBU_SEQUENCE_HEADER: u8 = 1;
const OBU_FRAME_HEADER: u8 = 3;
const OBU_FRAME: u8 = 6;

fn av1_is_keyframe(au: &[u8]) -> bool {
    // A key frame's temporal unit starts with a sequence header, and its frame
    // header begins show_existing_frame = 0, frame_type = KEY_FRAME (0). Encoders
    // that emit reduced_still_picture_header streams are not used here.
    let mut sequence_header = false;
    for (obu_type, payload) in av1_obus(au) {
        match obu_type {
            OBU_SEQUENCE_HEADER => sequence_header = true,
            OBU_FRAME_HEADER | OBU_FRAME => {
                let Some(&b) = payload.first() else { return false };
                let show_existing = b >> 7;
                let frame_type = (b >> 5) & 0x03;
                return sequence_header && show_existing == 0 && frame_type == 0;
            }
            _ => {}
        }
    }
    false
}

#[cfg(test)]
#[path = "codec_tests.rs"]
mod tests;
