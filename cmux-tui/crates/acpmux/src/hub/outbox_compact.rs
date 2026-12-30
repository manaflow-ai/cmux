//! Compact in-memory storage for [`Proof::records`].
//!
//! An open-on-peer outbox delivery can retain its prompt's journal records for up to 30 days
//! (`OPEN_ON_PEER_FOR_MS`), and busy daemons accumulate thousands of open proofs (~3.5 MB raw
//! JSON = ~12-20 MB of unpacked `serde_json::Value` heap trees). Storing proof records as
//! zstd-compressed UTF-8 JSON bytes shrinks idle proof RAM by ~10x+ and avoids constructing
//! `serde_json::Value` DOM trees during `Outbox::open` and `Outbox::save`, while preserving the
//! exact on-disk JSON array format for full backward and forward compatibility.

use serde::ser::SerializeSeq as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;
use serde_json::value::RawValue;

/// Fast zstd level for in-memory proof compression.
const ZSTD_LEVEL: i32 = 1;
/// Skip zstd framing overhead for tiny JSON arrays; still avoids unpacked `Value` DOM nodes.
const COMPRESS_MIN_BYTES: usize = 128;

/// What the owner's copy wrote of a delivery's prompt (`open_delivery.rs`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Proof {
    /// Each journal record of the prompt's life the copy wrote (it waits, runs, ends, or is
    /// taken off the queue), in seq order.
    pub records: ProofRecords,
    /// The peer's link when the first of them was written: only a later link releases it.
    pub link: (u64, u64),
    /// The owner daemon's start that wrote it (`open_delivery::incarnation`): a link's numbers
    /// start again at each start, so a proof of an earlier one is checked on the next link of
    /// any number (review of #37284 at 4dcbe192, F6). Empty: from before this was kept.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub incarnation: String,
    /// The seq from which the owner's copy of its session last said it saw every record
    /// (`peer_snapshot.rs` `Written`): one past its first record says a record of its prompt's
    /// life was cut before a write told it, so the proof is not whole, whether or not that copy
    /// is kept (review of #37284 at 918d2403, F1). 0: none said.
    #[serde(default, skip_serializing_if = "super::is_zero")]
    pub since: u64,
}

/// Compact in-memory storage for [`Proof::records`].
///
/// Encoding invariant:
/// - Empty slice (`bytes.is_empty()`): empty record list `[]` (0 heap bytes).
/// - Starts with `b'['`: raw UTF-8 JSON array bytes (used for tiny arrays or when zstd does not
///   shrink the input).
/// - Otherwise: a zstd frame (`0x28 0xB5 0x2F 0xFD`) containing UTF-8 JSON array bytes.
#[derive(Clone, Default)]
pub struct ProofRecords {
    bytes: Box<[u8]>,
}

impl ProofRecords {
    pub fn from_vec(records: Vec<Value>) -> Self {
        if records.is_empty() {
            return Self::default();
        }
        match serde_json::to_vec(&records) {
            Ok(raw) => Self::from_raw_array(&raw),
            Err(_) => Self::default(),
        }
    }

    fn from_raw_array(raw: &[u8]) -> Self {
        if raw.len() >= COMPRESS_MIN_BYTES
            && let Ok(compressed) = zstd::bulk::compress(raw, ZSTD_LEVEL)
            && compressed.len() < raw.len()
            && !compressed.starts_with(b"[")
        {
            return Self { bytes: compressed.into_boxed_slice() };
        }
        Self { bytes: raw.to_vec().into_boxed_slice() }
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    #[cfg(test)]
    pub(crate) fn stored_bytes(&self) -> usize {
        self.bytes.len()
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.to_vec().len()
    }

    #[cfg(test)]
    pub(crate) fn filter_map<T>(&self, f: impl FnMut(&Value) -> Option<T>) -> Vec<T> {
        self.to_vec().iter().filter_map(f).collect()
    }

    fn to_json_string(&self) -> Option<String> {
        if self.bytes.is_empty() {
            return Some("[]".to_owned());
        }
        if self.bytes.starts_with(b"[") {
            return String::from_utf8(self.bytes.to_vec()).ok();
        }
        let decoded = zstd::stream::decode_all(self.bytes.as_ref()).ok()?;
        String::from_utf8(decoded).ok()
    }

    pub fn to_vec(&self) -> Vec<Value> {
        if self.bytes.is_empty() {
            return Vec::new();
        }
        self.to_json_string()
            .and_then(|json| serde_json::from_str::<Vec<Value>>(&json).ok())
            .unwrap_or_default()
    }
}

impl From<Vec<Value>> for ProofRecords {
    fn from(records: Vec<Value>) -> Self {
        Self::from_vec(records)
    }
}

impl PartialEq for ProofRecords {
    fn eq(&self, other: &Self) -> bool {
        self.bytes == other.bytes || self.to_vec() == other.to_vec()
    }
}

impl std::fmt::Debug for ProofRecords {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.to_vec().iter()).finish()
    }
}

impl Serialize for ProofRecords {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        if self.bytes.is_empty() {
            return serializer.serialize_seq(Some(0))?.end();
        }
        let json = self
            .to_json_string()
            .ok_or_else(|| serde::ser::Error::custom("failed to decode proof records"))?;
        let raw = RawValue::from_string(json).map_err(serde::ser::Error::custom)?;
        raw.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for ProofRecords {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Box::<RawValue>::deserialize(deserializer)?;
        let trimmed = raw.get().trim();
        if !trimmed.starts_with('[') || !trimmed.ends_with(']') {
            return Err(serde::de::Error::custom("expected JSON array for proof records"));
        }
        if trimmed[1..trimmed.len() - 1].trim().is_empty() {
            return Ok(Self::default());
        }
        // `outbox.journal` is newline-delimited JSONL: compact multi-line input so a pretty-printed
        // snapshot can never emit raw LF/CR bytes into a journal entry.
        if trimmed.as_bytes().iter().any(|&b| b == b'\n' || b == b'\r') {
            let parsed: Vec<Value> =
                serde_json::from_str(trimmed).map_err(serde::de::Error::custom)?;
            return Ok(Self::from_vec(parsed));
        }
        Ok(Self::from_raw_array(trimmed.as_bytes()))
    }
}
