//! Times as RFC 3339 text for the wire, without a date crate.

const DEC_PAIRS: &[u8; 200] = b"\
0001020304050607080910111213141516171819\
2021222324252627282930313233343536373839\
4041424344454647484950515253545556575859\
6061626364656667686970717273747576777879\
8081828384858687888990919293949596979899";

#[inline]
fn write_pair(dst: &mut [u8], at: usize, val: usize) {
    let idx = val.saturating_mul(2);
    if let (Some(pair), Some(out)) =
        (DEC_PAIRS.get(idx..idx.saturating_add(2)), dst.get_mut(at..at.saturating_add(2)))
    {
        out.copy_from_slice(pair);
    }
}

/// Exact saturating conversion from a finite non-negative `f64` to `u64` without `as` truncation.
#[inline]
pub(crate) fn f64_to_u64_sat(value: f64) -> u64 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    let bits = value.to_bits();
    let exp_biased = (bits >> 52) & 0x7ff;
    if exp_biased < 1023 {
        return 0;
    }
    let exp = exp_biased.wrapping_sub(1023);
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    if exp >= 52 {
        mantissa.wrapping_shl(u32::try_from(exp.wrapping_sub(52)).unwrap_or(0))
    } else {
        mantissa >> u32::try_from(52u64.wrapping_sub(exp)).unwrap_or(0)
    }
}

/// Exact saturating conversion from a finite `f64` to `i64` without `as` truncation.
#[inline]
pub(crate) fn f64_to_i64_sat(value: f64) -> i64 {
    if !value.is_finite() {
        return 0;
    }
    if value >= 0.0 {
        i64::try_from(f64_to_u64_sat(value)).unwrap_or(i64::MAX)
    } else {
        let mag = f64_to_u64_sat(-value);
        if mag >= (1u64 << 63) {
            i64::MIN
        } else {
            i64::try_from(mag).map_or(i64::MIN, i64::wrapping_neg)
        }
    }
}

pub fn iso(ms: u64) -> String {
    // Minimal RFC3339 without pulling a date crate.
    let secs = i64::try_from(ms / 1000).unwrap_or(i64::MAX);
    let days = secs.div_euclid(86_400);
    let rem = u32::try_from(secs.rem_euclid(86_400)).unwrap_or(0);
    let (y, m, d) = civil_from_days(days);
    let hour = usize::try_from(rem / 3600).unwrap_or(0);
    let rem_h = rem % 3600;
    let min = usize::try_from(rem_h / 60).unwrap_or(0);
    let sec = usize::try_from(rem_h % 60).unwrap_or(0);
    let milli = usize::try_from(ms % 1000).unwrap_or(0);
    if let Ok(year) = usize::try_from(y)
        && year <= 9999
    {
        let mut buf = *b"0000-00-00T00:00:00.000Z";
        write_pair(&mut buf, 0, year / 100);
        write_pair(&mut buf, 2, year % 100);
        write_pair(&mut buf, 5, usize::try_from(m).unwrap_or(0));
        write_pair(&mut buf, 8, usize::try_from(d).unwrap_or(0));
        write_pair(&mut buf, 11, hour);
        write_pair(&mut buf, 14, min);
        write_pair(&mut buf, 17, sec);
        if let Some(slot) = buf.get_mut(20) {
            *slot = b'0'.wrapping_add(u8::try_from(milli / 100).unwrap_or(0));
        }
        write_pair(&mut buf, 21, milli % 100);
        if let Ok(s) = std::str::from_utf8(&buf) {
            return s.to_owned();
        }
    }
    format!("{y:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}.{milli:03}Z")
}

/// The proleptic Gregorian (year, month, day) of a day count since 1970-01-01 (Howard Hinnant's
/// algorithm).
pub fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z.wrapping_add(719_468);
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe =
        doe.wrapping_sub(doe / 1460).wrapping_add(doe / 36_524).wrapping_sub(doe / 146_096) / 365;
    let y = yoe.wrapping_add(era.wrapping_mul(400));
    let doy = doe.wrapping_sub(yoe.wrapping_mul(365).wrapping_add(yoe / 4).wrapping_sub(yoe / 100));
    let mp = doy.wrapping_mul(5).wrapping_add(2) / 153;
    let d =
        u32::try_from(doy.wrapping_sub(mp.wrapping_mul(153).wrapping_add(2) / 5).wrapping_add(1))
            .unwrap_or(1);
    let m =
        u32::try_from(if mp < 10 { mp.wrapping_add(3) } else { mp.wrapping_sub(9) }).unwrap_or(1);
    (if m <= 2 { y.wrapping_add(1) } else { y }, m, d)
}

#[inline]
fn parse_2(a: u8, b: u8) -> Option<i64> {
    let d0 = a.wrapping_sub(b'0');
    let d1 = b.wrapping_sub(b'0');
    if d0 <= 9 && d1 <= 9 {
        Some(i64::from(d0).wrapping_mul(10).wrapping_add(i64::from(d1)))
    } else {
        None
    }
}

#[inline]
fn parse_4(a: u8, b: u8, c: u8, d: u8) -> Option<i64> {
    let hi = parse_2(a, b)?;
    let lo = parse_2(c, d)?;
    Some(hi.wrapping_mul(100).wrapping_add(lo))
}

/// A strict RFC 3339 time in ms since the epoch: `YYYY-MM-DDTHH:MM:SS`, an
/// optional fraction, then `Z` or `+HH:MM`/`-HH:MM`; a real calendar date at
/// or after 1970. Anything else is `None`.
pub fn rfc3339_ms(text: &str) -> Option<u64> {
    let b = text.as_bytes();
    let head = b.get(..19)?;
    let &[y0, y1, y2, y3, b'-', m0, m1, b'-', d0, d1, b'T', h0, h1, b':', mi0, mi1, b':', s0, s1] =
        head
    else {
        return None;
    };
    let y = parse_4(y0, y1, y2, y3)?;
    let mo = parse_2(m0, m1)?;
    let d = parse_2(d0, d1)?;
    let h = parse_2(h0, h1)?;
    let mi = parse_2(mi0, mi1)?;
    let s = parse_2(s0, s1)?;
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let days_in = [31, if leap { 29 } else { 28 }, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let mo_idx = usize::try_from(mo.checked_sub(1)?).ok()?;
    if !(1..=12).contains(&mo)
        || d < 1
        || days_in.get(mo_idx).is_none_or(|&last| d > last)
        || h > 23
        || mi > 59
        || s > 59
    {
        return None;
    }
    let mut rest = b.get(19..).unwrap_or_default();
    let mut ms = 0i64;
    if let Some((b'.', frac)) = rest.split_first() {
        let mut n = 0usize;
        let mut acc = 0i64;
        for &c in frac {
            let dig = c.wrapping_sub(b'0');
            if dig > 9 {
                break;
            }
            if n < 3 {
                acc = acc.wrapping_mul(10).wrapping_add(i64::from(dig));
            }
            n = n.saturating_add(1);
        }
        if n == 0 {
            return None;
        }
        let scale = match n {
            1 => 100,
            2 => 10,
            _ => 1,
        };
        ms = acc.wrapping_mul(scale);
        rest = frac.get(n..).unwrap_or_default();
    }
    let offset = match rest {
        b"Z" => 0i64,
        [sign @ (b'+' | b'-'), oh0, oh1, b':', om0, om1] => {
            let oh = parse_2(*oh0, *oh1)?;
            let om = parse_2(*om0, *om1)?;
            if oh > 23 || om > 59 {
                return None;
            }
            let mins = oh.wrapping_mul(60).wrapping_add(om);
            if *sign == b'-' { mins.wrapping_neg() } else { mins }
        }
        _ => return None,
    };
    // Days since 1970-01-01 (H. Hinnant's days_from_civil).
    let yy = if mo <= 2 { y.wrapping_sub(1) } else { y };
    let era = yy.div_euclid(400);
    let yoe = yy.wrapping_sub(era.wrapping_mul(400));
    let m_adj = mo.wrapping_add(9) % 12;
    let doy = m_adj.wrapping_mul(153).wrapping_add(2) / 5;
    let doy = doy.wrapping_add(d).wrapping_sub(1);
    let days = era
        .wrapping_mul(146_097)
        .wrapping_add(yoe.wrapping_mul(365))
        .wrapping_add(yoe / 4)
        .wrapping_sub(yoe / 100)
        .wrapping_add(doy)
        .wrapping_sub(719_468);
    let secs = days
        .checked_mul(86_400)?
        .checked_add(h.wrapping_mul(3_600))?
        .checked_add(mi.wrapping_mul(60))?
        .checked_add(s)?
        .checked_sub(offset.wrapping_mul(60))?;
    u64::try_from(secs.checked_mul(1_000)?.checked_add(ms)?).ok()
}

#[cfg(test)]
mod clock_text_parity_tests {
    use super::*;

    #[test]
    fn iso_and_rfc3339_ms_roundtrip_across_calendar_boundaries() {
        let samples = [
            0u64,
            1,
            999,
            1_000,
            86_400_000,
            946_684_800_000,     // 2000-01-01T00:00:00.000Z (century leap)
            951_782_400_000,     // 2000-02-29T00:00:00.000Z
            1_709_251_199_999,   // 2024-02-29T23:59:59.999Z
            1_735_538_045_123,   // 2024-12-30T05:54:05.123Z
            4_102_444_799_999,   // 2099-12-31T23:59:59.999Z
            253_402_300_799_999, // 9999-12-31T23:59:59.999Z
        ];
        for ms in samples {
            let formatted = iso(ms);
            assert_eq!(formatted.len(), 24, "formatted={formatted}");
            assert_eq!(rfc3339_ms(&formatted), Some(ms), "roundtrip failed for {formatted}");
        }
        assert_eq!(rfc3339_ms("2025-07-04T12:34:56.7Z"), rfc3339_ms("2025-07-04T12:34:56.700Z"));
        assert_eq!(rfc3339_ms("2025-07-04T12:34:56.78Z"), rfc3339_ms("2025-07-04T12:34:56.780Z"));
        assert_eq!(
            rfc3339_ms("2025-07-04T14:34:56.123+02:00"),
            rfc3339_ms("2025-07-04T12:34:56.123Z")
        );
        assert_eq!(
            rfc3339_ms("2025-07-04T07:04:56.123-05:30"),
            rfc3339_ms("2025-07-04T12:34:56.123Z")
        );
        assert!(rfc3339_ms("2025-02-29T00:00:00Z").is_none());
        assert!(rfc3339_ms("2025-07-04T12:34:56.Z").is_none());
        assert!(rfc3339_ms("1969-12-31T23:59:59Z").is_none());
    }
}
