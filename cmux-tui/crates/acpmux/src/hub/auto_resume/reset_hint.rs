//! Provider reset and retry hints. Times are absolute milliseconds since Unix epoch.
use chrono::{Datelike, LocalResult, TimeZone, Utc};
use chrono_tz::Tz;
use serde_json::Value;

const MAX_HINT_DELAY_MS: u64 = 8 * 24 * 60 * 60 * 1000;
/// A reset that names its calendar day ("resets Dec 14 at 3pm") is the provider's own word for
/// a weekly or monthly window, so it is believed further out than a bare wait.
const MAX_DATED_DELAY_MS: u64 = 32 * 24 * 60 * 60 * 1000;

fn seconds(s: &str) -> Option<u64> {
    s.trim().parse::<u64>().ok().filter(|v| *v > 0)
}

fn duration_ms(s: &str) -> Option<u64> {
    let s = s.trim();
    let split = match s.find(|c: char| !c.is_ascii_digit() && c != '.') {
        Some(split) => split,
        None => {
            let seconds = s.parse::<u64>().ok()?;
            let ms = seconds.checked_mul(1000)?;
            return (ms <= MAX_HINT_DELAY_MS).then_some(ms);
        }
    };
    let (number, unit) = s.split_at_checked(split)?;
    let n = number.parse::<f64>().ok()?;
    if !n.is_finite() || n <= 0.0 {
        return None;
    }
    let unit = unit.trim().to_ascii_lowercase();
    let multiplier = if unit.starts_with("ms") || unit.starts_with("millisecond") {
        1.0
    } else if unit.starts_with('m') {
        60_000.0
    } else if unit.starts_with('h') {
        3_600_000.0
    } else if unit.starts_with('d') {
        86_400_000.0
    } else {
        1_000.0
    };
    let ms = n * multiplier;
    (ms.is_finite() && ms <= MAX_HINT_DELAY_MS as f64).then_some(ms as u64)
}

fn fixed_offset(zone: &str) -> Option<time::UtcOffset> {
    let (sign, digits) = zone.split_at_checked(1)?;
    let sign: i8 = match sign {
        "+" => 1,
        "-" => -1,
        _ => return None,
    };
    let (h, m) = match digits.split_once(':') {
        Some(parts) => parts,
        None if digits.len() == 4 => digits.split_at_checked(2)?,
        None => (digits, "00"),
    };
    // Integer parsing alone also accepts a leading sign on either component.
    if !(1..=2).contains(&h.len())
        || m.len() != 2
        || !h.bytes().chain(m.bytes()).all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let hours = h.parse::<i8>().ok().filter(|&h| h < 24)?;
    let minutes = m.parse::<i8>().ok().filter(|&m| m < 60)?;
    time::UtcOffset::from_hms(sign.checked_mul(hours)?, sign.checked_mul(minutes)?, 0).ok()
}

fn named_deadline_ms(
    zone: Tz,
    date: chrono::NaiveDate,
    hour: u8,
    minute: u8,
    now_ms: u64,
) -> Option<u64> {
    let local = date.and_hms_opt(u32::from(hour), u32::from(minute), 0)?;
    let timestamps = match zone.from_local_datetime(&local) {
        LocalResult::Single(value) => [value.timestamp_millis(), i64::MAX],
        LocalResult::Ambiguous(first, second) => {
            [first.timestamp_millis(), second.timestamp_millis()]
        }
        LocalResult::None => return None,
    };
    timestamps
        .into_iter()
        .filter(|timestamp| *timestamp != i64::MAX)
        .filter_map(|timestamp| u64::try_from(timestamp).ok())
        .filter(|timestamp| *timestamp > now_ms)
        .min()
        .or_else(|| {
            timestamps
                .into_iter()
                .filter(|timestamp| *timestamp != i64::MAX)
                .filter_map(|timestamp| u64::try_from(timestamp).ok())
                .min()
        })
}

/// Antigravity's quota errors name the wait, not the clock: "Individual quota reached. ... Resets
/// in 11m24s." or "Third-party quota reached. Please switch to Gemini models ... Resets in
/// 4h25m5s." Unread, a rate-limited Antigravity chat retried on its 60 s backoff long before
/// its reset and struck out (2026-12-02: 15 chats, each 2-6 strikes in minutes).
fn resets_in(error: &str, now_ms: u64) -> Option<u64> {
    let lower = error.to_ascii_lowercase();
    let at = lower.find("resets in ")? + "resets in ".len();
    let mut rest = lower.get(at..)?.trim_start();
    let mut total = 0u64;
    let mut any = false;
    loop {
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 {
            break;
        }
        let (number, after) = rest.split_at_checked(digits)?;
        let after = after.trim_start();
        let letters = after.bytes().take_while(u8::is_ascii_alphabetic).count();
        let (unit, next) = after.split_at_checked(letters)?;
        let unit_ms: u64 = match unit {
            "ms" => 1,
            "s" | "sec" | "secs" | "second" | "seconds" => 1_000,
            "m" | "min" | "mins" | "minute" | "minutes" => 60_000,
            "h" | "hr" | "hrs" | "hour" | "hours" => 3_600_000,
            "d" | "day" | "days" => 86_400_000,
            _ => break,
        };
        total = total.checked_add(number.parse::<u64>().ok()?.checked_mul(unit_ms)?)?;
        any = true;
        rest = next.trim_start_matches([' ', ',']);
        rest = rest.strip_prefix("and ").unwrap_or(rest);
    }
    (any && total > 0).then_some(())?;
    bounded_deadline(now_ms.checked_add(total)?, now_ms)
}

struct ResetDay {
    month: u32,
    day: u32,
    year: Option<i32>,
}

impl ResetDay {
    fn years(&self, local_year: i32) -> std::ops::RangeInclusive<i32> {
        match self.year {
            Some(year) => year..=year,
            None => local_year..=local_year + 1,
        }
    }
}

/// The calendar day a weekly limit names ahead of its clock, as Claude Code writes it: "You've hit
/// your weekly limit · resets Dec 14 at 3pm (America/Los_Angeles)" (2026-12-09). Unread, a desktop
/// chat on that limit was held for a guessed hour, replayed, failed again at once, and replayed
/// again (`bridge_hold.rs`). Gives the date and what follows ("3pm ...").
fn month_day(tail: &str) -> Option<(ResetDay, &str)> {
    const MONTHS: [&str; 12] =
        ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
    let letters = tail.bytes().take_while(u8::is_ascii_alphabetic).count();
    let (word, rest) = tail.split_at_checked(letters)?;
    if word.len() < 3 {
        return None;
    }
    let month = MONTHS.iter().position(|m| word.starts_with(m))?;
    let rest = rest.trim_start_matches('.').trim_start();
    let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
    if !(1..=2).contains(&digits) {
        return None;
    }
    let (day, rest) = rest.split_at_checked(digits)?;
    let day = day.parse::<u32>().ok().filter(|d| (1..=31).contains(d))?;
    let rest = ["st", "nd", "rd", "th"].iter().find_map(|s| rest.strip_prefix(s)).unwrap_or(rest);
    let rest = rest.trim_start_matches(',').trim_start();
    // Claude includes the year across New Year ("Jan 5, 2027 at 9am"). Only infer
    // a year when it is absent, so an expired date cannot roll into next January.
    let (year, clock) = match rest.split_once(char::is_whitespace) {
        Some((year, after)) if year.len() == 4 && year.bytes().all(|b| b.is_ascii_digit()) => {
            (Some(year.parse().ok()?), after.trim_start().strip_prefix("at ")?)
        }
        _ => (None, rest.strip_prefix("at ").unwrap_or(rest)),
    };
    Some((ResetDay { month: u32::try_from(month).ok()? + 1, day, year }, clock.trim_start()))
}

fn clock_reset(error: &str, now_ms: u64, saved: Option<u64>) -> Option<u64> {
    let lower = error.to_ascii_lowercase();
    let at = lower.find("resets ")? + "resets ".len();
    let tail = lower.get(at..)?.trim_start();
    let (dated, tail) = match month_day(tail) {
        Some((date, rest)) => (Some(date), rest),
        None => (None, tail),
    };
    let end = tail.bytes().take_while(u8::is_ascii_digit).count();
    if end == 0 {
        return None;
    }
    let (hour_digits, mut rest) = tail.split_at_checked(end)?;
    let mut hour = hour_digits.parse::<u8>().ok()?;
    let explicit_year = dated.as_ref().is_some_and(|date| date.year.is_some());
    if explicit_year && (end > 2 || !(1..=12).contains(&hour)) {
        return None;
    }
    let mut minute = 0u8;
    if let Some(after_colon) = rest.strip_prefix(':') {
        let minute_end = after_colon.bytes().take_while(u8::is_ascii_digit).count();
        if explicit_year && minute_end != 2 {
            return None;
        }
        let (minute_digits, after) = after_colon.split_at_checked(minute_end)?;
        minute = minute_digits.parse::<u8>().ok()?;
        rest = after;
    }
    let (meridiem, suffix) = rest.trim_start().split_at_checked(2)?;
    match meridiem {
        "am" if hour == 12 => hour = 0,
        "pm" if hour < 12 => hour = hour.saturating_add(12),
        "am" | "pm" => {}
        _ => return None,
    }
    if hour > 23 || minute > 59 {
        return None;
    }
    let now = time::OffsetDateTime::from_unix_timestamp((now_ms / 1000) as i64).ok()?;
    // The bridge joins text blocks with newlines. Read only the zone following this
    // clock, preserving its case in the original text (ASCII folding keeps byte lengths).
    let original = error.get(error.len().checked_sub(suffix.len())?..)?;
    let line = original.lines().next().unwrap_or_default().trim();
    let zone = match line.strip_prefix('(') {
        Some(tail) => tail.split_once(')')?.0,
        None if explicit_year && !matches!(line, "" | ".") => return None,
        None => "UTC",
    };
    // An explicit year used to fall through to the saved usage window. Reading
    // that date must never shorten a wait for a window that is still full.
    let floor = if explicit_year { saved } else { None };
    if let Ok(named) = zone.parse::<Tz>() {
        let utc = Utc.timestamp_millis_opt(now_ms as i64).single()?;
        let local_now = utc.with_timezone(&named);
        if let Some(date) = dated {
            return date
                .years(local_now.year())
                .filter_map(|year| chrono::NaiveDate::from_ymd_opt(year, date.month, date.day))
                .filter_map(|date| named_deadline_ms(named, date, hour, minute, now_ms))
                .find(|&deadline| deadline > now_ms)
                .and_then(|deadline| dated_deadline(deadline, now_ms))
                .max(floor);
        }
        let mut deadline = named_deadline_ms(named, local_now.date_naive(), hour, minute, now_ms)?;
        if deadline <= now_ms {
            deadline = named_deadline_ms(
                named,
                local_now.date_naive() + chrono::Duration::days(1),
                hour,
                minute,
                now_ms,
            )?;
        }
        return Some(deadline);
    }
    let offset = fixed_offset(zone)?;
    let local_now = now.to_offset(offset);
    let clock = time::Time::from_hms(hour, minute, 0).ok()?;
    if let Some(date) = dated {
        let month = time::Month::try_from(u8::try_from(date.month).ok()?).ok()?;
        let day = u8::try_from(date.day).ok()?;
        return date
            .years(local_now.year())
            .filter_map(|year| time::Date::from_calendar_date(year, month, day).ok())
            .filter_map(|date| {
                let at = time::PrimitiveDateTime::new(date, clock).assume_offset(offset);
                u64::try_from(at.unix_timestamp_nanos() / 1_000_000).ok()
            })
            .find(|&deadline| deadline > now_ms)
            .and_then(|deadline| dated_deadline(deadline, now_ms))
            .max(floor);
    }
    let mut deadline = u64::try_from(
        time::PrimitiveDateTime::new(local_now.date(), clock)
            .assume_offset(offset)
            .unix_timestamp_nanos()
            / 1_000_000,
    )
    .ok()?;
    if deadline <= now_ms {
        let tomorrow = local_now.date().next_day()?;
        deadline = u64::try_from(
            time::PrimitiveDateTime::new(tomorrow, clock)
                .assume_offset(offset)
                .unix_timestamp_nanos()
                / 1_000_000,
        )
        .ok()?;
    }
    Some(deadline)
}

fn dated_deadline(deadline: u64, now_ms: u64) -> Option<u64> {
    deadline.checked_sub(now_ms).filter(|delay| *delay <= MAX_DATED_DELAY_MS).map(|_| deadline)
}

fn bounded_deadline(deadline: u64, now_ms: u64) -> Option<u64> {
    deadline.checked_sub(now_ms).filter(|delay| *delay <= MAX_HINT_DELAY_MS).map(|_| deadline)
}

fn as_deadline(v: u64, now_ms: u64) -> Option<u64> {
    let deadline = if v >= 10_000_000_000 {
        v
    } else if v >= 1_000_000_000 {
        v.saturating_mul(1000)
    } else {
        now_ms.saturating_add(v.saturating_mul(1000))
    };
    bounded_deadline(deadline, now_ms)
}

/// Parse an IMF-fixdate without adding a date crate to the daemon.
fn http_date_ms(s: &str) -> Option<u64> {
    let (_, rest) = s.trim().split_once(", ")?;
    let p: Vec<&str> = rest.split_whitespace().collect();
    let [day, month, year, clock, "GMT"] = p.as_slice() else {
        return None;
    };
    let day = day.parse::<u32>().ok()?;
    let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        .iter()
        .position(|m| m.eq_ignore_ascii_case(month))? as u32
        + 1;
    if year.len() != 4 || !year.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let year = year.parse::<i32>().ok()?;
    if !(1970..=9999).contains(&year) {
        return None;
    }
    let t: Vec<&str> = clock.split(':').collect();
    let [hour, minute, second] = t.as_slice() else {
        return None;
    };
    let hour = hour.parse::<u32>().ok()?;
    let minute = minute.parse::<u32>().ok()?;
    let second = second.parse::<u32>().ok()?;
    if !(1..=31).contains(&day) || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let y = i64::from(year) - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = i64::from(month) + if month > 2 { -3 } else { 9 };
    let doy = (153 * mp + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    (days >= 0).then(|| {
        (days as u64 * 86_400 + hour as u64 * 3_600 + minute as u64 * 60 + second as u64) * 1000
    })
}

/// The wait, in ms, an error's own `retry after Ss` (or `Retry-After`) names, as [`reset_at`] reads it.
pub fn retry_after_ms(text: &str) -> Option<u64> {
    retry_after(text, 0)
}

fn retry_after(text: &str, now_ms: u64) -> Option<u64> {
    let lower = text.to_ascii_lowercase();
    for marker in ["retry after", "retry-after", "retry_after"] {
        let Some(at) = lower.find(marker) else { continue };
        let Some(tail) = text.get(at + marker.len()..) else { continue };
        let tail =
            tail.trim_start_matches(|c: char| c == ':' || c == '=' || c.is_ascii_whitespace());
        let end = tail.bytes().take_while(|b| b.is_ascii_digit() || *b == b'.').count();
        if end == 0 {
            if let Some(deadline) =
                http_date_ms(tail).and_then(|deadline| bounded_deadline(deadline, now_ms))
            {
                return Some(deadline);
            }
            continue;
        }
        let ms = duration_ms(tail)?;
        return bounded_deadline(now_ms.saturating_add(ms), now_ms);
    }
    if let Some(pipe) = text.rfind('|')
        && let Some(v) = text.get(pipe + 1..).and_then(seconds)
    {
        return as_deadline(v, now_ms);
    }
    None
}

/// Finds an absolute reset deadline in an agent error or saved Claude usage windows.
pub(in crate::hub) fn reset_at(
    error: &str,
    usage_limits: Option<&Value>,
    now_ms: u64,
) -> Option<u64> {
    retry_after(error, now_ms)
        .or_else(|| {
            let lower = error.to_ascii_lowercase();
            lower.find("resets at ").and_then(|at| {
                let n: String =
                    lower.get(at + 10..)?.chars().take_while(|c| c.is_ascii_digit()).collect();
                seconds(&n).and_then(|v| as_deadline(v, now_ms))
            })
        })
        .or_else(|| resets_in(error, now_ms))
        .or_else(|| {
            // Only a usage-limit failure can inherit a saved Claude window.
            let saved = usage_limits
                .filter(|_| {
                    let lower = error.to_ascii_lowercase();
                    lower.contains("limit") || lower.contains("quota") || lower.contains("credit")
                })
                .and_then(|v| v.get("windows"))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|w| {
                    w.get("usedPercent").and_then(Value::as_f64).is_some_and(|u| u >= 100.0)
                })
                .filter_map(|w| {
                    let seconds = w.get("resetsAt").and_then(Value::as_u64)?;
                    let reset = seconds.checked_mul(1000)?;
                    bounded_deadline(reset, now_ms)
                })
                .max();
            clock_reset(error, now_ms, saved).or(saved)
        })
}

/// Retry-After and structured error data.
pub(in crate::hub) fn error_reset_at(data: Option<&Value>, now_ms: u64) -> Option<u64> {
    fn walk(v: &Value, now_ms: u64) -> Option<u64> {
        let o = v.as_object()?;
        for (key, value) in o {
            let lower = key.to_ascii_lowercase();
            if lower == "retryafterms" || lower == "retry_after_ms" {
                if let Some(n) = value.as_u64() {
                    return bounded_deadline(now_ms.saturating_add(n), now_ms);
                }
            } else if lower == "retryafter" || lower == "retry_after" || lower == "retry-after" {
                if let Some(n) = value.as_u64() {
                    return n
                        .checked_mul(1000)
                        .and_then(|ms| bounded_deadline(now_ms.saturating_add(ms), now_ms));
                }
                if let Some(s) = value.as_str() {
                    if let Some(ms) = duration_ms(s) {
                        return bounded_deadline(now_ms.saturating_add(ms), now_ms);
                    }
                    if let Some(n) = http_date_ms(s) {
                        return bounded_deadline(n, now_ms);
                    }
                }
            }
            if let Some(n) = value.as_object().and_then(|_| walk(value, now_ms)) {
                return Some(n);
            }
        }
        None
    }
    data.and_then(|v| walk(v, now_ms))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "reset_hint_tests.rs"]
mod tests;
