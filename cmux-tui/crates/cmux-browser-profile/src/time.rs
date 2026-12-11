//! UTC times without a calendar crate: milliseconds since 1970, the snapshot
//! folder stamp `20261207T190403.123Z` (sorts by time as text, like
//! CEFStoreBackup's) and RFC 3339 for the stamp's `written_at`.

use std::time::{SystemTime, UNIX_EPOCH};

/// Milliseconds since 1970-01-01T00:00:00Z.
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// Days since 1970-01-01 to (year, month, day) (Howard Hinnant's civil_from_days).
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

/// (year, month, day) to days since 1970-01-01.
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m = i64::from(m);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(d) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

struct Parts {
    y: i64,
    mo: u32,
    d: u32,
    h: i64,
    mi: i64,
    s: i64,
    ms: i64,
}

fn parts(ms: i64) -> Parts {
    let days = ms.div_euclid(86_400_000);
    let rem = ms.rem_euclid(86_400_000);
    let (y, mo, d) = civil_from_days(days);
    Parts {
        y,
        mo,
        d,
        h: rem / 3_600_000,
        mi: rem / 60_000 % 60,
        s: rem / 1000 % 60,
        ms: rem % 1000,
    }
}

/// `20261207T190403.123Z`.
pub fn folder_stamp(ms: i64) -> String {
    let p = parts(ms);
    format!("{:04}{:02}{:02}T{:02}{:02}{:02}.{:03}Z", p.y, p.mo, p.d, p.h, p.mi, p.s, p.ms)
}

/// `2026-12-07T19:04:03.123Z`.
pub fn rfc3339(ms: i64) -> String {
    let p = parts(ms);
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z", p.y, p.mo, p.d, p.h, p.mi, p.s, p.ms)
}

fn digits(s: &str) -> Option<i64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

/// The time in a folder named `<folder_stamp>-...`, or None for a folder this crate did not name.
pub fn parse_folder_stamp(name: &str) -> Option<i64> {
    let end = name.find('Z')?;
    if name.as_bytes().get(end + 1) != Some(&b'-') {
        return None;
    }
    let s = &name[..end];
    // YYYYMMDDTHHMMSS.mmm
    if s.len() != 19 || s.as_bytes()[8] != b'T' || s.as_bytes()[15] != b'.' {
        return None;
    }
    let y = digits(&s[0..4])?;
    let mo = u32::try_from(digits(&s[4..6])?).ok()?;
    let d = u32::try_from(digits(&s[6..8])?).ok()?;
    let h = digits(&s[9..11])?;
    let mi = digits(&s[11..13])?;
    let sec = digits(&s[13..15])?;
    let ms = digits(&s[16..19])?;
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || sec > 60 {
        return None;
    }
    Some(days_from_civil(y, mo, d) * 86_400_000 + h * 3_600_000 + mi * 60_000 + sec * 1000 + ms)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folder_stamp_round_trips() {
        let ms = 1_796_670_243_123; // 2026-12-07T19:04:03.123Z
        assert_eq!(folder_stamp(ms), "20261207T190403.123Z");
        assert_eq!(rfc3339(ms), "2026-12-07T19:04:03.123Z");
        assert_eq!(parse_folder_stamp("20261207T190403.123Z-before-2.0.0"), Some(ms));
        assert_eq!(parse_folder_stamp("20261207T190403.123Z"), None);
        assert_eq!(parse_folder_stamp("downgrade-150"), None);
        assert_eq!(parse_folder_stamp("2026120xT190403.123Z-x"), None);
        for ms in [0, 86_399_999, 951_782_400_000, 4_102_444_800_000] {
            assert_eq!(parse_folder_stamp(&format!("{}-x", folder_stamp(ms))), Some(ms));
        }
    }
}
