//! Direct single-allocation JSON formatting for hot VM host helpers.

use serde_json::json;

#[inline]
fn is_plain_json_str(s: &str) -> bool {
    s.bytes().all(|b| (0x20..=0x7e).contains(&b) && b != b'"' && b != b'\\')
}

pub(crate) fn gesture_context_json(gesture: Option<&str>) -> String {
    let Some(gesture) = gesture else {
        return r#"{"gesture":null}"#.to_owned();
    };
    if is_plain_json_str(gesture) {
        let mut out = String::with_capacity(14usize.saturating_add(gesture.len()));
        out.push_str(r#"{"gesture":""#);
        out.push_str(gesture);
        out.push_str(r#""}"#);
        return out;
    }
    let mut buf = Vec::with_capacity(16usize.saturating_add(gesture.len()));
    buf.extend_from_slice(br#"{"gesture":"#);
    let _ = serde_json::to_writer(&mut buf, gesture);
    buf.push(b'}');
    String::from_utf8(buf).unwrap_or_else(|_| r#"{"gesture":null}"#.to_owned())
}

/// `__cmuxAppNative.zone(name, atMs)`: an IANA zone's UTC offset and abbreviation at
/// an instant, as JSON (`{"offsetMinutes","abbreviation"}`, or `{"error"}` for a name
/// the database does not know). QuickJS has no Intl, so this is how an extension shows
/// the time in another zone (`cmux.time.zone`).
pub(crate) fn zone_json(name: &str, at_ms: f64) -> String {
    use chrono::{Offset as _, TimeZone as _};
    use chrono_tz::OffsetName as _;
    use std::fmt::Write as _;
    let Ok(tz) = name.parse::<chrono_tz::Tz>() else {
        return json!({ "error": format!("{name} is not an IANA time zone") }).to_string();
    };
    let ms = if !at_ms.is_finite() {
        0
    } else if at_ms < 0.0 {
        let mag = crate::particles::f64_to_u64_sat(-at_ms);
        if mag >= i64::MIN.unsigned_abs() {
            i64::MIN
        } else {
            i64::try_from(mag).ok().and_then(i64::checked_neg).unwrap_or(0)
        }
    } else {
        i64::try_from(crate::particles::f64_to_u64_sat(at_ms)).unwrap_or(i64::MAX)
    };
    let Some(instant) = chrono::DateTime::from_timestamp_millis(ms) else {
        return json!({ "error": format!("{at_ms} is not a time") }).to_string();
    };
    let offset = tz.offset_from_utc_datetime(&instant.naive_utc());
    let minutes = offset.fix().local_minus_utc() / 60;
    let abbreviation = offset.abbreviation().unwrap_or_default();
    if is_plain_json_str(abbreviation) {
        let mut out = String::with_capacity(42usize.saturating_add(abbreviation.len()));
        out.push_str(r#"{"abbreviation":""#);
        out.push_str(abbreviation);
        out.push_str(r#"","offsetMinutes":"#);
        let _ = write!(out, "{minutes}}}");
        return out;
    }
    json!({ "offsetMinutes": minutes, "abbreviation": abbreviation }).to_string()
}
