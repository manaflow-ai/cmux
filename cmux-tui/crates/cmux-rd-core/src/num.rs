//! Checked, cast-free IEEE-754 floating-point to integer conversions matching
//! Rust's saturating `as` truncation semantics without triggering truncation lints.

/// Converts `v` to `u64` with Rust saturating-cast semantics:
/// `NaN` and values `<= 0.0` become `0`; values `>= 2^64` saturate to `u64::MAX`;
/// finite values in `[0.0, 2^64)` truncate toward zero.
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

/// Converts `v` to `usize` with Rust saturating-cast semantics.
#[inline]
pub(crate) fn f64_to_usize_clamped(v: f64) -> usize {
    usize::try_from(f64_to_u64_clamped(v)).unwrap_or(usize::MAX)
}

/// Converts `v` to `u32` with Rust saturating-cast semantics.
#[inline]
pub(crate) fn f64_to_u32_clamped(v: f64) -> u32 {
    u32::try_from(f64_to_u64_clamped(v)).unwrap_or(u32::MAX)
}

/// Converts `v` to `i64` with Rust saturating-cast semantics:
/// `NaN` becomes `0`; infinities and out-of-range values saturate to `i64::MIN..=i64::MAX`;
/// finite values truncate toward zero.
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
