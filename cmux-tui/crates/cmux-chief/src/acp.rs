//! The acpmux shapes the core reads (the `_acpmux/*` wire, camelCase), and
//! the turn folder: one session's event log folded into turns. Port of
//! `mux/host/src/acpmux-client.ts` (types) and `turns.ts` (folder).

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};

use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStatus {
    Idle,
    Ready,
    Running,
    Waiting,
    Disconnected,
    Closed,
}

/// `_acpmux/session_changed` and `_acpmux/sessions` rows.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub session_id: String,
    pub name: String,
    #[serde(default)]
    pub harness: String,
    #[serde(default)]
    pub cwd: String,
    pub status: SessionStatus,
    #[serde(default)]
    pub pending_permissions: u64,
    #[serde(default)]
    pub state_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_count: Option<u64>,
    #[serde(default)]
    pub preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_prompt: Option<String>,
    /// One line for a list row: the reply's last line, else the prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message: Option<LastMessage>,
    #[serde(default)]
    pub tags: BTreeMap<String, String>,
}

/// A summary's `lastMessage`: who said it (`agent` or `user`) and its text.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LastMessage {
    pub role: String,
    pub text: String,
}

/// One recorded acpmux event (`_acpmux/event`, attach replays, `events`).
/// It reads leniently, as the TypeScript core does: a missing (or null) seq
/// is 0 (folded, never deduped), a missing msg is `{}`, and a seq or at that
/// is not a non-negative integer up to 2^53 - 1 marks the event invalid
/// (both cores drop it with a log) instead of failing the parse.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "RawAcpmuxEvent")]
pub struct AcpmuxEvent {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub seq: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    pub dir: String,
    pub kind: String,
    pub msg: Map<String, Value>,
    /// False when seq or at was present but not a valid count.
    #[serde(skip)]
    pub valid: bool,
}

/// JavaScript's `Number.MAX_SAFE_INTEGER`.
const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

/// Lenient wire count decoded directly without building an intermediate `serde_json::Value`.
#[derive(Default)]
enum LenientCount {
    #[default]
    Absent,
    Valid(u64),
    Invalid,
}

impl<'de> Deserialize<'de> for LenientCount {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = LenientCount;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientCount::Absent)
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientCount::Absent)
            }
            fn visit_u64<E: de::Error>(self, n: u64) -> Result<Self::Value, E> {
                Ok(if n <= MAX_SAFE_INTEGER {
                    LenientCount::Valid(n)
                } else {
                    LenientCount::Invalid
                })
            }
            fn visit_i64<E: de::Error>(self, n: i64) -> Result<Self::Value, E> {
                Ok(u64::try_from(n)
                    .ok()
                    .filter(|v| *v <= MAX_SAFE_INTEGER)
                    .map_or(LenientCount::Invalid, LenientCount::Valid))
            }
            fn visit_f64<E: de::Error>(self, float: f64) -> Result<Self::Value, E> {
                // In range and integral (`-0.0` included), so the cast is exact.
                if float.fract() == 0.0 && (0.0..=MAX_SAFE_INTEGER as f64).contains(&float) {
                    #[allow(
                        clippy::cast_possible_truncation,
                        reason = "float is integral and within 0..=2^53-1"
                    )]
                    #[allow(
                        clippy::cast_sign_loss,
                        reason = "float is non-negative (-0.0 maps to 0)"
                    )]
                    return Ok(LenientCount::Valid(float as u64));
                }
                Ok(LenientCount::Invalid)
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientCount::Invalid)
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientCount::Invalid)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientCount::Invalid)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientCount::Invalid)
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

/// Lenient wire string: captures a JSON string directly, ignoring non-string values with zero alloc.
#[derive(Default)]
struct LenientString(String);

impl<'de> Deserialize<'de> for LenientString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = LenientString;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientString(v.to_owned()))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientString(v))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientString(String::new()))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientString(String::new()))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientString(String::new()))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

/// Lenient wire JSON object: captures a map directly, skipping non-object values with zero alloc.
#[derive(Default)]
struct LenientMap(Map<String, Value>);

impl<'de> Deserialize<'de> for LenientMap {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = LenientMap;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = Map::new();
                while let Some((k, v)) = map.next_entry::<String, Value>()? {
                    out.insert(k, v);
                }
                Ok(LenientMap(out))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientMap(Map::new()))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientMap(Map::new()))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

/// The wire shape of an event before its counts are checked.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawAcpmuxEvent {
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    seq: LenientCount,
    #[serde(default)]
    at: LenientCount,
    #[serde(default)]
    dir: LenientString,
    #[serde(default)]
    kind: LenientString,
    #[serde(default)]
    msg: LenientMap,
}

/// A count on the acpmux wire (seq, at, log id): a non-negative safe
/// integer, else `None` (a fraction, a negative number, a string).
pub fn lenient_count_value(value: &Value) -> Option<u64> {
    let Value::Number(number) = value else { return None };
    match (number.as_u64(), number.as_f64()) {
        (Some(n), _) => Some(n).filter(|n| *n <= MAX_SAFE_INTEGER),
        // In range and integral (`-0.0` included), so the cast is exact.
        (None, Some(float))
            if float.fract() == 0.0 && (0.0..=MAX_SAFE_INTEGER as f64).contains(&float) =>
        {
            #[allow(
                clippy::cast_possible_truncation,
                reason = "float is integral and within 0..=2^53-1"
            )]
            #[allow(clippy::cast_sign_loss, reason = "float is non-negative (-0.0 maps to 0)")]
            Some(float as u64)
        }
        _ => None,
    }
}

impl From<RawAcpmuxEvent> for AcpmuxEvent {
    fn from(raw: RawAcpmuxEvent) -> Self {
        let valid =
            !matches!(raw.seq, LenientCount::Invalid) && !matches!(raw.at, LenientCount::Invalid);
        let seq = match raw.seq {
            LenientCount::Valid(n) => n,
            LenientCount::Absent | LenientCount::Invalid => 0,
        };
        let at = match raw.at {
            LenientCount::Valid(n) => Some(n),
            LenientCount::Absent | LenientCount::Invalid => None,
        };
        Self {
            session_id: raw.session_id,
            seq,
            at,
            dir: raw.dir.0,
            kind: raw.kind.0,
            msg: raw.msg.0,
            valid,
        }
    }
}

impl AcpmuxEvent {
    fn is_from_mux(&self) -> bool {
        self.dir == "mux"
    }

    /// The event's prompt id: a non-empty string, else none.
    fn prompt_id_str(&self) -> Option<&str> {
        self.msg.get("promptId").and_then(Value::as_str).filter(|id| !id.is_empty())
    }
}

/// A turn of one acpmux session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Turn {
    /// The seq of its `turn_started` event: unique within the session.
    pub turn_seq: u64,
    /// The promptId of the prompt that started it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_id: Option<String>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TurnOutput {
    Accepted { prompt_id: String, seq: u64 },
    Started { turn: Turn, seq: u64 },
    Ended { turn: Turn, seq: u64, error: Option<String> },
}

/// Longest turn error kept in a reply.
const ERROR_CHARS: usize = 300;

/// Folds events into turns: `user_message {promptId}`, `turn_started`,
/// `agent_message_chunk` text, then `turn_end` or `turn_error`. Replays and
/// live events fold the same way; events at or below the last seq are ignored.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TurnFolder {
    last_seq: u64,
    current: Option<Turn>,
    last_prompt_id: Option<String>,
}

impl TurnFolder {
    pub fn new(after_seq: u64) -> Self {
        Self { last_seq: after_seq, ..Self::default() }
    }

    pub fn seq(&self) -> u64 {
        self.last_seq
    }

    pub fn running(&self) -> Option<&Turn> {
        self.current.as_ref()
    }

    pub fn apply(&mut self, event: &AcpmuxEvent) -> Vec<TurnOutput> {
        if !event.valid {
            return Vec::new();
        }
        if event.seq > 0 {
            if event.seq <= self.last_seq {
                return Vec::new();
            }
            self.last_seq = event.seq;
        }
        let mut out = Vec::new();
        match (event.is_from_mux(), event.kind.as_str()) {
            (true, "user_message") => {
                let prompt_id = event.prompt_id_str();
                // A steered prompt joins the running turn; any other starts the next one.
                let steer = event.msg.get("steer") == Some(&Value::Bool(true));
                if !steer || self.current.is_none() {
                    self.last_prompt_id = prompt_id.map(str::to_owned);
                }
                if let Some(prompt_id) = prompt_id {
                    out.push(TurnOutput::Accepted {
                        prompt_id: prompt_id.to_owned(),
                        seq: event.seq,
                    });
                }
            }
            (true, "queued") => {
                if let Some(prompt_id) = event.prompt_id_str() {
                    out.push(TurnOutput::Accepted {
                        prompt_id: prompt_id.to_owned(),
                        seq: event.seq,
                    });
                }
            }
            (true, "turn_started") => {
                let turn = Turn {
                    turn_seq: event.seq,
                    prompt_id: self.last_prompt_id.take(),
                    text: String::new(),
                };
                out.push(TurnOutput::Started { turn: turn.clone(), seq: event.seq });
                self.current = Some(turn);
            }
            // A subagent's words (`_meta.acpmux.subagent`) are its own, never the turn's reply.
            (_, "agent_message_chunk")
                if event
                    .msg
                    .get("params")
                    .and_then(|p| p.pointer("/_meta/acpmux/subagent"))
                    .is_some() => {}
            (_, "agent_message_chunk") => {
                let content = event
                    .msg
                    .get("params")
                    .and_then(|p| p.get("update"))
                    .and_then(|u| u.get("content"));
                if let (Some(current), Some(content)) = (self.current.as_mut(), content)
                    && content.get("type").and_then(Value::as_str) == Some("text")
                    && let Some(text) = content.get("text").and_then(Value::as_str)
                {
                    current.text.push_str(text);
                }
            }
            (true, kind @ ("turn_end" | "turn_error")) => {
                if let Some(turn) = self.current.take() {
                    let error =
                        (kind == "turn_error").then(|| turn_error_text(&event.msg)).flatten();
                    out.push(TurnOutput::Ended { turn, seq: event.seq, error });
                }
            }
            _ => {}
        }
        out
    }
}

/// The error text of a `turn_error` event's `msg`, as every Chief brain
/// posts it (the shared behavior corpus): JavaScript
/// `String(msg.error ?? canonicalJson(msg))`, cut at `ERROR_CHARS` UTF-16
/// units; an empty error is no error.
pub fn turn_error_text(msg: &Map<String, Value>) -> Option<String> {
    let text = match msg.get("error") {
        None | Some(Value::Null) => serde_json::to_string(msg).unwrap_or_default(),
        Some(Value::String(s)) => {
            let prefix = utf16_prefix_slice(s, ERROR_CHARS);
            return (!prefix.is_empty()).then(|| prefix.to_owned());
        }
        Some(error) => js_string(error),
    };
    let prefix = utf16_prefix_slice(&text, ERROR_CHARS);
    (!prefix.is_empty()).then(|| prefix.to_owned())
}

/// The text of the last turn that ended in an event list (a child's last reply).
pub fn last_reply(events: &[AcpmuxEvent]) -> String {
    let mut folder = TurnFolder::default();
    let mut reply = String::new();
    for event in events {
        for output in folder.apply(event) {
            if let TurnOutput::Ended { turn, .. } = output {
                reply = js_trim(&turn.text).to_owned();
            }
        }
    }
    reply
}

/// JavaScript whitespace (`\s`, `String.prototype.trim`): WhiteSpace and
/// LineTerminator. Unlike Rust's `char::is_whitespace` it has U+FEFF and not
/// U+0085.
pub(crate) fn is_js_whitespace(ch: char) -> bool {
    matches!(ch, '\t'..='\r' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'..='\u{200a}')
        || matches!(ch, '\u{2028}' | '\u{2029}' | '\u{202f}' | '\u{205f}' | '\u{3000}' | '\u{feff}')
}

/// JavaScript `String.prototype.trim`.
pub(crate) fn js_trim(text: &str) -> &str {
    text.trim_matches(is_js_whitespace)
}

fn write_js_string(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(true) => out.push_str("true"),
        Value::Bool(false) => out.push_str("false"),
        Value::Number(number) => match (number.as_i64(), number.as_u64(), number.as_f64()) {
            (Some(int), _, _) => {
                let _ = write!(out, "{int}");
            }
            (None, Some(int), _) => {
                let _ = write!(out, "{int}");
            }
            (None, None, Some(float)) => {
                let _ = write!(out, "{float}");
            }
            (None, None, None) => {
                let _ = write!(out, "{number}");
            }
        },
        Value::String(text) => out.push_str(text),
        Value::Array(items) => {
            for (idx, item) in items.iter().enumerate() {
                if idx > 0 {
                    out.push(',');
                }
                if !item.is_null() {
                    write_js_string(item, out);
                }
            }
        }
        Value::Object(_) => out.push_str("[object Object]"),
    }
}

/// JavaScript `String(value)` for a JSON value: an object is
/// `[object Object]`, an array joins its items with commas (null items are
/// empty). Numbers use Rust's shortest form, which is JavaScript's for
/// integers and for floats from 1e-6 to 1e21.
pub(crate) fn js_string(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Null => "null".to_owned(),
        Value::Bool(true) => "true".to_owned(),
        Value::Bool(false) => "false".to_owned(),
        Value::Object(_) => "[object Object]".to_owned(),
        _ => {
            let mut out = String::new();
            write_js_string(value, &mut out);
            out
        }
    }
}

/// Borrowed slice of the first `limit` UTF-16 units (JavaScript `slice(0, limit)`),
/// never splitting a character.
pub(crate) fn utf16_prefix_slice(text: &str, limit: usize) -> &str {
    let mut units = 0usize;
    let mut end = text.len();
    for (byte_idx, ch) in text.char_indices() {
        units = units.saturating_add(ch.len_utf16());
        if units > limit {
            end = byte_idx;
            break;
        }
    }
    text.get(..end).unwrap_or(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn streaming_acpmux_event_lenient_parse_matches_wire_rules() {
        let ev: AcpmuxEvent = serde_json::from_str(
            r#"{"sessionId":"s1","seq":42.0,"at":1700000000000,"dir":"mux","kind":"turn_started","msg":{"a":1}}"#,
        )
        .unwrap();
        assert!(ev.valid);
        assert_eq!(ev.seq, 42);
        assert_eq!(ev.at, Some(1_700_000_000_000));
        assert_eq!(ev.dir, "mux");
        assert_eq!(ev.kind, "turn_started");
        assert_eq!(ev.msg.get("a"), Some(&json!(1)));

        // Null/missing fields stay valid with defaults.
        let minimal: AcpmuxEvent =
            serde_json::from_str(r#"{"seq":null,"at":null,"dir":123,"kind":["x"],"msg":"nope"}"#)
                .unwrap();
        assert!(minimal.valid);
        assert_eq!(minimal.seq, 0);
        assert_eq!(minimal.at, None);
        assert_eq!(minimal.dir, "");
        assert_eq!(minimal.kind, "");
        assert!(minimal.msg.is_empty());

        // Negative, fractional, > MAX_SAFE_INTEGER, or non-numeric seq/at marks event invalid.
        for bad in [
            r#"{"seq":-1}"#,
            r#"{"seq":1.5}"#,
            r#"{"seq":"5"}"#,
            r#"{"seq":9007199254740992}"#,
            r#"{"at":[1,2]}"#,
            r#"{"at":{"x":1}}"#,
        ] {
            let ev: AcpmuxEvent = serde_json::from_str(bad).unwrap();
            assert!(!ev.valid, "expected invalid for {bad}");
        }

        // Exact max safe integer (2^53 - 1) and -0.0 are valid.
        let max_safe: AcpmuxEvent =
            serde_json::from_str(r#"{"seq":9007199254740991.0,"at":-0.0}"#).unwrap();
        assert!(max_safe.valid);
        assert_eq!(max_safe.seq, MAX_SAFE_INTEGER);
        assert_eq!(max_safe.at, Some(0));

        assert_eq!(lenient_count_value(&json!(9007199254740991u64)), Some(MAX_SAFE_INTEGER));
        assert_eq!(lenient_count_value(&json!(9007199254740992u64)), None);
        assert_eq!(lenient_count_value(&json!(-1)), None);
        assert_eq!(lenient_count_value(&json!("123")), None);
        assert_eq!(utf16_prefix_slice("a🚀b", 2), "a");
        assert_eq!(utf16_prefix_slice("a🚀b", 3), "a🚀");
    }
}
