//! The routing fields of one daemon line (`LineTransport.Envelope` in the
//! app), read in one pass that skips every other value without building it.
//!
//! The app's reader thread routes each line by its `id`, `ok`, `event`,
//! `type` and `stream_id`, and an `ok:true` reply by
//! `data.lines_written_before_read`. A full JSON tree of a multi-megabyte
//! reply only to read those cost the app most of its reader CPU; here the
//! payload is skipped as bytes (serde's `IgnoredAny`), and the strings are
//! returned as ranges of the input, never copied.
//!
//! [`scan`] answers only for lines whose meaning it reads exactly as the
//! app's `Envelope` decoder does; for every other line (an error reply, a
//! string with escapes, a duplicate routed key, an id that is not a plain
//! unsigned integer, invalid JSON or UTF-8) it returns `None`, and the app
//! decodes the line its general way. So a line's meaning never depends on
//! this scanner.

use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use std::fmt;
#[path = "envelope_fast.rs"]
mod envelope_fast;

use std::ops::Range;

/// The `type` of a line.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum LineType {
    /// No `type` key, or a value that is not a string.
    #[default]
    None = 0,
    StreamItem = 1,
    StreamEnd = 2,
    Refused = 3,
    /// Any other string.
    Other = 4,
}

/// What [`scan`] read from a line. Ranges are byte ranges of the input,
/// without quotes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Envelope {
    pub id: Option<u64>,
    pub ok: Option<bool>,
    pub event: Option<Range<usize>>,
    pub stream_id: Option<Range<usize>>,
    pub line_type: LineType,
    /// `data.lines_written_before_read` of an `ok:true` reply.
    pub lines_written_before_read: Option<u64>,
}

/// The routing fields of `line`, or `None` when the app must decode it
/// itself (see the module docs).
pub fn scan(line: &[u8]) -> Option<Envelope> {
    match envelope_fast::scan_fast(line) {
        envelope_fast::FastOutcome::Done(result) => result,
        envelope_fast::FastOutcome::UseSerde => scan_serde(line),
    }
}

fn scan_serde(line: &[u8]) -> Option<Envelope> {
    // The app's decoder refuses a line that is not UTF-8; IgnoredAny would not check skipped strings.
    std::str::from_utf8(line).ok()?;
    let mut deserializer = serde_json::Deserializer::from_slice(line);
    let fields = deserializer.deserialize_map(Top { base: line.as_ptr() as usize }).ok()?;
    deserializer.end().ok()?;
    fields.finish()
}

/// The error that sends a line to the app's general decoder.
fn fallback<E: de::Error>() -> E {
    E::custom("fallback")
}

#[derive(Default)]
pub(super) struct Fields {
    pub(super) id: Option<u64>,
    pub(super) ok: Option<bool>,
    pub(super) event: Option<Range<usize>>,
    pub(super) stream_id: Option<Range<usize>>,
    pub(super) line_type: LineType,
    pub(super) data_lines: Option<u64>,
}

impl Fields {
    pub(super) fn finish(self) -> Option<Envelope> {
        // An `ok:false` reply's error fields are the general decoder's.
        if self.ok == Some(false) {
            return None;
        }
        Some(Envelope {
            id: self.id,
            ok: self.ok,
            event: self.event,
            stream_id: self.stream_id,
            line_type: self.line_type,
            lines_written_before_read: if self.ok == Some(true) { self.data_lines } else { None },
        })
    }
}

/// A key, compared after unescaping (as the app's decoder compares keys).
enum Key {
    Id,
    Ok,
    Event,
    Type,
    StreamId,
    Data,
    /// `error`, `error_code`: the line is an error reply.
    Error,
    Other,
}

impl Key {
    fn of(name: &str) -> Self {
        match name {
            "id" => Self::Id,
            "ok" => Self::Ok,
            "event" => Self::Event,
            "type" => Self::Type,
            "stream_id" => Self::StreamId,
            "data" => Self::Data,
            "error" | "error_code" => Self::Error,
            _ => Self::Other,
        }
    }
}

struct KeySeed;

impl<'de> DeserializeSeed<'de> for KeySeed {
    type Value = Key;
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Key, D::Error> {
        deserializer.deserialize_str(KeySeed)
    }
}

impl Visitor<'_> for KeySeed {
    type Value = Key;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a key")
    }
    fn visit_str<E: de::Error>(self, name: &str) -> Result<Key, E> {
        Ok(Key::of(name))
    }
}

/// Drains a map or a sequence the caller does not read.
fn drain_map<'de, A: MapAccess<'de>>(mut map: A) -> Result<(), A::Error> {
    while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
    Ok(())
}

fn drain_seq<'de, A: SeqAccess<'de>>(mut seq: A) -> Result<(), A::Error> {
    while seq.next_element::<IgnoredAny>()?.is_some() {}
    Ok(())
}

/// Implements the named visits of a value the app reads with `try?`: a value
/// of such a type reads as absent, after it is consumed.
macro_rules! absent {
    ($value:ty; $($kind:ident),+) => { $(absent!(@one $value; $kind);)+ };
    (@one $value:ty; bool) => {
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; i64) => {
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; u64) => {
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; f64) => {
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; str) => {
        fn visit_str<E: de::Error>(self, _: &str) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; unit) => {
        fn visit_unit<E: de::Error>(self) -> Result<$value, E> { Ok(None) }
    };
    (@one $value:ty; map) => {
        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<$value, A::Error> { drain_map(map).map(|()| None) }
    };
    (@one $value:ty; seq) => {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<$value, A::Error> { drain_seq(seq).map(|()| None) }
    };
}

/// `ok`: a bool, else absent.
struct OkValue;

impl<'de> Visitor<'de> for OkValue {
    type Value = Option<bool>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    absent!(Option<bool>; i64, u64, f64, str, unit, map, seq);
    fn visit_bool<E: de::Error>(self, value: bool) -> Result<Option<bool>, E> {
        Ok(Some(value))
    }
}

/// `id`: an unsigned integer or its decimal string; null and other types are
/// absent. A negative or fractional number, or a string that is not plain
/// digits, is the general decoder's (its integer and string rules differ in
/// corners this does not copy).
struct IdValue;

impl<'de> Visitor<'de> for IdValue {
    type Value = Option<u64>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    absent!(Option<u64>; bool, unit, map, seq);
    fn visit_u64<E: de::Error>(self, value: u64) -> Result<Option<u64>, E> {
        Ok(Some(value))
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Option<u64>, E> {
        Err(fallback())
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Option<u64>, E> {
        Err(fallback())
    }
    fn visit_str<E: de::Error>(self, text: &str) -> Result<Option<u64>, E> {
        if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
            return Err(fallback());
        }
        text.parse().map(Some).map_err(|_| fallback())
    }
}

/// `event`, `stream_id`, `type`: a string without escapes, as its range;
/// another type is absent; an escaped string is the general decoder's.
struct StrValue {
    base: usize,
}

impl<'de> Visitor<'de> for StrValue {
    type Value = Option<Range<usize>>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    absent!(Option<Range<usize>>; bool, i64, u64, f64, unit, map, seq);
    fn visit_borrowed_str<E: de::Error>(self, text: &'de str) -> Result<Self::Value, E> {
        let start = (text.as_ptr() as usize).wrapping_sub(self.base);
        Ok(Some(start..start + text.len()))
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        // Unescaped into a scratch buffer: not a range of the line.
        Err(fallback())
    }
}

/// `type`: the kind of a string (escaped too: only compared); another type is absent.
struct TypeValue;

impl<'de> Visitor<'de> for TypeValue {
    type Value = Option<LineType>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    absent!(Option<LineType>; bool, i64, u64, f64, unit, map, seq);
    fn visit_str<E: de::Error>(self, text: &str) -> Result<Self::Value, E> {
        Ok(Some(match text {
            "stream_item" => LineType::StreamItem,
            "stream_end" => LineType::StreamEnd,
            "refused" => LineType::Refused,
            _ => LineType::Other,
        }))
    }
}

/// `data` of a reply: `lines_written_before_read` when `data` is an object
/// whose `lines_written_before_read` is an unsigned integer or absent; any
/// other value of it makes the app's barrier decode fail, so absent.
struct DataValue;

impl<'de> Visitor<'de> for DataValue {
    type Value = Option<u64>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    absent!(Option<u64>; bool, i64, u64, f64, str, unit, seq);
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Option<u64>, A::Error> {
        let mut lines: Option<Option<u64>> = None;
        let mut valid = true;
        while let Some(is_lines) = map.next_key_seed(LinesKey)? {
            if !is_lines {
                map.next_value::<IgnoredAny>()?;
                continue;
            }
            if lines.is_some() {
                return Err(fallback());
            }
            let value = map.next_value_seed(LinesSeed)?;
            valid &= value.is_ok();
            lines = Some(value.unwrap_or(None));
        }
        Ok(if valid { lines.flatten() } else { None })
    }
}

/// Whether a key of `data` is `lines_written_before_read`.
struct LinesKey;

impl<'de> DeserializeSeed<'de> for LinesKey {
    type Value = bool;
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        deserializer.deserialize_str(LinesKey)
    }
}

impl Visitor<'_> for LinesKey {
    type Value = bool;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a key")
    }
    fn visit_str<E: de::Error>(self, name: &str) -> Result<bool, E> {
        Ok(name == "lines_written_before_read")
    }
}

/// `lines_written_before_read`: `Ok(Some(n))`, `Ok(None)` for null, `Err(())`
/// for another type (the app's barrier decode throws, so `data` reads absent).
struct LinesSeed;

impl<'de> DeserializeSeed<'de> for LinesSeed {
    type Value = Result<Option<u64>, ()>;
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(LinesSeed)
    }
}

impl<'de> Visitor<'de> for LinesSeed {
    type Value = Result<Option<u64>, ()>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }
    fn visit_u64<E: de::Error>(self, value: u64) -> Result<Self::Value, E> {
        Ok(Ok(Some(value)))
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(Ok(None))
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(Err(()))
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
        // A negative number (serde_json visits non-negative integers as u64).
        Ok(Err(()))
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
        // The app's decoder may read `5.0` as an integer: not this scanner's to say.
        Err(fallback())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Err(()))
    }
    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        drain_map(map).map(|()| Err(()))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        drain_seq(seq).map(|()| Err(()))
    }
}

/// Reads a value with `visitor` through `deserialize_any`.
struct Any<V>(V);

impl<'de, V: Visitor<'de>> DeserializeSeed<'de> for Any<V> {
    type Value = V::Value;
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<V::Value, D::Error> {
        deserializer.deserialize_any(self.0)
    }
}

/// The top-level object.
struct Top {
    base: usize,
}

impl<'de> Visitor<'de> for Top {
    type Value = Fields;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an object")
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Fields, A::Error> {
        let mut fields = Fields::default();
        // One bit per routed key: a repeat is the general decoder's.
        let mut seen = 0u8;
        let mut once = |bit: u8| -> Result<(), A::Error> {
            if seen & bit != 0 {
                return Err(fallback());
            }
            seen |= bit;
            Ok(())
        };
        let base = self.base;
        while let Some(key) = map.next_key_seed(KeySeed)? {
            match key {
                Key::Id => {
                    once(1)?;
                    fields.id = map.next_value_seed(Any(IdValue))?;
                }
                Key::Ok => {
                    once(2)?;
                    fields.ok = map.next_value_seed(Any(OkValue))?;
                }
                Key::Event => {
                    once(4)?;
                    fields.event = map.next_value_seed(Any(StrValue { base }))?;
                }
                Key::StreamId => {
                    once(8)?;
                    fields.stream_id = map.next_value_seed(Any(StrValue { base }))?;
                }
                Key::Type => {
                    once(16)?;
                    fields.line_type = map.next_value_seed(Any(TypeValue))?.unwrap_or_default();
                }
                Key::Data => {
                    once(32)?;
                    fields.data_lines = map.next_value_seed(Any(DataValue))?;
                }
                Key::Error => return Err(fallback()),
                Key::Other => {
                    map.next_value::<IgnoredAny>()?;
                }
            }
        }
        Ok(fields)
    }
}

#[cfg(test)]
#[path = "envelope_tests.rs"]
mod tests;
