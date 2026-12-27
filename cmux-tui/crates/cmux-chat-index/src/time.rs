/// Parses an RFC 3339 / ISO 8601 timestamp (`2026-10-01T10:00:00.123Z`,
/// offsets `+02:00`, a space instead of `T`) to Unix milliseconds.
#[inline]
pub fn parse_rfc3339_ms(text: &str) -> Option<i64> {
    let mut bytes = text.as_bytes();
    while let Some(&b) = bytes.first() {
        if b.is_ascii_whitespace() {
            bytes = bytes.get(1..)?;
        } else if b >= 0x80 {
            return parse_rfc3339_bytes(text.trim().as_bytes());
        } else {
            break;
        }
    }
    while let Some(&b) = bytes.last() {
        if b.is_ascii_whitespace() {
            bytes = bytes.get(..bytes.len() - 1)?;
        } else if b >= 0x80 {
            return parse_rfc3339_bytes(text.trim().as_bytes());
        } else {
            break;
        }
    }
    parse_rfc3339_bytes(bytes)
}

#[inline(always)]
fn digits2(a: u8, b: u8) -> Option<u32> {
    let d0 = a.wrapping_sub(b'0');
    let d1 = b.wrapping_sub(b'0');
    if (d0 > 9) | (d1 > 9) {
        return None;
    }
    Some(u32::from(d0) * 10 + u32::from(d1))
}

#[inline(always)]
fn digits4(a: u8, b: u8, c: u8, d: u8) -> Option<u32> {
    let d0 = a.wrapping_sub(b'0');
    let d1 = b.wrapping_sub(b'0');
    let d2 = c.wrapping_sub(b'0');
    let d3 = d.wrapping_sub(b'0');
    if (d0 > 9) | (d1 > 9) | (d2 > 9) | (d3 > 9) {
        return None;
    }
    Some(u32::from(d0) * 1000 + u32::from(d1) * 100 + u32::from(d2) * 10 + u32::from(d3))
}

/// Parses an already-trimmed RFC 3339 / ISO 8601 byte slice to Unix milliseconds.
#[inline(always)]
pub(crate) fn parse_rfc3339_bytes(bytes: &[u8]) -> Option<i64> {
    let &[
        y0,
        y1,
        y2,
        y3,
        b'-',
        mo0,
        mo1,
        b'-',
        d0,
        d1,
        sep,
        h0,
        h1,
        b':',
        mi0,
        mi1,
        b':',
        s0,
        s1,
        ref rest @ ..,
    ] = bytes
    else {
        return None;
    };
    if !matches!(sep, b'T' | b't' | b' ') {
        return None;
    }
    let year = digits4(y0, y1, y2, y3)?;
    let month = digits2(mo0, mo1)?;
    let day = digits2(d0, d1)?;
    let hour = digits2(h0, h1)?;
    let minute = digits2(mi0, mi1)?;
    let second = digits2(s0, s1)?;
    if month == 0 || month > 12 || day == 0 || day > 31 || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let mut rest = rest;
    let mut millis = 0i64;
    if let Some((&b'.', frac)) = rest.split_first() {
        let mut len = 0usize;
        for &byte in frac {
            let d = byte.wrapping_sub(b'0');
            if d > 9 {
                break;
            }
            if len < 3 {
                millis = match len {
                    0 => i64::from(d) * 100,
                    1 => millis + i64::from(d) * 10,
                    _ => millis + i64::from(d),
                };
            }
            len += 1;
        }
        if len == 0 {
            return None;
        }
        rest = frac.get(len..)?;
    }
    let offset_minutes = match rest {
        [] | [b'Z' | b'z'] => 0i64,
        [sign @ (b'+' | b'-'), h1, h2, b':', m1, m2] | [sign @ (b'+' | b'-'), h1, h2, m1, m2] => {
            let minutes = i64::from(digits2(*h1, *h2)? * 60 + digits2(*m1, *m2)?);
            if *sign == b'-' { -minutes } else { minutes }
        }
        _ => return None,
    };
    let days = days_from_civil(year, month, day);
    let seconds =
        days * 86_400 + i64::from(hour * 3_600 + minute * 60 + second) - offset_minutes * 60;
    Some(seconds * 1_000 + millis)
}

/// Days since 1970-01-01 for a proleptic Gregorian date (H. Hinnant).
#[inline(always)]
fn days_from_civil(year: u32, month: u32, day: u32) -> i64 {
    let mp = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    if year > 0 || month > 2 {
        let y = if month <= 2 { year - 1 } else { year };
        let era = y / 400;
        let yoe = y - era * 400;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        i64::from(era) * 146_097 + i64::from(doe) - 719_468
    } else {
        // year == 0 && month <= 2 -> shifted year = -1 -> era = -1, yoe = 399.
        let yoe = 399i64;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + i64::from(doy);
        -146_097 + doe - 719_468
    }
}
