//! Tight (lossless parts): fill, and basic compression with the copy,
//! palette and gradient filters over four zlib streams. JPEG is never
//! requested (no quality pseudo-encoding is sent), so a JPEG rectangle is a
//! protocol error.

use std::io::Read;

use flate2::Decompress;

use super::{Scratch, inflate_into, zrle};
use crate::error::{Result, VncError};
use crate::framebuffer::{Framebuffer, Rect};
use crate::pixel::{ChannelScale, PixelFormat};
use crate::wire::{MAX_COMPRESSED_BYTES, WireReader};

const FILL: u8 = 0x08;
const JPEG: u8 = 0x09;
const EXPLICIT_FILTER: u8 = 0x04;
const FILTER_COPY: u8 = 0;
const FILTER_PALETTE: u8 = 1;
const FILTER_GRADIENT: u8 = 2;
/// Data shorter than this is sent uncompressed.
const MIN_TO_COMPRESS: usize = 12;

pub(crate) fn decode<R: Read>(
    reader: &mut WireReader<R>,
    streams: &mut [Decompress; 4],
    scratch: &mut Scratch,
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
) -> Result<()> {
    let control = reader.u8()?;
    for (index, stream) in streams.iter_mut().enumerate() {
        if control & (1 << index) != 0 {
            *stream = Decompress::new(true);
        }
    }
    let kind = control >> 4;
    let tpixel = format.tpixel_len();
    if kind == FILL {
        let px = reader.pixel_bytes(tpixel)?;
        return fb.fill(rect, format.tpixel_rgba(px.get(..tpixel).unwrap_or(&[])));
    }
    if kind == JPEG {
        return Err(VncError::protocol("Tight JPEG was not requested"));
    }
    if kind > JPEG {
        return Err(VncError::protocol(format!("Tight compression {kind}")));
    }
    let stream = streams
        .get_mut(usize::from(kind & 3))
        .ok_or_else(|| VncError::protocol("Tight stream index"))?;
    let filter = if kind & EXPLICIT_FILTER != 0 { reader.u8()? } else { FILTER_COPY };
    let (width, height) = (usize::from(rect.width), usize::from(rect.height));
    match filter {
        FILTER_COPY => {
            read_data_into(
                reader,
                stream,
                width * height * tpixel,
                &mut scratch.compressed,
                &mut scratch.inflated,
            )?;
            let data = &scratch.inflated;
            if let Some(dst) = fb.contiguous_mut(rect)? {
                format.tpixel_to_rgba_slice(data, dst);
                return Ok(());
            }
            let src_stride = width * tpixel;
            fb.write_rows(rect, |row, dst| {
                let start = row * src_stride;
                let src = data
                    .get(start..start + src_stride)
                    .ok_or_else(|| VncError::protocol("Tight copy row bounds"))?;
                format.tpixel_to_rgba_slice(src, dst);
                Ok(())
            })
        }
        FILTER_PALETTE => {
            let size = usize::from(reader.u8()?) + 1;
            let mut pal_raw = [0u8; 256 * 4];
            let pal_bytes = pal_raw
                .get_mut(..size * tpixel)
                .ok_or_else(|| VncError::protocol("Tight palette bounds"))?;
            reader.exact(pal_bytes)?;
            let mut palette = [[0u8; 4]; 256];
            for (src, dst) in pal_bytes.chunks_exact(tpixel).zip(palette.iter_mut().take(size)) {
                *dst = format.tpixel_rgba(src);
            }
            if size == 2 {
                let stride = width.div_ceil(8);
                read_data_into(
                    reader,
                    stream,
                    stride * height,
                    &mut scratch.compressed,
                    &mut scratch.inflated,
                )?;
                let data = &scratch.inflated;
                let [c0, c1, ..] = palette;
                fb.write_rows(rect, |row, dst| {
                    let packed_row = data
                        .get(row * stride..(row + 1) * stride)
                        .ok_or_else(|| VncError::protocol("Tight packed palette bounds"))?;
                    zrle::unpack_1bit_row(packed_row, dst, c0, c1);
                    Ok(())
                })
            } else {
                read_data_into(
                    reader,
                    stream,
                    width * height,
                    &mut scratch.compressed,
                    &mut scratch.inflated,
                )?;
                let data = &scratch.inflated;
                // Auto-vectorized max check validates every index before mutating `fb`.
                let max_idx = data.iter().copied().fold(0u8, u8::max);
                if usize::from(max_idx) >= size {
                    return Err(VncError::protocol("Tight palette index"));
                }
                if let Some(dst) = fb.contiguous_mut(rect)? {
                    for (&index, px) in data.iter().zip(dst.as_chunks_mut::<4>().0.iter_mut()) {
                        if let Some(&color) = palette.get(usize::from(index)) {
                            *px = color;
                        }
                    }
                    return Ok(());
                }
                fb.write_rows(rect, |row, dst| {
                    let src_row = data
                        .get(row * width..(row + 1) * width)
                        .ok_or_else(|| VncError::protocol("Tight palette row bounds"))?;
                    for (&index, px) in src_row.iter().zip(dst.as_chunks_mut::<4>().0.iter_mut()) {
                        if let Some(&color) = palette.get(usize::from(index)) {
                            *px = color;
                        }
                    }
                    Ok(())
                })
            }
        }
        FILTER_GRADIENT => {
            read_data_into(
                reader,
                stream,
                width * height * tpixel,
                &mut scratch.compressed,
                &mut scratch.inflated,
            )?;
            let data = &scratch.inflated;
            if tpixel == 3 {
                gradient_rgb24(data, fb, rect, &mut scratch.gradient_above)
            } else {
                gradient_general(data, format, fb, rect)
            }
        }
        other => Err(VncError::protocol(format!("Tight filter {other}"))),
    }
}

/// Reads `len` bytes of filtered data into `out`: raw when short, else a
/// compact length and zlib data on `stream`.
fn read_data_into<R: Read>(
    reader: &mut WireReader<R>,
    stream: &mut Decompress,
    len: usize,
    compressed_buf: &mut Vec<u8>,
    out: &mut Vec<u8>,
) -> Result<()> {
    if len < MIN_TO_COMPRESS {
        return reader.read_into(out, len);
    }
    let mut compressed = 0usize;
    for shift in [0, 7, 14] {
        let byte = reader.u8()?;
        let bits = if shift == 14 { usize::from(byte) } else { usize::from(byte & 0x7F) };
        compressed |= bits << shift;
        if byte & 0x80 == 0 || shift == 14 {
            break;
        }
    }
    if compressed > MAX_COMPRESSED_BYTES {
        return Err(VncError::protocol("Tight payload too large"));
    }
    reader.read_into(compressed_buf, compressed)?;
    inflate_into(stream, compressed_buf, len, out)?;
    if out.len() != len {
        return Err(VncError::protocol("Tight rectangle size"));
    }
    Ok(())
}

/// Fast-path Tight gradient filter for 24-bit RGB TPIXELs (`tpixel == 3`):
/// unrolled R/G/B prediction in `i32` with a single in-place `above` row buffer,
/// writing directly into `fb` rows with zero intermediate RGBA allocation.
fn gradient_rgb24(
    data: &[u8],
    fb: &mut Framebuffer,
    rect: &Rect,
    above: &mut Vec<[u8; 3]>,
) -> Result<()> {
    let width = usize::from(rect.width);
    above.clear();
    above.resize(width, [0, 0, 0]);
    let src_stride = width * 3;
    fb.write_rows(rect, |row, dst| {
        let src_row = data
            .get(row * src_stride..(row + 1) * src_stride)
            .ok_or_else(|| VncError::protocol("Tight gradient row bounds"))?;
        let (mut lr, mut lg, mut lb) = (0i32, 0i32, 0i32);
        let (mut ulr, mut ulg, mut ulb) = (0i32, 0i32, 0i32);
        for ((&[sr, sg, sb], up), px) in src_row
            .as_chunks::<3>()
            .0
            .iter()
            .zip(above.iter_mut())
            .zip(dst.as_chunks_mut::<4>().0.iter_mut())
        {
            let [ur, ug, ub] = *up;
            let (ur_i, ug_i, ub_i) = (i32::from(ur), i32::from(ug), i32::from(ub));
            let pr = (lr + ur_i - ulr).clamp(0, 255) as u8;
            let pg = (lg + ug_i - ulg).clamp(0, 255) as u8;
            let pb = (lb + ub_i - ulb).clamp(0, 255) as u8;
            let r = sr.wrapping_add(pr);
            let g = sg.wrapping_add(pg);
            let b = sb.wrapping_add(pb);
            *up = [r, g, b];
            *px = [r, g, b, 255];
            (lr, lg, lb) = (i32::from(r), i32::from(g), i32::from(b));
            (ulr, ulg, ulb) = (ur_i, ug_i, ub_i);
        }
        Ok(())
    })
}

/// General Tight gradient filter for non-24-bit pixel formats.
fn gradient_general(
    data: &[u8],
    format: &PixelFormat,
    fb: &mut Framebuffer,
    rect: &Rect,
) -> Result<()> {
    let width = usize::from(rect.width);
    let tpixel = format.tpixel_len();
    let src_stride = width * tpixel;
    let (rs, gs, bs) = (format.red_shift, format.green_shift, format.blue_shift);
    let (rm, gm, bm) =
        (u32::from(format.red_max), u32::from(format.green_max), u32::from(format.blue_max));
    let (rm_i, gm_i, bm_i) = (i64::from(rm), i64::from(gm), i64::from(bm));
    let r_scale = ChannelScale::from_max(format.red_max);
    let g_scale = ChannelScale::from_max(format.green_max);
    let b_scale = ChannelScale::from_max(format.blue_max);
    let mut above = vec![[0u32; 3]; width];
    fb.write_rows(rect, |row, dst| {
        let src_row = data
            .get(row * src_stride..(row + 1) * src_stride)
            .ok_or_else(|| VncError::protocol("Tight gradient row bounds"))?;
        let (mut lr, mut lg, mut lb) = (0i64, 0i64, 0i64);
        let (mut ulr, mut ulg, mut ulb) = (0i64, 0i64, 0i64);
        for ((pixel, up), px) in src_row
            .chunks_exact(tpixel)
            .zip(above.iter_mut())
            .zip(dst.as_chunks_mut::<4>().0.iter_mut())
        {
            let value = wire_value(format, pixel);
            let sr = (value >> rs) & rm;
            let sg = (value >> gs) & gm;
            let sb = (value >> bs) & bm;
            let [ur, ug, ub] = *up;
            let (ur_i, ug_i, ub_i) = (i64::from(ur), i64::from(ug), i64::from(ub));
            let pr = (lr + ur_i - ulr).clamp(0, rm_i) as u32;
            let pg = (lg + ug_i - ulg).clamp(0, gm_i) as u32;
            let pb = (lb + ub_i - ulb).clamp(0, bm_i) as u32;
            let r = (sr + pr) & rm;
            let g = (sg + pg) & gm;
            let b = (sb + pb) & bm;
            *up = [r, g, b];
            *px = [r_scale.apply(r), g_scale.apply(g), b_scale.apply(b), 255];
            (lr, lg, lb) = (i64::from(r), i64::from(g), i64::from(b));
            (ulr, ulg, ulb) = (ur_i, ug_i, ub_i);
        }
        Ok(())
    })
}

fn wire_value(format: &PixelFormat, bytes: &[u8]) -> u32 {
    match (bytes, format.big_endian) {
        ([a], _) => u32::from(*a),
        ([a, b], false) => u32::from(u16::from_le_bytes([*a, *b])),
        ([a, b], true) => u32::from(u16::from_be_bytes([*a, *b])),
        ([a, b, c, d], false) => u32::from_le_bytes([*a, *b, *c, *d]),
        ([a, b, c, d], true) => u32::from_be_bytes([*a, *b, *c, *d]),
        _ => 0,
    }
}
