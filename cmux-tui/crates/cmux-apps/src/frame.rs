//! A version's first frame (RFD 0003, publish step 7): the PNG of its loopback target, fitted
//! to what the platform keeps and this machine's agent carries.
//!
//! The platform keeps at most [`FRAME_LIMIT`] decoded bytes (`PUT
//! /v1/cloud/apps/{slug}/versions/{n}/frame`, cmux-platform#1732). The frame goes there as one
//! `apps.call` line, whose JSON body this machine's agent caps at 64 KiB (cmux-host
//! `cloud::apps_call`), so the base64 PNG has to fit in that: [`FRAME_BUDGET`]. A frame over it is
//! re-encoded, then halved until it fits. It is never replaced by anything the app didn't draw.

use std::io::Cursor;

/// The platform's cap on a stored frame, in decoded bytes.
pub const FRAME_LIMIT: usize = 256 * 1024;
/// The decoded bytes one `apps.call` carries: base64 of it, in `{"png": ...}` and the call's
/// line, stays under the agent's 64 KiB body and line caps.
pub const FRAME_BUDGET: usize = 46 * 1024;
/// The page size the frame is rendered at, in CSS pixels at scale 1.
pub const FRAME_WIDTH: u32 = 1280;
pub const FRAME_HEIGHT: u32 = 800;
/// A frame halved below this width is too small to show; none is sent.
const MIN_WIDTH: u32 = 160;
/// A decoded frame larger than this is refused (the capture is 1280x800 RGBA, 4 MB).
const DECODE_LIMIT: usize = 64 * 1024 * 1024;

const SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1a, b'\n'];

/// Whether `bytes` starts with the PNG signature (the platform checks it too).
pub fn is_png(bytes: &[u8]) -> bool {
    bytes.starts_with(&SIGNATURE)
}

/// `png` as it is when it fits `budget`, else re-encoded, then halved (2x2 box) until it fits.
/// `Err` when it isn't a PNG, can't be decoded, or no size from its width down to 160 px fits.
pub fn fit(png: &[u8], budget: usize) -> Result<Vec<u8>, String> {
    if !is_png(png) {
        return Err("the capture is not a PNG".to_owned());
    }
    if png.len() <= budget {
        return Ok(png.to_vec());
    }
    let mut image = decode(png)?;
    loop {
        let encoded = image.encode()?;
        if encoded.len() <= budget {
            return Ok(encoded);
        }
        if image.width / 2 < MIN_WIDTH || image.height < 2 {
            return Err(format!(
                "no frame fits {budget} bytes: {}x{} is still {} bytes",
                image.width,
                image.height,
                encoded.len()
            ));
        }
        image = image.halved();
    }
}

/// An 8-bit RGBA image.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rgba {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<u8>,
}

fn decode(png: &[u8]) -> Result<Rgba, String> {
    let mut decoder =
        png::Decoder::new_with_limits(Cursor::new(png), png::Limits { bytes: DECODE_LIMIT });
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    let mut reader = decoder.read_info().map_err(|e| format!("the capture's PNG: {e}"))?;
    let mut buf = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).map_err(|e| format!("the capture's PNG: {e}"))?;
    let used = info.buffer_size();
    let pixels: Vec<u8> = match info.color_type {
        png::ColorType::Rgba => {
            if used <= buf.len() {
                buf.truncate(used);
                buf
            } else {
                Vec::new()
            }
        }
        png::ColorType::Rgb => {
            let data = buf.get(..used).unwrap_or_default();
            let mut out = Vec::with_capacity((data.len() / 3).saturating_mul(4));
            for p in data.chunks_exact(3) {
                if let [r, g, b] = *p {
                    out.extend_from_slice(&[r, g, b, 255]);
                }
            }
            out
        }
        png::ColorType::GrayscaleAlpha => {
            let data = buf.get(..used).unwrap_or_default();
            let mut out = Vec::with_capacity((data.len() / 2).saturating_mul(4));
            for p in data.chunks_exact(2) {
                if let [g, a] = *p {
                    out.extend_from_slice(&[g, g, g, a]);
                }
            }
            out
        }
        png::ColorType::Grayscale => {
            let data = buf.get(..used).unwrap_or_default();
            let mut out = Vec::with_capacity(data.len().saturating_mul(4));
            for &g in data {
                out.extend_from_slice(&[g, g, g, 255]);
            }
            out
        }
        png::ColorType::Indexed => return Err("the capture's PNG kept its palette".to_owned()),
    };
    Ok(Rgba { width: info.width, height: info.height, pixels })
}

#[inline]
fn avg4(a: u8, b: u8, c: u8, d: u8) -> u8 {
    // Max sum is 255 * 4 + 2 = 1022, which fits in u16; >> 2 is exact (sum + 2) / 4 <= 255.
    let sum = u16::from(a)
        .wrapping_add(u16::from(b))
        .wrapping_add(u16::from(c))
        .wrapping_add(u16::from(d))
        .wrapping_add(2);
    u8::try_from(sum >> 2).unwrap_or(u8::MAX)
}

impl Rgba {
    /// Half the width and height, each pixel the mean of its 2x2 block (an odd last row or
    /// column is dropped).
    pub fn halved(&self) -> Rgba {
        let (w, h) = (self.width / 2, self.height / 2);
        let wu = usize::try_from(w).unwrap_or(0);
        let hu = usize::try_from(h).unwrap_or(0);
        let src_w = usize::try_from(self.width).unwrap_or(0);
        let stride = src_w.saturating_mul(4);
        let out_len = wu.saturating_mul(hu).saturating_mul(4);
        if out_len == 0 {
            return Rgba { width: w, height: h, pixels: Vec::new() };
        }
        let two_rows = stride.saturating_mul(2);
        let needed = two_rows.saturating_mul(hu);
        let dst_row_bytes = wu.saturating_mul(4);
        let src_used_bytes = wu.saturating_mul(8);
        if self.pixels.len() >= needed
            && let Some(src_slice) = self.pixels.get(..needed)
        {
            let mut pixels = vec![0u8; out_len];
            for (pair_rows, dst_row) in
                src_slice.chunks_exact(two_rows).zip(pixels.chunks_exact_mut(dst_row_bytes))
            {
                let (row0, row1) = pair_rows.split_at(stride);
                let Some(r0) = row0.get(..src_used_bytes) else { continue };
                let Some(r1) = row1.get(..src_used_bytes) else { continue };
                for ((p0, p1), dst) in
                    r0.chunks_exact(8).zip(r1.chunks_exact(8)).zip(dst_row.chunks_exact_mut(4))
                {
                    if let (
                        &[a0, a1, a2, a3, b0, b1, b2, b3],
                        &[c0, c1, c2, c3, d0, d1, d2, d3],
                        [o0, o1, o2, o3],
                    ) = (p0, p1, dst)
                    {
                        *o0 = avg4(a0, b0, c0, d0);
                        *o1 = avg4(a1, b1, c1, d1);
                        *o2 = avg4(a2, b2, c2, d2);
                        *o3 = avg4(a3, b3, c3, d3);
                    }
                }
            }
            return Rgba { width: w, height: h, pixels };
        }
        let mut pixels = Vec::with_capacity(out_len);
        for y in 0..hu {
            for x in 0..wu {
                let at = |dy: usize, dx: usize, c: usize| {
                    let row = y.saturating_mul(2).saturating_add(dy);
                    let col = x.saturating_mul(2).saturating_add(dx);
                    let i = row
                        .saturating_mul(stride)
                        .saturating_add(col.saturating_mul(4))
                        .saturating_add(c);
                    self.pixels.get(i).copied().unwrap_or_default()
                };
                for c in 0..4 {
                    pixels.push(avg4(at(0, 0, c), at(0, 1, c), at(1, 0, c), at(1, 1, c)));
                }
            }
        }
        Rgba { width: w, height: h, pixels }
    }

    /// A PNG at the best compression; RGB when every pixel is opaque.
    pub fn encode(&self) -> Result<Vec<u8>, String> {
        let opaque = self.pixels.chunks_exact(4).all(|p| matches!(*p, [_, _, _, 255]));
        let rgb_buf: Vec<u8>;
        let (color, data): (png::ColorType, &[u8]) = if opaque {
            let mut rgb = Vec::with_capacity((self.pixels.len() / 4).saturating_mul(3));
            for p in self.pixels.chunks_exact(4) {
                if let [r, g, b, _] = *p {
                    rgb.extend_from_slice(&[r, g, b]);
                }
            }
            rgb_buf = rgb;
            (png::ColorType::Rgb, &rgb_buf)
        } else {
            (png::ColorType::Rgba, &self.pixels)
        };
        let mut out = Vec::new();
        let mut encoder = png::Encoder::new(&mut out, self.width, self.height);
        encoder.set_color(color);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Best);
        encoder.set_adaptive_filter(png::AdaptiveFilterType::Adaptive);
        let mut writer = encoder.write_header().map_err(|e| format!("encode the frame: {e}"))?;
        writer.write_image_data(data).map_err(|e| format!("encode the frame: {e}"))?;
        writer.finish().map_err(|e| format!("encode the frame: {e}"))?;
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reference_halved(src: &Rgba) -> Rgba {
        let (w, h) = (src.width / 2, src.height / 2);
        let stride = src.width as usize * 4;
        let mut pixels = Vec::with_capacity(w as usize * h as usize * 4);
        for y in 0..h as usize {
            for x in 0..w as usize {
                let at = |dy: usize, dx: usize, c: usize| {
                    let i = (2 * y + dy) * stride + (2 * x + dx) * 4 + c;
                    u32::from(src.pixels.get(i).copied().unwrap_or_default())
                };
                for c in 0..4 {
                    let sum = at(0, 0, c) + at(0, 1, c) + at(1, 0, c) + at(1, 1, c);
                    pixels.push(u8::try_from((sum + 2) / 4).unwrap_or(u8::MAX));
                }
            }
        }
        Rgba { width: w, height: h, pixels }
    }

    #[test]
    fn halved_matches_reference_for_even_odd_and_truncated_buffers() {
        for (w, h) in [(0u32, 0u32), (1, 1), (2, 2), (5, 3), (7, 5), (16, 10)] {
            let full_len = w as usize * h as usize * 4;
            let pixels: Vec<u8> = (0..full_len).map(|i| ((i * 73 + 19) % 256) as u8).collect();
            let img = Rgba { width: w, height: h, pixels: pixels.clone() };
            let got = img.halved();
            let want = reference_halved(&img);
            assert_eq!((got.width, got.height, got.pixels), (want.width, want.height, want.pixels));

            if full_len > 8 {
                let trunc = Rgba { width: w, height: h, pixels: pixels[..full_len / 2].to_vec() };
                let got_t = trunc.halved();
                let want_t = reference_halved(&trunc);
                assert_eq!(
                    (got_t.width, got_t.height, got_t.pixels),
                    (want_t.width, want_t.height, want_t.pixels)
                );
            }
        }
    }

    #[test]
    fn encode_decode_roundtrips_opaque_and_translucent() {
        for alpha in [255u8, 128u8] {
            let pixels =
                vec![10, 20, 30, alpha, 40, 50, 60, alpha, 70, 80, 90, alpha, 1, 2, 3, alpha];
            let img = Rgba { width: 2, height: 2, pixels: pixels.clone() };
            let png = img.encode().expect("encode");
            let back = decode(&png).expect("decode");
            assert_eq!((back.width, back.height, back.pixels), (2, 2, pixels));
        }
    }
}
