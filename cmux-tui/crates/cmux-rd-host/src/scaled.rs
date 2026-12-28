//! The bench viewer's half of cap `video.scaled` (the resolution ladder, design D5): the host
//! may encode a picture smaller than the stream, and a viewer shows it scaled up to the
//! stream's size. The bench reads the marker, the quality region and the snapshot in stream
//! pixels, from the picture scaled up the way a viewer shows it (bilinear), so a run with the
//! ladder measures what a person sees, not the smaller picture.

/// Maps stream pixels onto one decoded picture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Scale {
    picture: (usize, usize),
    stream: (usize, usize),
}

#[derive(Clone, Copy)]
struct AxisTap {
    i0: usize,
    i1: usize,
    f: f64,
    inv_f: f64,
}

impl Scale {
    /// A picture of `picture` pixels shown at `stream` pixels.
    pub fn new(picture: (usize, usize), stream: (usize, usize)) -> Self {
        Self { picture, stream }
    }

    /// The picture is the full stream: read it directly.
    pub fn is_identity(&self) -> bool {
        self.picture == self.stream
    }

    /// The picture coordinate under the centre of stream pixel `i` along one axis.
    #[inline]
    fn source(i: usize, picture: usize, stream: usize) -> f64 {
        let at = (i as f64 + 0.5) * picture as f64 / stream.max(1) as f64 - 0.5;
        at.clamp(0.0, picture.saturating_sub(1) as f64)
    }

    #[inline]
    fn tap(i: usize, picture: usize, stream: usize) -> AxisTap {
        let s = Self::source(i, picture, stream);
        let i0 = s.floor() as usize;
        let i1 = (i0 + 1).min(picture.saturating_sub(1));
        let f = s - i0 as f64;
        AxisTap { i0, i1, f, inv_f: 1.0 - f }
    }

    /// The value at stream pixel (`x`, `y`) of a plane of `channels` interleaved bytes per
    /// pixel, `stride` bytes per row; `None` outside the plane.
    fn at(
        &self,
        plane: &[u8],
        stride: usize,
        channels: usize,
        x: usize,
        y: usize,
        c: usize,
    ) -> Option<u8> {
        let xt = Self::tap(x, self.picture.0, self.stream.0);
        let yt = Self::tap(y, self.picture.1, self.stream.1);
        let row0 = yt.i0 * stride;
        let row1 = yt.i1 * stride;
        let x0 = xt.i0 * channels + c;
        let x1 = xt.i1 * channels + c;
        let p00 = f64::from(*plane.get(row0 + x0)?);
        let p10 = f64::from(*plane.get(row0 + x1)?);
        let p01 = f64::from(*plane.get(row1 + x0)?);
        let p11 = f64::from(*plane.get(row1 + x1)?);
        let top = p00 * xt.inv_f + p10 * xt.f;
        let bottom = p01 * xt.inv_f + p11 * xt.f;
        Some((top * yt.inv_f + bottom * yt.f).round() as u8)
    }

    /// One luma sample at stream pixel (`x`, `y`).
    pub fn luma(&self, plane: &[u8], stride: usize, x: usize, y: usize) -> Option<u8> {
        self.at(plane, stride, 1, x, y, 0)
    }

    /// The luma of the stream rectangle (`x`, `y`, `width`, `height`), row by row.
    pub fn luma_rect(
        &self,
        plane: &[u8],
        stride: usize,
        (x, y, width, height): (usize, usize, usize, usize),
    ) -> Option<Vec<u8>> {
        if x.saturating_add(width) > self.stream.0 || y.saturating_add(height) > self.stream.1 {
            return None;
        }
        let mut out = Vec::with_capacity(width.saturating_mul(height));
        if width == 0 || height == 0 {
            return Some(out);
        }
        if self.is_identity() {
            for row in y..y + height {
                let start = row.checked_mul(stride)?.checked_add(x)?;
                let end = start.checked_add(width)?;
                out.extend_from_slice(plane.get(start..end)?);
            }
            return Some(out);
        }
        let x_taps: Vec<AxisTap> =
            (x..x + width).map(|col| Self::tap(col, self.picture.0, self.stream.0)).collect();
        for row in y..y + height {
            let yt = Self::tap(row, self.picture.1, self.stream.1);
            let row0 = plane.get(yt.i0.checked_mul(stride)?..)?;
            let row1 = plane.get(yt.i1.checked_mul(stride)?..)?;
            for xt in &x_taps {
                let top =
                    f64::from(*row0.get(xt.i0)?) * xt.inv_f + f64::from(*row0.get(xt.i1)?) * xt.f;
                let bottom =
                    f64::from(*row1.get(xt.i0)?) * xt.inv_f + f64::from(*row1.get(xt.i1)?) * xt.f;
                out.push((top * yt.inv_f + bottom * yt.f).round() as u8);
            }
        }
        Some(out)
    }

    /// A packed RGB picture scaled up to the stream: (width, height, pixels).
    pub fn rgb(&self, rgb: &[u8]) -> (usize, usize, Vec<u8>) {
        let (w, h) = self.stream;
        let total = w.saturating_mul(h).saturating_mul(3);
        if total == 0 {
            return (w, h, Vec::new());
        }
        let stride = self.picture.0.saturating_mul(3);
        if self.is_identity() && rgb.len() >= total {
            return (w, h, rgb.get(..total).unwrap_or(&[]).to_vec());
        }
        // Precompute horizontal taps once instead of recomputing per row and per RGB channel.
        let x_taps: Vec<(usize, usize, f64, f64)> = (0..w)
            .map(|x| {
                let xt = Self::tap(x, self.picture.0, w);
                (xt.i0.saturating_mul(3), xt.i1.saturating_mul(3), xt.f, xt.inv_f)
            })
            .collect();
        let mut out = vec![0u8; total];
        for y in 0..h {
            let yt = Self::tap(y, self.picture.1, h);
            let Some(dst_row) = out.get_mut(y * w * 3..(y + 1) * w * 3) else { break };
            let r0 = rgb.get(yt.i0.saturating_mul(stride)..);
            let r1 = rgb.get(yt.i1.saturating_mul(stride)..);
            let (Some(row0), Some(row1)) = (r0, r1) else { continue };
            for (dst_px, &(x0, x1, fx, inv_fx)) in dst_row.chunks_exact_mut(3).zip(&x_taps) {
                if let (Some(p00), Some(p10), Some(p01), Some(p11)) = (
                    row0.get(x0..x0 + 3),
                    row0.get(x1..x1 + 3),
                    row1.get(x0..x0 + 3),
                    row1.get(x1..x1 + 3),
                ) {
                    for ((out_c, (&a00, &a10)), (&a01, &a11)) in
                        dst_px.iter_mut().zip(p00.iter().zip(p10)).zip(p01.iter().zip(p11))
                    {
                        let top = f64::from(a00) * inv_fx + f64::from(a10) * fx;
                        let bottom = f64::from(a01) * inv_fx + f64::from(a11) * fx;
                        *out_c = (top * yt.inv_f + bottom * yt.f).round() as u8;
                    }
                }
            }
        }
        (w, h, out)
    }
}

#[cfg(test)]
#[path = "scaled_tests.rs"]
mod tests;
