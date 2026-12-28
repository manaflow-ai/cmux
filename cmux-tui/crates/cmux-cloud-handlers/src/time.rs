//! UTC timestamps as the app has always written them: ISO 8601 in result
//! fields (`2026-11-06T12:00:00Z`, whole seconds), and a date's plain
//! description in answer text (`2026-11-06 12:00:00 +0000`).

/// `(year, month, day, hour, minute, second)` of `unix` seconds, in UTC.
#[allow(
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    reason = "days of an i64 of seconds stay far inside i64, and each part is in range of u32 by construction"
)]
fn civil(unix: i64) -> (i64, u32, u32, u32, u32, u32) {
    let days = unix.div_euclid(86_400);
    let seconds = unix.rem_euclid(86_400);
    // Howard Hinnant's days-to-civil.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    let year = yoe + era * 400 + i64::from(month <= 2);
    let (hour, minute, second) =
        ((seconds / 3_600) as u32, (seconds / 60 % 60) as u32, (seconds % 60) as u32);
    (year, month, day, hour, minute, second)
}

#[inline]
#[allow(
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    reason = "value is 0..=99, each digit is 0..=9"
)]
fn write_2(slot: &mut [u8], value: u32) {
    if let [hi, lo] = slot {
        *hi = b'0' + (value / 10) as u8;
        *lo = b'0' + (value % 10) as u8;
    }
}

#[inline]
#[allow(
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    reason = "y is checked to be in 0..=9999"
)]
fn write_date_time(buf: &mut [u8], (y, mo, d, h, mi, s): (u32, u32, u32, u32, u32, u32), sep: u8) {
    if let Some(year) = buf.get_mut(0..4)
        && let [y0, y1, y2, y3] = year
    {
        *y0 = b'0' + (y / 1000) as u8;
        *y1 = b'0' + ((y / 100) % 10) as u8;
        *y2 = b'0' + ((y / 10) % 10) as u8;
        *y3 = b'0' + (y % 10) as u8;
    }
    if let Some(slot) = buf.get_mut(4) {
        *slot = b'-';
    }
    if let Some(slot) = buf.get_mut(5..7) {
        write_2(slot, mo);
    }
    if let Some(slot) = buf.get_mut(7) {
        *slot = b'-';
    }
    if let Some(slot) = buf.get_mut(8..10) {
        write_2(slot, d);
    }
    if let Some(slot) = buf.get_mut(10) {
        *slot = sep;
    }
    if let Some(slot) = buf.get_mut(11..13) {
        write_2(slot, h);
    }
    if let Some(slot) = buf.get_mut(13) {
        *slot = b':';
    }
    if let Some(slot) = buf.get_mut(14..16) {
        write_2(slot, mi);
    }
    if let Some(slot) = buf.get_mut(16) {
        *slot = b':';
    }
    if let Some(slot) = buf.get_mut(17..19) {
        write_2(slot, s);
    }
}

/// `unix` seconds (fractions dropped) as ISO 8601 in UTC: `2026-11-06T12:00:00Z`.
#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "a date's seconds; an out-of-range value saturates, and fast path checks 0..=9999"
)]
pub fn iso8601(unix: f64) -> String {
    let (y, mo, d, h, mi, s) = civil(unix.floor() as i64);
    if (0..=9999).contains(&y) {
        let mut buf = [0u8; 20];
        write_date_time(&mut buf, (y as u32, mo, d, h, mi, s), b'T');
        buf[19] = b'Z';
        return std::str::from_utf8(&buf).unwrap_or_default().to_owned();
    }
    format!("{y:04}-{mo:02}-{d:02}T{h:02}:{mi:02}:{s:02}Z")
}

/// `unix` seconds as a date's plain description: `2026-11-06 12:00:00 +0000`.
#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "fast path checks 0..=9999"
)]
pub fn described(unix: i64) -> String {
    let (y, mo, d, h, mi, s) = civil(unix);
    if (0..=9999).contains(&y) {
        let mut buf = [0u8; 25];
        write_date_time(&mut buf, (y as u32, mo, d, h, mi, s), b' ');
        if let Some(suffix) = buf.get_mut(19..25) {
            suffix.copy_from_slice(b" +0000");
        }
        return std::str::from_utf8(&buf).unwrap_or_default().to_owned();
    }
    format!("{y:04}-{mo:02}-{d:02} {h:02}:{mi:02}:{s:02} +0000")
}

#[cfg(test)]
#[path = "time_tests.rs"]
mod tests;
