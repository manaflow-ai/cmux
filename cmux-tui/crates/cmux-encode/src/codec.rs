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

/// Finds the offset `i` of the first `[0, 0, 1]` start code in `data`, or `None`.
/// Scans 32 bytes per iteration in pure safe Rust using SWAR `0x01` detection.
#[inline]
fn find_start_code(data: &[u8]) -> Option<usize> {
    let hay = data.get(2..)?;
    let (blocks, rem) = hay.as_chunks::<32>();
    let mut base = 0usize;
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
                        let lane = (m.trailing_zeros() / 8) as usize;
                        let off = base + wi * 8 + lane;
                        if data.get(off..off + 3) == Some([0, 0, 1].as_slice()) {
                            return Some(off);
                        }
                        m &= m - 1;
                    }
                }
            }
        }
        base += 32;
    }
    let (words, tail) = rem.as_chunks::<8>();
    for word in words {
        let mut m = mask_byte_01(u64::from_le_bytes(*word));
        while m != 0 {
            let lane = (m.trailing_zeros() / 8) as usize;
            let off = base + lane;
            if data.get(off..off + 3) == Some([0, 0, 1].as_slice()) {
                return Some(off);
            }
            m &= m - 1;
        }
        base += 8;
    }
    for (i, &b) in tail.iter().enumerate() {
        if b == 1 {
            let off = base + i;
            if data.get(off..off + 2) == Some([0, 0].as_slice()) {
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
            first + 3
        };
        let rest = self.au.get(start..)?;
        if let Some(rel) = find_start_code(rest) {
            let code_pos = start + rel;
            let end = if code_pos > 0 && self.au.get(code_pos - 1) == Some(&0) {
                code_pos - 1
            } else {
                code_pos
            };
            self.next_start = Some(code_pos + 3);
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
    let mut pos = 0;
    while let Some(rel) = find_start_code(au.get(pos..).unwrap_or(&[])) {
        let start = pos + rel + 3;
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
    let mut bit = 4;
    if profile == 3 {
        bit -= 1;
    }
    let show_existing = (b >> (bit - 1)) & 1;
    if show_existing == 1 {
        return false;
    }
    (b >> (bit - 2)) & 1 == 0
}

/// Reads one LEB128 value from `data` at `*pos`.
fn leb128(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut value = 0u64;
    for i in 0..8 {
        let byte = *data.get(*pos)?;
        *pos += 1;
        value |= u64::from(byte & 0x7f) << (i * 7);
        if byte & 0x80 == 0 {
            return Some(value);
        }
    }
    None
}

/// AV1 OBUs of a low-overhead temporal unit: (obu_type, payload).
pub fn av1_obus(au: &[u8]) -> impl Iterator<Item = (u8, &[u8])> {
    let mut pos = 0;
    std::iter::from_fn(move || {
        let header = *au.get(pos)?;
        let obu_type = (header >> 3) & 0x0f;
        let has_extension = header & 0x04 != 0;
        let has_size = header & 0x02 != 0;
        pos += 1 + usize::from(has_extension);
        let size =
            if has_size { leb128(au, &mut pos)? as usize } else { au.len().checked_sub(pos)? };
        let payload = au.get(pos..pos.checked_add(size)?)?;
        pos += size;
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
