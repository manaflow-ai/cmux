//! Checked and IEEE-754 bit-exact numeric conversions without raw `as` casts.

/// Saturating `usize` to `i64`.
#[inline]
pub(crate) fn usize_to_i64(n: usize) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

/// Saturating `usize` to `isize`.
#[inline]
pub(crate) fn usize_to_isize(n: usize) -> isize {
    isize::try_from(n).unwrap_or(isize::MAX)
}

/// Saturating `usize` to `u32`.
#[inline]
pub(crate) fn usize_to_u32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

/// Saturating `usize` to `i32`.
#[inline]
pub(crate) fn usize_to_i32(n: usize) -> i32 {
    i32::try_from(n).unwrap_or(i32::MAX)
}

/// Clamping `i64` to `usize` (negative values map to `0`).
#[inline]
pub(crate) fn i64_to_usize(n: i64) -> usize {
    if n < 0 { 0 } else { usize::try_from(n).unwrap_or(usize::MAX) }
}

/// Exact `i64` to `f64` conversion via two 32-bit halves (`f64::mul_add`).
#[inline]
pub(crate) fn i64_to_f64(n: i64) -> f64 {
    let [b0, b1, b2, b3, b4, b5, b6, b7] = n.to_le_bytes();
    let lo = u32::from_le_bytes([b0, b1, b2, b3]);
    let hi = i32::from_le_bytes([b4, b5, b6, b7]);
    f64::from(hi).mul_add(4_294_967_296.0, f64::from(lo))
}

/// Exact `u64` to `f64` conversion via two 32-bit halves (`f64::mul_add`).
#[inline]
pub(crate) fn u64_to_f64(n: u64) -> f64 {
    let [b0, b1, b2, b3, b4, b5, b6, b7] = n.to_le_bytes();
    let lo = u32::from_le_bytes([b0, b1, b2, b3]);
    let hi = u32::from_le_bytes([b4, b5, b6, b7]);
    f64::from(hi).mul_add(4_294_967_296.0, f64::from(lo))
}

/// Exact `usize` to `f64` conversion.
#[inline]
pub(crate) fn usize_to_f64(n: usize) -> f64 {
    u64_to_f64(u64::try_from(n).unwrap_or(u64::MAX))
}

/// Saturating truncating `f64` to `i64` (bit-exact to Rust `v as i64`).
#[inline]
pub(crate) fn f64_to_i64_trunc(v: f64) -> i64 {
    if v.is_nan() {
        return 0;
    }
    let bits = v.to_bits();
    let negative = bits.wrapping_shr(63) != 0;
    let exp_bits = bits.wrapping_shr(52) & 0x7ff;
    if exp_bits < 1023 {
        return 0;
    }
    let exp = exp_bits.saturating_sub(1023);
    if exp >= 63 {
        return if negative { i64::MIN } else { i64::MAX };
    }
    let mantissa = (bits & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000;
    let magnitude = if exp >= 52 {
        mantissa.checked_shl(u32::try_from(exp.saturating_sub(52)).unwrap_or(64)).unwrap_or(0)
    } else {
        mantissa.checked_shr(u32::try_from(52_u64.saturating_sub(exp)).unwrap_or(64)).unwrap_or(0)
    };
    let signed = i64::try_from(magnitude).unwrap_or(i64::MAX);
    if negative { signed.wrapping_neg() } else { signed }
}

/// Saturating truncating `f64` to `u32` (bit-exact to Rust `v as u32`).
#[inline]
pub(crate) fn f64_to_u32_trunc(v: f64) -> u32 {
    if v.is_nan() || v <= 0.0 {
        return 0;
    }
    if v == f64::INFINITY {
        return u32::MAX;
    }
    u32::try_from(f64_to_i64_trunc(v)).unwrap_or(u32::MAX)
}

/// IEEE-754 round-to-nearest-even `f64` to `f32` (bit-exact to Rust `v as f32`).
#[inline]
pub(crate) fn f64_to_f32(v: f64) -> f32 {
    let bits = v.to_bits();
    let sign = u32::try_from(bits.wrapping_shr(63)).unwrap_or(0).wrapping_shl(31);
    let exp = bits.wrapping_shr(52) & 0x7ff;
    let frac = bits & 0x000f_ffff_ffff_ffff;
    if exp == 0x7ff {
        if frac == 0 {
            return f32::from_bits(sign | 0x7f80_0000);
        }
        return f32::from_bits(sign | 0x7fc0_0000 | u32::try_from(frac.wrapping_shr(29)).unwrap_or(0));
    }
    if exp == 0 {
        return f32::from_bits(sign);
    }
    let fe = i32::try_from(exp).unwrap_or(0).saturating_sub(1023).saturating_add(127);
    if fe >= 255 {
        return f32::from_bits(sign | 0x7f80_0000);
    }
    if fe > 0 {
        let mant = frac.wrapping_shr(29);
        let rem = frac & 0x1fff_ffff;
        let round_up = rem > 0x1000_0000 || (rem == 0x1000_0000 && (mant & 1) != 0);
        let raw = u32::try_from(fe)
            .unwrap_or(0)
            .wrapping_shl(23)
            .wrapping_add(u32::try_from(mant).unwrap_or(0))
            .wrapping_add(u32::from(round_up));
        return f32::from_bits(sign | raw);
    }
    let shift = 1_i32.saturating_sub(fe);
    if shift > 24 {
        return f32::from_bits(sign);
    }
    let full = 0x0010_0000_0000_0000_u64 | frac;
    let total_shift = 29_u32.saturating_add(u32::try_from(shift).unwrap_or(25));
    let mant = full.checked_shr(total_shift).unwrap_or(0);
    let mask = 1_u64.checked_shl(total_shift).unwrap_or(0).wrapping_sub(1);
    let half = 1_u64.checked_shl(total_shift.saturating_sub(1)).unwrap_or(0);
    let rem = full & mask;
    let round_up = rem > half || (rem == half && (mant & 1) != 0);
    f32::from_bits(sign | u32::try_from(mant).unwrap_or(0).wrapping_add(u32::from(round_up)))
}

/// Exact `i64` to `f32` via `i64_to_f64` + `f64_to_f32`.
#[inline]
pub(crate) fn i64_to_f32(n: i64) -> f32 {
    f64_to_f32(i64_to_f64(n))
}

/// Stack-buffered ASCII decimal formatter for `i64` (zero heap allocation).
#[inline]
pub(crate) fn format_i64_bytes(n: i64, buf: &mut [u8; 24]) -> &[u8] {
    let mut mag = n.unsigned_abs();
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(mag.checked_rem(10).unwrap_or(0)).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        mag = mag.checked_div(10).unwrap_or(0);
        if mag == 0 {
            break;
        }
    }
    if n < 0 {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'-';
        }
    }
    buf.get(pos..).unwrap_or(&[])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f64_to_i64_trunc_matches_as_cast() {
        let cases = [
            0.0,
            -0.0,
            0.5,
            -0.5,
            0.999_999,
            -0.999_999,
            1.0,
            -1.0,
            42.9,
            -42.9,
            1_700_000_000_123.75,
            -1_700_000_000_123.75,
            9_007_199_254_740_992.0,
            -9_007_199_254_740_992.0,
            9_223_372_036_854_775_808.0,
            -9_223_372_036_854_775_808.0,
            1e30,
            -1e30,
            f64::INFINITY,
            f64::NEG_INFINITY,
            f64::NAN,
        ];
        for v in cases {
            assert_eq!(f64_to_i64_trunc(v), v as i64, "failed for {v}");
        }
    }

    #[test]
    fn f64_to_u32_trunc_matches_as_cast() {
        let cases = [
            0.0,
            -0.0,
            -1.5,
            0.4,
            1.9,
            1000.0,
            4_294_967_295.0,
            4_294_967_296.0,
            1e20,
            f64::INFINITY,
            f64::NEG_INFINITY,
            f64::NAN,
        ];
        for v in cases {
            assert_eq!(f64_to_u32_trunc(v), v as u32, "failed for {v}");
        }
    }

    #[test]
    fn int_to_f64_matches_as_cast() {
        for n in [
            i64::MIN,
            i64::MIN + 1,
            -1_700_000_000_000,
            -1,
            0,
            1,
            1_700_000_000_000,
            (1_i64 << 53) - 1,
            1_i64 << 53,
            i64::MAX,
        ] {
            assert_eq!(i64_to_f64(n).to_bits(), (n as f64).to_bits(), "i64 {n}");
        }
        for n in [0_u64, 1, u64::from(u32::MAX), 1_u64 << 53, u64::MAX] {
            assert_eq!(u64_to_f64(n).to_bits(), (n as f64).to_bits(), "u64 {n}");
        }
    }

    #[test]
    fn f64_to_f32_matches_as_cast() {
        let cases = [
            0.0,
            -0.0,
            1.0,
            -1.0,
            0.333_333_333_333_333_3,
            0.5,
            1.5,
            12345.6789,
            -98765.4321,
            1e-40,
            -1e-40,
            1e-45,
            1e-50,
            f64::from(f32::MIN_POSITIVE),
            f64::from(f32::MAX),
            1e39,
            -1e39,
            f64::INFINITY,
            f64::NEG_INFINITY,
        ];
        for v in cases {
            assert_eq!(f64_to_f32(v).to_bits(), (v as f32).to_bits(), "f64_to_f32 {v}");
        }
        assert!(f64_to_f32(f64::NAN).is_nan());
    }

    #[test]
    fn format_i64_bytes_matches_to_string() {
        for n in [i64::MIN, -1_700_000_000_000, -42, -1, 0, 1, 42, 1_700_000_000_000, i64::MAX] {
            let mut buf = [0_u8; 24];
            let s = std::str::from_utf8(format_i64_bytes(n, &mut buf)).unwrap();
            assert_eq!(s, n.to_string());
        }
    }
}
