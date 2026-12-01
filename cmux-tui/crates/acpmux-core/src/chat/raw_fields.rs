//! Card fields read back from logged source lines: a card's records and single fields.
use super::{ActorState, raw_line};
use acpmux_book::translate;
use std::collections::BTreeMap;

/// A card's records: a JSON array of each listed line's `msg`, in order. A line that no longer
/// reads is left out and counted in `missed`.
pub(super) fn records_value(
    state: &mut ActorState,
    lines: &[translate::RawLine],
    missed: &mut u64,
) -> String {
    let mut value = String::from("[");
    let mut first = true;
    for line in lines {
        let msg = raw_line(state, line.place, line.span).ok().and_then(|bytes| {
            let logged = serde_json::from_slice::<LoggedMsg<'_>>(&bytes).ok()?;
            compact(logged.msg.get())
        });
        match msg {
            Some(msg) => {
                if !first {
                    value.push(',');
                }
                first = false;
                value.push_str(&msg);
            }
            None => *missed = missed.saturating_add(1),
        }
    }
    value.push(']');
    value
}

/// One card field, `msg.<key>` of one logged line: a string is cut at `cap` bytes on a character
/// (the translator counted the cut when it first read the line), any other value is copied.
/// None when the line no longer reads or has no such field.
pub(super) fn raw_field_value(
    state: &mut ActorState,
    place: u64,
    span: u64,
    key: &str,
    cap: usize,
) -> Option<String> {
    let bytes = raw_line(state, place, span).ok()?;
    let logged = serde_json::from_slice::<LoggedFields<'_>>(&bytes).ok()?;
    let raw = logged.msg.get(key)?.get();
    if raw.starts_with('"') {
        let text = serde_json::from_str::<String>(raw).ok()?;
        return serde_json::to_string(translate::cut(&text, cap)).ok();
    }
    compact(raw)
}

#[derive(serde::Deserialize)]
struct LoggedMsg<'a> {
    #[serde(borrow)]
    msg: &'a serde_json::value::RawValue,
}

#[derive(serde::Deserialize)]
struct LoggedFields<'a> {
    #[serde(borrow)]
    msg: BTreeMap<String, &'a serde_json::value::RawValue>,
}

/// A logged JSON value as the log holds it when it has no whitespace outside its strings (a
/// body takes only compact JSON), else encoded again.
fn compact(raw: &str) -> Option<String> {
    let (mut in_string, mut escaped) = (false, false);
    let spaced = raw.bytes().any(|byte| {
        if in_string {
            match byte {
                _ if escaped => escaped = false,
                b'\\' => escaped = true,
                b'"' => in_string = false,
                _ => {}
            }
            false
        } else {
            in_string = byte == b'"';
            matches!(byte, b' ' | b'\t' | b'\n' | b'\r')
        }
    });
    if !spaced {
        return Some(raw.to_owned());
    }
    let value = serde_json::from_str::<serde_json::Value>(raw).ok()?;
    serde_json::to_string(&value).ok()
}
