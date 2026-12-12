//! ISO 8601 date-times as the store's rows carry them, to milliseconds since 1970.

/// `2026-11-30T12:00:00Z`, `...:00.123+02:00`; none for anything else.
pub(crate) fn iso_ms(text: &str) -> Option<f64> {
    let (date, rest) = text.split_once(['T', 't'])?;
    let mut d = date.split('-');
    let (year, month, day) = (d.next()?, d.next()?, d.next()?);
    if d.next().is_some() || year.len() != 4 || month.len() != 2 || day.len() != 2 {
        return None;
    }
    let (year, month, day): (i64, i64, i64) =
        (year.parse().ok()?, month.parse().ok()?, day.parse().ok()?);
    let zone_at = rest.find(['Z', 'z', '+', '-'])?;
    let (clock, zone) = rest.split_at(zone_at);
    let mut c = clock.split(':');
    let (hour, minute, second) = (c.next()?, c.next()?, c.next()?);
    if c.next().is_some() || hour.len() != 2 || minute.len() != 2 {
        return None;
    }
    let (second, fraction) = match second.split_once('.') {
        Some((whole, fraction)) => (whole, Some(fraction)),
        None => (second, None),
    };
    if second.len() != 2 {
        return None;
    }
    let (hour, minute, second): (i64, i64, i64) =
        (hour.parse().ok()?, minute.parse().ok()?, second.parse().ok()?);
    let millis = match fraction {
        Some(f) if !f.is_empty() && f.bytes().all(|b| b.is_ascii_digit()) => {
            let padded: String = f.chars().chain("000".chars()).take(3).collect();
            padded.parse::<i64>().ok()?
        }
        Some(_) => return None,
        None => 0,
    };
    let offset = match zone {
        "Z" | "z" => 0,
        _ => {
            let sign = if zone.starts_with('-') { -1 } else { 1 };
            let body = &zone[1..];
            let (h, m) = body.split_once(':').unwrap_or_else(|| body.split_at(body.len().min(2)));
            if h.len() != 2 || m.len() != 2 {
                return None;
            }
            sign * (h.parse::<i64>().ok()? * 60 + m.parse::<i64>().ok()?)
        }
    };
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset * 60;
    #[allow(clippy::cast_precision_loss)]
    Some((seconds * 1000 + millis) as f64)
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

#[cfg(test)]
mod tests {
    use super::iso_ms;

    #[test]
    fn reads_the_forms_the_owner_sends() {
        assert_eq!(iso_ms("1970-01-01T00:00:00Z"), Some(0.0));
        assert_eq!(iso_ms("2026-11-30T12:00:00Z"), Some(1_796_040_000_000.0));
        assert_eq!(iso_ms("2026-11-30T12:00:00.250Z"), Some(1_796_040_000_250.0));
        assert_eq!(iso_ms("2026-11-30T14:00:00+02:00"), Some(1_796_040_000_000.0));
        assert_eq!(iso_ms("2026-11-30T09:30:00-02:30"), Some(1_796_040_000_000.0));
    }

    #[test]
    fn refuses_the_rest() {
        for bad in [
            "",
            "2026-11-30",
            "2026-13-30T00:00:00Z",
            "2026-11-30T25:00:00Z",
            "nonsense",
            "2026-11-30T00:00:00",
        ] {
            assert_eq!(iso_ms(bad), None, "{bad}");
        }
    }
}
