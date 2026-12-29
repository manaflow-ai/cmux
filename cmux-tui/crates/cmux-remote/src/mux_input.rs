#![cfg_attr(not(feature = "workspace"), allow(dead_code))]

use std::borrow::Cow;
use std::fmt;
use std::io::Write as _;

use base64::Engine;
use bytes::{BufMut, Bytes, BytesMut};
use cmux_remote_protocol::{MAX_FRAME_PAYLOAD, MUX_INPUT_MAGIC};
use serde::de::{self, DeserializeSeed, IgnoredAny, MapAccess, Visitor};

const HEADER_BYTES: usize = 4 + 8 + 8;
const MAX_INPUT_BYTES: usize = MAX_FRAME_PAYLOAD - HEADER_BYTES;
const MAX_ENCODED_INPUT_BYTES: usize = MAX_INPUT_BYTES.div_ceil(3) * 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MuxInput {
    pub(crate) request: u64,
    pub(crate) surface: u64,
    pub(crate) bytes: Bytes,
}

impl MuxInput {
    pub(crate) fn into_local_line(self) -> Result<Vec<u8>, MuxInputError> {
        // Exact JSON key order matches serde_json's BTreeMap serialization:
        // {"bytes":"<b64>","cmd":"send","id":<u64>,"surface":<u64>}\n
        let b64_len =
            base64::encoded_len(self.bytes.len(), true).ok_or(MuxInputError::InvalidPacket)?;
        let mut line = Vec::with_capacity(64usize.saturating_add(b64_len));
        line.extend_from_slice(br#"{"bytes":""#);
        let b64_start = line.len();
        line.resize(b64_start + b64_len, 0);
        if let Some(dst) = line.get_mut(b64_start..b64_start + b64_len) {
            let written = base64::engine::general_purpose::STANDARD
                .encode_slice(&self.bytes, dst)
                .map_err(|_| MuxInputError::InvalidPacket)?;
            line.truncate(b64_start + written);
        }
        line.extend_from_slice(br#"","cmd":"send","id":"#);
        let _ = write!(&mut line, "{}", self.request);
        line.extend_from_slice(br#","surface":"#);
        let _ = write!(&mut line, "{}", self.surface);
        line.extend_from_slice(b"}\n");
        Ok(line)
    }
}

/// Zero-DOM representation of a compact one-way local mux `send` command.
/// Tracks validity per field with last-key-wins semantics matching `serde_json::Value`.
#[derive(Default)]
struct LocalSendFields<'a> {
    cmd_send: bool,
    no_reply_true: bool,
    paste_bad: bool,
    text_bad: bool,
    id: Option<u64>,
    surface: Option<u64>,
    bytes: Option<Cow<'a, str>>,
}

struct MaybeU64;
impl<'de> DeserializeSeed<'de> for MaybeU64 {
    type Value = Option<u64>;
    fn deserialize<D: de::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<u64>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(u64::try_from(v).ok())
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(None)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(None)
            }
        }
        deserializer.deserialize_any(V)
    }
}

struct MaybeBool;
impl<'de> DeserializeSeed<'de> for MaybeBool {
    type Value = Option<bool>;
    fn deserialize<D: de::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<bool>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(None)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(None)
            }
        }
        deserializer.deserialize_any(V)
    }
}

struct MaybeStr;
impl<'de> DeserializeSeed<'de> for MaybeStr {
    type Value = Option<Cow<'de, str>>;
    fn deserialize<D: de::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Cow<'de, str>>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(Some(Cow::Borrowed(v)))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(Some(Cow::Owned(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(Some(Cow::Owned(v)))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(None)
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(None)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(None)
            }
        }
        deserializer.deserialize_any(V)
    }
}

impl<'de> serde::Deserialize<'de> for LocalSendFields<'de> {
    fn deserialize<D: de::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LocalSendVisitor;
        impl<'de> Visitor<'de> for LocalSendVisitor {
            type Value = LocalSendFields<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a local mux command JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut fields = LocalSendFields::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "cmd" => {
                            let val = map.next_value_seed(MaybeStr)?;
                            fields.cmd_send = val.as_deref() == Some("send");
                        }
                        "no_reply" => {
                            fields.no_reply_true = map.next_value_seed(MaybeBool)? == Some(true);
                        }
                        "paste" => {
                            fields.paste_bad = map.next_value_seed(MaybeBool)? != Some(false);
                        }
                        "text" => {
                            let val = map.next_value_seed(MaybeStr)?;
                            fields.text_bad = val.as_deref() != Some("");
                        }
                        "id" => {
                            fields.id = map.next_value_seed(MaybeU64)?;
                        }
                        "surface" => {
                            fields.surface = map.next_value_seed(MaybeU64)?;
                        }
                        "bytes" => {
                            fields.bytes = map.next_value_seed(MaybeStr)?;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(fields)
            }
        }
        deserializer.deserialize_map(LocalSendVisitor)
    }
}

/// Convert an explicitly one-way local mux `send` command to its compact
/// network representation. Commands outside this narrow shape stay on the
/// backwards-compatible JSON mux-control path.
pub(crate) fn encode_local_line(line: &[u8]) -> Result<Option<Bytes>, MuxInputError> {
    let Ok(fields) = serde_json::from_slice::<LocalSendFields<'_>>(line) else {
        return Ok(None);
    };
    if !fields.cmd_send || !fields.no_reply_true || fields.paste_bad || fields.text_bad {
        return Ok(None);
    }
    let (Some(request), Some(surface), Some(encoded)) = (fields.id, fields.surface, fields.bytes)
    else {
        return Ok(None);
    };
    if encoded.len() > MAX_ENCODED_INPUT_BYTES {
        return Ok(None);
    }
    let estimate = base64::decoded_len_estimate(encoded.len());

    let mut packet = BytesMut::with_capacity(HEADER_BYTES + estimate);
    packet.extend_from_slice(&MUX_INPUT_MAGIC);
    packet.put_u64(request);
    packet.put_u64(surface);
    packet.resize(HEADER_BYTES + estimate, 0);
    let written = match packet.get_mut(HEADER_BYTES..) {
        Some(dst) => {
            match base64::engine::general_purpose::STANDARD.decode_slice(encoded.as_bytes(), dst) {
                Ok(written) => written,
                Err(_) => return Ok(None),
            }
        }
        None => return Ok(None),
    };
    if written > MAX_INPUT_BYTES {
        return Ok(None);
    }
    packet.truncate(HEADER_BYTES + written);
    Ok(Some(packet.freeze()))
}

pub(crate) fn decode_packet(packet: &Bytes) -> Result<Option<MuxInput>, MuxInputError> {
    let Some(rest) = packet.strip_prefix(&MUX_INPUT_MAGIC) else {
        return Ok(None);
    };
    let Some((request, rest)) = rest.split_first_chunk::<8>() else {
        return Err(MuxInputError::InvalidPacket);
    };
    let Some((surface, _)) = rest.split_first_chunk::<8>() else {
        return Err(MuxInputError::InvalidPacket);
    };
    Ok(Some(MuxInput {
        request: u64::from_be_bytes(*request),
        surface: u64::from_be_bytes(*surface),
        bytes: packet.slice(HEADER_BYTES..),
    }))
}

#[derive(Debug)]
pub enum MuxInputError {
    Json(serde_json::Error),
    InvalidPacket,
}

impl fmt::Display for MuxInputError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(formatter, "mux input JSON failed: {error}"),
            Self::InvalidPacket => formatter.write_str("invalid compact mux input packet"),
        }
    }
}

impl std::error::Error for MuxInputError {}

impl From<serde_json::Error> for MuxInputError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

#[cfg(test)]
#[path = "mux_input_tests.rs"]
mod tests;
