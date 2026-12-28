//! The little H.264 a recording needs (`record.rs`): Annex-B NAL units, and
//! the fields of a sequence parameter set an MP4 sample entry repeats
//! (profile, level, chroma format, bit depths, cropped picture size).

/// NAL unit types the recorder looks at.
pub const NAL_IDR: u8 = 5;
pub const NAL_SPS: u8 = 7;
pub const NAL_PPS: u8 = 8;
pub const NAL_AUD: u8 = 9;

const LO_BITS: u64 = 0x0101_0101_0101_0101;
const HI_BITS: u64 = 0x8080_8080_8080_8080;

/// Finds the earliest index `>= from` where `au[idx..idx + 3] == [0, 0, 1]`,
/// scanning 8 bytes at a time via a SWAR zero-byte prefilter.
#[inline]
fn find_start_code(au: &[u8], mut i: usize) -> Option<usize> {
    let limit = au.len().checked_sub(2)?;
    while i < limit {
        if let Some(chunk) = au.get(i..i + 8)
            && let Ok(arr) = <[u8; 8]>::try_from(chunk)
        {
            let word = u64::from_le_bytes(arr);
            let zero_mask = word.wrapping_sub(LO_BITS) & !word & HI_BITS;
            if zero_mask == 0 {
                i += 8;
                continue;
            }
            i += (zero_mask.trailing_zeros() >> 3) as usize;
            if i >= limit {
                return None;
            }
        }
        if au.get(i) != Some(&0) {
            i += 1;
        } else if au.get(i + 1) != Some(&0) {
            i += 2;
        } else if au.get(i + 2) == Some(&1) {
            return Some(i);
        } else {
            i += 1;
        }
    }
    None
}

/// Zero-allocation iterator over the NAL units of an Annex-B access unit
/// (start codes and trailing zero bytes removed; empty units skipped).
pub(crate) struct NalUnits<'a> {
    au: &'a [u8],
    /// Start of the next NAL payload (immediately after its `00 00 01`), or `None`.
    next_start: Option<usize>,
}

impl<'a> Iterator for NalUnits<'a> {
    type Item = &'a [u8];

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        while let Some(start) = self.next_start {
            let raw_end = match find_start_code(self.au, start) {
                Some(sc) => {
                    self.next_start = Some(sc + 3);
                    sc
                }
                None => {
                    self.next_start = None;
                    self.au.len()
                }
            };
            let mut end = raw_end;
            while end > start && self.au.get(end - 1) == Some(&0) {
                end -= 1;
            }
            if end > start {
                return self.au.get(start..end);
            }
        }
        None
    }
}

/// Zero-allocation streaming iterator over Annex-B NAL units.
#[inline]
pub(crate) fn nal_units_iter(au: &[u8]) -> NalUnits<'_> {
    NalUnits { au, next_start: find_start_code(au, 0).map(|sc| sc + 3) }
}

/// The NAL units of an Annex-B access unit (start codes and trailing zero
/// bytes removed; empty units skipped).
#[cfg(test)]
pub fn nal_units(au: &[u8]) -> Vec<&[u8]> {
    nal_units_iter(au).collect()
}

/// The type of a NAL unit (its low five bits).
pub fn nal_type(nal: &[u8]) -> u8 {
    nal.first().map_or(0, |b| b & 0x1f)
}

/// What an MP4 `avc1`/`avcC` entry repeats from a sequence parameter set.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpsInfo {
    pub profile_idc: u8,
    pub constraint_flags: u8,
    pub level_idc: u8,
    pub chroma_format_idc: u32,
    pub bit_depth_luma: u32,
    pub bit_depth_chroma: u32,
    pub width: u32,
    pub height: u32,
}

impl SpsInfo {
    /// The profiles whose SPS carries chroma format and bit depths (and
    /// whose `avcC` must repeat them).
    pub fn high_profile(profile_idc: u8) -> bool {
        matches!(
            profile_idc,
            100 | 110 | 122 | 244 | 44 | 83 | 86 | 118 | 128 | 138 | 139 | 134 | 135
        )
    }
}

/// Zero-allocation streaming RBSP bit reader (skips `00 00 03` emulation
/// prevention bytes on the fly into a `u64` bit accumulator).
struct Bits<'a> {
    src: &'a [u8],
    idx: usize,
    zeros: u8,
    buf: u64,
    avail: u32,
}

impl<'a> Bits<'a> {
    /// Bits of a NAL payload with emulation prevention bytes (00 00 03) removed.
    #[inline]
    fn rbsp(payload: &'a [u8]) -> Self {
        Self { src: payload, idx: 0, zeros: 0, buf: 0, avail: 0 }
    }

    #[inline]
    fn refill(&mut self) {
        while self.avail <= 56 {
            let Some(&b) = self.src.get(self.idx) else { break };
            self.idx += 1;
            if self.zeros >= 2 && b == 3 {
                self.zeros = 0;
                continue;
            }
            self.zeros = if b == 0 { self.zeros.saturating_add(1) } else { 0 };
            self.buf |= u64::from(b) << (56 - self.avail);
            self.avail += 8;
        }
    }

    #[inline]
    fn bit(&mut self) -> Option<u32> {
        if self.avail == 0 {
            self.refill();
            if self.avail == 0 {
                return None;
            }
        }
        let bit = (self.buf >> 63) as u32;
        self.buf <<= 1;
        self.avail -= 1;
        Some(bit)
    }

    #[inline]
    fn bits(&mut self, n: u32) -> Option<u32> {
        if n == 0 {
            return Some(0);
        }
        if self.avail < n {
            self.refill();
            if self.avail < n {
                return None;
            }
        }
        let val = (self.buf >> (64 - n)) as u32;
        self.buf <<= n;
        self.avail -= n;
        Some(val)
    }

    #[inline]
    fn ue(&mut self) -> Option<u32> {
        if self.avail < 32 {
            self.refill();
        }
        if self.avail == 0 {
            return None;
        }
        let zeros = self.buf.leading_zeros().min(self.avail);
        if zeros >= self.avail || zeros > 31 {
            return None;
        }
        // Consume the `zeros` leading zero bits plus the terminating `1` bit.
        let consume = zeros + 1;
        self.buf <<= consume;
        self.avail -= consume;
        let suffix = self.bits(zeros)?;
        Some(((1u64 << zeros) - 1 + u64::from(suffix)) as u32)
    }

    #[inline]
    fn se(&mut self) -> Option<i64> {
        let k = i64::from(self.ue()?);
        Some(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }

    fn skip_scaling_list(&mut self, size: usize) -> Option<()> {
        let (mut last, mut next) = (8i64, 8i64);
        for _ in 0..size {
            if next != 0 {
                next = (last + self.se()? + 256) % 256;
            }
            if next != 0 {
                last = next;
            }
        }
        Some(())
    }
}

/// The fields of a sequence parameter set NAL unit (header byte included);
/// `None` when it is not an SPS or ends early.
pub fn parse_sps(nal: &[u8]) -> Option<SpsInfo> {
    if nal_type(nal) != NAL_SPS {
        return None;
    }
    let (&profile_idc, &constraint_flags, &level_idc) = (nal.get(1)?, nal.get(2)?, nal.get(3)?);
    let mut r = Bits::rbsp(nal.get(4..)?);
    r.ue()?; // seq_parameter_set_id
    let (mut chroma, mut luma, mut chroma_depth, mut separate) = (1, 8, 8, 0);
    if SpsInfo::high_profile(profile_idc) {
        chroma = r.ue()?;
        if chroma == 3 {
            separate = r.bit()?;
        }
        luma = r.ue()?.checked_add(8)?;
        chroma_depth = r.ue()?.checked_add(8)?;
        r.bit()?; // qpprime_y_zero_transform_bypass_flag
        if r.bit()? == 1 {
            for i in 0..if chroma == 3 { 12 } else { 8 } {
                if r.bit()? == 1 {
                    r.skip_scaling_list(if i < 6 { 16 } else { 64 })?;
                }
            }
        }
    }
    r.ue()?; // log2_max_frame_num_minus4
    match r.ue()? {
        0 => {
            r.ue()?; // log2_max_pic_order_cnt_lsb_minus4
        }
        1 => {
            r.bit()?;
            r.se()?;
            r.se()?;
            for _ in 0..r.ue()? {
                r.se()?;
            }
        }
        _ => {}
    }
    r.ue()?; // max_num_ref_frames
    r.bit()?; // gaps_in_frame_num_value_allowed_flag
    let width_mbs = r.ue()?.checked_add(1)?;
    let height_units = r.ue()?.checked_add(1)?;
    let frame_mbs_only = r.bit()?;
    if frame_mbs_only == 0 {
        r.bit()?; // mb_adaptive_frame_field_flag
    }
    r.bit()?; // direct_8x8_inference_flag
    let (mut left, mut right, mut top, mut bottom) = (0, 0, 0, 0);
    if r.bit()? == 1 {
        (left, right, top, bottom) = (r.ue()?, r.ue()?, r.ue()?, r.ue()?);
    }
    // Crop units (H.264 7.4.2.1.1): ChromaArrayType 0 counts luma samples.
    let array_type = if separate == 1 { 0 } else { chroma };
    let (sub_w, sub_h) = match array_type {
        1 => (2, 2),
        2 => (2, 1),
        _ => (1, 1),
    };
    let unit_x = if array_type == 0 { 1 } else { sub_w };
    let unit_y = (2 - frame_mbs_only) * if array_type == 0 { 1 } else { sub_h };
    let crop_x = left.checked_add(right)?.checked_mul(unit_x)?;
    let crop_y = top.checked_add(bottom)?.checked_mul(unit_y)?;
    let width = width_mbs.checked_mul(16)?.checked_sub(crop_x)?;
    let height =
        (2 - frame_mbs_only).checked_mul(height_units)?.checked_mul(16)?.checked_sub(crop_y)?;
    Some(SpsInfo {
        profile_idc,
        constraint_flags,
        level_idc,
        chroma_format_idc: chroma,
        bit_depth_luma: luma,
        bit_depth_chroma: chroma_depth,
        width,
        height,
    })
}
