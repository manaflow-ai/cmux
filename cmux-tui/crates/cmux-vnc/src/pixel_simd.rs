//! SIMD-accelerated pixel format conversions, framebuffer fills, 1-bit palette
//! unpacking, and Tight RGB24 gradient reconstruction (AVX2/SSSE3/SSE2 on
//! `x86_64`, NEON on `aarch64`, scalar fallback elsewhere).

const ALPHA_MASK: u32 = u32::from_ne_bytes([0, 0, 0, 255]);

/// Copies 4-byte RGBX pixels to RGBA (forcing alpha to 255).
#[inline]
pub(crate) fn rgbx_to_rgba(src: &[[u8; 4]], dst: &mut [[u8; 4]]) {
    let n = src.len().min(dst.len());
    let (Some(src), Some(dst)) = (src.get(..n), dst.get_mut(..n)) else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        if n >= 8 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { rgbx_to_rgba_avx2(src, dst) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 4 {
            // SAFETY: NEON is mandatory on aarch64.
            unsafe { rgbx_to_rgba_neon(src, dst) };
            return;
        }
    }
    for (&s, d) in src.iter().zip(dst.iter_mut()) {
        *d = (u32::from_ne_bytes(s) | ALPHA_MASK).to_ne_bytes();
    }
}

/// Forces every pixel's alpha channel to 255 in place.
#[cfg(feature = "client")]
#[inline]
pub(crate) fn set_alpha_opaque_in_place(rgba: &mut [u8]) {
    let pixels = rgba.as_chunks_mut::<4>().0;
    #[cfg(target_arch = "x86_64")]
    {
        if pixels.len() >= 8 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { set_alpha_opaque_avx2(pixels) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if pixels.len() >= 4 {
            // SAFETY: NEON is mandatory on aarch64.
            unsafe { set_alpha_opaque_neon(pixels) };
            return;
        }
    }
    for pixel in pixels {
        *pixel = (u32::from_ne_bytes(*pixel) | ALPHA_MASK).to_ne_bytes();
    }
}

/// Permutes 4-byte 8-bit/channel pixels (`r_off`, `g_off`, `b_off` in `0..=3`)
/// into RGBA with alpha forced to 255.
#[inline]
pub(crate) fn shuffle32_to_rgba(
    src: &[[u8; 4]],
    dst: &mut [[u8; 4]],
    r_off: u8,
    g_off: u8,
    b_off: u8,
) {
    let n = src.len().min(dst.len());
    let (Some(src), Some(dst)) = (src.get(..n), dst.get_mut(..n)) else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        if n >= 8 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { shuffle32_to_rgba_avx2(src, dst, r_off, g_off, b_off) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 4 {
            // SAFETY: NEON is mandatory on aarch64.
            unsafe { shuffle32_to_rgba_neon(src, dst, r_off, g_off, b_off) };
            return;
        }
    }
    let (ri, gi, bi) = (usize::from(r_off), usize::from(g_off), usize::from(b_off));
    for (s, d) in src.iter().zip(dst.iter_mut()) {
        *d = [
            s.get(ri).copied().unwrap_or(0),
            s.get(gi).copied().unwrap_or(0),
            s.get(bi).copied().unwrap_or(0),
            255,
        ];
    }
}

/// Converts 16-bit RGB565 pixels (little- or big-endian) to RGBA, matching
/// `((r * 527 + 23) >> 6)` and `((g * 259 + 33) >> 6)` bit-for-bit.
#[inline]
pub(crate) fn rgb565_to_rgba(src: &[[u8; 2]], dst: &mut [[u8; 4]], big_endian: bool) {
    let n = src.len().min(dst.len());
    let (Some(src), Some(dst)) = (src.get(..n), dst.get_mut(..n)) else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        if n >= 16 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { rgb565_to_rgba_avx2(src, dst, big_endian) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 8 {
            // SAFETY: NEON is mandatory on aarch64.
            unsafe { rgb565_to_rgba_neon(src, dst, big_endian) };
            return;
        }
    }
    rgb565_to_rgba_scalar(src, dst, big_endian);
}

#[inline]
fn rgb565_to_rgba_scalar(src: &[[u8; 2]], dst: &mut [[u8; 4]], big_endian: bool) {
    for (&s, d) in src.iter().zip(dst.iter_mut()) {
        let v = u32::from(if big_endian { u16::from_be_bytes(s) } else { u16::from_le_bytes(s) });
        let r = u8::try_from((v >> 11).wrapping_mul(527).wrapping_add(23) >> 6).unwrap_or(255);
        let g =
            u8::try_from(((v >> 5) & 63).wrapping_mul(259).wrapping_add(33) >> 6).unwrap_or(255);
        let b = u8::try_from((v & 31).wrapping_mul(527).wrapping_add(23) >> 6).unwrap_or(255);
        *d = [r, g, b, 255];
    }
}

/// Converts 3-byte 24-bit pixels (`r_off`, `g_off`, `b_off` in `0..=2`) to RGBA.
#[cfg(feature = "client")]
#[inline]
pub(crate) fn rgb24_to_rgba(src: &[[u8; 3]], dst: &mut [[u8; 4]], r_off: u8, g_off: u8, b_off: u8) {
    let n = src.len().min(dst.len());
    let (Some(src), Some(dst)) = (src.get(..n), dst.get_mut(..n)) else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        if n >= 8 && std::arch::is_x86_feature_detected!("ssse3") {
            // SAFETY: SSSE3 support verified via runtime detection.
            unsafe { rgb24_to_rgba_ssse3(src, dst, r_off, g_off, b_off) };
            return;
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 16
            && ((r_off == 0 && g_off == 1 && b_off == 2)
                || (r_off == 2 && g_off == 1 && b_off == 0))
        {
            // SAFETY: NEON is mandatory on aarch64.
            unsafe { rgb24_to_rgba_neon(src, dst, r_off == 2) };
            return;
        }
    }
    rgb24_to_rgba_scalar(src, dst, r_off, g_off, b_off);
}

#[cfg(feature = "client")]
#[inline]
fn rgb24_to_rgba_scalar(src: &[[u8; 3]], dst: &mut [[u8; 4]], r_off: u8, g_off: u8, b_off: u8) {
    if r_off == 0 && g_off == 1 && b_off == 2 {
        for (&[r, g, b], d) in src.iter().zip(dst.iter_mut()) {
            *d = [r, g, b, 255];
        }
    } else if r_off == 2 && g_off == 1 && b_off == 0 {
        for (&[b, g, r], d) in src.iter().zip(dst.iter_mut()) {
            *d = [r, g, b, 255];
        }
    } else {
        let (ri, gi, bi) = (usize::from(r_off), usize::from(g_off), usize::from(b_off));
        for (s, d) in src.iter().zip(dst.iter_mut()) {
            *d = [
                s.get(ri).copied().unwrap_or(0),
                s.get(gi).copied().unwrap_or(0),
                s.get(bi).copied().unwrap_or(0),
                255,
            ];
        }
    }
}

/// Fills an RGBA byte slice (multiple of 4 bytes) with `rgba` using wide SIMD stores.
#[cfg(feature = "client")]
#[inline]
pub(crate) fn fill_rgba_slice(dst: &mut [u8], rgba: [u8; 4]) {
    let [r, g, b, a] = rgba;
    if r == g && r == b && r == a {
        dst.fill(r);
        return;
    }
    #[cfg(target_arch = "x86_64")]
    {
        if dst.len() >= 128 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { fill_rgba_avx2(dst, rgba) };
            return;
        }
    }
    let pattern: [u8; 32] = [
        r, g, b, a, r, g, b, a, r, g, b, a, r, g, b, a, r, g, b, a, r, g, b, a, r, g, b, a, r, g,
        b, a,
    ];
    let (chunks, rem) = dst.as_chunks_mut::<32>();
    for chunk in chunks {
        *chunk = pattern;
    }
    for pixel in rem.as_chunks_mut::<4>().0 {
        *pixel = rgba;
    }
}

/// Unpacks a 1-bit MSB-first packed palette row into RGBA bytes (8 pixels per input byte).
#[cfg(feature = "client")]
#[inline]
pub(crate) fn unpack_1bit_row(packed: &[u8], dst: &mut [u8], c0: [u8; 4], c1: [u8; 4]) {
    #[cfg(target_arch = "x86_64")]
    {
        if dst.len() >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified via runtime detection.
            unsafe { unpack_1bit_row_avx2(packed, dst, c0, c1) };
            return;
        }
    }
    unpack_1bit_row_scalar(packed, dst, c0, c1);
}

#[cfg(feature = "client")]
#[inline]
fn unpack_1bit_row_scalar(packed: &[u8], dst: &mut [u8], c0: [u8; 4], c1: [u8; 4]) {
    let (eight_chunks, tail) = dst.as_chunks_mut::<32>();
    for (&byte, group) in packed.iter().zip(eight_chunks.iter_mut()) {
        let pixels = group.as_chunks_mut::<4>().0;
        let [p0, p1, p2, p3, p4, p5, p6, p7] = pixels else {
            continue;
        };
        *p0 = if byte & 0x80 != 0 { c1 } else { c0 };
        *p1 = if byte & 0x40 != 0 { c1 } else { c0 };
        *p2 = if byte & 0x20 != 0 { c1 } else { c0 };
        *p3 = if byte & 0x10 != 0 { c1 } else { c0 };
        *p4 = if byte & 0x08 != 0 { c1 } else { c0 };
        *p5 = if byte & 0x04 != 0 { c1 } else { c0 };
        *p6 = if byte & 0x02 != 0 { c1 } else { c0 };
        *p7 = if byte & 0x01 != 0 { c1 } else { c0 };
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(eight_chunks.len())
    {
        for (bit, px) in tail.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            *px = if byte & (0x80 >> bit) != 0 { c1 } else { c0 };
        }
    }
}

/// Applies the Tight RGB24 gradient filter across one row, updating `above` in
/// place and writing RGBA pixels to `dst`.
#[cfg(feature = "client")]
#[inline]
pub(crate) fn gradient_rgb24_row(src_row: &[[u8; 3]], above: &mut [[u8; 3]], dst: &mut [[u8; 4]]) {
    let n = src_row.len().min(above.len()).min(dst.len());
    let (Some(src_row), Some(above), Some(dst)) =
        (src_row.get(..n), above.get_mut(..n), dst.get_mut(..n))
    else {
        return;
    };
    #[cfg(target_arch = "x86_64")]
    {
        // SAFETY: SSE2 is baseline on all x86_64 targets.
        unsafe { gradient_rgb24_row_sse2(src_row, above, dst) };
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        let (mut lr, mut lg, mut lb) = (0i32, 0i32, 0i32);
        let (mut ulr, mut ulg, mut ulb) = (0i32, 0i32, 0i32);
        for ((&[sr, sg, sb], up), px) in src_row.iter().zip(above.iter_mut()).zip(dst.iter_mut()) {
            let [ur, ug, ub] = *up;
            let (ur_i, ug_i, ub_i) = (i32::from(ur), i32::from(ug), i32::from(ub));
            let pr =
                u8::try_from(lr.wrapping_add(ur_i).wrapping_sub(ulr).clamp(0, 255)).unwrap_or(0);
            let pg =
                u8::try_from(lg.wrapping_add(ug_i).wrapping_sub(ulg).clamp(0, 255)).unwrap_or(0);
            let pb =
                u8::try_from(lb.wrapping_add(ub_i).wrapping_sub(ulb).clamp(0, 255)).unwrap_or(0);
            let r = sr.wrapping_add(pr);
            let g = sg.wrapping_add(pg);
            let b = sb.wrapping_add(pb);
            *up = [r, g, b];
            *px = [r, g, b, 255];
            (lr, lg, lb) = (i32::from(r), i32::from(g), i32::from(b));
            (ulr, ulg, ulb) = (ur_i, ug_i, ub_i);
        }
    }
}

// ============================================================================
// x86_64 AVX2 / SSSE3 / SSE2 implementations
// ============================================================================

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn rgbx_to_rgba_avx2(src: &[[u8; 4]], dst: &mut [[u8; 4]]) {
    use std::arch::x86_64::{
        __m256i, _mm256_loadu_si256, _mm256_or_si256, _mm256_set1_epi32, _mm256_storeu_si256,
    };
    let n = src.len();
    let alpha = _mm256_set1_epi32(i32::from_ne_bytes([0, 0, 0, 255]));
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(32) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 32 <= n`, so 128 bytes at `sp.add(off)` and `dp.add(off)` are valid.
        unsafe {
            let v0 = _mm256_or_si256(_mm256_loadu_si256(sp.add(off).cast::<__m256i>()), alpha);
            let v1 = _mm256_or_si256(
                _mm256_loadu_si256(sp.add(off.saturating_add(32)).cast::<__m256i>()),
                alpha,
            );
            let v2 = _mm256_or_si256(
                _mm256_loadu_si256(sp.add(off.saturating_add(64)).cast::<__m256i>()),
                alpha,
            );
            let v3 = _mm256_or_si256(
                _mm256_loadu_si256(sp.add(off.saturating_add(96)).cast::<__m256i>()),
                alpha,
            );
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v0);
            _mm256_storeu_si256(dp.add(off.saturating_add(32)).cast::<__m256i>(), v1);
            _mm256_storeu_si256(dp.add(off.saturating_add(64)).cast::<__m256i>(), v2);
            _mm256_storeu_si256(dp.add(off.saturating_add(96)).cast::<__m256i>(), v3);
        }
        i = i.saturating_add(32);
    }
    while i.saturating_add(8) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 8 <= n`, so 32 bytes at `sp.add(off)` and `dp.add(off)` are valid.
        unsafe {
            let v = _mm256_or_si256(_mm256_loadu_si256(sp.add(off).cast::<__m256i>()), alpha);
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v);
        }
        i = i.saturating_add(8);
    }
    for (&s, d) in
        src.get(i..).unwrap_or_default().iter().zip(dst.get_mut(i..).unwrap_or_default().iter_mut())
    {
        *d = (u32::from_ne_bytes(s) | ALPHA_MASK).to_ne_bytes();
    }
}

#[cfg(all(target_arch = "x86_64", feature = "client"))]
#[target_feature(enable = "avx2")]
unsafe fn set_alpha_opaque_avx2(pixels: &mut [[u8; 4]]) {
    use std::arch::x86_64::{
        __m256i, _mm256_loadu_si256, _mm256_or_si256, _mm256_set1_epi32, _mm256_storeu_si256,
    };
    let n = pixels.len();
    let alpha = _mm256_set1_epi32(i32::from_ne_bytes([0, 0, 0, 255]));
    let dp = pixels.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(32) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 32 <= n`, so 128 bytes at `dp.add(off)` are valid.
        unsafe {
            let v0 = _mm256_or_si256(_mm256_loadu_si256(dp.add(off).cast::<__m256i>()), alpha);
            let v1 = _mm256_or_si256(
                _mm256_loadu_si256(dp.add(off.saturating_add(32)).cast::<__m256i>()),
                alpha,
            );
            let v2 = _mm256_or_si256(
                _mm256_loadu_si256(dp.add(off.saturating_add(64)).cast::<__m256i>()),
                alpha,
            );
            let v3 = _mm256_or_si256(
                _mm256_loadu_si256(dp.add(off.saturating_add(96)).cast::<__m256i>()),
                alpha,
            );
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v0);
            _mm256_storeu_si256(dp.add(off.saturating_add(32)).cast::<__m256i>(), v1);
            _mm256_storeu_si256(dp.add(off.saturating_add(64)).cast::<__m256i>(), v2);
            _mm256_storeu_si256(dp.add(off.saturating_add(96)).cast::<__m256i>(), v3);
        }
        i = i.saturating_add(32);
    }
    while i.saturating_add(8) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 8 <= n`, so 32 bytes at `dp.add(off)` are valid.
        unsafe {
            let v = _mm256_or_si256(_mm256_loadu_si256(dp.add(off).cast::<__m256i>()), alpha);
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v);
        }
        i = i.saturating_add(8);
    }
    for pixel in pixels.get_mut(i..).unwrap_or_default() {
        *pixel = (u32::from_ne_bytes(*pixel) | ALPHA_MASK).to_ne_bytes();
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn shuffle32_to_rgba_avx2(
    src: &[[u8; 4]],
    dst: &mut [[u8; 4]],
    r_off: u8,
    g_off: u8,
    b_off: u8,
) {
    use std::arch::x86_64::{
        __m256i, _mm256_loadu_si256, _mm256_or_si256, _mm256_set1_epi32, _mm256_setr_epi8,
        _mm256_shuffle_epi8, _mm256_storeu_si256,
    };
    let n = src.len();
    let r = i8::from_ne_bytes([r_off]);
    let g = i8::from_ne_bytes([g_off]);
    let b = i8::from_ne_bytes([b_off]);
    let z = -1i8;
    let shuf = _mm256_setr_epi8(
        r,
        g,
        b,
        z,
        r.wrapping_add(4),
        g.wrapping_add(4),
        b.wrapping_add(4),
        z,
        r.wrapping_add(8),
        g.wrapping_add(8),
        b.wrapping_add(8),
        z,
        r.wrapping_add(12),
        g.wrapping_add(12),
        b.wrapping_add(12),
        z,
        r,
        g,
        b,
        z,
        r.wrapping_add(4),
        g.wrapping_add(4),
        b.wrapping_add(4),
        z,
        r.wrapping_add(8),
        g.wrapping_add(8),
        b.wrapping_add(8),
        z,
        r.wrapping_add(12),
        g.wrapping_add(12),
        b.wrapping_add(12),
        z,
    );
    let alpha = _mm256_set1_epi32(i32::from_ne_bytes([0, 0, 0, 255]));
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(32) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 32 <= n`, so 128 bytes at `sp.add(off)` and `dp.add(off)` are valid.
        unsafe {
            let v0 = _mm256_or_si256(
                _mm256_shuffle_epi8(_mm256_loadu_si256(sp.add(off).cast::<__m256i>()), shuf),
                alpha,
            );
            let v1 = _mm256_or_si256(
                _mm256_shuffle_epi8(
                    _mm256_loadu_si256(sp.add(off.saturating_add(32)).cast::<__m256i>()),
                    shuf,
                ),
                alpha,
            );
            let v2 = _mm256_or_si256(
                _mm256_shuffle_epi8(
                    _mm256_loadu_si256(sp.add(off.saturating_add(64)).cast::<__m256i>()),
                    shuf,
                ),
                alpha,
            );
            let v3 = _mm256_or_si256(
                _mm256_shuffle_epi8(
                    _mm256_loadu_si256(sp.add(off.saturating_add(96)).cast::<__m256i>()),
                    shuf,
                ),
                alpha,
            );
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v0);
            _mm256_storeu_si256(dp.add(off.saturating_add(32)).cast::<__m256i>(), v1);
            _mm256_storeu_si256(dp.add(off.saturating_add(64)).cast::<__m256i>(), v2);
            _mm256_storeu_si256(dp.add(off.saturating_add(96)).cast::<__m256i>(), v3);
        }
        i = i.saturating_add(32);
    }
    while i.saturating_add(8) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 8 <= n`, so 32 bytes at `sp.add(off)` and `dp.add(off)` are valid.
        unsafe {
            let v = _mm256_or_si256(
                _mm256_shuffle_epi8(_mm256_loadu_si256(sp.add(off).cast::<__m256i>()), shuf),
                alpha,
            );
            _mm256_storeu_si256(dp.add(off).cast::<__m256i>(), v);
        }
        i = i.saturating_add(8);
    }
    let (ri, gi, bi) = (usize::from(r_off), usize::from(g_off), usize::from(b_off));
    for (s, d) in
        src.get(i..).unwrap_or_default().iter().zip(dst.get_mut(i..).unwrap_or_default().iter_mut())
    {
        *d = [
            s.get(ri).copied().unwrap_or(0),
            s.get(gi).copied().unwrap_or(0),
            s.get(bi).copied().unwrap_or(0),
            255,
        ];
    }
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn rgb565_to_rgba_avx2(src: &[[u8; 2]], dst: &mut [[u8; 4]], big_endian: bool) {
    use std::arch::x86_64::{
        __m256i, _mm256_add_epi16, _mm256_and_si256, _mm256_loadu_si256, _mm256_mullo_epi16,
        _mm256_or_si256, _mm256_permute2x128_si256, _mm256_set1_epi16, _mm256_setr_epi8,
        _mm256_shuffle_epi8, _mm256_slli_epi16, _mm256_srli_epi16, _mm256_storeu_si256,
        _mm256_unpackhi_epi16, _mm256_unpacklo_epi16,
    };
    let n = src.len();
    let mask_5 = _mm256_set1_epi16(31);
    let mask_6 = _mm256_set1_epi16(63);
    let mul_5 = _mm256_set1_epi16(527);
    let add_5 = _mm256_set1_epi16(23);
    let mul_6 = _mm256_set1_epi16(259);
    let add_6 = _mm256_set1_epi16(33);
    let alpha_hi = _mm256_set1_epi16(i16::from_ne_bytes([0, 255]));
    let bswap16 = _mm256_setr_epi8(
        1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14, 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10,
        13, 12, 15, 14,
    );
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(16) <= n {
        // SAFETY: `i + 16 <= n`, so 32 source bytes and 64 destination bytes are valid.
        unsafe {
            let mut v = _mm256_loadu_si256(sp.add(i.saturating_mul(2)).cast::<__m256i>());
            if big_endian {
                v = _mm256_shuffle_epi8(v, bswap16);
            }
            let r5 = _mm256_srli_epi16::<11>(v);
            let g6 = _mm256_and_si256(_mm256_srli_epi16::<5>(v), mask_6);
            let b5 = _mm256_and_si256(v, mask_5);

            let r8 = _mm256_srli_epi16::<6>(_mm256_add_epi16(_mm256_mullo_epi16(r5, mul_5), add_5));
            let g8 = _mm256_srli_epi16::<6>(_mm256_add_epi16(_mm256_mullo_epi16(g6, mul_6), add_6));
            let b8 = _mm256_srli_epi16::<6>(_mm256_add_epi16(_mm256_mullo_epi16(b5, mul_5), add_5));

            let rg = _mm256_or_si256(r8, _mm256_slli_epi16::<8>(g8));
            let ba = _mm256_or_si256(b8, alpha_hi);

            let lo = _mm256_unpacklo_epi16(rg, ba);
            let hi = _mm256_unpackhi_epi16(rg, ba);
            // Re-order 128-bit lanes so pixels 0..8 are in `out0` and pixels 8..16 in `out1`.
            let out0 = _mm256_permute2x128_si256::<0x20>(lo, hi);
            let out1 = _mm256_permute2x128_si256::<0x31>(lo, hi);

            let doff = i.saturating_mul(4);
            _mm256_storeu_si256(dp.add(doff).cast::<__m256i>(), out0);
            _mm256_storeu_si256(dp.add(doff.saturating_add(32)).cast::<__m256i>(), out1);
        }
        i = i.saturating_add(16);
    }
    rgb565_to_rgba_scalar(
        src.get(i..).unwrap_or_default(),
        dst.get_mut(i..).unwrap_or_default(),
        big_endian,
    );
}

#[cfg(all(target_arch = "x86_64", feature = "client"))]
#[target_feature(enable = "ssse3")]
unsafe fn rgb24_to_rgba_ssse3(
    src: &[[u8; 3]],
    dst: &mut [[u8; 4]],
    r_off: u8,
    g_off: u8,
    b_off: u8,
) {
    use std::arch::x86_64::{
        __m128i, _mm_loadu_si128, _mm_or_si128, _mm_set1_epi32, _mm_setr_epi8, _mm_shuffle_epi8,
        _mm_storeu_si128,
    };
    let n = src.len();
    let r = i8::from_ne_bytes([r_off]);
    let g = i8::from_ne_bytes([g_off]);
    let b = i8::from_ne_bytes([b_off]);
    let z = -1i8;
    let shuf = _mm_setr_epi8(
        r,
        g,
        b,
        z,
        r.wrapping_add(3),
        g.wrapping_add(3),
        b.wrapping_add(3),
        z,
        r.wrapping_add(6),
        g.wrapping_add(6),
        b.wrapping_add(6),
        z,
        r.wrapping_add(9),
        g.wrapping_add(9),
        b.wrapping_add(9),
        z,
    );
    let alpha = _mm_set1_epi32(i32::from_ne_bytes([0, 0, 0, 255]));
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    // Reading 16 bytes for 4 pixels requires 4 trailing guard bytes (`src_bytes >= soff + 16`),
    // so stop 2 pixels before `n` when loading 16 bytes (`(n - i) * 3 >= 28` for 8 pixels).
    while i.saturating_add(10) <= n {
        let soff = i.saturating_mul(3);
        let doff = i.saturating_mul(4);
        // SAFETY: `i + 10 <= n` implies `soff + 28 <= n * 3`, so both 16-byte loads are in bounds.
        unsafe {
            let v0 = _mm_or_si128(
                _mm_shuffle_epi8(_mm_loadu_si128(sp.add(soff).cast::<__m128i>()), shuf),
                alpha,
            );
            let v1 = _mm_or_si128(
                _mm_shuffle_epi8(
                    _mm_loadu_si128(sp.add(soff.saturating_add(12)).cast::<__m128i>()),
                    shuf,
                ),
                alpha,
            );
            _mm_storeu_si128(dp.add(doff).cast::<__m128i>(), v0);
            _mm_storeu_si128(dp.add(doff.saturating_add(16)).cast::<__m128i>(), v1);
        }
        i = i.saturating_add(8);
    }
    while i.saturating_add(6) <= n {
        let soff = i.saturating_mul(3);
        let doff = i.saturating_mul(4);
        // SAFETY: `i + 6 <= n` implies `soff + 16 <= n * 3`.
        unsafe {
            let v = _mm_or_si128(
                _mm_shuffle_epi8(_mm_loadu_si128(sp.add(soff).cast::<__m128i>()), shuf),
                alpha,
            );
            _mm_storeu_si128(dp.add(doff).cast::<__m128i>(), v);
        }
        i = i.saturating_add(4);
    }
    rgb24_to_rgba_scalar(
        src.get(i..).unwrap_or_default(),
        dst.get_mut(i..).unwrap_or_default(),
        r_off,
        g_off,
        b_off,
    );
}

#[cfg(all(target_arch = "x86_64", feature = "client"))]
#[target_feature(enable = "avx2")]
unsafe fn fill_rgba_avx2(dst: &mut [u8], rgba: [u8; 4]) {
    use std::arch::x86_64::{__m256i, _mm256_set1_epi32, _mm256_storeu_si256};
    let pat = _mm256_set1_epi32(i32::from_ne_bytes(rgba));
    let len = dst.len();
    let dp = dst.as_mut_ptr();
    let mut i = 0usize;
    while i.saturating_add(128) <= len {
        // SAFETY: `i + 128 <= len`, so 4x32-byte stores are in bounds.
        unsafe {
            _mm256_storeu_si256(dp.add(i).cast::<__m256i>(), pat);
            _mm256_storeu_si256(dp.add(i.saturating_add(32)).cast::<__m256i>(), pat);
            _mm256_storeu_si256(dp.add(i.saturating_add(64)).cast::<__m256i>(), pat);
            _mm256_storeu_si256(dp.add(i.saturating_add(96)).cast::<__m256i>(), pat);
        }
        i = i.saturating_add(128);
    }
    while i.saturating_add(32) <= len {
        // SAFETY: `i + 32 <= len`.
        unsafe {
            _mm256_storeu_si256(dp.add(i).cast::<__m256i>(), pat);
        }
        i = i.saturating_add(32);
    }
    for pixel in dst.get_mut(i..).unwrap_or_default().as_chunks_mut::<4>().0 {
        *pixel = rgba;
    }
}

#[cfg(all(target_arch = "x86_64", feature = "client"))]
#[target_feature(enable = "avx2")]
unsafe fn unpack_1bit_row_avx2(packed: &[u8], dst: &mut [u8], c0: [u8; 4], c1: [u8; 4]) {
    use std::arch::x86_64::{
        __m256i, _mm256_and_si256, _mm256_blendv_epi8, _mm256_cmpeq_epi32, _mm256_set1_epi32,
        _mm256_setr_epi32, _mm256_setzero_si256, _mm256_storeu_si256,
    };
    let v0 = _mm256_set1_epi32(i32::from_ne_bytes(c0));
    let v1 = _mm256_set1_epi32(i32::from_ne_bytes(c1));
    let bit_masks = _mm256_setr_epi32(0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01);
    let zero = _mm256_setzero_si256();
    let (eight_chunks, tail) = dst.as_chunks_mut::<32>();
    for (&byte, group) in packed.iter().zip(eight_chunks.iter_mut()) {
        let bvec = _mm256_set1_epi32(i32::from(byte));
        let is_zero = _mm256_cmpeq_epi32(_mm256_and_si256(bvec, bit_masks), zero);
        let out = _mm256_blendv_epi8(v1, v0, is_zero);
        // SAFETY: `group` is `&mut [u8; 32]`.
        unsafe {
            _mm256_storeu_si256(group.as_mut_ptr().cast::<__m256i>(), out);
        }
    }
    if !tail.is_empty()
        && let Some(&byte) = packed.get(eight_chunks.len())
    {
        for (bit, px) in tail.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            *px = if byte & (0x80 >> bit) != 0 { c1 } else { c0 };
        }
    }
}

#[cfg(all(target_arch = "x86_64", feature = "client"))]
#[target_feature(enable = "sse2")]
unsafe fn gradient_rgb24_row_sse2(src_row: &[[u8; 3]], above: &mut [[u8; 3]], dst: &mut [[u8; 4]]) {
    use std::arch::x86_64::{
        _mm_add_epi8, _mm_add_epi16, _mm_cvtsi32_si128, _mm_cvtsi128_si32, _mm_packus_epi16,
        _mm_setzero_si128, _mm_sub_epi16, _mm_unpacklo_epi8,
    };
    let zero = _mm_setzero_si128();
    let mut left = zero;
    let mut up_left = zero;
    for ((&[sr, sg, sb], up), px) in src_row.iter().zip(above.iter_mut()).zip(dst.iter_mut()) {
        let [ur, ug, ub] = *up;
        let up_u8 = _mm_cvtsi32_si128(i32::from_ne_bytes([ur, ug, ub, 0]));
        let up_i16 = _mm_unpacklo_epi8(up_u8, zero);
        // `clamp(left + up - up_left, 0, 255)` for R, G, B simultaneously in 3 ops.
        let pred_i16 = _mm_sub_epi16(_mm_add_epi16(left, up_i16), up_left);
        let pred_u8 = _mm_packus_epi16(pred_i16, zero);
        let src_u8 = _mm_cvtsi32_si128(i32::from_ne_bytes([sr, sg, sb, 0]));
        let cur_u8 = _mm_add_epi8(src_u8, pred_u8);
        let packed = u32::from_ne_bytes(_mm_cvtsi128_si32(cur_u8).to_ne_bytes());
        let [r, g, b, _] = packed.to_ne_bytes();
        *up = [r, g, b];
        *px = [r, g, b, 255];
        left = _mm_unpacklo_epi8(cur_u8, zero);
        up_left = up_i16;
    }
}

// ============================================================================
// aarch64 NEON implementations
// ============================================================================

#[cfg(target_arch = "aarch64")]
unsafe fn rgbx_to_rgba_neon(src: &[[u8; 4]], dst: &mut [[u8; 4]]) {
    use std::arch::aarch64::{vdupq_n_u32, vld1q_u32, vorrq_u32, vst1q_u32};
    let n = src.len();
    // SAFETY: NEON intrinsics are always available on aarch64.
    let alpha = unsafe { vdupq_n_u32(ALPHA_MASK) };
    let sp = src.as_ptr().cast::<u32>();
    let dp = dst.as_mut_ptr().cast::<u32>();
    let mut i = 0usize;
    while i.saturating_add(4) <= n {
        // SAFETY: `i + 4 <= n`, so 16 bytes at `sp.add(i)` and `dp.add(i)` are valid.
        unsafe {
            let v = vorrq_u32(vld1q_u32(sp.add(i)), alpha);
            vst1q_u32(dp.add(i), v);
        }
        i = i.saturating_add(4);
    }
    for (&s, d) in
        src.get(i..).unwrap_or_default().iter().zip(dst.get_mut(i..).unwrap_or_default().iter_mut())
    {
        *d = (u32::from_ne_bytes(s) | ALPHA_MASK).to_ne_bytes();
    }
}

#[cfg(all(target_arch = "aarch64", feature = "client"))]
unsafe fn set_alpha_opaque_neon(pixels: &mut [[u8; 4]]) {
    use std::arch::aarch64::{vdupq_n_u32, vld1q_u32, vorrq_u32, vst1q_u32};
    let n = pixels.len();
    // SAFETY: NEON intrinsics are always available on aarch64.
    let alpha = unsafe { vdupq_n_u32(ALPHA_MASK) };
    let dp = pixels.as_mut_ptr().cast::<u32>();
    let mut i = 0usize;
    while i.saturating_add(4) <= n {
        // SAFETY: `i + 4 <= n`.
        unsafe {
            let v = vorrq_u32(vld1q_u32(dp.add(i)), alpha);
            vst1q_u32(dp.add(i), v);
        }
        i = i.saturating_add(4);
    }
    for pixel in pixels.get_mut(i..).unwrap_or_default() {
        *pixel = (u32::from_ne_bytes(*pixel) | ALPHA_MASK).to_ne_bytes();
    }
}

#[cfg(target_arch = "aarch64")]
unsafe fn shuffle32_to_rgba_neon(
    src: &[[u8; 4]],
    dst: &mut [[u8; 4]],
    r_off: u8,
    g_off: u8,
    b_off: u8,
) {
    use std::arch::aarch64::{
        vdupq_n_u32, vld1q_u8, vorrq_u8, vqtbl1q_u8, vreinterpretq_u8_u32, vst1q_u8,
    };
    let n = src.len();
    let idx_arr: [u8; 16] = [
        r_off,
        g_off,
        b_off,
        255,
        r_off.wrapping_add(4),
        g_off.wrapping_add(4),
        b_off.wrapping_add(4),
        255,
        r_off.wrapping_add(8),
        g_off.wrapping_add(8),
        b_off.wrapping_add(8),
        255,
        r_off.wrapping_add(12),
        g_off.wrapping_add(12),
        b_off.wrapping_add(12),
        255,
    ];
    // SAFETY: NEON intrinsics are always available on aarch64.
    let (idx, alpha) =
        unsafe { (vld1q_u8(idx_arr.as_ptr()), vreinterpretq_u8_u32(vdupq_n_u32(ALPHA_MASK))) };
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(4) <= n {
        let off = i.saturating_mul(4);
        // SAFETY: `i + 4 <= n`.
        unsafe {
            let v = vorrq_u8(vqtbl1q_u8(vld1q_u8(sp.add(off)), idx), alpha);
            vst1q_u8(dp.add(off), v);
        }
        i = i.saturating_add(4);
    }
    let (ri, gi, bi) = (usize::from(r_off), usize::from(g_off), usize::from(b_off));
    for (s, d) in
        src.get(i..).unwrap_or_default().iter().zip(dst.get_mut(i..).unwrap_or_default().iter_mut())
    {
        *d = [
            s.get(ri).copied().unwrap_or(0),
            s.get(gi).copied().unwrap_or(0),
            s.get(bi).copied().unwrap_or(0),
            255,
        ];
    }
}

#[cfg(target_arch = "aarch64")]
unsafe fn rgb565_to_rgba_neon(src: &[[u8; 2]], dst: &mut [[u8; 4]], big_endian: bool) {
    use std::arch::aarch64::{
        uint8x8x4_t, vaddq_u16, vandq_u16, vdup_n_u8, vdupq_n_u16, vld1q_u16, vmovn_u16,
        vmulq_n_u16, vreinterpretq_u8_u16, vreinterpretq_u16_u8, vrev16q_u8, vshrq_n_u16, vst4_u8,
    };
    let n = src.len();
    // SAFETY: NEON intrinsics are always available on aarch64.
    let (mask_5, mask_6, add_5, add_6, alpha) = unsafe {
        (vdupq_n_u16(31), vdupq_n_u16(63), vdupq_n_u16(23), vdupq_n_u16(33), vdup_n_u8(255))
    };
    let sp = src.as_ptr().cast::<u16>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(8) <= n {
        // SAFETY: `i + 8 <= n`.
        unsafe {
            let mut v = vld1q_u16(sp.add(i));
            if big_endian {
                v = vreinterpretq_u16_u8(vrev16q_u8(vreinterpretq_u8_u16(v)));
            }
            let r5 = vshrq_n_u16::<11>(v);
            let g6 = vandq_u16(vshrq_n_u16::<5>(v), mask_6);
            let b5 = vandq_u16(v, mask_5);
            let r8 = vmovn_u16(vshrq_n_u16::<6>(vaddq_u16(vmulq_n_u16(r5, 527), add_5)));
            let g8 = vmovn_u16(vshrq_n_u16::<6>(vaddq_u16(vmulq_n_u16(g6, 259), add_6)));
            let b8 = vmovn_u16(vshrq_n_u16::<6>(vaddq_u16(vmulq_n_u16(b5, 527), add_5)));
            vst4_u8(dp.add(i.saturating_mul(4)), uint8x8x4_t(r8, g8, b8, alpha));
        }
        i = i.saturating_add(8);
    }
    rgb565_to_rgba_scalar(
        src.get(i..).unwrap_or_default(),
        dst.get_mut(i..).unwrap_or_default(),
        big_endian,
    );
}

#[cfg(all(target_arch = "aarch64", feature = "client"))]
unsafe fn rgb24_to_rgba_neon(src: &[[u8; 3]], dst: &mut [[u8; 4]], bgr: bool) {
    use std::arch::aarch64::{uint8x16x4_t, vdupq_n_u8, vld3q_u8, vst4q_u8};
    let n = src.len();
    // SAFETY: NEON intrinsics are always available on aarch64.
    let alpha = unsafe { vdupq_n_u8(255) };
    let sp = src.as_ptr().cast::<u8>();
    let dp = dst.as_mut_ptr().cast::<u8>();
    let mut i = 0usize;
    while i.saturating_add(16) <= n {
        // SAFETY: `i + 16 <= n`.
        unsafe {
            let v = vld3q_u8(sp.add(i.saturating_mul(3)));
            let out = if bgr {
                uint8x16x4_t(v.2, v.1, v.0, alpha)
            } else {
                uint8x16x4_t(v.0, v.1, v.2, alpha)
            };
            vst4q_u8(dp.add(i.saturating_mul(4)), out);
        }
        i = i.saturating_add(16);
    }
    let (r, g, b) = if bgr { (2, 1, 0) } else { (0, 1, 2) };
    rgb24_to_rgba_scalar(
        src.get(i..).unwrap_or_default(),
        dst.get_mut(i..).unwrap_or_default(),
        r,
        g,
        b,
    );
}
