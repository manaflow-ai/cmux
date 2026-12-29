//! RFC 3339 timestamps in UTC (`YYYY-MM-DDTHH:MM:SS[.fff]Z`) to Unix ms.

#[inline]
fn digit(b: u8) -> Option<u64> {
    b.is_ascii_digit().then(|| u64::from(b - b'0'))
}

#[inline]
fn parse_2(b0: u8, b1: u8) -> Option<u64> {
    Some(digit(b0)? * 10 + digit(b1)?)
}

#[inline]
fn parse_4(b0: u8, b1: u8, b2: u8, b3: u8) -> Option<u64> {
    Some(digit(b0)? * 1000 + digit(b1)? * 100 + digit(b2)? * 10 + digit(b3)?)
}

/// Days from 1970-01-01 to `y-m-d` in the proleptic Gregorian calendar.
fn days_from_civil(y: i64, m: u64, d: u64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy as i64;
    era * 146_097 + doe - 719_468
}

fn days_in_month(y: u64, m: u64) -> u64 {
    match m {
        2 if (y.is_multiple_of(4) && !y.is_multiple_of(100)) || y.is_multiple_of(400) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Parses a UTC timestamp. Offsets other than `Z` are refused so a signed
/// expiry has exactly one reading. Years before 1970 are refused.
pub fn parse_rfc3339_utc_ms(s: &str) -> Option<u64> {
    let bytes = s.as_bytes().strip_suffix(b"Z")?;
    let (prefix, rest) = bytes.split_first_chunk::<19>()?;
    let [y0, y1, y2, y3, d0, mo0, mo1, d1, da0, da1, sep_t, h0, h1, c0, mi0, mi1, c1, se0, se1] =
        *prefix;
    if d0 != b'-' || d1 != b'-' || sep_t != b'T' || c0 != b':' || c1 != b':' {
        return None;
    }
    let y = parse_4(y0, y1, y2, y3)?;
    let mo = parse_2(mo0, mo1)?;
    let da = parse_2(da0, da1)?;
    let h = parse_2(h0, h1)?;
    let mi = parse_2(mi0, mi1)?;
    let se = parse_2(se0, se1)?;
    if y < 1970
        || !(1..=12).contains(&mo)
        || da == 0
        || da > days_in_month(y, mo)
        || h > 23
        || mi > 59
        || se > 59
    {
        return None;
    }
    let ms = if rest.is_empty() {
        0
    } else {
        let frac = rest.strip_prefix(b".")?;
        if !(1..=9).contains(&frac.len()) {
            return None;
        }
        let mut ms = 0u64;
        let mut scale = 100u64;
        for &b in frac {
            let d = digit(b)?;
            if scale > 0 {
                ms += d * scale;
                scale /= 10;
            }
        }
        ms
    };
    let days = days_from_civil(y as i64, mo, da) as u64;
    Some(((days * 86_400 + h * 3600 + mi * 60 + se) * 1000) + ms)
}
