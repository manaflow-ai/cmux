//! Single-pass lenient decoder for [`super::HandFrame`].

use serde::Deserialize;
use serde_json::Value;

use super::{
    HandApproval, HandFrame, HandOutcome, approval_key, describe, is_approval_id, is_hand_id,
};

#[derive(Clone, Copy)]
enum FrameField {
    T,
    Hand,
    Id,
    Summary,
    At,
    Outcome,
    Ignore,
}

impl<'de> Deserialize<'de> for FrameField {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = FrameField;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a frame field name")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match v {
                    "t" => FrameField::T,
                    "hand" => FrameField::Hand,
                    "id" => FrameField::Id,
                    "summary" => FrameField::Summary,
                    "at" => FrameField::At,
                    "outcome" => FrameField::Outcome,
                    _ => FrameField::Ignore,
                })
            }
        }
        deserializer.deserialize_identifier(V)
    }
}

macro_rules! ignore_json_others {
    ($default:expr) => {
        fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok($default)
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

/// Lenient string reader: accepts a JSON string and ignores any other JSON value.
struct LenientString(Option<String>);

impl<'de> Deserialize<'de> for LenientString {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientString;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientString(Some(v.to_owned())))
            }
            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientString(Some(v)))
            }
            ignore_json_others!(LenientString(None));
        }
        deserializer.deserialize_any(V)
    }
}

/// Lenient `f64` reader: matches `Value::as_f64` while ignoring any non-number value.
struct LenientF64(Option<f64>);

impl<'de> Deserialize<'de> for LenientF64 {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientF64;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Number::as_f64")]
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v as f64)))
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Number::as_f64")]
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v as f64)))
            }
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v)))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientF64(None))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientF64(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HandTag {
    Welcome,
    Snapshot,
    Pending,
    Settled,
    Other,
}

struct LenientTag(HandTag);

impl<'de> Deserialize<'de> for LenientTag {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientTag;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientTag(match v {
                    "welcome" => HandTag::Welcome,
                    "snapshot" => HandTag::Snapshot,
                    "hand-approval-pending" => HandTag::Pending,
                    "hand-approval-settled" => HandTag::Settled,
                    _ => HandTag::Other,
                }))
            }
            ignore_json_others!(LenientTag(HandTag::Other));
        }
        deserializer.deserialize_any(V)
    }
}

struct LenientOutcome(Option<HandOutcome>);

impl<'de> Deserialize<'de> for LenientOutcome {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientOutcome;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientOutcome(HandOutcome::parse(v)))
            }
            ignore_json_others!(LenientOutcome(None));
        }
        deserializer.deserialize_any(V)
    }
}

enum DecodeOutcome {
    Frame(HandFrame),
    DuplicateTag,
}

struct HandFrameSeed {
    now_ms: f64,
}

impl<'de> serde::de::DeserializeSeed<'de> for HandFrameSeed {
    type Value = DecodeOutcome;

    fn deserialize<D: serde::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct Visitor {
            now_ms: f64,
        }

        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = DecodeOutcome;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a hand socket frame object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                use serde::de::IgnoredAny;

                let mut tag: Option<HandTag> = None;
                let mut duplicate_tag = false;
                let mut hand: Option<String> = None;
                let mut id: Option<String> = None;
                let mut summary: Option<Value> = None;
                let mut at: Option<f64> = None;
                let mut outcome: Option<HandOutcome> = None;

                while let Some(field) = map.next_key::<FrameField>()? {
                    if matches!(field, FrameField::T) {
                        if tag.is_some() {
                            duplicate_tag = true;
                            let _ = map.next_value::<IgnoredAny>()?;
                        } else {
                            tag = Some(map.next_value::<LenientTag>()?.0);
                        }
                        continue;
                    }
                    if duplicate_tag
                        || matches!(
                            tag,
                            Some(HandTag::Welcome | HandTag::Snapshot | HandTag::Other)
                        )
                    {
                        let _ = map.next_value::<IgnoredAny>()?;
                        continue;
                    }
                    match field {
                        FrameField::Hand => hand = map.next_value::<LenientString>()?.0,
                        FrameField::Id => id = map.next_value::<LenientString>()?.0,
                        FrameField::Summary if tag != Some(HandTag::Settled) => {
                            summary = Some(map.next_value::<Value>()?);
                        }
                        FrameField::At if tag != Some(HandTag::Settled) => {
                            at = map.next_value::<LenientF64>()?.0;
                        }
                        FrameField::Outcome if tag != Some(HandTag::Pending) => {
                            outcome = map.next_value::<LenientOutcome>()?.0;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                if duplicate_tag {
                    return Ok(DecodeOutcome::DuplicateTag);
                }
                let frame = match tag {
                    Some(HandTag::Welcome) => HandFrame::Welcome,
                    Some(HandTag::Snapshot) => HandFrame::Snapshot,
                    Some(HandTag::Pending) => match (hand, id) {
                        (Some(hand), Some(id)) if is_hand_id(&hand) && is_approval_id(&id) => {
                            let key = approval_key(&hand, &id);
                            HandFrame::Pending(HandApproval {
                                hand,
                                id,
                                summary: describe(summary.as_ref()),
                                at: at.unwrap_or(self.now_ms),
                                key,
                            })
                        }
                        _ => HandFrame::Ignored,
                    },
                    Some(HandTag::Settled) => match (hand, id, outcome) {
                        (Some(hand), Some(id), Some(outcome))
                            if is_hand_id(&hand) && is_approval_id(&id) =>
                        {
                            HandFrame::Settled { hand, id, outcome }
                        }
                        _ => HandFrame::Ignored,
                    },
                    _ => HandFrame::Ignored,
                };
                Ok(DecodeOutcome::Frame(frame))
            }
        }

        deserializer.deserialize_map(Visitor { now_ms: self.now_ms })
    }
}

fn decode_from_value(object: &Value, now_ms: f64) -> HandFrame {
    match object.get("t").and_then(Value::as_str) {
        Some("welcome") => HandFrame::Welcome,
        Some("snapshot") => HandFrame::Snapshot,
        Some("hand-approval-pending") => HandApproval::from_value(object, None, now_ms)
            .map_or(HandFrame::Ignored, HandFrame::Pending),
        Some("hand-approval-settled") => {
            let field = |key: &str| object.get(key).and_then(Value::as_str);
            match (field("hand"), field("id"), field("outcome").and_then(HandOutcome::parse)) {
                (Some(hand), Some(id), Some(outcome)) if is_hand_id(hand) && is_approval_id(id) => {
                    HandFrame::Settled { hand: hand.to_owned(), id: id.to_owned(), outcome }
                }
                _ => HandFrame::Ignored,
            }
        }
        _ => HandFrame::Ignored,
    }
}

/// Decodes one text frame in a single pass. A snapshot (up to about 1.5 MB)
/// is only scanned for its type, never built into a value.
pub(super) fn decode_frame(text: &[u8], now_ms: f64) -> HandFrame {
    use serde::de::DeserializeSeed;
    let mut de = serde_json::Deserializer::from_slice(text);
    match (HandFrameSeed { now_ms }.deserialize(&mut de), de.end()) {
        (Ok(DecodeOutcome::Frame(frame)), Ok(())) => frame,
        (Ok(DecodeOutcome::DuplicateTag), Ok(())) => serde_json::from_slice::<Value>(text)
            .ok()
            .map_or(HandFrame::Ignored, |v| decode_from_value(&v, now_ms)),
        _ => HandFrame::Ignored,
    }
}
