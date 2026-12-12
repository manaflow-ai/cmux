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

/// Days since 1970-01-01 to (year, month, day) (Howard Hinnant's civil_from_days), in saturating arithmetic:
/// a time this crate writes is a year between 1970 and 9999, far inside every bound.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z.saturating_add(719_468);
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe =
        doe.saturating_sub(doe / 1460).saturating_add(doe / 36_524).saturating_sub(doe / 146_096)
            / 365;
    let y = yoe.saturating_add(era.saturating_mul(400));
    let doy = doe
        .saturating_sub(yoe.saturating_mul(365).saturating_add(yoe / 4).saturating_sub(yoe / 100));
    let mp = doy.saturating_mul(5).saturating_add(2) / 153;
    let d = doy.saturating_sub(mp.saturating_mul(153).saturating_add(2) / 5).saturating_add(1);
    let m = if mp < 10 { mp.saturating_add(3) } else { mp.saturating_sub(9) };
    let (d, m) = (u32::try_from(d).unwrap_or(1), u32::try_from(m).unwrap_or(1));
    (if m <= 2 { y.saturating_add(1) } else { y }, m, d)
}

/// (year, month, day) to days since 1970-01-01, saturating.
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y.saturating_sub(1) } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m = i64::from(m);
    let shifted = if m > 2 { m.saturating_sub(3) } else { m.saturating_add(9) };
    let doy = (shifted.saturating_mul(153).saturating_add(2) / 5)
        .saturating_add(i64::from(d))
        .saturating_sub(1);
    let doe = yoe
        .saturating_mul(365)
        .saturating_add(yoe / 4)
        .saturating_sub(yoe / 100)
        .saturating_add(doy);
    era.saturating_mul(146_097).saturating_add(doe).saturating_sub(719_468)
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
    // YYYYMMDDTHHMMSS.mmmZ-
    let b = name.as_bytes();
    if b.len() < 21
        || b.get(8) != Some(&b'T')
        || b.get(15) != Some(&b'.')
        || b.get(19) != Some(&b'Z')
        || b.get(20) != Some(&b'-')
    {
        return None;
    }
    let field = |from: usize, to: usize| name.get(from..to).and_then(digits);
    let y = field(0, 4)?;
    let mo = u32::try_from(field(4, 6)?).ok()?;
    let d = u32::try_from(field(6, 8)?).ok()?;
    let h = field(9, 11)?;
    let mi = field(11, 13)?;
    let sec = field(13, 15)?;
    let ms = field(16, 19)?;
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || sec > 60 {
        return None;
    }
    // Every field is bounded above (four-digit year at most), so the sum fits; checked anyway.
    days_from_civil(y, mo, d)
        .checked_mul(86_400_000)?
        .checked_add(h.checked_mul(3_600_000)?)?
        .checked_add(mi.checked_mul(60_000)?)?
        .checked_add(sec.checked_mul(1000)?)?
        .checked_add(ms)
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
