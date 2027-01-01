//! Checked, cast-free numeric conversions matching Rust's saturating `as`
//! semantics without triggering `clippy::cast_possible_truncation`.

/// Converts `v` to `u64` with Rust saturating-cast semantics.
#[inline]
pub(crate) fn f64_to_u64_clamped(v: f64) -> u64 {
    let bits = v.to_bits();
    let neg = (bits >> 63) != 0;
    let exp = (bits >> 52) & 0x7ff;
    let frac = bits & ((1u64 << 52) - 1);
    if neg || exp < 1023 || (exp == 0x7ff && frac != 0) {
        return 0;
    }
    let shift = exp.wrapping_sub(1023);
    if shift >= 64 {
        return u64::MAX;
    }
    let mant = (1u64 << 52) | frac;
    if shift >= 52 { mant << shift.wrapping_sub(52) } else { mant >> 52u64.wrapping_sub(shift) }
}

/// Converts `v` to `u32` with Rust saturating-cast semantics.
#[inline]
pub(crate) fn f64_to_u32_clamped(v: f64) -> u32 {
    u32::try_from(f64_to_u64_clamped(v)).unwrap_or(u32::MAX)
}

/// Converts `v` to `i64` with Rust saturating-cast semantics.
#[inline]
pub(crate) fn f64_to_i64_clamped(v: f64) -> i64 {
    let bits = v.to_bits();
    let neg = (bits >> 63) != 0;
    let exp = (bits >> 52) & 0x7ff;
    let frac = bits & ((1u64 << 52) - 1);
    if exp < 1023 {
        return 0;
    }
    if exp == 0x7ff {
        return if frac != 0 {
            0
        } else if neg {
            i64::MIN
        } else {
            i64::MAX
        };
    }
    let shift = exp.wrapping_sub(1023);
    if shift >= 63 {
        return if neg { i64::MIN } else { i64::MAX };
    }
    let mant = (1u64 << 52) | frac;
    let mag = if shift >= 52 {
        mant << shift.wrapping_sub(52)
    } else {
        mant >> 52u64.wrapping_sub(shift)
    };
    let signed = i64::try_from(mag).unwrap_or(i64::MAX);
    if neg { 0i64.wrapping_sub(signed) } else { signed }
}

/// Converts `v` to `f32` matching IEEE-754 round-to-nearest-even (`v as f32`).
#[inline]
pub(crate) fn f64_to_f32_round(v: f64) -> f32 {
    const MANT_MASK: u64 = 0x000f_ffff_ffff_ffff;
    const ROUND_HALF: u64 = 1u64 << 28;
    const ROUND_MASK: u64 = (1u64 << 29) - 1;
    if v.is_nan() {
        return f32::NAN;
    }
    let bits = v.to_bits();
    let sign = u32::try_from((bits >> 63) & 1).unwrap_or(0) << 31;
    let exp64 = (bits >> 52) & 0x7ff;
    if exp64 == 0x7ff {
        return f32::from_bits(sign | 0x7f80_0000);
    }
    if exp64 < 873 {
        return f32::from_bits(sign);
    }
    if exp64 > 1150 {
        return f32::from_bits(sign | 0x7f80_0000);
    }
    let mant64 = bits & MANT_MASK;
    if exp64 < 897 {
        let shift = 897u64.wrapping_sub(exp64).wrapping_add(29);
        let full = mant64 | (1u64 << 52);
        let mut mant32 = u32::try_from(full >> shift).unwrap_or(0);
        let half = 1u64 << shift.wrapping_sub(1);
        let mask = (1u64 << shift).wrapping_sub(1);
        let rem = full & mask;
        if rem > half || (rem == half && (mant32 & 1) != 0) {
            mant32 = mant32.wrapping_add(1);
        }
        return f32::from_bits(sign | mant32);
    }
    let exp32 = u32::try_from(exp64.wrapping_sub(896)).unwrap_or(0);
    let mut mant32 = u32::try_from(mant64 >> 29).unwrap_or(0);
    let rem = mant64 & ROUND_MASK;
    if rem > ROUND_HALF || (rem == ROUND_HALF && (mant32 & 1) != 0) {
        mant32 = mant32.wrapping_add(1);
    }
    let combined = (exp32 << 23).wrapping_add(mant32);
    f32::from_bits(sign | combined)
}

/// Saturating conversion from `usize` to `i64` without truncating casts.
#[inline]
pub(crate) fn usize_to_i64(n: usize) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

/// Clamps signed `index` into `0..=max` without truncating casts.
#[inline]
pub(crate) fn clamp_i64_to_usize(index: i64, max: usize) -> usize {
    if index <= 0 { 0 } else { usize::try_from(index).unwrap_or(usize::MAX).min(max) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f64_to_i64_and_u32_match_saturating_as() {
        let cases = [
            f64::NAN,
            f64::INFINITY,
            f64::NEG_INFINITY,
            0.0,
            -0.0,
            0.5,
            -0.5,
            1.0,
            -1.0,
            42.9,
            -42.9,
            1_000_000.0,
            -1_000_000.0,
            (u32::MAX as f64) + 100.0,
            i64::MAX as f64,
            i64::MIN as f64,
            1e20,
            -1e20,
        ];
        for v in cases {
            assert_eq!(f64_to_i64_clamped(v), v as i64, "i64 mismatch for {v}");
            assert_eq!(f64_to_u32_clamped(v), v as u32, "u32 mismatch for {v}");
        }
    }

    #[test]
    fn f64_to_f32_round_matches_hardware_cast() {
        let cases = [
            0.0,
            -0.0,
            1.0,
            -1.0,
            0.1,
            0.333_333_333_333_333_3,
            -0.666_666_666_666_666_6,
            1.0 / 3.0,
            f64::from(f32::MIN_POSITIVE),
            f64::from(f32::MIN_POSITIVE) * 0.5,
            f64::from(f32::MIN_POSITIVE) * 0.25,
            f64::from(f32::MAX),
            f64::from(f32::MAX) * 2.0,
            f64::INFINITY,
            f64::NEG_INFINITY,
        ];
        for v in cases {
            assert_eq!(f64_to_f32_round(v).to_bits(), (v as f32).to_bits(), "f32 mismatch for {v}");
        }
        assert!(f64_to_f32_round(f64::NAN).is_nan());
    }
}
