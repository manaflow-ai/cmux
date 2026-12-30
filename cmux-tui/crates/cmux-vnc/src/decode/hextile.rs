//! Hextile (RFC 6143 7.7.4): 16x16 tiles, each raw or a background plus
//! colored subrectangles.

use std::io::Read;

use crate::error::{Result, VncError};
use crate::framebuffer::{Framebuffer, Rect};
use crate::pixel::PixelFormat;
use crate::wire::WireReader;

const RAW: u8 = 1;
const BACKGROUND: u8 = 2;
const FOREGROUND: u8 = 4;
const ANY_SUBRECTS: u8 = 8;
const SUBRECTS_COLORED: u8 = 16;

pub fn decode<R: Read>(
    reader: &mut WireReader<R>,
    fb: &mut Framebuffer,
    format: &PixelFormat,
    rect: &Rect,
) -> Result<()> {
    let bpp = format.bytes_per_pixel();
    let mut background = [0, 0, 0, 255];
    let mut foreground = [0, 0, 0, 255];
    let mut raw_buf = [0u8; 16 * 16 * 4];
    for ty in (0..rect.height).step_by(16) {
        for tx in (0..rect.width).step_by(16) {
            let tile = Rect::new(
                rect.x.saturating_add(tx),
                rect.y.saturating_add(ty),
                rect.width.saturating_sub(tx).min(16),
                rect.height.saturating_sub(ty).min(16),
            );
            let flags = reader.u8()?;
            if flags & RAW != 0 {
                let raw_len = super::pixel_bytes(&tile, bpp);
                let raw_slice = raw_buf
                    .get_mut(..raw_len)
                    .ok_or_else(|| VncError::protocol("hextile raw tile bounds"))?;
                reader.exact(raw_slice)?;
                super::put_wire_pixels(fb, format, &tile, raw_slice)?;
                continue;
            }
            if flags & BACKGROUND != 0 {
                let px = reader.pixel_bytes(bpp)?;
                background = format.rgba(px.get(..bpp).unwrap_or(&[]));
            }
            fb.fill(&tile, background)?;
            if flags & FOREGROUND != 0 {
                let px = reader.pixel_bytes(bpp)?;
                foreground = format.rgba(px.get(..bpp).unwrap_or(&[]));
            }
            if flags & ANY_SUBRECTS == 0 {
                continue;
            }
            let count = reader.u8()?;
            let colored = flags & SUBRECTS_COLORED != 0;
            for _ in 0..count {
                let color = if colored {
                    let px = reader.pixel_bytes(bpp)?;
                    format.rgba(px.get(..bpp).unwrap_or(&[]))
                } else {
                    foreground
                };
                let mut xywh = [0u8; 2];
                reader.exact(&mut xywh)?;
                let [xy, wh] = xywh;
                let sub = super::sub_rect(
                    &tile,
                    u16::from(xy >> 4),
                    u16::from(xy & 15),
                    u16::from(wh >> 4).saturating_add(1),
                    u16::from(wh & 15).saturating_add(1),
                )?;
                fb.fill(&sub, color)?;
            }
        }
    }
    Ok(())
}
