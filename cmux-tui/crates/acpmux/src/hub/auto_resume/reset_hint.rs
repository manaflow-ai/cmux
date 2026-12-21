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
    let sign = if zone.starts_with('-') { -1 } else { 1 };
    let digits = zone.trim_start_matches(['+', '-']);
    let (h, m) = if let Some((h, m)) = digits.split_once(':') {
        (h.parse::<i32>().ok()?, m.parse::<i32>().ok()?)
    } else if digits.len() == 4 && digits.bytes().all(|byte| byte.is_ascii_digit()) {
        let (h, m) = digits.split_at_checked(2)?;
        (h.parse::<i32>().ok()?, m.parse::<i32>().ok()?)
    } else {
        (digits.parse::<i32>().ok()?, 0)
    };
    let hours = i8::try_from(sign * h).ok()?;
    let minutes = i8::try_from(sign * m).ok()?;
    time::UtcOffset::from_hms(hours, minutes, 0).ok()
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

/// The calendar day a weekly limit names ahead of its clock, as Claude Code writes it: "You've hit
/// your weekly limit · resets Dec 14 at 3pm (America/Los_Angeles)" (2026-12-09). Unread, a desktop
/// chat on that limit was held for a guessed hour, replayed, failed again at once, and replayed
/// again (`bridge_hold.rs`). Gives the month, the day and what follows ("3pm ...").
fn month_day(tail: &str) -> Option<(u32, u32, &str)> {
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
    let rest = rest.strip_prefix("at ").unwrap_or(rest).trim_start();
    Some((u32::try_from(month).ok()? + 1, day, rest))
}

fn clock_reset(error: &str, now_ms: u64) -> Option<u64> {
    let lower = error.to_ascii_lowercase();
    let at = lower.find("resets ")? + "resets ".len();
    let tail = lower.get(at..)?.trim_start();
    let (dated, tail) = match month_day(tail) {
        Some((month, day, rest)) => (Some((month, day)), rest),
        None => (None, tail),
    };
    let end = tail.bytes().take_while(u8::is_ascii_digit).count();
    if end == 0 {
        return None;
    }
    let (hour_digits, mut rest) = tail.split_at_checked(end)?;
    let mut hour = hour_digits.parse::<u8>().ok()?;
    let mut minute = 0u8;
    if let Some(after_colon) = rest.strip_prefix(':') {
        let minute_end = after_colon.bytes().take_while(u8::is_ascii_digit).count();
        let (minute_digits, after) = after_colon.split_at_checked(minute_end)?;
        minute = minute_digits.parse::<u8>().ok()?;
        rest = after;
    }
    let meridiem = rest.trim_start().as_bytes().get(..2).and_then(|m| std::str::from_utf8(m).ok());
    match meridiem {
        Some("am") if hour == 12 => hour = 0,
        Some("pm") if hour < 12 => hour = hour.saturating_add(12),
        Some("am") | Some("pm") => {}
        _ => return None,
    }
    if hour > 23 || minute > 59 {
        return None;
    }
    let now = time::OffsetDateTime::from_unix_timestamp((now_ms / 1000) as i64).ok()?;
    let zone = error
        .rsplit_once('(')
        .and_then(|(_, tail)| tail.split_once(')').map(|(zone, _)| zone))
        .unwrap_or("UTC");
    if let Ok(named) = zone.parse::<Tz>() {
        let utc = Utc.timestamp_millis_opt(now_ms as i64).single()?;
        let local_now = utc.with_timezone(&named);
        if let Some((month, day)) = dated {
            // This year's day, else next year's once it has passed.
            return [local_now.year(), local_now.year() + 1]
                .into_iter()
                .filter_map(|year| chrono::NaiveDate::from_ymd_opt(year, month, day))
                .filter_map(|date| named_deadline_ms(named, date, hour, minute, now_ms))
                .find(|&deadline| deadline > now_ms)
                .and_then(|deadline| dated_deadline(deadline, now_ms));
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
    let offset = fixed_offset(&zone.to_ascii_lowercase())?;
    let local_now = now.to_offset(offset);
    let clock = time::Time::from_hms(hour, minute, 0).ok()?;
    if let Some((month, day)) = dated {
        let month = time::Month::try_from(u8::try_from(month).ok()?).ok()?;
        let day = u8::try_from(day).ok()?;
        return [local_now.year(), local_now.year() + 1]
            .into_iter()
            .filter_map(|year| time::Date::from_calendar_date(year, month, day).ok())
            .filter_map(|date| {
                let at = time::PrimitiveDateTime::new(date, clock).assume_offset(offset);
                u64::try_from(at.unix_timestamp_nanos() / 1_000_000).ok()
            })
            .find(|&deadline| deadline > now_ms)
            .and_then(|deadline| dated_deadline(deadline, now_ms));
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

impl crate::hub::Session {
    /// A subagent or a previous turn can use a different model. Keep every
    /// window for display, but only hold this chat for limits that apply to it.
    pub(in crate::hub) fn recovery_usage_limits(&self) -> Option<Value> {
        let (limits, model) = self.read_meta(|m| {
            Some((m.usage_limits.clone()?, crate::hub::model_options::current_model(m)))
        })?;
        let model =
            model.or_else(|| self.applied.lock().unwrap_or_else(|e| e.into_inner()).model.clone());
        Some(limits_for_model(limits, model.as_deref()))
    }
}

/// The model families Claude Code keeps a weekly window for (`weekly_<family>`).
static MODEL_FAMILIES: [&str; 4] = ["opus", "sonnet", "haiku", "fable"];

/// The families a model string names: `claude-opus-5`, `opus[1m]` or `Fable` one each,
/// `opusplan` (Opus plans, Sonnet executes) both of its. Empty for an alias that names none
/// (`default`, Claude Code's choice) or a model this list does not know.
fn model_families(model: &str) -> Vec<&'static str> {
    let mut named = Vec::new();
    for part in model.split(|c: char| !c.is_ascii_alphanumeric()) {
        let found: &[&'static str] = if part.eq_ignore_ascii_case("opusplan") {
            &["opus", "sonnet"]
        } else {
            match MODEL_FAMILIES.iter().find(|f| part.eq_ignore_ascii_case(f)) {
                Some(f) => std::slice::from_ref(f),
                None => &[],
            }
        };
        for family in found {
            if !named.contains(family) {
                named.push(*family);
            }
        }
    }
    named
}

/// The saved limits without the weekly windows of families the model clearly is not. A
/// model that names no family (`default`, an unknown id, none recorded) may run on any of
/// them, so every window still holds it, as does a window of a family this list does not know.
fn limits_for_model(mut limits: Value, model: Option<&str>) -> Value {
    let named = model.map(model_families).unwrap_or_default();
    if named.is_empty() {
        return limits;
    }
    if let Some(windows) = limits.get_mut("windows").and_then(Value::as_array_mut) {
        windows.retain(|window| {
            let family =
                window.get("id").and_then(Value::as_str).and_then(|id| id.strip_prefix("weekly_"));
            match family {
                Some(family) if MODEL_FAMILIES.contains(&family) => named.contains(&family),
                _ => true,
            }
        });
    }
    limits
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
        .or_else(|| clock_reset(error, now_ms))
        .or_else(|| {
            // Saved Claude usage windows only describe a usage-limit failure.  A later
            // transport/gateway error must not inherit a stale weekly reset deadline.
            let lower = error.to_ascii_lowercase();
            let usage_error =
                lower.contains("limit") || lower.contains("quota") || lower.contains("credit");
            usage_error.then_some(())?;
            usage_limits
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
                .max()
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
