//! The client's copy of the remote screen, RGBA, row-major.

use crate::error::{Result, VncError};

/// Largest framebuffer side this client accepts (a hostile size would
/// otherwise allocate without bound).
pub const MAX_SIDE: u16 = 16384;

/// A rectangle in framebuffer pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rect {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

impl Rect {
    pub fn new(x: u16, y: u16, width: u16, height: u16) -> Self {
        Self { x, y, width, height }
    }

    pub fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0
    }

    /// The smallest rectangle that holds both.
    pub fn union(&self, other: &Rect) -> Rect {
        if self.is_empty() {
            return *other;
        }
        if other.is_empty() {
            return *self;
        }
        let x0 = self.x.min(other.x);
        let y0 = self.y.min(other.y);
        let x1 = u32::from(self.x)
            .saturating_add(u32::from(self.width))
            .max(u32::from(other.x).saturating_add(u32::from(other.width)));
        let y1 = u32::from(self.y)
            .saturating_add(u32::from(self.height))
            .max(u32::from(other.y).saturating_add(u32::from(other.height)));
        Rect::new(
            x0,
            y0,
            u16::try_from(x1.saturating_sub(u32::from(x0))).unwrap_or(u16::MAX),
            u16::try_from(y1.saturating_sub(u32::from(y0))).unwrap_or(u16::MAX),
        )
    }
}

/// Fills an RGBA byte slice (length a multiple of 4) with a single color using
/// 32-byte (8-pixel) stores that auto-vectorize to wide SIMD stores.
#[inline]
pub(crate) fn fill_rgba_slice(dst: &mut [u8], rgba: [u8; 4]) {
    crate::pixel_simd::fill_rgba_slice(dst, rgba);
}

/// RGBA pixels of the remote screen.
#[derive(Debug, Clone)]
pub struct Framebuffer {
    width: u16,
    height: u16,
    pixels: Vec<u8>,
}

impl Framebuffer {
    pub fn new(width: u16, height: u16) -> Result<Self> {
        check_size(width, height)?;
        Ok(Self {
            width,
            height,
            pixels: black(usize::from(width).saturating_mul(usize::from(height))),
        })
    }

    pub fn width(&self) -> u16 {
        self.width
    }

    pub fn height(&self) -> u16 {
        self.height
    }

    /// RGBA bytes, `width * height * 4`.
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    /// Resizes to a new size, black (servers repaint after a resize).
    pub fn resize(&mut self, width: u16, height: u16) -> Result<()> {
        check_size(width, height)?;
        self.width = width;
        self.height = height;
        let byte_len = usize::from(width).saturating_mul(usize::from(height)).saturating_mul(4);
        self.pixels.resize(byte_len, 0);
        fill_rgba_slice(&mut self.pixels, [0, 0, 0, 255]);
        Ok(())
    }

    /// Fails unless `rect` is nonempty and lies inside the framebuffer.
    pub fn check(&self, rect: &Rect) -> Result<()> {
        if rect.is_empty() {
            return Err(VncError::protocol("empty pixel rectangle"));
        }
        let fits = u32::from(rect.x).saturating_add(u32::from(rect.width)) <= u32::from(self.width)
            && u32::from(rect.y).saturating_add(u32::from(rect.height)) <= u32::from(self.height);
        if fits {
            Ok(())
        } else {
            Err(VncError::protocol(format!(
                "rectangle {rect:?} outside the {}x{} framebuffer",
                self.width, self.height
            )))
        }
    }

    fn offset(&self, x: u16, y: u16) -> usize {
        usize::from(y)
            .saturating_mul(usize::from(self.width))
            .saturating_add(usize::from(x))
            .saturating_mul(4)
    }

    /// Returns a single contiguous mutable RGBA slice when `rect` spans the
    /// full framebuffer width, after checking bounds.
    pub(crate) fn contiguous_mut(&mut self, rect: &Rect) -> Result<Option<&mut [u8]>> {
        self.check(rect)?;
        if rect.width != self.width {
            return Ok(None);
        }
        let start = self.offset(0, rect.y);
        let len =
            usize::from(rect.width).saturating_mul(usize::from(rect.height)).saturating_mul(4);
        let slice = self
            .pixels
            .get_mut(start..start.saturating_add(len))
            .ok_or_else(|| VncError::protocol("framebuffer write bounds"))?;
        Ok(Some(slice))
    }

    /// Invokes `f(row_index, dst_row)` for every row of `rect`, checking
    /// bounds once up front.
    pub(crate) fn write_rows<F>(&mut self, rect: &Rect, mut f: F) -> Result<()>
    where
        F: FnMut(usize, &mut [u8]) -> Result<()>,
    {
        self.check(rect)?;
        let fb_stride = usize::from(self.width).saturating_mul(4);
        let rect_stride = usize::from(rect.width).saturating_mul(4);
        let height = usize::from(rect.height);
        let start = self.offset(rect.x, rect.y);
        let span = height.saturating_sub(1).saturating_mul(fb_stride).saturating_add(rect_stride);
        let region = self
            .pixels
            .get_mut(start..start.saturating_add(span))
            .ok_or_else(|| VncError::protocol("framebuffer write bounds"))?;
        for (row, fb_row) in region.chunks_mut(fb_stride).take(height).enumerate() {
            let line = fb_row
                .get_mut(..rect_stride)
                .ok_or_else(|| VncError::protocol("framebuffer write bounds"))?;
            f(row, line)?;
        }
        Ok(())
    }

    /// Fills `rect` with one color.
    pub fn fill(&mut self, rect: &Rect, rgba: [u8; 4]) -> Result<()> {
        if rect.is_empty() {
            return Ok(());
        }
        if let Some(slice) = self.contiguous_mut(rect)? {
            fill_rgba_slice(slice, rgba);
            return Ok(());
        }
        self.write_rows(rect, |_, line| {
            fill_rgba_slice(line, rgba);
            Ok(())
        })
    }

    /// Writes RGBA rows (`rect.width * 4` bytes each) into `rect`.
    pub fn put(&mut self, rect: &Rect, rgba: &[u8]) -> Result<()> {
        self.check(rect)?;
        let stride = usize::from(rect.width).saturating_mul(4);
        if rgba.len() != stride.saturating_mul(usize::from(rect.height)) {
            return Err(VncError::protocol("framebuffer pixel count"));
        }
        if let Some(slice) = self.contiguous_mut(rect)? {
            slice.copy_from_slice(rgba);
            return Ok(());
        }
        let fb_stride = usize::from(self.width).saturating_mul(4);
        let height = usize::from(rect.height);
        let start = self.offset(rect.x, rect.y);
        let span = height.saturating_sub(1).saturating_mul(fb_stride).saturating_add(stride);
        let region = self
            .pixels
            .get_mut(start..start.saturating_add(span))
            .ok_or_else(|| VncError::protocol("framebuffer write bounds"))?;
        for (src_line, fb_row) in rgba.chunks_exact(stride).zip(region.chunks_mut(fb_stride)) {
            let dst_line = fb_row
                .get_mut(..stride)
                .ok_or_else(|| VncError::protocol("framebuffer write bounds"))?;
            dst_line.copy_from_slice(src_line);
        }
        Ok(())
    }

    /// Copies the `rect`-sized area at (`src_x`, `src_y`) to `rect`; both
    /// checked before copying. Overlap is handled in place (scrolling moves
    /// overlap) with zero allocations.
    pub fn copy(&mut self, src_x: u16, src_y: u16, rect: &Rect) -> Result<()> {
        self.check(rect)?;
        self.check(&Rect::new(src_x, src_y, rect.width, rect.height))?;
        if src_x == rect.x && src_y == rect.y {
            return Ok(());
        }
        let fb_stride = usize::from(self.width).saturating_mul(4);
        let stride = usize::from(rect.width).saturating_mul(4);
        if rect.width == self.width {
            let src_start = self.offset(0, src_y);
            let dst_start = self.offset(0, rect.y);
            let len = usize::from(rect.height).saturating_mul(fb_stride);
            self.pixels.copy_within(src_start..src_start.saturating_add(len), dst_start);
            return Ok(());
        }
        let src_base = self.offset(src_x, src_y);
        let dst_base = self.offset(rect.x, rect.y);
        if rect.y <= src_y {
            for row in 0..usize::from(rect.height) {
                let s = src_base.saturating_add(row.saturating_mul(fb_stride));
                let d = dst_base.saturating_add(row.saturating_mul(fb_stride));
                self.pixels.copy_within(s..s.saturating_add(stride), d);
            }
        } else {
            for row in (0..usize::from(rect.height)).rev() {
                let s = src_base.saturating_add(row.saturating_mul(fb_stride));
                let d = dst_base.saturating_add(row.saturating_mul(fb_stride));
                self.pixels.copy_within(s..s.saturating_add(stride), d);
            }
        }
        Ok(())
    }
}

fn check_size(width: u16, height: u16) -> Result<()> {
    if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE {
        return Err(VncError::protocol(format!("framebuffer of {width}x{height}")));
    }
    Ok(())
}

fn black(pixels: usize) -> Vec<u8> {
    let mut buf = vec![0; pixels.saturating_mul(4)];
    fill_rgba_slice(&mut buf, [0, 0, 0, 255]);
    buf
}

#[cfg(test)]
#[path = "framebuffer_tests.rs"]
mod tests;
