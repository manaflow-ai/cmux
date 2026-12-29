//! Streaming zero-DOM extractor for a group row's `body.out` visible ranges.
//!
//! Avoids allocating a full `serde_json::Value` tree (up to 16 KB) for every closed fold visited
//! during a book window or page read. Unknown top-level and `body` fields skip via `IgnoredAny`
//! with zero heap allocations, and object keys are matched in-place via `Visitor::visit_str`
//! (zero key allocations even for `\uXXXX`-escaped keys).

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use std::fmt;

/// Extracts validated `(first, last)` pairs (`first <= last`) from `body.out` of a group row's
/// JSON bytes without building a `serde_json::Value` DOM. Returns empty on malformed or
/// non-matching JSON.
pub(super) fn parse_fold_out_ranges(bytes: &[u8]) -> Vec<(u64, u64)> {
    serde_json::from_slice::<FoldRow>(bytes).map_or_else(|_| Vec::new(), |row| row.out)
}

#[derive(Copy, Clone)]
enum TopField {
    Body,
    Other,
}

impl<'de> Deserialize<'de> for TopField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;
        impl Visitor<'_> for FieldVisitor {
            type Value = TopField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a row field name")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(if v == "body" { TopField::Body } else { TopField::Other })
            }
        }
        deserializer.deserialize_identifier(FieldVisitor)
    }
}

#[derive(Copy, Clone)]
enum BodyField {
    Out,
    Other,
}

impl<'de> Deserialize<'de> for BodyField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;
        impl Visitor<'_> for FieldVisitor {
            type Value = BodyField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a body field name")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(if v == "out" { BodyField::Out } else { BodyField::Other })
            }
        }
        deserializer.deserialize_identifier(FieldVisitor)
    }
}

struct OptU64(Option<u64>);

impl<'de> Deserialize<'de> for OptU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = OptU64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptU64(Some(v)))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptU64(u64::try_from(v).ok()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptU64(None))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptU64(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptU64(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptU64(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptU64(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

struct RangePair(Option<(u64, u64)>);

impl<'de> Deserialize<'de> for RangePair {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = RangePair;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a range pair")
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(RangePair(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(RangePair(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let first = seq.next_element::<OptU64>()?.and_then(|v| v.0);
                let last = if first.is_some() {
                    seq.next_element::<OptU64>()?.and_then(|v| v.0)
                } else {
                    None
                };
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(RangePair(match (first, last) {
                    (Some(a), Some(b)) if a <= b => Some((a, b)),
                    _ => None,
                }))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

struct OutList(Vec<(u64, u64)>);

impl<'de> Deserialize<'de> for OutList {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = OutList;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OutList(Vec::new()))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OutList(Vec::new()))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(pair) = seq.next_element::<RangePair>()? {
                    if let Some(range) = pair.0 {
                        out.push(range);
                    }
                }
                Ok(OutList(out))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

struct BodyObj(Vec<(u64, u64)>);

impl<'de> Deserialize<'de> for BodyObj {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = BodyObj;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(BodyObj(Vec::new()))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(BodyObj(Vec::new()))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(field) = map.next_key::<BodyField>()? {
                    match field {
                        BodyField::Out => out = map.next_value::<OutList>()?.0,
                        BodyField::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(BodyObj(out))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

struct FoldRow {
    out: Vec<(u64, u64)>,
}

impl<'de> Deserialize<'de> for FoldRow {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = FoldRow;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON value")
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(FoldRow { out: Vec::new() })
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(field) = map.next_key::<TopField>()? {
                    match field {
                        TopField::Body => out = map.next_value::<BodyObj>()?.0,
                        TopField::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(FoldRow { out })
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

/// Removes any refused row ids from `rows` without allocating when `refused` is empty.
pub(super) fn drop_refused(rows: &mut Vec<super::RowRef>, refused: &[u64]) {
    if refused.is_empty() {
        return;
    }
    let set: std::collections::BTreeSet<u64> = refused.iter().copied().collect();
    rows.retain(|row| !set.contains(&row.row_id));
}

/// Merges previously validated fold-group row texts with newly read `ranges` into `window.at`.
pub(super) fn merge_validated_at(
    window: &mut super::Window,
    validated: &std::collections::BTreeMap<u64, (super::RowRef, Vec<u8>)>,
    ranges: Vec<std::ops::Range<usize>>,
) -> Result<(), super::Error> {
    let mut filled = ranges.into_iter();
    window.at.clear();
    window.at.reserve(window.rows.len());
    for row in &window.rows {
        let range = match validated.get(&row.row_id).filter(|(checked, _)| checked == row) {
            Some((_, text)) => {
                let start = window.bytes.len();
                window.bytes.extend_from_slice(text);
                start..window.bytes.len()
            }
            None => filled.next().ok_or(super::Error::Corrupt("a checked row has no text"))?,
        };
        window.at.push(range);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::parse_fold_out_ranges;
    use serde_json::Value;

    fn dom_fold_out_ranges(bytes: &[u8]) -> Vec<(u64, u64)> {
        let Ok(value) = serde_json::from_slice::<Value>(bytes) else { return Vec::new() };
        let Some(out) =
            value.get("body").and_then(|body| body.get("out")).and_then(Value::as_array)
        else {
            return Vec::new();
        };
        out.iter()
            .filter_map(|range| {
                let pair = range.as_array()?;
                let first = pair.first()?.as_u64()?;
                let last = pair.get(1)?.as_u64()?;
                (first <= last).then_some((first, last))
            })
            .collect()
    }

    #[test]
    fn streaming_fold_ranges_match_dom_across_edge_cases() {
        let cases: &[&[u8]] = &[
            br#"{"id":10,"kind":"group","body":{"label":"Worked","out":[[11,12],[15,20]]}}"#,
            br#"{"id":10,"body":{"out":[[5,5],[9,3],[-1,4],[1.5,2],["x",2],[7],[8,9,"extra"],null,{},[10,11]]}}"#,
            br#"{"\u0062ody":{"\u006fut":[[1,2],[3,4]]},"extra":[1,2,3]}"#,
            br#"{"body":{"out":[[1,2]],"out":[[3,4]]}}"#,
            br#"{"body":{"out":[[1,2]]},"body":{"out":[[5,6]]}}"#,
            br#"{"body":{"out":null}}"#,
            br#"{"body":null}"#,
            br#"{"body":[1,2]}"#,
            br#"{}"#,
            br#"[]"#,
            br#"null"#,
            br#"42"#,
            br#""text""#,
            br#"not json"#,
            br#"{"body":{"out":[[1,2"#,
        ];
        for bytes in cases {
            assert_eq!(
                parse_fold_out_ranges(bytes),
                dom_fold_out_ranges(bytes),
                "mismatch for {}",
                String::from_utf8_lossy(bytes)
            );
        }
    }
}
