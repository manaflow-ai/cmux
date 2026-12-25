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

#[inline(always)]
fn has_zero_byte(w: u64) -> bool {
    w.wrapping_sub(0x0101_0101_0101_0101) & !w & 0x8080_8080_8080_8080 != 0
}

/// Offset of the first `00 00 01` start code in `data`, scanning 8 bytes per step via SWAR.
#[inline]
fn find_start_code(data: &[u8]) -> Option<usize> {
    let mut zeros = 0u32;
    let mut offset = 0usize;
    let mut chunks = data.chunks_exact(8);
    for chunk in chunks.by_ref() {
        let &[b0, b1, b2, b3, b4, b5, b6, b7] = chunk else { continue };
        let w = u64::from_ne_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
        if (zeros < 2 || b0 != 1) && !has_zero_byte(w) {
            zeros = 0;
            offset += 8;
            continue;
        }
        for (j, &b) in chunk.iter().enumerate() {
            if zeros >= 2 && b == 1 {
                return Some(offset + j - 2);
            }
            zeros = if b == 0 { zeros + 1 } else { 0 };
        }
        offset += 8;
    }
    for (j, &b) in chunks.remainder().iter().enumerate() {
        if zeros >= 2 && b == 1 {
            return Some(offset + j - 2);
        }
        zeros = if b == 0 { zeros + 1 } else { 0 };
    }
    None
}

struct AnnexBNals<'a> {
    au: &'a [u8],
    next_start: Option<usize>,
}

impl<'a> Iterator for AnnexBNals<'a> {
    type Item = &'a [u8];

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        let start = self.next_start?;
        let rest = self.au.get(start..).unwrap_or_default();
        match find_start_code(rest) {
            Some(rel) => {
                let sc = start + rel;
                self.next_start = Some(sc + 3);
                // The next start code begins 3 bytes before its payload, 4 with a leading zero.
                let end = if sc > 0 && self.au.get(sc - 1) == Some(&0) { sc - 1 } else { sc };
                self.au.get(start..end.max(start))
            }
            None => {
                self.next_start = None;
                self.au.get(start..)
            }
        }
    }
}

/// Annex-B NAL units of `au` (start codes 00 00 01 or 00 00 00 01).
pub fn annexb_nals(au: &[u8]) -> impl Iterator<Item = &[u8]> {
    AnnexBNals { au, next_start: find_start_code(au).map(|i| i + 3) }
}

fn h264_is_idr(au: &[u8]) -> bool {
    let mut pos = 0usize;
    while let Some(rel) = find_start_code(au.get(pos..).unwrap_or_default()) {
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
