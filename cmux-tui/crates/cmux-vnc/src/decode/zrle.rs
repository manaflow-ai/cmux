//! ZRLE (RFC 6143 7.7.6): 64x64 tiles of CPIXELs, raw, solid, packed
//! palette, plain RLE or palette RLE, inside one zlib stream.

use super::Cursor8;
use crate::error::{Result, VncError};
use crate::framebuffer::{Framebuffer, Rect, fill_rgba_slice};
use crate::pixel::PixelFormat;

const MAX_TILE_BYTES: usize = 64 * 64 * 4;

#[cfg(test)]
pub fn decode(bytes: &[u8], fb: &mut Framebuffer, format: &PixelFormat, rect: &Rect) -> Result<()> {
    let mut tile_buf = Vec::new();
    decode_with_scratch(bytes, fb, format, rect, &mut tile_buf)
}

pub(crate) fn decode_with_scratch(
    bytes: &[u8],
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
    tile_buf: &mut Vec<u8>,
) -> Result<()> {
    let mut data = Cursor8::new(bytes);
    let cpixel = format.cpixel_len();
    if tile_buf.len() < MAX_TILE_BYTES {
        tile_buf.resize(MAX_TILE_BYTES, 0);
    }
    let mut palette16 = [[0u8; 4]; 16];
    let mut palette128 = [[0u8; 4]; 128];

    for ty in (0..rect.height).step_by(64) {
        for tx in (0..rect.width).step_by(64) {
            let tile = Rect::new(
                rect.x.saturating_add(tx),
                rect.y.saturating_add(ty),
                rect.width.saturating_sub(tx).min(64),
                rect.height.saturating_sub(ty).min(64),
            );
            let tw = usize::from(tile.width);
            let th = usize::from(tile.height);
            let pixels = tw.saturating_mul(th);
            let sub = data.u8()?;
            match sub {
                0 => {
                    let raw = data.take(pixels.saturating_mul(cpixel))?;
                    let src_stride = tw.saturating_mul(cpixel);
                    fb.write_rows(&tile, |row, dst| {
                        let start = row.saturating_mul(src_stride);
                        let src = raw
                            .get(start..start.saturating_add(src_stride))
                            .ok_or_else(|| VncError::protocol("ZRLE raw tile bounds"))?;
                        format.cpixel_to_rgba_slice(src, dst);
                        Ok(())
                    })?;
                }
                1 => {
                    fb.fill(&tile, format.cpixel_rgba(data.take(cpixel)?))?;
                }
                2 => {
                    let mut pal = [[0u8; 4]; 2];
                    read_palette_into(&mut data, format, &mut pal)?;
                    let [c0, c1] = pal;
                    let stride = tw.div_ceil(8);
                    let packed = data.take(stride.saturating_mul(th))?;
                    fb.write_rows(&tile, |row, dst| {
                        let packed_row = packed
                            .get(
                                row.saturating_mul(stride)
                                    ..row.saturating_add(1).saturating_mul(stride),
                            )
                            .ok_or_else(|| VncError::protocol("ZRLE packed palette bounds"))?;
                        unpack_1bit_row(packed_row, dst, c0, c1);
                        Ok(())
                    })?;
                }
                3 => {
                    let mut pal = [[0u8; 4]; 3];
                    read_palette_into(&mut data, format, &mut pal)?;
                    let [c0, c1, c2] = pal;
                    let stride = tw.saturating_mul(2).div_ceil(8);
                    let packed = data.take(stride.saturating_mul(th))?;
                    let tile_slice = tile_buf
                        .get_mut(..pixels.saturating_mul(4))
                        .ok_or_else(|| VncError::protocol("ZRLE tile buffer bounds"))?;
                    for (packed_row, dst_row) in packed
                        .chunks_exact(stride)
                        .zip(tile_slice.chunks_exact_mut(tw.saturating_mul(4)))
                    {
                        unpack_2bit_row_checked(packed_row, dst_row, [c0, c1, c2])?;
                    }
                    fb.put(&tile, tile_slice)?;
                }
                4 => {
                    let mut pal = [[0u8; 4]; 4];
                    read_palette_into(&mut data, format, &mut pal)?;
                    let [c0, c1, c2, c3] = pal;
                    let stride = tw.saturating_mul(2).div_ceil(8);
                    let packed = data.take(stride.saturating_mul(th))?;
                    fb.write_rows(&tile, |row, dst| {
                        let packed_row = packed
                            .get(
                                row.saturating_mul(stride)
                                    ..row.saturating_add(1).saturating_mul(stride),
                            )
                            .ok_or_else(|| VncError::protocol("ZRLE packed palette bounds"))?;
                        unpack_2bit_row_4(packed_row, dst, c0, c1, c2, c3);
                        Ok(())
                    })?;
                }
                5..=16 => {
                    let pal_size = usize::from(sub);
                    let pal_slice = palette16
                        .get_mut(..pal_size)
                        .ok_or_else(|| VncError::protocol("ZRLE palette size"))?;
                    read_palette_into(&mut data, format, pal_slice)?;
                    let stride = tw.saturating_mul(4).div_ceil(8);
                    let packed = data.take(stride.saturating_mul(th))?;
                    if pal_size == 16 {
                        fb.write_rows(&tile, |row, dst| {
                            let packed_row = packed
                                .get(
                                    row.saturating_mul(stride)
                                        ..row.saturating_add(1).saturating_mul(stride),
                                )
                                .ok_or_else(|| VncError::protocol("ZRLE packed palette bounds"))?;
                            unpack_4bit_row_16(packed_row, dst, &palette16);
                            Ok(())
                        })?;
                    } else {
                        let tile_slice = tile_buf
                            .get_mut(..pixels.saturating_mul(4))
                            .ok_or_else(|| VncError::protocol("ZRLE tile buffer bounds"))?;
                        for (packed_row, dst_row) in packed
                            .chunks_exact(stride)
                            .zip(tile_slice.chunks_exact_mut(tw.saturating_mul(4)))
                        {
                            unpack_4bit_row_checked(packed_row, dst_row, &palette16, pal_size)?;
                        }
                        fb.put(&tile, tile_slice)?;
                    }
                }
                128 => {
                    let tile_slice = tile_buf
                        .get_mut(..pixels.saturating_mul(4))
                        .ok_or_else(|| VncError::protocol("ZRLE tile buffer bounds"))?;
                    let mut pos = 0usize;
                    while pos < pixels {
                        let color = format.cpixel_rgba(data.take(cpixel)?);
                        let length = read_run_len(&mut data, pixels.saturating_sub(pos))?;
                        fill_tile_run(tile_slice, pos, length, color)?;
                        pos = pos.saturating_add(length);
                    }
                    fb.put(&tile, tile_slice)?;
                }
                130..=255 => {
                    let pal_size = usize::from(sub.saturating_sub(128));
                    let pal_slice = palette128
                        .get_mut(..pal_size)
                        .ok_or_else(|| VncError::protocol("ZRLE palette size"))?;
                    read_palette_into(&mut data, format, pal_slice)?;
                    let tile_slice = tile_buf
                        .get_mut(..pixels.saturating_mul(4))
                        .ok_or_else(|| VncError::protocol("ZRLE tile buffer bounds"))?;
                    let mut pos = 0usize;
                    while pos < pixels {
                        let index = data.u8()?;
                        let color_idx = usize::from(index & 127);
                        if color_idx >= pal_size {
                            return Err(VncError::protocol("ZRLE palette index"));
                        }
                        let color = palette128
                            .get(color_idx)
                            .copied()
                            .ok_or_else(|| VncError::protocol("ZRLE palette index"))?;
                        if index & 128 == 0 {
                            let dst = tile_slice
                                .get_mut(
                                    pos.saturating_mul(4)..pos.saturating_add(1).saturating_mul(4),
                                )
                                .ok_or_else(|| VncError::protocol("ZRLE run past its tile"))?;
                            dst.copy_from_slice(&color);
                            pos = pos.saturating_add(1);
                        } else {
                            let length = read_run_len(&mut data, pixels.saturating_sub(pos))?;
                            fill_tile_run(tile_slice, pos, length, color)?;
                            pos = pos.saturating_add(length);
                        }
                    }
                    fb.put(&tile, tile_slice)?;
                }
                other => return Err(VncError::protocol(format!("ZRLE subencoding {other}"))),
            }
        }
    }
    Ok(())
}

fn read_palette_into(
    data: &mut Cursor8<'_>,
    format: &PixelFormat,
    out: &mut [[u8; 4]],
) -> Result<()> {
    let cpixel = format.cpixel_len();
    let raw = data.take(out.len().saturating_mul(cpixel))?;
    for (src, dst) in raw.chunks_exact(cpixel).zip(out.iter_mut()) {
        *dst = format.cpixel_rgba(src);
    }
    Ok(())
}

/// Unpacks a 1-bit MSB-first packed palette row into RGBA bytes (8 pixels per
/// input byte in registers, plus tail bits when `width % 8 != 0`).
#[inline]
pub(crate) fn unpack_1bit_row(packed: &[u8], dst: &mut [u8], c0: [u8; 4], c1: [u8; 4]) {
    crate::pixel_simd::unpack_1bit_row(packed, dst, c0, c1);
}

#[inline(always)]
fn pick4(idx: u8, c0: [u8; 4], c1: [u8; 4], c2: [u8; 4], c3: [u8; 4]) -> [u8; 4] {
    match idx {
        0 => c0,
        1 => c1,
        2 => c2,
        _ => c3,
    }
}

#[inline]
fn unpack_2bit_row_4(
    packed: &[u8],
    dst: &mut [u8],
    c0: [u8; 4],
    c1: [u8; 4],
    c2: [u8; 4],
    c3: [u8; 4],
) {
    let (four_chunks, tail) = dst.as_chunks_mut::<16>();
    for (&byte, group) in packed.iter().zip(four_chunks.iter_mut()) {
        let pixels = group.as_chunks_mut::<4>().0;
        let [p0, p1, p2, p3] = pixels else {
            continue;
        };
        *p0 = pick4(byte >> 6, c0, c1, c2, c3);
        *p1 = pick4((byte >> 4) & 3, c0, c1, c2, c3);
        *p2 = pick4((byte >> 2) & 3, c0, c1, c2, c3);
        *p3 = pick4(byte & 3, c0, c1, c2, c3);
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(four_chunks.len())
    {
        for (i, px) in tail.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            let idx = (byte >> (6usize.saturating_sub(i.saturating_mul(2)))) & 3;
            *px = pick4(idx, c0, c1, c2, c3);
        }
    }
}

fn unpack_2bit_row_checked(packed: &[u8], dst: &mut [u8], pal: [[u8; 4]; 3]) -> Result<()> {
    let [c0, c1, c2] = pal;
    let pick3 = |idx: u8| -> Result<[u8; 4]> {
        match idx {
            0 => Ok(c0),
            1 => Ok(c1),
            2 => Ok(c2),
            _ => Err(VncError::protocol("ZRLE palette index")),
        }
    };
    let (four_chunks, tail) = dst.as_chunks_mut::<16>();
    for (&byte, group) in packed.iter().zip(four_chunks.iter_mut()) {
        let pixels = group.as_chunks_mut::<4>().0;
        let [p0, p1, p2, p3] = pixels else {
            continue;
        };
        *p0 = pick3(byte >> 6)?;
        *p1 = pick3((byte >> 4) & 3)?;
        *p2 = pick3((byte >> 2) & 3)?;
        *p3 = pick3(byte & 3)?;
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(four_chunks.len())
    {
        for (i, px) in tail.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            *px = pick3((byte >> (6usize.saturating_sub(i.saturating_mul(2)))) & 3)?;
        }
    }
    Ok(())
}

#[inline]
fn unpack_4bit_row_16(packed: &[u8], dst: &mut [u8], palette: &[[u8; 4]; 16]) {
    let (pair_chunks, tail) = dst.as_chunks_mut::<8>();
    for (&byte, group) in packed.iter().zip(pair_chunks.iter_mut()) {
        let pixels = group.as_chunks_mut::<4>().0;
        let [p0, p1] = pixels else {
            continue;
        };
        if let Some(&c) = palette.get(usize::from(byte >> 4)) {
            *p0 = c;
        }
        if let Some(&c) = palette.get(usize::from(byte & 0x0F)) {
            *p1 = c;
        }
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(pair_chunks.len())
        && let Some(px) = tail.as_chunks_mut::<4>().0.first_mut()
        && let Some(&c) = palette.get(usize::from(byte >> 4))
    {
        *px = c;
    }
}

fn unpack_4bit_row_checked(
    packed: &[u8],
    dst: &mut [u8],
    palette: &[[u8; 4]; 16],
    pal_size: usize,
) -> Result<()> {
    let (pair_chunks, tail) = dst.as_chunks_mut::<8>();
    for (&byte, group) in packed.iter().zip(pair_chunks.iter_mut()) {
        let hi = usize::from(byte >> 4);
        let lo = usize::from(byte & 0x0F);
        if hi >= pal_size || lo >= pal_size {
            return Err(VncError::protocol("ZRLE palette index"));
        }
        let pixels = group.as_chunks_mut::<4>().0;
        let [p0, p1] = pixels else {
            continue;
        };
        if let Some(&c) = palette.get(hi) {
            *p0 = c;
        }
        if let Some(&c) = palette.get(lo) {
            *p1 = c;
        }
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(pair_chunks.len())
    {
        let hi = usize::from(byte >> 4);
        if hi >= pal_size {
            return Err(VncError::protocol("ZRLE palette index"));
        }
        if let Some(px) = tail.as_chunks_mut::<4>().0.first_mut()
            && let Some(&c) = palette.get(hi)
        {
            *px = c;
        }
    }
    Ok(())
}

/// Reads a run length (sum of bytes until one below 255, plus 1) bounded by `max_len`.
#[inline]
fn read_run_len(data: &mut Cursor8<'_>, max_len: usize) -> Result<usize> {
    let first = data.u8()?;
    let mut length = 1usize.saturating_add(usize::from(first));
    if first == 255 {
        loop {
            if length > max_len {
                return Err(VncError::protocol("ZRLE run past its tile"));
            }
            let byte = data.u8()?;
            length = length.saturating_add(usize::from(byte));
            if byte != 255 {
                break;
            }
        }
    }
    if length > max_len {
        return Err(VncError::protocol("ZRLE run past its tile"));
    }
    Ok(length)
}

#[inline]
fn fill_tile_run(tile_slice: &mut [u8], pos: usize, length: usize, color: [u8; 4]) -> Result<()> {
    let dst = tile_slice
        .get_mut(pos.saturating_mul(4)..pos.saturating_add(length).saturating_mul(4))
        .ok_or_else(|| VncError::protocol("ZRLE run past its tile"))?;
    if length == 1 {
        dst.copy_from_slice(&color);
    } else {
        fill_rgba_slice(dst, color);
    }
    Ok(())
}
