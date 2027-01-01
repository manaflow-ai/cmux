//! Rectangle decoders. Every length and coordinate from the server is
//! checked before it is used; a bad one ends the session with
//! [`VncError::Protocol`].

mod hextile;
mod tight;
pub(crate) mod zrle;

use std::io::Read;

use flate2::{Decompress, FlushDecompress};

use crate::error::{Result, VncError};
use crate::framebuffer::{Framebuffer, Rect};
use crate::pixel::PixelFormat;
use crate::wire::WireReader;

/// Cap retained scratch buffer capacity so an outlier large frame does not pin
/// excessive memory across subsequent small updates.
const MAX_RETAINED_SCRATCH: usize = 16 << 20;

/// Rectangle encodings and pseudo-encodings (RFC 6143 7.7 and 7.8).
pub mod encoding {
    pub const RAW: i32 = 0;
    pub const COPY_RECT: i32 = 1;
    pub const RRE: i32 = 2;
    pub const HEXTILE: i32 = 5;
    pub const ZLIB: i32 = 6;
    pub const TIGHT: i32 = 7;
    pub const ZRLE: i32 = 16;
    pub const DESKTOP_SIZE: i32 = -223;
    pub const LAST_RECT: i32 = -224;
    pub const CURSOR: i32 = -239;
    pub const DESKTOP_NAME: i32 = -307;
    pub const EXTENDED_DESKTOP_SIZE: i32 = -308;
    /// Tight/Zlib compression level 6 (-256 + level).
    pub const COMPRESS_LEVEL_6: i32 = -250;

    /// What this client advertises, most preferred first. ZRLE is the best
    /// lossless choice on every target server; Tight (no JPEG: no quality
    /// level is sent) for TightVNC; Hextile and RRE for old servers; CopyRect
    /// makes scrolling and window moves cheap; Raw always works.
    pub fn advertised(local_cursor: bool) -> Vec<i32> {
        let mut list = vec![
            COPY_RECT,
            ZRLE,
            TIGHT,
            ZLIB,
            HEXTILE,
            RRE,
            RAW,
            EXTENDED_DESKTOP_SIZE,
            DESKTOP_SIZE,
            LAST_RECT,
            DESKTOP_NAME,
            COMPRESS_LEVEL_6,
        ];
        if local_cursor {
            list.push(CURSOR);
        }
        list
    }
}

/// A cursor shape the server asked the client to draw (Cursor pseudo-encoding).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cursor {
    pub hotspot_x: u16,
    pub hotspot_y: u16,
    pub width: u16,
    pub height: u16,
    /// RGBA, alpha 0 where the mask is clear.
    pub rgba: Vec<u8>,
}

/// Reusable scratch allocations shared across rectangle decodes on one connection.
#[derive(Default)]
pub(crate) struct Scratch {
    pub compressed: Vec<u8>,
    pub inflated: Vec<u8>,
    pub tile: Vec<u8>,
    pub gradient_above: Vec<[u8; 3]>,
}

impl Scratch {
    fn trim(&mut self) {
        cap_scratch(&mut self.compressed);
        cap_scratch(&mut self.inflated);
    }
}

fn cap_scratch(buf: &mut Vec<u8>) {
    if buf.capacity() > MAX_RETAINED_SCRATCH {
        buf.clear();
        buf.shrink_to(MAX_RETAINED_SCRATCH);
    }
}

/// The persistent zlib streams and reusable scratch buffers of one connection.
pub struct Decoders {
    zlib: Decompress,
    zrle: Decompress,
    tight: [Decompress; 4],
    scratch: Scratch,
}

impl Default for Decoders {
    fn default() -> Self {
        Self {
            zlib: Decompress::new(true),
            zrle: Decompress::new(true),
            tight: std::array::from_fn(|_| Decompress::new(true)),
            scratch: Scratch::default(),
        }
    }
}

impl Decoders {
    /// Decodes one pixel-data rectangle into `fb`. `rect` is checked first.
    pub fn decode<R: Read>(
        &mut self,
        reader: &mut WireReader<R>,
        fb: &mut Framebuffer,
        format: &PixelFormat,
        encoding: i32,
        rect: &Rect,
    ) -> Result<()> {
        fb.check(rect)?;
        let result = match encoding {
            encoding::RAW => raw(reader, fb, format, rect, &mut self.scratch.tile),
            encoding::COPY_RECT => {
                let (src_x, src_y) = (reader.u16()?, reader.u16()?);
                fb.check(&Rect::new(src_x, src_y, rect.width, rect.height))?;
                fb.copy(src_x, src_y, rect)
            }
            encoding::RRE => rre(reader, fb, format, rect),
            encoding::HEXTILE => hextile::decode(reader, fb, format, rect),
            encoding::ZLIB => {
                reader.compressed_into("Zlib", &mut self.scratch.compressed)?;
                let expected = pixel_bytes(rect, format.bytes_per_pixel());
                inflate_into(
                    &mut self.zlib,
                    &self.scratch.compressed,
                    expected,
                    &mut self.scratch.inflated,
                )?;
                if self.scratch.inflated.len() != expected {
                    return Err(VncError::protocol("Zlib rectangle size"));
                }
                put_wire_pixels(fb, format, rect, &self.scratch.inflated)
            }
            encoding::ZRLE => {
                reader.compressed_into("ZRLE", &mut self.scratch.compressed)?;
                // Raw tiles plus one subencoding byte per 64x64 tile is the most a rectangle can need.
                let tiles = usize::from(rect.width.div_ceil(64))
                    .saturating_mul(usize::from(rect.height.div_ceil(64)));
                let limit = pixel_bytes(rect, format.cpixel_len())
                    .saturating_add(tiles.saturating_mul(509));
                inflate_into(
                    &mut self.zrle,
                    &self.scratch.compressed,
                    limit,
                    &mut self.scratch.inflated,
                )?;
                zrle::decode_with_scratch(
                    &self.scratch.inflated,
                    fb,
                    format,
                    rect,
                    &mut self.scratch.tile,
                )
            }
            encoding::TIGHT => {
                tight::decode(reader, &mut self.tight, &mut self.scratch, fb, format, rect)
            }
            other => Err(VncError::protocol(format!("encoding {other} was not requested"))),
        };
        self.scratch.trim();
        result
    }
}

pub(crate) fn pixel_bytes(rect: &Rect, bytes_per_pixel: usize) -> usize {
    usize::from(rect.width).saturating_mul(usize::from(rect.height)).saturating_mul(bytes_per_pixel)
}

/// Writes wire-format pixels (`rect.width * rect.height` of them) directly
/// into `fb` without allocating an intermediate RGBA buffer.
pub(crate) fn put_wire_pixels(
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
    bytes: &[u8],
) -> Result<()> {
    if let Some(dst) = fb.contiguous_mut(rect)? {
        format.to_rgba_row(bytes, dst);
        return Ok(());
    }
    let src_stride = usize::from(rect.width).saturating_mul(format.bytes_per_pixel());
    fb.write_rows(rect, |row, dst| {
        let start = row.saturating_mul(src_stride);
        let src = bytes
            .get(start..start.saturating_add(src_stride))
            .ok_or_else(|| VncError::protocol("wire pixel row bounds"))?;
        format.to_rgba_row(src, dst);
        Ok(())
    })
}

fn raw<R: Read>(
    reader: &mut WireReader<R>,
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
    line_buf: &mut Vec<u8>,
) -> Result<()> {
    if format.is_rgbx() {
        if let Some(dst) = fb.contiguous_mut(rect)? {
            reader.exact(dst)?;
            PixelFormat::set_alpha_opaque_in_place(dst);
            return Ok(());
        }
        return fb.write_rows(rect, |_, dst| {
            reader.exact(dst)?;
            PixelFormat::set_alpha_opaque_in_place(dst);
            Ok(())
        });
    }
    let line_len = usize::from(rect.width).saturating_mul(format.bytes_per_pixel());
    if line_buf.len() < line_len {
        line_buf.resize(line_len, 0);
    }
    let line =
        line_buf.get_mut(..line_len).ok_or_else(|| VncError::protocol("raw line buffer bounds"))?;
    fb.write_rows(rect, |_, dst| {
        reader.exact(line)?;
        format.to_rgba_row(line, dst);
        Ok(())
    })
}

fn rre<R: Read>(
    reader: &mut WireReader<R>,
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
) -> Result<()> {
    let count = reader.u32()?;
    let bpp = format.bytes_per_pixel();
    let bg_raw = reader.pixel_bytes(bpp)?;
    let background = format.rgba(bg_raw.get(..bpp).unwrap_or(&[]));
    fb.fill(rect, background)?;
    for _ in 0..count {
        let fg_raw = reader.pixel_bytes(bpp)?;
        let color = format.rgba(fg_raw.get(..bpp).unwrap_or(&[]));
        let (x, y, w, h) = (reader.u16()?, reader.u16()?, reader.u16()?, reader.u16()?);
        let sub = sub_rect(rect, x, y, w, h)?;
        fb.fill(&sub, color)?;
    }
    Ok(())
}

/// A subrectangle relative to `rect`, checked to lie inside it.
pub(crate) fn sub_rect(rect: &Rect, x: u16, y: u16, w: u16, h: u16) -> Result<Rect> {
    if u32::from(x).saturating_add(u32::from(w)) > u32::from(rect.width)
        || u32::from(y).saturating_add(u32::from(h)) > u32::from(rect.height)
    {
        return Err(VncError::protocol("subrectangle outside its rectangle"));
    }
    Ok(Rect::new(rect.x.saturating_add(x), rect.y.saturating_add(y), w, h))
}

/// Reads a Cursor pseudo-encoding rectangle (pixels then a 1-bit mask).
pub fn cursor<R: Read>(
    reader: &mut WireReader<R>,
    format: &PixelFormat,
    rect: &Rect,
) -> Result<Cursor> {
    if rect.width > 256 || rect.height > 256 {
        return Err(VncError::protocol("cursor larger than 256x256"));
    }
    let pixels = reader.bytes(pixel_bytes(rect, format.bytes_per_pixel()))?;
    let width = usize::from(rect.width);
    let mask_stride = width.div_ceil(8);
    let mask = reader.bytes(mask_stride.saturating_mul(usize::from(rect.height)))?;
    let mut rgba = vec![0u8; pixel_bytes(rect, 4)];
    format.to_rgba_row(&pixels, &mut rgba);
    if width > 0 {
        let row_bytes = width.saturating_mul(4);
        for (mask_row, rgba_row) in
            mask.chunks_exact(mask_stride).zip(rgba.chunks_exact_mut(row_bytes))
        {
            let (eight_chunks, tail_bytes) = rgba_row.as_chunks_mut::<32>();
            for (&m, group) in mask_row.iter().zip(eight_chunks.iter_mut()) {
                if m == 0xFF {
                    continue;
                }
                let pixels_8 = group.as_chunks_mut::<4>().0;
                if m == 0x00 {
                    for [_, _, _, alpha] in pixels_8 {
                        *alpha = 0;
                    }
                } else {
                    for (bit, [_, _, _, alpha]) in pixels_8.iter_mut().enumerate() {
                        *alpha = if m & (0x80 >> bit) != 0 { 255 } else { 0 };
                    }
                }
            }
            if !tail_bytes.is_empty() {
                let m = mask_row
                    .get(eight_chunks.len())
                    .copied()
                    .ok_or_else(|| VncError::protocol("cursor mask bounds"))?;
                for (bit, [_, _, _, alpha]) in
                    tail_bytes.as_chunks_mut::<4>().0.iter_mut().enumerate()
                {
                    *alpha = if m & (0x80 >> bit) != 0 { 255 } else { 0 };
                }
            }
        }
    }
    Ok(Cursor {
        hotspot_x: rect.x,
        hotspot_y: rect.y,
        width: rect.width,
        height: rect.height,
        rgba,
    })
}

/// Inflates `input` on a persistent stream into `out`, producing at most
/// `limit` bytes. `out` keeps one spare byte past `limit` so the stream can
/// consume the server's sync-flush marker after the last pixel.
pub(crate) fn inflate_into(
    stream: &mut Decompress,
    input: &[u8],
    limit: usize,
    out: &mut Vec<u8>,
) -> Result<()> {
    let room = limit.saturating_add(1);
    out.clear();
    let initial = room.min(input.len().saturating_mul(4).max(1024));
    if out.capacity() < initial {
        out.reserve_exact(initial);
    }
    let start = stream.total_in();
    loop {
        if out.len() == out.capacity() {
            if out.len() >= room {
                return Err(VncError::protocol("compressed rectangle inflates past its size"));
            }
            out.reserve_exact(room.saturating_sub(out.len()).min(out.len().max(4096)));
        }
        let consumed =
            usize::try_from(stream.total_in().saturating_sub(start)).unwrap_or(usize::MAX);
        let (before_in, before_out) = (stream.total_in(), stream.total_out());
        stream
            .decompress_vec(
                input.get(consumed..).ok_or_else(|| VncError::protocol("zlib input bounds"))?,
                out,
                FlushDecompress::Sync,
            )
            .map_err(|error| VncError::protocol(format!("zlib: {error}")))?;
        if out.len() > limit {
            return Err(VncError::protocol("compressed rectangle inflates past its size"));
        }
        let consumed =
            usize::try_from(stream.total_in().saturating_sub(start)).unwrap_or(usize::MAX);
        if consumed >= input.len() && out.len() < out.capacity() {
            return Ok(());
        }
        if stream.total_in() == before_in && stream.total_out() == before_out {
            if consumed >= input.len() {
                return Ok(());
            }
            return Err(VncError::protocol("zlib stream stalled"));
        }
    }
}

/// Reads bytes from a decompressed buffer, failing past its end.
pub(crate) struct Cursor8<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Cursor8<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, at: 0 }
    }

    #[inline]
    pub fn take(&mut self, len: usize) -> Result<&'a [u8]> {
        let end = self.at.checked_add(len).filter(|&end| end <= self.bytes.len());
        let end = end.ok_or_else(|| VncError::protocol("compressed data ends early"))?;
        let slice = self
            .bytes
            .get(self.at..end)
            .ok_or_else(|| VncError::protocol("compressed data ends early"))?;
        self.at = end;
        Ok(slice)
    }

    #[inline]
    pub fn u8(&mut self) -> Result<u8> {
        let byte = self
            .bytes
            .get(self.at)
            .copied()
            .ok_or_else(|| VncError::protocol("compressed data ends early"))?;
        self.at = self.at.saturating_add(1);
        Ok(byte)
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod bench_tests;

#[cfg(test)]
mod oracle_tests;
