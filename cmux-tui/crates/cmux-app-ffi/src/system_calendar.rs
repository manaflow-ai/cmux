//! The `system_calendar.*` app ops' rules for the macOS app
//! (`include/cmux_system_calendar.h`, Swift module `CCmuxSystemCalendarFFI`):
//! the `days` and `limit` params, the window the app reads, and the answer an
//! app gets (which occurrences, in what order, how many, text capped). The
//! app's `CalendarAppOps` keeps only what needs EventKit: the access status,
//! the prompt, and reading the occurrences in the window.
//!
//! Two JSON ops of `cmux_system_calendar_call`:
//! - `window` `{params, now}` answers `{days, limit, start, end}`, or
//!   `{error: {code: "invalid_params", message}}` for a bad param.
//! - `answer` `{access, records, now, days, limit}` answers `{access, events}`:
//!   the records with `end > now` and `start < now + days`, sorted by start
//!   (then end, title, id), at most `limit`; no events unless `access` is
//!   `granted`.
//!
//! Times are seconds since 1970 (a Swift `Date`'s `timeIntervalSince1970`),
//! as the app reads them; an event's `start` and `end` go out as epoch
//! milliseconds, rounded.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::ffi::{CStr, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use unicode_segmentation::UnicodeSegmentation;

/// Bumped on any change to a type, a function or an op.
pub const CMUX_SYSTEM_CALENDAR_ABI_VERSION: u32 = 1;
/// The op ran; `*out` holds its reply.
pub const CMUX_SYSTEM_CALENDAR_OK: i32 = 0;
/// A null pointer where one is required.
pub const CMUX_SYSTEM_CALENDAR_ERR_NULL: i32 = -1;
/// Not UTF-8, or not the JSON the op takes.
pub const CMUX_SYSTEM_CALENDAR_ERR_INVALID: i32 = -2;
/// The op is not one of the header's.
pub const CMUX_SYSTEM_CALENDAR_ERR_UNKNOWN_OP: i32 = -3;
/// A panic inside, caught.
pub const CMUX_SYSTEM_CALENDAR_ERR_PANIC: i32 = -4;

const DEFAULT_DAYS: i64 = 7;
const MAX_DAYS: i64 = 31;
const DEFAULT_LIMIT: i64 = 20;
const MAX_LIMIT: i64 = 50;
/// The most characters (grapheme clusters, as Swift counts) of an id, a title,
/// a calendar or a location an app gets.
const MAX_TEXT: usize = 200;
/// The longest link an app gets; a longer one is dropped.
const MAX_URL: usize = 2_000;
const DAY_SECONDS: f64 = 86_400.0;

/// A reply buffer owned by the caller (JSON, UTF-8). `ptr` is null when `len`
/// is 0.
#[repr(C)]
pub struct CmuxSystemCalendarBytes {
    pub ptr: *mut u8,
    pub len: usize,
}

/// One occurrence as the app read it from the system calendar.
#[derive(Debug, Clone, Deserialize)]
pub struct Record {
    pub id: String,
    #[serde(default)]
    pub title: String,
    /// Seconds since 1970.
    pub start: f64,
    /// Seconds since 1970.
    pub end: f64,
    #[serde(default, rename = "allDay")]
    pub all_day: bool,
    #[serde(default)]
    pub calendar: String,
    #[serde(default)]
    pub location: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
}

/// `invalid_params` and its message, as `AppHostCapabilityError` carries it.
#[derive(Debug, PartialEq, Eq)]
pub struct Invalid(pub String);

/// The days and limit of a `system_calendar.events` call (`params` is its JSON
/// params): each absent or null takes its default.
pub fn window_params(op: &str, params: &Value) -> Result<(i64, i64), Invalid> {
    if !params.is_null() && !params.is_object() {
        return Err(Invalid(format!("{op} takes an object")));
    }
    let days = integer(params, "days", DEFAULT_DAYS, 1, MAX_DAYS)?;
    let limit = integer(params, "limit", DEFAULT_LIMIT, 1, MAX_LIMIT)?;
    Ok((days, limit))
}

fn integer(params: &Value, key: &str, fallback: i64, low: i64, high: i64) -> Result<i64, Invalid> {
    let value = match params.get(key) {
        None | Some(Value::Null) => return Ok(fallback),
        Some(value) => value,
    };
    if let Some(i) = value.as_i64()
        && (low..=high).contains(&i)
    {
        return Ok(i);
    }
    if let Some(n) = value.as_f64()
        && n.round() == n
        && let Some(i) = (low..=high).find(|&k| k as f64 == n)
    {
        return Ok(i);
    }
    Err(Invalid(format!("{key} is a whole number from {low} to {high}")))
}

#[derive(Serialize)]
struct EventOut<'a> {
    id: &'a str,
    title: &'a str,
    start: f64,
    end: f64,
    #[serde(rename = "allDay")]
    all_day: bool,
    calendar: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    location: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    color: Option<&'a str>,
}

#[derive(Serialize)]
struct AnswerReply<'a> {
    access: &'a str,
    events: Vec<EventOut<'a>>,
}

fn filter_and_sort_records(records: &mut Vec<Record>, now: f64, days: i64, limit: i64) {
    let end = now + days as f64 * DAY_SECONDS;
    records.retain(|r| r.end > now && r.start < end);
    records.sort_by(|a, b| {
        a.start
            .total_cmp(&b.start)
            .then(a.end.total_cmp(&b.end))
            .then_with(|| a.title.cmp(&b.title))
            .then_with(|| a.id.cmp(&b.id))
    });
    let max_count = usize::try_from(limit.max(0)).unwrap_or(usize::MAX);
    records.truncate(max_count);
}

fn event_out(record: &Record) -> EventOut<'_> {
    let location = record.location.as_deref().map(str::trim).filter(|l| !l.is_empty()).map(capped);
    let url = record.url.as_deref().filter(|u| !u.is_empty() && within_graphemes(u, MAX_URL));
    let color = record.color.as_deref().filter(|c| is_hex_color(c));
    EventOut {
        id: capped(&record.id),
        title: capped(&record.title),
        start: milliseconds(record.start),
        end: milliseconds(record.end),
        all_day: record.all_day,
        calendar: capped(&record.calendar),
        location,
        url,
        color,
    }
}

/// `system_calendar.events`' answer for `records` read at `now` (seconds).
pub fn answer(access: &str, mut records: Vec<Record>, now: f64, days: i64, limit: i64) -> Value {
    if access != "granted" {
        return json!({ "access": access, "events": [] });
    }
    filter_and_sort_records(&mut records, now, days, limit);
    let events: Vec<Value> = records.iter().map(event).collect();
    json!({ "access": access, "events": events })
}

/// One event as the app sees it (`CmuxCalendarEvent`): epoch ms, capped text,
/// no empty optionals.
fn event(record: &Record) -> Value {
    let out = event_out(record);
    let mut map = Map::with_capacity(9);
    map.insert("id".into(), out.id.into());
    map.insert("title".into(), out.title.into());
    map.insert("start".into(), json!(out.start));
    map.insert("end".into(), json!(out.end));
    map.insert("allDay".into(), out.all_day.into());
    map.insert("calendar".into(), out.calendar.into());
    if let Some(location) = out.location {
        map.insert("location".into(), location.into());
    }
    if let Some(url) = out.url {
        map.insert("url".into(), url.into());
    }
    if let Some(color) = out.color {
        map.insert("color".into(), color.into());
    }
    Value::Object(map)
}

/// Epoch milliseconds for `seconds`, rounded half away from zero.
pub fn milliseconds(seconds: f64) -> f64 {
    (seconds * 1_000.0).round()
}

/// Returns the prefix of `text` containing at most `MAX_TEXT` grapheme clusters
/// without allocating. Every grapheme cluster is at least 1 UTF-8 byte, so
/// strings of at most `MAX_TEXT` bytes skip segmentation in O(1).
fn capped(text: &str) -> &str {
    if text.len() <= MAX_TEXT {
        return text;
    }
    match text.grapheme_indices(true).nth(MAX_TEXT) {
        Some((idx, _)) => text.get(..idx).unwrap_or(text),
        None => text,
    }
}

fn within_graphemes(text: &str, max: usize) -> bool {
    text.len() <= max || text.graphemes(true).nth(max).is_none()
}

/// Whether `text` is a `#rrggbb` color, the only form an app gets.
pub fn is_hex_color(text: &str) -> bool {
    matches!(
        text.as_bytes(),
        [b'#', rest @ ..] if rest.len() == 6 && rest.iter().all(u8::is_ascii_hexdigit)
    )
}

#[allow(
    clippy::cast_possible_truncation,
    reason = "clamped to exact i64-representable f64 range before conversion"
)]
fn f64_to_i64_saturating(value: f64) -> i64 {
    if !value.is_finite() {
        return 0;
    }
    value.clamp(-9_007_199_254_740_992.0, 9_007_199_254_740_992.0) as i64
}

#[derive(Debug)]
enum OpError {
    Unknown,
    Invalid,
}

fn call_bytes(op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    if bytes.iter().find(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n')) != Some(&b'{') {
        return Err(OpError::Invalid);
    }
    match op {
        "window" => {
            #[derive(Deserialize)]
            struct WindowRequest {
                now: f64,
                #[serde(default)]
                params: Value,
            }
            #[derive(Serialize)]
            struct WindowReply {
                days: i64,
                limit: i64,
                start: f64,
                end: f64,
            }
            #[derive(Serialize)]
            struct ErrorBody<'a> {
                code: &'static str,
                message: &'a str,
            }
            #[derive(Serialize)]
            struct ErrorReply<'a> {
                error: ErrorBody<'a>,
            }
            let request: WindowRequest =
                serde_json::from_slice(bytes).map_err(|_| OpError::Invalid)?;
            let out = match window_params("system_calendar.events", &request.params) {
                Ok((days, limit)) => serde_json::to_vec(&WindowReply {
                    days,
                    limit,
                    start: request.now,
                    end: request.now + days as f64 * DAY_SECONDS,
                }),
                Err(Invalid(message)) => serde_json::to_vec(&ErrorReply {
                    error: ErrorBody { code: "invalid_params", message: &message },
                }),
            };
            Ok(out.unwrap_or_default())
        }
        "answer" => {
            #[derive(Deserialize)]
            struct AnswerRequest {
                access: String,
                #[serde(default)]
                records: Vec<Record>,
                now: f64,
                // Whole numbers from `window`; the app's JSON may write them as 7.0.
                days: f64,
                limit: f64,
            }
            let mut request: AnswerRequest =
                serde_json::from_slice(bytes).map_err(|_| OpError::Invalid)?;
            let events = if request.access == "granted" {
                filter_and_sort_records(
                    &mut request.records,
                    request.now,
                    f64_to_i64_saturating(request.days),
                    f64_to_i64_saturating(request.limit),
                );
                request.records.iter().map(event_out).collect()
            } else {
                Vec::new()
            };
            let reply = AnswerReply { access: &request.access, events };
            Ok(serde_json::to_vec(&reply).unwrap_or_default())
        }
        _ => {
            // Preserve invalid-JSON-object precedence over unknown-op without building a Value DOM.
            struct JsonObjectOnly;
            impl<'de> Deserialize<'de> for JsonObjectOnly {
                fn deserialize<D: serde::Deserializer<'de>>(
                    deserializer: D,
                ) -> Result<Self, D::Error> {
                    struct Visitor;
                    impl<'de> serde::de::Visitor<'de> for Visitor {
                        type Value = JsonObjectOnly;
                        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                            f.write_str("a JSON object")
                        }
                        fn visit_map<A: serde::de::MapAccess<'de>>(
                            self,
                            mut map: A,
                        ) -> Result<Self::Value, A::Error> {
                            while map
                                .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                                .is_some()
                            {}
                            Ok(JsonObjectOnly)
                        }
                    }
                    deserializer.deserialize_map(Visitor)
                }
            }
            let _: JsonObjectOnly = serde_json::from_slice(bytes).map_err(|_| OpError::Invalid)?;
            Err(OpError::Unknown)
        }
    }
}

/// `CMUX_SYSTEM_CALENDAR_ABI_VERSION`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_system_calendar_abi_version() -> u32 {
    CMUX_SYSTEM_CALENDAR_ABI_VERSION
}

/// Runs one JSON op: `op` (NUL-terminated, `window` or `answer`) on `request`
/// (a JSON object, UTF-8); `*out` gets the reply's JSON, which the caller
/// frees with `cmux_system_calendar_bytes_free`.
///
/// # Safety
///
/// `op` is a NUL-terminated string; `request_ptr` with `request_len` is
/// readable; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_system_calendar_call(
    op: *const c_char,
    request_ptr: *const u8,
    request_len: usize,
    out: *mut CmuxSystemCalendarBytes,
) -> i32 {
    if op.is_null() || out.is_null() || (request_ptr.is_null() && request_len != 0) {
        return CMUX_SYSTEM_CALENDAR_ERR_NULL;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: a NUL-terminated string from the caller.
        let Ok(op) = unsafe { CStr::from_ptr(op) }.to_str() else {
            return Err(CMUX_SYSTEM_CALENDAR_ERR_INVALID);
        };
        let bytes: &[u8] = if request_len == 0 {
            &[]
        } else {
            // SAFETY: readable for `request_len` bytes per the contract.
            unsafe { std::slice::from_raw_parts(request_ptr, request_len) }
        };
        match call_bytes(op, bytes) {
            Ok(reply) => Ok(reply),
            Err(OpError::Unknown) => Err(CMUX_SYSTEM_CALENDAR_ERR_UNKNOWN_OP),
            Err(OpError::Invalid) => Err(CMUX_SYSTEM_CALENDAR_ERR_INVALID),
        }
    }));
    let reply = match result {
        Ok(Ok(reply)) => reply,
        Ok(Err(code)) => return code,
        Err(_) => return CMUX_SYSTEM_CALENDAR_ERR_PANIC,
    };
    let boxed = reply.into_boxed_slice();
    let len = boxed.len();
    let ptr = if len == 0 { std::ptr::null_mut() } else { Box::into_raw(boxed).cast::<u8>() };
    // SAFETY: `out` is writable per the contract.
    unsafe { out.write(CmuxSystemCalendarBytes { ptr, len }) };
    CMUX_SYSTEM_CALENDAR_OK
}

/// Frees a reply buffer. A null `ptr` is ignored.
///
/// # Safety
///
/// `bytes` came from `cmux_system_calendar_call` and is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_system_calendar_bytes_free(bytes: CmuxSystemCalendarBytes) {
    if bytes.ptr.is_null() {
        return;
    }
    // SAFETY: a boxed slice of `len` bytes from `cmux_system_calendar_call`.
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes.ptr, bytes.len)) });
}

#[cfg(test)]
#[path = "system_calendar_tests.rs"]
mod tests;
