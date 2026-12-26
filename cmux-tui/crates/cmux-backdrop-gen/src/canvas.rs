//! A linear-light RGB canvas and the colour math every layer shares.

/// A colour in linear light, each channel 0...1 (a glow may go past 1 until the final encode).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rgb {
    pub r: f32,
    pub g: f32,
    pub b: f32,
}

impl Rgb {
    pub const WHITE: Rgb = Rgb { r: 1.0, g: 1.0, b: 1.0 };

    pub const fn new(r: f32, g: f32, b: f32) -> Self {
        Rgb { r, g, b }
    }

    /// An sRGB `0xRRGGBB` colour, converted to linear light.
    pub fn hex(rgb: u32) -> Self {
        let channel = |shift: u32| srgb_to_linear(((rgb >> shift) & 0xFF) as f32 / 255.0);
        Rgb::new(channel(16), channel(8), channel(0))
    }

    #[inline]
    pub fn mix(self, other: Rgb, t: f32) -> Rgb {
        Rgb::new(lerp(self.r, other.r, t), lerp(self.g, other.g, t), lerp(self.b, other.b, t))
    }

    #[inline]
    pub fn scale(self, k: f32) -> Rgb {
        Rgb::new(self.r * k, self.g * k, self.b * k)
    }

    #[inline]
    pub fn plus(self, other: Rgb) -> Rgb {
        Rgb::new(self.r + other.r, self.g + other.g, self.b + other.b)
    }

    #[inline]
    pub fn times(self, other: Rgb) -> Rgb {
        Rgb::new(self.r * other.r, self.g * other.g, self.b * other.b)
    }

    /// Screen blend of `light` at strength `t`: brightens without ever passing white.
    #[inline]
    pub fn screen(self, light: Rgb, t: f32) -> Rgb {
        let s = |a: f32, b: f32| 1.0 - (1.0 - a.min(1.0)) * (1.0 - (b * t).min(1.0));
        Rgb::new(s(self.r, light.r), s(self.g, light.g), s(self.b, light.b))
    }

    #[inline]
    pub fn luminance(self) -> f32 {
        0.2126 * self.r + 0.7152 * self.g + 0.0722 * self.b
    }
}

#[inline]
pub fn lerp(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t
}

#[inline]
pub fn smoothstep(edge0: f32, edge1: f32, x: f32) -> f32 {
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

pub fn srgb_to_linear(c: f32) -> f32 {
    if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
}

#[inline]
pub fn linear_to_srgb(c: f32) -> f32 {
    let c = c.clamp(0.0, 1.0);
    if c <= 0.003_130_8 { c * 12.92 } else { 1.055 * c.powf(1.0 / 2.4) - 0.055 }
}

/// A gradient through `stops` (position 0...1, colour), positions ascending.
pub fn gradient(stops: &[(f32, Rgb)], t: f32) -> Rgb {
    let mut previous: Option<(f32, Rgb)> = None;
    for &(at, color) in stops {
        if t <= at {
            return match previous {
                Some((from, before)) if at > from => {
                    before.mix(color, smoothstep(0.0, 1.0, (t - from) / (at - from)))
                }
                _ => color,
            };
        }
        previous = Some((at, color));
    }
    previous.map_or(Rgb::default(), |(_, color)| color)
}

/// The picture being built: `width` × `height` linear-light pixels, rows top to bottom.
#[derive(Clone, Debug, PartialEq)]
pub struct Canvas {
    pub width: usize,
    pub height: usize,
    pixels: Vec<Rgb>,
}

impl Canvas {
    /// A black canvas; a zero side is taken as one pixel.
    pub fn new(width: usize, height: usize) -> Self {
        let (width, height) = (width.max(1), height.max(1));
        Canvas { width, height, pixels: vec![Rgb::default(); width.saturating_mul(height)] }
    }

    /// The short side in pixels: the unit every layer measures in, so a picture keeps its
    /// composition at any size.
    pub fn unit(&self) -> f32 {
        self.width.min(self.height) as f32
    }

    /// The pixel at (x, y), clamped to the edges.
    pub fn at(&self, x: usize, y: usize) -> Rgb {
        let x = x.min(self.width.saturating_sub(1));
        let y = y.min(self.height.saturating_sub(1));
        self.pixels.get(y.saturating_mul(self.width).saturating_add(x)).copied().unwrap_or_default()
    }

    /// Bilinear sample at pixel coordinates (centres at +0.5), clamped to the edges.
    #[inline]
    pub fn sample(&self, x: f32, y: f32) -> Rgb {
        let max_x = self.width.saturating_sub(1);
        let max_y = self.height.saturating_sub(1);
        let fx = (x - 0.5).clamp(0.0, max_x as f32);
        let fy = (y - 0.5).clamp(0.0, max_y as f32);
        let fxf = fx.floor();
        let fyf = fy.floor();
        let (x0, y0) = (fxf as usize, fyf as usize);
        let (x1, y1) = ((x0 + 1).min(max_x), (y0 + 1).min(max_y));
        let (tx, ty) = (fx - fxf, fy - fyf);
        let row0 = y0.saturating_mul(self.width);
        let row1 = y1.saturating_mul(self.width);
        let p00 = self.pixels.get(row0.saturating_add(x0)).copied().unwrap_or_default();
        let p10 = self.pixels.get(row0.saturating_add(x1)).copied().unwrap_or_default();
        let p01 = self.pixels.get(row1.saturating_add(x0)).copied().unwrap_or_default();
        let p11 = self.pixels.get(row1.saturating_add(x1)).copied().unwrap_or_default();
        p00.mix(p10, tx).mix(p01.mix(p11, tx), ty)
    }

    /// Repaints every pixel: `f(x, y, current)` with x, y at the pixel's centre.
    pub fn shade(&mut self, f: impl Fn(f32, f32, Rgb) -> Rgb) {
        let (width, height) = (self.width, self.height);
        self.shade_rect(0, 0, width, height, f);
    }

    /// Repaints the pixels in columns `x0..x1`, rows `y0..y1` (clamped to the canvas).
    pub fn shade_rect(
        &mut self,
        x0: usize,
        y0: usize,
        x1: usize,
        y1: usize,
        f: impl Fn(f32, f32, Rgb) -> Rgb,
    ) {
        let (x1, y1) = (x1.min(self.width), y1.min(self.height));
        if x0 >= x1 || y0 >= y1 {
            return;
        }
        for (dy, row) in self.pixels.chunks_exact_mut(self.width).skip(y0).take(y1 - y0).enumerate()
        {
            let y = (y0 + dy) as f32 + 0.5;
            if let Some(span) = row.get_mut(x0..x1) {
                for (dx, pixel) in span.iter_mut().enumerate() {
                    *pixel = f((x0 + dx) as f32 + 0.5, y, *pixel);
                }
            }
        }
    }

    /// Parallel row-wise shader over columns `x0..x1`, rows `y0..y1`, invoking
    /// `f(y_idx, x_start, row_slice)` for each row. Dispatches across available CPU
    /// cores when the rectangle is large enough to amortize thread wake-up.
    pub(crate) fn shade_rows_par<F>(&mut self, x0: usize, y0: usize, x1: usize, y1: usize, f: F)
    where
        F: Fn(usize, usize, &mut [Rgb]) + Sync,
    {
        let width = self.width;
        let (x1, y1) = (x1.min(width), y1.min(self.height));
        if x0 >= x1 || y0 >= y1 {
            return;
        }
        let rows = y1 - y0;
        let area = rows.saturating_mul(x1 - x0);
        let workers = if area >= 8_192 && rows >= 4 {
            std::thread::available_parallelism().map_or(1, usize::from).min(rows)
        } else {
            1
        };
        let Some(slice) = self.pixels.get_mut(y0.saturating_mul(width)..y1.saturating_mul(width))
        else {
            return;
        };
        if workers <= 1 {
            for (dy, row) in slice.chunks_exact_mut(width).enumerate() {
                if let Some(span) = row.get_mut(x0..x1) {
                    f(y0 + dy, x0, span);
                }
            }
            return;
        }
        let band_rows = rows.div_ceil(workers);
        let band_elems = band_rows.saturating_mul(width);
        let f_ref = &f;
        std::thread::scope(|scope| {
            for (band_idx, band) in slice.chunks_mut(band_elems).enumerate() {
                let start_y = y0 + band_idx * band_rows;
                scope.spawn(move || {
                    for (dy, row) in band.chunks_exact_mut(width).enumerate() {
                        if let Some(span) = row.get_mut(x0..x1) {
                            f_ref(start_y + dy, x0, span);
                        }
                    }
                });
            }
        });
    }

    /// Direct mutable slice for row `y` (used by sparse cell-based passes such as `stars`).
    #[inline]
    pub(crate) fn row_mut(&mut self, y: usize) -> Option<&mut [Rgb]> {
        let start = y.checked_mul(self.width)?;
        self.pixels.get_mut(start..start.checked_add(self.width)?)
    }

    /// The pixels as 8-bit sRGB, rows top to bottom, with a seeded half-step dither so the
    /// long soft gradients never band.
    pub fn to_srgb8(&self, seed: u64) -> Vec<u8> {
        let width = self.width;
        let height = self.height;
        let mut out = vec![0u8; self.pixels.len().saturating_mul(3)];
        let workers = if self.pixels.len() >= 8_192 && height >= 4 {
            std::thread::available_parallelism().map_or(1, usize::from).min(height)
        } else {
            1
        };
        let encode_band = |start_y: usize, src_band: &[Rgb], dst_band: &mut [u8]| {
            let dither_seed = seed ^ 0x9E37;
            for (dy, (src_row, dst_row)) in src_band
                .chunks_exact(width)
                .zip(dst_band.chunks_exact_mut(width.saturating_mul(3)))
                .enumerate()
            {
                let y = (start_y + dy) as i32;
                for (x, (pixel, dst_px)) in
                    src_row.iter().zip(dst_row.chunks_exact_mut(3)).enumerate()
                {
                    let xi = x as i32;
                    let n = crate::noise::hash2(xi, y, seed);
                    if let [r_out, g_out, b_out] = dst_px {
                        let d0 = crate::noise::hash2(xi, y, dither_seed) + n - 1.0;
                        let d1 = crate::noise::hash2(xi ^ 7919, y, dither_seed) + n - 1.0;
                        let d2 = crate::noise::hash2(xi ^ (2 * 7919), y, dither_seed) + n - 1.0;
                        *r_out = (linear_to_srgb(pixel.r) * 255.0 + 0.5 + d0 * 0.5)
                            .clamp(0.0, 255.0) as u8;
                        *g_out = (linear_to_srgb(pixel.g) * 255.0 + 0.5 + d1 * 0.5)
                            .clamp(0.0, 255.0) as u8;
                        *b_out = (linear_to_srgb(pixel.b) * 255.0 + 0.5 + d2 * 0.5)
                            .clamp(0.0, 255.0) as u8;
                    }
                }
            }
        };
        if workers <= 1 {
            encode_band(0, &self.pixels, &mut out);
            return out;
        }
        let band_rows = height.div_ceil(workers);
        let src_elems = band_rows.saturating_mul(width);
        let dst_elems = src_elems.saturating_mul(3);
        std::thread::scope(|scope| {
            for (band_idx, (src_band, dst_band)) in
                self.pixels.chunks(src_elems).zip(out.chunks_mut(dst_elems)).enumerate()
            {
                let start_y = band_idx * band_rows;
                scope.spawn(move || encode_band(start_y, src_band, dst_band));
            }
        });
        out
    }
}
