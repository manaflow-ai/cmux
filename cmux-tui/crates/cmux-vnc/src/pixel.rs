//! RFB pixel formats and their conversion to RGBA.

use crate::error::{Result, VncError};

const ALPHA_MASK: u32 = u32::from_ne_bytes([0, 0, 0, 255]);

/// A server pixel format (RFC 6143 7.4). Only true color is decoded; this
/// client always asks for [`PixelFormat::RGBX`] and every server it targets
/// (macOS Screen Sharing, TigerVNC, TightVNC, UltraVNC, RealVNC) honors it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PixelFormat {
    pub bits_per_pixel: u8,
    pub depth: u8,
    pub big_endian: bool,
    pub true_color: bool,
    pub red_max: u16,
    pub green_max: u16,
    pub blue_max: u16,
    pub red_shift: u8,
    pub green_shift: u8,
    pub blue_shift: u8,
}

/// Precomputed division-free channel scaler for bulk pixel loops.
#[derive(Clone, Copy)]
pub(crate) enum ChannelScale {
    Direct,
    Bits5,
    Bits6,
    Zero,
    General { half: u64, recip: u64 },
}

impl ChannelScale {
    #[inline]
    pub(crate) fn from_max(max: u16) -> Self {
        match max {
            255 => Self::Direct,
            31 => Self::Bits5,
            63 => Self::Bits6,
            0 => Self::Zero,
            m => Self::General {
                half: u64::from(m / 2),
                // For any m in 1..=65535 and v in 0..=m, n = v * 255 + m / 2 < 2^24.
                // With 40 fractional bits, the rounding error is < 2^24 / 2^40 = 1/65536 < 1/m,
                // so floor((n * ceil(2^40 / m)) / 2^40) == floor(n / m) identically.
                recip: (1u64 << 40).div_ceil(u64::from(m)),
            },
        }
    }

    #[inline(always)]
    pub(crate) fn apply(self, value: u32) -> u8 {
        match self {
            Self::Direct => value as u8,
            Self::Bits5 => ((value * 527 + 23) >> 6) as u8,
            Self::Bits6 => ((value * 259 + 33) >> 6) as u8,
            Self::Zero => 0,
            Self::General { half, recip } => {
                (((u64::from(value) * 255 + half) * recip) >> 40) as u8
            }
        }
    }
}

impl PixelFormat {
    /// 32 bits per pixel, little endian, 8 bits per channel: the bytes in
    /// memory are R, G, B, unused, which is RGBA once the last byte is 255.
    pub const RGBX: Self = Self {
        bits_per_pixel: 32,
        depth: 24,
        big_endian: false,
        true_color: true,
        red_max: 255,
        green_max: 255,
        blue_max: 255,
        red_shift: 0,
        green_shift: 8,
        blue_shift: 16,
    };

    /// Parses the 16-byte wire form.
    pub fn parse(bytes: &[u8; 16]) -> Self {
        Self {
            bits_per_pixel: bytes[0],
            depth: bytes[1],
            big_endian: bytes[2] != 0,
            true_color: bytes[3] != 0,
            red_max: u16::from_be_bytes([bytes[4], bytes[5]]),
            green_max: u16::from_be_bytes([bytes[6], bytes[7]]),
            blue_max: u16::from_be_bytes([bytes[8], bytes[9]]),
            red_shift: bytes[10],
            green_shift: bytes[11],
            blue_shift: bytes[12],
        }
    }

    /// The 16-byte wire form.
    pub fn encode(&self) -> [u8; 16] {
        let [rh, rl] = self.red_max.to_be_bytes();
        let [gh, gl] = self.green_max.to_be_bytes();
        let [bh, bl] = self.blue_max.to_be_bytes();
        [
            self.bits_per_pixel,
            self.depth,
            u8::from(self.big_endian),
            u8::from(self.true_color),
            rh,
            rl,
            gh,
            gl,
            bh,
            bl,
            self.red_shift,
            self.green_shift,
            self.blue_shift,
            0,
            0,
            0,
        ]
    }

    /// Checks that pixels in this format can be decoded.
    pub fn validate(&self) -> Result<()> {
        if !matches!(self.bits_per_pixel, 8 | 16 | 32) {
            return Err(VncError::protocol(format!("{} bits per pixel", self.bits_per_pixel)));
        }
        if !self.true_color {
            return Err(VncError::protocol("color-map pixel formats are not supported"));
        }
        for (max, shift) in [
            (self.red_max, self.red_shift),
            (self.green_max, self.green_shift),
            (self.blue_max, self.blue_shift),
        ] {
            if max == 0 || u32::from(shift) >= u32::from(self.bits_per_pixel) {
                return Err(VncError::protocol("pixel format channel out of range"));
            }
        }
        Ok(())
    }

    pub fn bytes_per_pixel(&self) -> usize {
        usize::from(self.bits_per_pixel / 8)
    }

    #[cfg(feature = "client")]
    #[inline]
    pub(crate) fn is_rgbx(&self) -> bool {
        *self == Self::RGBX
    }

    /// Sets every pixel's alpha channel to 255 in place for an RGBX buffer.
    #[cfg(feature = "client")]
    #[inline]
    pub(crate) fn set_alpha_opaque_in_place(rgba: &mut [u8]) {
        for pixel in rgba.as_chunks_mut::<4>().0 {
            *pixel = (u32::from_ne_bytes(*pixel) | ALPHA_MASK).to_ne_bytes();
        }
    }

    /// The pixel value of `bytes` (exactly [`Self::bytes_per_pixel`] long).
    fn value(&self, bytes: &[u8]) -> u32 {
        match (bytes, self.big_endian) {
            ([a], _) => u32::from(*a),
            ([a, b], false) => u32::from(u16::from_le_bytes([*a, *b])),
            ([a, b], true) => u32::from(u16::from_be_bytes([*a, *b])),
            ([a, b, c, d, ..], false) => u32::from_le_bytes([*a, *b, *c, *d]),
            ([a, b, c, d, ..], true) => u32::from_be_bytes([*a, *b, *c, *d]),
            _ => 0,
        }
    }

    /// RGBA of a pixel value.
    pub fn rgba_of_value(&self, value: u32) -> [u8; 4] {
        [
            scale((value >> self.red_shift) & u32::from(self.red_max), self.red_max),
            scale((value >> self.green_shift) & u32::from(self.green_max), self.green_max),
            scale((value >> self.blue_shift) & u32::from(self.blue_max), self.blue_max),
            255,
        ]
    }

    /// RGBA of one pixel in wire bytes.
    pub fn rgba(&self, bytes: &[u8]) -> [u8; 4] {
        if *self == Self::RGBX
            && let [r, g, b, ..] = bytes
        {
            return [*r, *g, *b, 255];
        }
        self.rgba_of_value(self.value(bytes))
    }

    /// Returns byte offsets `(r, g, b)` inside a 4-byte pixel when each channel
    /// is 8-bit (`max == 255`) and byte-aligned (`shift` in `{0, 8, 16, 24}`).
    fn byte_offsets_32(&self) -> Option<(u8, u8, u8)> {
        if self.bits_per_pixel != 32
            || self.red_max != 255
            || self.green_max != 255
            || self.blue_max != 255
            || (self.red_shift | self.green_shift | self.blue_shift) & 7 != 0
            || self.red_shift > 24
            || self.green_shift > 24
            || self.blue_shift > 24
        {
            return None;
        }
        let lane = |shift: u8| {
            let idx = shift >> 3;
            if self.big_endian { 3 - idx } else { idx }
        };
        Some((lane(self.red_shift), lane(self.green_shift), lane(self.blue_shift)))
    }

    /// Returns byte offsets `(r, g, b)` inside a 3-byte CPIXEL when each channel
    /// is 8-bit (`max == 255`) and byte-aligned.
    #[cfg(feature = "client")]
    fn byte_offsets_cpixel3(&self) -> Option<(u8, u8, u8)> {
        if self.red_max != 255
            || self.green_max != 255
            || self.blue_max != 255
            || (self.red_shift | self.green_shift | self.blue_shift) & 7 != 0
            || self.red_shift > 24
            || self.green_shift > 24
            || self.blue_shift > 24
        {
            return None;
        }
        let fits_low = self.fits_low();
        let lane = |shift: u8| -> Option<u8> {
            let s = shift >> 3;
            match (fits_low, self.big_endian) {
                (true, false) if s <= 2 => Some(s),
                (true, true) if s <= 2 => Some(2 - s),
                (false, false) if (1..=3).contains(&s) => Some(s - 1),
                (false, true) if (1..=3).contains(&s) => Some(3 - s),
                _ => None,
            }
        };
        Some((lane(self.red_shift)?, lane(self.green_shift)?, lane(self.blue_shift)?))
    }

    /// Converts a run of wire pixels to RGBA into `out` (4 bytes per pixel).
    pub fn to_rgba_row(&self, bytes: &[u8], out: &mut [u8]) {
        let dst = out.as_chunks_mut::<4>().0;
        match self.bytes_per_pixel() {
            4 => self.to_rgba_row_32(bytes.as_chunks::<4>().0, dst),
            2 => self.to_rgba_row_16(bytes.as_chunks::<2>().0, dst),
            1 => self.to_rgba_row_8(bytes, dst),
            bpp if bpp > 0 => {
                for (pixel, rgba) in bytes.chunks_exact(bpp).zip(dst.iter_mut()) {
                    *rgba = self.rgba(pixel);
                }
            }
            _ => {}
        }
    }

    fn to_rgba_row_32(self, src: &[[u8; 4]], dst: &mut [[u8; 4]]) {
        if let Some(offsets) = self.byte_offsets_32() {
            match offsets {
                (0, 1, 2) => {
                    for (&s, d) in src.iter().zip(dst.iter_mut()) {
                        *d = (u32::from_ne_bytes(s) | ALPHA_MASK).to_ne_bytes();
                    }
                    return;
                }
                (1, 2, 3) => {
                    for (&[_, r, g, b], d) in src.iter().zip(dst.iter_mut()) {
                        *d = [r, g, b, 255];
                    }
                    return;
                }
                (2, 1, 0) => {
                    for (&[b, g, r, _], d) in src.iter().zip(dst.iter_mut()) {
                        *d = [r, g, b, 255];
                    }
                    return;
                }
                (3, 2, 1) => {
                    for (&[_, b, g, r], d) in src.iter().zip(dst.iter_mut()) {
                        *d = [r, g, b, 255];
                    }
                    return;
                }
                (ri, gi, bi) => {
                    let (ri, gi, bi) = (usize::from(ri), usize::from(gi), usize::from(bi));
                    for (s, d) in src.iter().zip(dst.iter_mut()) {
                        let r = s.get(ri).copied().unwrap_or(0);
                        let g = s.get(gi).copied().unwrap_or(0);
                        let b = s.get(bi).copied().unwrap_or(0);
                        *d = [r, g, b, 255];
                    }
                    return;
                }
            }
        }
        let (rs, gs, bs) = (self.red_shift, self.green_shift, self.blue_shift);
        let (rm, gm, bm) =
            (u32::from(self.red_max), u32::from(self.green_max), u32::from(self.blue_max));
        let r_scale = ChannelScale::from_max(self.red_max);
        let g_scale = ChannelScale::from_max(self.green_max);
        let b_scale = ChannelScale::from_max(self.blue_max);
        if self.big_endian {
            for (&s, d) in src.iter().zip(dst.iter_mut()) {
                let v = u32::from_be_bytes(s);
                *d = [
                    r_scale.apply((v >> rs) & rm),
                    g_scale.apply((v >> gs) & gm),
                    b_scale.apply((v >> bs) & bm),
                    255,
                ];
            }
        } else {
            for (&s, d) in src.iter().zip(dst.iter_mut()) {
                let v = u32::from_le_bytes(s);
                *d = [
                    r_scale.apply((v >> rs) & rm),
                    g_scale.apply((v >> gs) & gm),
                    b_scale.apply((v >> bs) & bm),
                    255,
                ];
            }
        }
    }

    fn to_rgba_row_16(self, src: &[[u8; 2]], dst: &mut [[u8; 4]]) {
        if self.red_max == 31
            && self.green_max == 63
            && self.blue_max == 31
            && self.red_shift == 11
            && self.green_shift == 5
            && self.blue_shift == 0
        {
            if self.big_endian {
                for (&s, d) in src.iter().zip(dst.iter_mut()) {
                    let v = u32::from(u16::from_be_bytes(s));
                    *d = [
                        (((v >> 11) * 527 + 23) >> 6) as u8,
                        ((((v >> 5) & 63) * 259 + 33) >> 6) as u8,
                        (((v & 31) * 527 + 23) >> 6) as u8,
                        255,
                    ];
                }
            } else {
                for (&s, d) in src.iter().zip(dst.iter_mut()) {
                    let v = u32::from(u16::from_le_bytes(s));
                    *d = [
                        (((v >> 11) * 527 + 23) >> 6) as u8,
                        ((((v >> 5) & 63) * 259 + 33) >> 6) as u8,
                        (((v & 31) * 527 + 23) >> 6) as u8,
                        255,
                    ];
                }
            }
            return;
        }
        let (rs, gs, bs) = (self.red_shift, self.green_shift, self.blue_shift);
        let (rm, gm, bm) =
            (u32::from(self.red_max), u32::from(self.green_max), u32::from(self.blue_max));
        let r_scale = ChannelScale::from_max(self.red_max);
        let g_scale = ChannelScale::from_max(self.green_max);
        let b_scale = ChannelScale::from_max(self.blue_max);
        if self.big_endian {
            for (&s, d) in src.iter().zip(dst.iter_mut()) {
                let v = u32::from(u16::from_be_bytes(s));
                *d = [
                    r_scale.apply((v >> rs) & rm),
                    g_scale.apply((v >> gs) & gm),
                    b_scale.apply((v >> bs) & bm),
                    255,
                ];
            }
        } else {
            for (&s, d) in src.iter().zip(dst.iter_mut()) {
                let v = u32::from(u16::from_le_bytes(s));
                *d = [
                    r_scale.apply((v >> rs) & rm),
                    g_scale.apply((v >> gs) & gm),
                    b_scale.apply((v >> bs) & bm),
                    255,
                ];
            }
        }
    }

    fn to_rgba_row_8(self, src: &[u8], dst: &mut [[u8; 4]]) {
        let count = src.len().min(dst.len());
        if count >= 64 {
            let mut lut = [[0u8; 4]; 256];
            for (v, slot) in lut.iter_mut().enumerate() {
                *slot = self.rgba_of_value(v as u32);
            }
            for (&s, d) in src.iter().zip(dst.iter_mut()) {
                if let Some(&color) = lut.get(usize::from(s)) {
                    *d = color;
                }
            }
            return;
        }
        let (rs, gs, bs) = (self.red_shift, self.green_shift, self.blue_shift);
        let (rm, gm, bm) =
            (u32::from(self.red_max), u32::from(self.green_max), u32::from(self.blue_max));
        let r_scale = ChannelScale::from_max(self.red_max);
        let g_scale = ChannelScale::from_max(self.green_max);
        let b_scale = ChannelScale::from_max(self.blue_max);
        for (&s, d) in src.iter().zip(dst.iter_mut()) {
            let v = u32::from(s);
            *d = [
                r_scale.apply((v >> rs) & rm),
                g_scale.apply((v >> gs) & gm),
                b_scale.apply((v >> bs) & bm),
                255,
            ];
        }
    }

    /// Converts a run of ZRLE CPIXELs into RGBA bytes (`4` bytes per pixel).
    #[cfg(feature = "client")]
    pub(crate) fn cpixel_to_rgba_slice(&self, bytes: &[u8], out: &mut [u8]) {
        if self.cpixel_len() != 3 {
            self.to_rgba_row(bytes, out);
            return;
        }
        let src = bytes.as_chunks::<3>().0;
        let dst = out.as_chunks_mut::<4>().0;
        if let Some(offsets) = self.byte_offsets_cpixel3() {
            match offsets {
                (0, 1, 2) => {
                    for (&[r, g, b], d) in src.iter().zip(dst.iter_mut()) {
                        *d = [r, g, b, 255];
                    }
                    return;
                }
                (2, 1, 0) => {
                    for (&[b, g, r], d) in src.iter().zip(dst.iter_mut()) {
                        *d = [r, g, b, 255];
                    }
                    return;
                }
                (ri, gi, bi) => {
                    let (ri, gi, bi) = (usize::from(ri), usize::from(gi), usize::from(bi));
                    for (s, d) in src.iter().zip(dst.iter_mut()) {
                        let r = s.get(ri).copied().unwrap_or(0);
                        let g = s.get(gi).copied().unwrap_or(0);
                        let b = s.get(bi).copied().unwrap_or(0);
                        *d = [r, g, b, 255];
                    }
                    return;
                }
            }
        }
        let fits_low = self.fits_low();
        let big_endian = self.big_endian;
        let (rs, gs, bs) = (self.red_shift, self.green_shift, self.blue_shift);
        let (rm, gm, bm) =
            (u32::from(self.red_max), u32::from(self.green_max), u32::from(self.blue_max));
        let r_scale = ChannelScale::from_max(self.red_max);
        let g_scale = ChannelScale::from_max(self.green_max);
        let b_scale = ChannelScale::from_max(self.blue_max);
        for (&[b0, b1, b2], d) in src.iter().zip(dst.iter_mut()) {
            let (b0, b1, b2) = (u32::from(b0), u32::from(b1), u32::from(b2));
            let v = match (fits_low, big_endian) {
                (true, false) => b0 | (b1 << 8) | (b2 << 16),
                (true, true) => (b0 << 16) | (b1 << 8) | b2,
                (false, false) => (b0 << 8) | (b1 << 16) | (b2 << 24),
                (false, true) => (b0 << 24) | (b1 << 16) | (b2 << 8),
            };
            *d = [
                r_scale.apply((v >> rs) & rm),
                g_scale.apply((v >> gs) & gm),
                b_scale.apply((v >> bs) & bm),
                255,
            ];
        }
    }

    /// Converts a run of Tight TPIXELs into RGBA bytes (`4` bytes per pixel).
    #[cfg(feature = "client")]
    pub(crate) fn tpixel_to_rgba_slice(&self, bytes: &[u8], out: &mut [u8]) {
        if self.tight_rgb() {
            let src = bytes.as_chunks::<3>().0;
            let dst = out.as_chunks_mut::<4>().0;
            for (&[r, g, b], d) in src.iter().zip(dst.iter_mut()) {
                *d = [r, g, b, 255];
            }
        } else {
            self.to_rgba_row(bytes, out);
        }
    }

    /// Length of a ZRLE CPIXEL: 3 when a 32-bit true-color pixel's channels
    /// fit in its low or high three bytes, else the full pixel.
    pub fn cpixel_len(&self) -> usize {
        if self.bits_per_pixel == 32 && self.depth <= 24 && (self.fits_low() || self.fits_high()) {
            3
        } else {
            self.bytes_per_pixel()
        }
    }

    fn channel_mask(&self) -> u32 {
        (u32::from(self.red_max) << self.red_shift)
            | (u32::from(self.green_max) << self.green_shift)
            | (u32::from(self.blue_max) << self.blue_shift)
    }

    fn fits_low(&self) -> bool {
        self.channel_mask() & 0xFF00_0000 == 0
    }

    fn fits_high(&self) -> bool {
        self.channel_mask() & 0x0000_00FF == 0
    }

    /// RGBA of a CPIXEL (RFC 6143 7.7.6): the three least significant bytes
    /// when the channels fit there, else the three most significant, in the
    /// pixel's byte order.
    pub fn cpixel_rgba(&self, bytes: &[u8]) -> [u8; 4] {
        if *self == Self::RGBX
            && let &[r, g, b] = bytes
        {
            return [r, g, b, 255];
        }
        let &[b0, b1, b2] = bytes else {
            return self.rgba(bytes);
        };
        let (b0, b1, b2) = (u32::from(b0), u32::from(b1), u32::from(b2));
        let value = match (self.fits_low(), self.big_endian) {
            (true, false) => b0 | b1 << 8 | b2 << 16,
            (true, true) => b0 << 16 | b1 << 8 | b2,
            (false, false) => b0 << 8 | b1 << 16 | b2 << 24,
            (false, true) => b0 << 24 | b1 << 16 | b2 << 8,
        };
        self.rgba_of_value(value)
    }

    /// True when Tight sends 3-byte TPIXELs in R, G, B order.
    pub fn tight_rgb(&self) -> bool {
        self.bits_per_pixel == 32
            && self.depth == 24
            && self.red_max == 255
            && self.green_max == 255
            && self.blue_max == 255
    }

    /// Length of a Tight TPIXEL.
    pub fn tpixel_len(&self) -> usize {
        if self.tight_rgb() { 3 } else { self.bytes_per_pixel() }
    }

    /// RGBA of a Tight TPIXEL.
    pub fn tpixel_rgba(&self, bytes: &[u8]) -> [u8; 4] {
        if let &[r, g, b] = bytes { [r, g, b, 255] } else { self.rgba(bytes) }
    }
}

/// Scales a channel value of `0..=max` to `0..=255`.
fn scale(value: u32, max: u16) -> u8 {
    match max {
        255 => value as u8,
        31 => ((value * 527 + 23) >> 6) as u8,
        63 => ((value * 259 + 33) >> 6) as u8,
        _ => ((value * 255 + u32::from(max) / 2) / u32::from(max)) as u8,
    }
}

#[cfg(test)]
#[path = "pixel_tests.rs"]
mod tests;
