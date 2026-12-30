//! Five-field cron (minute hour day-of-month month day-of-week).
//!
//! Lists, ranges, steps, `*`, month and weekday names, `7` as Sunday, and
//! the `@hourly`, `@daily`, `@weekly`, `@monthly`, `@yearly` shorthands.
//! When both day fields are restricted, a day matches either (Vixie cron).

use crate::clock::Zone;

/// A parsed cron expression.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CronExpr {
    minutes: u64,
    hours: u32,
    days: u32,
    months: u16,
    weekdays: u8,
    day_restricted: bool,
    weekday_restricted: bool,
}

const MONTHS: [&str; 12] =
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
const WEEKDAYS: [&str; 7] = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];

/// How far ahead [`CronExpr::next_after`] looks: long enough for any
/// expression that can match at all (Feb 29 on a given weekday recurs within
/// 28 years), short enough to stay cheap for one that never does.
const SEARCH_DAYS: i64 = 366 * 29;

impl CronExpr {
    /// Parse; the error names the field that is wrong.
    pub fn parse(text: &str) -> Result<CronExpr, String> {
        let text = text.trim();
        let expanded = match text {
            "@hourly" => "0 * * * *",
            "@daily" | "@midnight" => "0 0 * * *",
            "@weekly" => "0 0 * * 0",
            "@monthly" => "0 0 1 * *",
            "@yearly" | "@annually" => "0 0 1 1 *",
            other => other,
        };
        let mut fields = expanded.split_whitespace();
        let (minute, hour, day, month, weekday) = match (
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
        ) {
            (Some(m), Some(h), Some(d), Some(mo), Some(w), None) => (m, h, d, mo, w),
            (f1, f2, f3, f4, f5, f6) => {
                let count = [f1, f2, f3, f4, f5, f6].into_iter().flatten().count() + fields.count();
                return Err(format!(
                    "cron \"{text}\" needs 5 fields (minute hour day month weekday), not {count}"
                ));
            }
        };
        let minutes = field(minute, 0, 59, &[], "minute")?;
        let hours = field(hour, 0, 23, &[], "hour")?;
        let days = field(day, 1, 31, &[], "day")?;
        let months = field(month, 1, 12, &MONTHS, "month")?;
        let mut weekdays = field(weekday, 0, 7, &WEEKDAYS, "weekday")?;
        if weekdays & (1 << 7) != 0 {
            weekdays = (weekdays | 1) & 0x7f;
        }
        Ok(CronExpr {
            minutes,
            hours: hours as u32,
            days: days as u32,
            months: months as u16,
            weekdays: weekdays as u8,
            day_restricted: day != "*",
            weekday_restricted: weekday != "*",
        })
    }

    fn day_matches(&self, day: u32, weekday: u32) -> bool {
        let d = self.days & (1 << day) != 0;
        let w = self.weekdays & (1 << weekday) != 0;
        match (self.day_restricted, self.weekday_restricted) {
            (true, true) => d || w,
            (true, false) => d,
            (false, true) => w,
            (false, false) => true,
        }
    }

    /// The first fire strictly after `t` in `zone`, or `None` when the
    /// expression never matches (`0 0 30 2 *`).
    ///
    /// Each wall-clock minute fires once: a minute in a spring-forward gap
    /// fires at the time `mktime` moves it to; a minute of the repeated
    /// fall-back hour fires at its first occurrence only.
    pub fn next_after(&self, t: i64, zone: Zone) -> Option<i64> {
        let start = zone.civil(t);
        let mut year = start.year;
        let mut month = start.month;
        let mut day = start.day;
        let mut weekday = start.weekday;
        let mut offset = 0i64;
        while offset < SEARCH_DAYS {
            let dim = crate::clock::days_in_month(year, month);
            if self.months & (1 << month) == 0 {
                let skip = i64::from(dim - day + 1);
                offset += skip;
                weekday = ((i64::from(weekday) + skip) % 7) as u32;
                day = 1;
                month += 1;
                if month > 12 {
                    month = 1;
                    year += 1;
                }
                continue;
            }
            if self.day_matches(day, weekday) {
                let first_hour = if offset == 0 { start.hour.saturating_sub(1) } else { 0 };
                let mut h_mask = self.hours & (!0u32 << first_hour);
                while h_mask != 0 {
                    let hour = h_mask.trailing_zeros();
                    h_mask &= h_mask - 1;
                    if hour >= 24 {
                        break;
                    }
                    let (m_i, d_i, h_i) = (i64::from(month), i64::from(day), i64::from(hour));
                    if offset == 0 && zone.timestamp(year, m_i, d_i, h_i, 59) <= t {
                        continue;
                    }
                    let first_minute =
                        if offset == 0 && hour == start.hour { start.minute } else { 0 };
                    let mut m_mask = self.minutes & (!0u64 << first_minute);
                    while m_mask != 0 {
                        let minute = m_mask.trailing_zeros();
                        m_mask &= m_mask - 1;
                        if minute >= 60 {
                            break;
                        }
                        let fire = zone.timestamp(year, m_i, d_i, h_i, i64::from(minute));
                        if fire > t {
                            return Some(fire);
                        }
                    }
                }
            }
            offset += 1;
            weekday = if weekday == 6 { 0 } else { weekday + 1 };
            if day < dim {
                day += 1;
            } else {
                day = 1;
                month += 1;
                if month > 12 {
                    month = 1;
                    year += 1;
                }
            }
        }
        None
    }
}

fn field(text: &str, min: u32, max: u32, names: &[&str], what: &str) -> Result<u64, String> {
    let bad = |why: &str| Err(format!("cron {what} \"{text}\": {why}"));
    let mut bits = 0u64;
    for part in text.split(',') {
        let (range, step) = match part.split_once('/') {
            Some((r, s)) => match s.parse::<u32>() {
                Ok(n) if n > 0 => (r, n),
                _ => return bad("the step must be a positive number"),
            },
            None => (part, 1),
        };
        let (lo, hi) = if range == "*" {
            (min, max)
        } else if let Some((a, b)) = range.split_once('-') {
            (value(a, names, min)?, value(b, names, min)?)
        } else {
            let v = value(range, names, min)?;
            (v, if step > 1 { max } else { v })
        };
        if lo < min || hi > max {
            return bad(&format!("values run from {min} to {max}"));
        }
        if lo > hi {
            return bad("a range must go up");
        }
        let mut v = lo;
        while v <= hi {
            bits |= 1 << v;
            v += step;
        }
    }
    if bits == 0 {
        return bad("matches nothing");
    }
    Ok(bits)
}

fn value(text: &str, names: &[&str], base: u32) -> Result<u32, String> {
    if let Ok(v) = text.parse::<u32>() {
        return Ok(v);
    }
    names
        .iter()
        .position(|n| text.eq_ignore_ascii_case(n))
        .map(|i| i as u32 + base)
        .ok_or_else(|| format!("cron value \"{text}\" is not a number or a name"))
}
