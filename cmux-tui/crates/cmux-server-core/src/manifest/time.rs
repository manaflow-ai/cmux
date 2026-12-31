//! RFC 3339 timestamps in UTC (`YYYY-MM-DDTHH:MM:SS[.fff]Z`) to Unix ms.

#[inline]
fn digit(b: u8) -> Option<u64> {
    b.is_ascii_digit().then(|| u64::from(b.saturating_sub(b'0')))
}

#[inline]
fn parse_2(b0: u8, b1: u8) -> Option<u64> {
    Some(digit(b0)?.saturating_mul(10).saturating_add(digit(b1)?))
}

#[inline]
fn parse_4(b0: u8, b1: u8, b2: u8, b3: u8) -> Option<u64> {
    Some(
        digit(b0)?
            .saturating_mul(1000)
            .saturating_add(digit(b1)?.saturating_mul(100))
            .saturating_add(digit(b2)?.saturating_mul(10))
            .saturating_add(digit(b3)?),
    )
}

/// Days from 1970-01-01 to `y-m-d` in the proleptic Gregorian calendar (`y >= 1970`).
fn days_from_civil(y: u64, m: u64, d: u64) -> Option<u64> {
    let y = if m <= 2 { y.checked_sub(1)? } else { y };
    let era = y / 400;
    let yoe = y.checked_sub(era.checked_mul(400)?)?;
    let mp = if m > 2 { m.checked_sub(3)? } else { m.checked_add(9)? };
    let doy = (153u64.checked_mul(mp)?.checked_add(2)? / 5).checked_add(d)?.checked_sub(1)?;
    let doe =
        yoe.checked_mul(365)?.checked_add(yoe / 4)?.checked_sub(yoe / 100)?.checked_add(doy)?;
    era.checked_mul(146_097)?.checked_add(doe)?.checked_sub(719_468)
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
                ms = ms.saturating_add(d.saturating_mul(scale));
                scale /= 10;
            }
        }
        ms
    };
    let days = days_from_civil(y, mo, da)?;
    let secs = days
        .checked_mul(86_400)?
        .checked_add(h.saturating_mul(3600))?
        .checked_add(mi.saturating_mul(60))?
        .checked_add(se)?;
    secs.checked_mul(1000)?.checked_add(ms)
}
