//! The error and fault lines of a device log written by `log stream --style
//! ndjson`, newest last, for the feedback summary (Swift `PhoneLogTail`).
use crate::devices::OptStr;
use serde::de::{Deserializer, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::fmt;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct LogLine {
    pub level: String,
    pub process: String,
    pub message: String,
}

/// The longest message kept whole, in characters (grapheme clusters, as Swift counts them).
pub const MESSAGE_LIMIT: usize = 240;

/// Sound single-pass byte prefilter: a JSON line whose `messageType` is `"Error"`
/// or `"Fault"` must contain `Error`, `Fault`, or a JSON `\` escape sequence.
fn maybe_error_or_fault(raw: &[u8]) -> bool {
    for (i, &b) in raw.iter().enumerate() {
        if b == b'\\'
            || (b == b'E' && raw.get(i..i.saturating_add(5)) == Some(b"Error".as_slice()))
            || (b == b'F' && raw.get(i..i.saturating_add(5)) == Some(b"Fault".as_slice()))
        {
            return true;
        }
    }
    false
}

/// Zero-DOM extraction of the three fields `log_tail` reads from a JSON object.
/// Duplicate keys follow `serde_json::Map` (last value wins) and non-object
/// JSON values are rejected.
struct RawLogLine<'a> {
    message_type: Option<Cow<'a, str>>,
    event_message: Option<Cow<'a, str>>,
    process_image_path: Option<Cow<'a, str>>,
}

impl<'de> Deserialize<'de> for RawLogLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawLogLineVisitor;
        impl<'de> Visitor<'de> for RawLogLineVisitor {
            type Value = RawLogLine<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut message_type = None;
                let mut event_message = None;
                let mut process_image_path = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "messageType" => message_type = map.next_value::<OptStr<'de>>()?.0,
                        "eventMessage" => event_message = map.next_value::<OptStr<'de>>()?.0,
                        "processImagePath" => {
                            process_image_path = map.next_value::<OptStr<'de>>()?.0;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(RawLogLine { message_type, event_message, process_image_path })
            }
        }
        deserializer.deserialize_map(RawLogLineVisitor)
    }
}

fn truncate_message(message: Cow<'_, str>) -> String {
    // Every grapheme cluster is at least 1 UTF-8 byte, so byte length <= limit
    // guarantees grapheme count <= limit without scanning clusters.
    if message.len() <= MESSAGE_LIMIT {
        return message.into_owned();
    }
    if let Some((cut, _)) = message.grapheme_indices(true).nth(MESSAGE_LIMIT) {
        let prefix = message.get(..cut).unwrap_or("");
        let mut out = String::with_capacity(prefix.len() + '…'.len_utf8());
        out.push_str(prefix);
        out.push('…');
        out
    } else {
        message.into_owned()
    }
}

/// Keeps the last `limit` error and fault lines; lines that are not JSON (the
/// stream's header) are skipped.
pub fn log_tail(ndjson: &[u8], limit: usize) -> Vec<LogLine> {
    if limit == 0 {
        return Vec::new();
    }
    let mut kept: Vec<LogLine> = Vec::with_capacity(limit.min(64));
    for raw in ndjson.rsplit(|byte| *byte == b'\n').filter(|raw| !raw.is_empty()) {
        if !maybe_error_or_fault(raw) {
            continue;
        }
        let Ok(entry) = serde_json::from_slice::<RawLogLine<'_>>(raw) else { continue };
        let level = match entry.message_type.as_deref() {
            Some("Error") => "error",
            Some("Fault") => "fault",
            _ => continue,
        };
        let Some(message) = entry.event_message else { continue };
        let path = entry.process_image_path.as_deref().unwrap_or("");
        let process = path.split('/').rfind(|part| !part.is_empty()).unwrap_or("?").to_owned();
        kept.push(LogLine { level: level.to_owned(), process, message: truncate_message(message) });
        if kept.len() == limit {
            break;
        }
    }
    kept.reverse();
    kept
}
