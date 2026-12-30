//! `Rgb`: an sRGB color as plain values (port of cmux-next `ThemeRGB`).

use std::fmt::Write as _;

/// An sRGB color, components 0...1 (clamped). `#[repr(C)]` so a C caller can
/// read token structs directly.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct Rgb {
    pub r: f64,
    pub g: f64,
    pub b: f64,
    /// Opacity, 0...1.
    pub a: f64,
}

fn clamp(v: f64) -> f64 {
    v.clamp(0.0, 1.0)
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

#[inline]
pub(crate) fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

/// Parses 1..=8 ASCII hex digits into a `u32` via LUT with no allocations.
#[inline]
pub(crate) fn parse_hex_u32(bytes: &[u8]) -> Option<u32> {
    if bytes.is_empty() || bytes.len() > 8 {
        return None;
    }
    let mut acc = 0u32;
    for &b in bytes {
        let n = hex_nibble(b)?;
        acc = (acc << 4) | u32::from(n);
    }
    Some(acc)
}

#[inline]
fn push_hex6_with(out: &mut String, hex: u32, digits: &[u8; 16]) {
    let mut buf = [b'0'; 6];
    for (slot, shift) in buf.iter_mut().zip([20u32, 16, 12, 8, 4, 0]) {
        let idx = ((hex >> shift) & 0x0f) as usize;
        *slot = digits.get(idx).copied().unwrap_or(b'0');
    }
    if let Ok(s) = std::str::from_utf8(&buf) {
        out.push_str(s);
    }
}

#[inline]
pub(crate) fn push_hex6_lower(out: &mut String, hex: u32) {
    push_hex6_with(out, hex, HEX_LOWER);
}

#[inline]
pub(crate) fn push_hex6_upper(out: &mut String, hex: u32) {
    push_hex6_with(out, hex, HEX_UPPER);
}

impl Rgb {
    pub const BLACK: Rgb = Rgb { r: 0.0, g: 0.0, b: 0.0, a: 1.0 };
    pub const WHITE: Rgb = Rgb { r: 1.0, g: 1.0, b: 1.0, a: 1.0 };

    /// A color from 0...1 components; values outside the range are clamped.
    pub fn new(r: f64, g: f64, b: f64, a: f64) -> Self {
        Rgb { r: clamp(r), g: clamp(g), b: clamp(b), a: clamp(a) }
    }

    /// An opaque color from `0xRRGGBB`.
    pub const fn hex(hex: u32) -> Self {
        Rgb {
            r: ((hex >> 16) & 0xff) as f64 / 255.0,
            g: ((hex >> 8) & 0xff) as f64 / 255.0,
            b: (hex & 0xff) as f64 / 255.0,
            a: 1.0,
        }
    }

    #[inline]
    fn channel_u32(v: f64) -> u32 {
        (v * 255.0).round() as u32
    }

    /// `0xRRGGBB` of the color (alpha dropped), rounded per channel.
    pub fn to_hex(self) -> u32 {
        (Self::channel_u32(self.r) << 16)
            | (Self::channel_u32(self.g) << 8)
            | Self::channel_u32(self.b)
    }

    /// `0xRRGGBBAA`, rounded per channel (the format `gpui::rgba` takes).
    pub fn to_rgba_u32(self) -> u32 {
        (self.to_hex() << 8) | Self::channel_u32(self.a)
    }

    /// `#RRGGBB`, with `@alpha` appended when translucent (as Swift prints it).
    pub fn describe(self) -> String {
        let mut out = String::with_capacity(if self.a < 1.0 { 12 } else { 7 });
        out.push('#');
        push_hex6_upper(&mut out, self.to_hex());
        if self.a < 1.0 {
            let _ = write!(out, "@{:.2}", self.a);
        }
        out
    }

    /// WCAG 2 relative luminance of the opaque color.
    pub fn relative_luminance(self) -> f64 {
        fn linear(c: f64) -> f64 {
            if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
        }
        0.2126 * linear(self.r) + 0.7152 * linear(self.g) + 0.0722 * linear(self.b)
    }

    /// WCAG 2 contrast ratio between two opaque colors (1...21).
    pub fn contrast(self, other: Rgb) -> f64 {
        contrast_lums(self.relative_luminance(), other.relative_luminance())
    }

    /// WCAG 2 contrast ratio against a surface whose relative luminance is already known.
    #[inline]
    pub(crate) fn contrast_lum(self, other_lum: f64) -> f64 {
        contrast_lums(self.relative_luminance(), other_lum)
    }

    /// Linear sRGB mix: `fraction` 0 is self, 1 is `other`. Alpha is kept.
    pub fn mixed(self, other: Rgb, fraction: f64) -> Rgb {
        let t = clamp(fraction);
        Rgb::new(
            self.r + (other.r - self.r) * t,
            self.g + (other.g - self.g) * t,
            self.b + (other.b - self.b) * t,
            self.a,
        )
    }

    /// The same color at opacity `alpha`.
    pub fn with_alpha(self, alpha: f64) -> Rgb {
        Rgb::new(self.r, self.g, self.b, alpha)
    }

    /// The opaque color seen when this (possibly translucent) color is
    /// painted over `base` (whose own opacity is ignored).
    pub fn composited(self, base: Rgb) -> Rgb {
        base.mixed(self.with_alpha(1.0), self.a).with_alpha(1.0)
    }
}

#[inline]
pub(crate) fn contrast_lums(a: f64, b: f64) -> f64 {
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}
