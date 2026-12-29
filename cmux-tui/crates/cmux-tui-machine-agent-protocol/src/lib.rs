//! Versioned wire types for the outbound cmux machine-agent tunnel.
//!
//! The transport is newline-delimited JSON over one authenticated SSH exec
//! channel. Every envelope and message body is strict so a newer field cannot
//! silently weaken authentication, generation migration, or flow control.

use std::cell::RefCell;
use std::fmt;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use subtle::ConstantTimeEq;
use zeroize::Zeroize;

mod version_range;
pub use version_range::{PROTOCOL_MAX, PROTOCOL_MIN, VersionIncompatible, VersionPeek, speaks};

pub const PROTOCOL_NAME: &str = "cmux.machine-agent";
pub const PROTOCOL_VERSION: u16 = 1;
pub const MAX_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_DATA_BYTES: usize = 24 * 1024;
pub const MAX_STREAM_WINDOW_BYTES: u32 = 1024 * 1024;
pub const MAX_ACTIVE_STREAMS: usize = 64;
pub const MAX_RECENT_OPEN_IDS: usize = 1024;
pub const MAX_RECENT_MIGRATIONS: usize = 64;
pub const MIN_HEARTBEAT_INTERVAL_MS: u64 = 1_000;
pub const MAX_HEARTBEAT_INTERVAL_MS: u64 = 60_000;

const MAX_ID_BYTES: usize = 128;
const MAX_SESSION_BYTES: usize = 128;
const MAX_AGENT_VERSION_BYTES: usize = 128;
const MIN_SECRET_BYTES: usize = 32;
const MAX_SECRET_BYTES: usize = 256;
const MIN_MIGRATION_TOKEN_BYTES: usize = 16;
const MAX_MIGRATION_TOKEN_BYTES: usize = 256;
const MAX_PAIRING_CODE_BYTES: usize = 32;
const MAX_ERROR_CODE_BYTES: usize = 64;

macro_rules! impl_string_serde {
    ($type:ty) => {
        impl Serialize for $type {
            fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
            where
                S: Serializer,
            {
                serializer.serialize_str(&self.0)
            }
        }

        impl<'de> Deserialize<'de> for $type {
            fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
            where
                D: Deserializer<'de>,
            {
                Self::new(String::deserialize(deserializer)?).map_err(D::Error::custom)
            }
        }
    };
}

macro_rules! impl_redacted_secret {
    ($type:ty) => {
        impl fmt::Debug for $type {
            fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str(concat!(stringify!($type), "([redacted])"))
            }
        }

        impl Drop for $type {
            fn drop(&mut self) {
                self.0.zeroize();
            }
        }

        impl_string_serde!($type);
    };
}

macro_rules! impl_constant_time_eq {
    ($type:ty) => {
        impl PartialEq for $type {
            fn eq(&self, other: &Self) -> bool {
                bool::from(self.0.as_bytes().ct_eq(other.0.as_bytes()))
            }
        }

        impl Eq for $type {}
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Protocol;

impl Serialize for Protocol {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(PROTOCOL_NAME)
    }
}

impl<'de> Deserialize<'de> for Protocol {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct ProtocolVisitor;

        impl serde::de::Visitor<'_> for ProtocolVisitor {
            type Value = Protocol;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("machine-agent protocol name string")
            }

            fn visit_str<E>(self, value: &str) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                if value == PROTOCOL_NAME {
                    Ok(Protocol)
                } else {
                    Err(E::custom("unsupported machine-agent protocol"))
                }
            }
        }

        deserializer.deserialize_str(ProtocolVisitor)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Version;

impl Serialize for Version {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_u16(PROTOCOL_VERSION)
    }
}

impl<'de> Deserialize<'de> for Version {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = u16::deserialize(deserializer)?;
        if speaks(value) {
            Ok(Self)
        } else {
            Err(D::Error::custom("unsupported machine-agent protocol version"))
        }
    }
}

/// One bounded protocol message with an explicit protocol/version fence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Envelope {
    pub protocol: Protocol,
    pub version: Version,
    pub message: Message,
}

impl Envelope {
    pub fn new(message: Message) -> Self {
        Self { protocol: Protocol, version: Version, message }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", content = "body", rename_all = "snake_case", deny_unknown_fields)]
pub enum Message {
    Hello(Hello),
    Registered(Registered),
    ReconnectGeneration(ReconnectGeneration),
    GenerationReady(GenerationReady),
    GenerationRejected(GenerationRejected),
    DrainComplete(DrainComplete),
    Open(OpenStream),
    Opened(StreamOpened),
    Reject(StreamRejected),
    Data(StreamData),
    Window(StreamWindow),
    Close(StreamClosed),
    Ping(Heartbeat),
    Pong(Heartbeat),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hello {
    pub machine_id: OpaqueId,
    pub secret: MachineSecret,
    pub connection_nonce: OpaqueId,
    pub session: SessionName,
    pub agent_version: AgentVersion,
    pub minimum_generation: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migration: Option<MigrationProof>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MigrationProof {
    pub generation: u64,
    pub token: MigrationToken,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Registered {
    pub machine_id: OpaqueId,
    pub generation: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pairing_code: Option<PairingCode>,
    pub heartbeat_interval_ms: HeartbeatIntervalMs,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct HeartbeatIntervalMs(u64);

impl HeartbeatIntervalMs {
    pub fn new(value: u64) -> Result<Self, InvalidValue> {
        (MIN_HEARTBEAT_INTERVAL_MS..=MAX_HEARTBEAT_INTERVAL_MS)
            .contains(&value)
            .then_some(Self(value))
            .ok_or(InvalidValue)
    }

    pub fn get(self) -> u64 {
        self.0
    }
}

impl Serialize for HeartbeatIntervalMs {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_u64(self.0)
    }
}

impl<'de> Deserialize<'de> for HeartbeatIntervalMs {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        Self::new(u64::deserialize(deserializer)?).map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReconnectGeneration {
    pub generation: u64,
    pub token: MigrationToken,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenerationReady {
    pub from_generation: u64,
    pub to_generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenerationRejected {
    pub generation: u64,
    pub code: ErrorCode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DrainComplete {
    pub generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenStream {
    pub stream_id: u32,
    pub open_id: OpaqueId,
    pub initial_window: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamOpened {
    pub stream_id: u32,
    pub receive_window: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamRejected {
    pub stream_id: u32,
    pub code: ErrorCode,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamData {
    pub stream_id: u32,
    pub payload: DataPayload,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamWindow {
    pub stream_id: u32,
    pub bytes: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamClosed {
    pub stream_id: u32,
    pub code: ErrorCode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Heartbeat {
    pub nonce: u64,
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OpaqueId(String);

impl OpaqueId {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let value = value.into();
        valid_identifier(&value, MAX_ID_BYTES).then_some(Self(value)).ok_or(InvalidValue)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for OpaqueId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_tuple("OpaqueId").field(&self.0).finish()
    }
}

impl Serialize for OpaqueId {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for OpaqueId {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        Self::new(String::deserialize(deserializer)?).map_err(D::Error::custom)
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct SessionName(String);

impl SessionName {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let value = value.into();
        valid_identifier(&value, MAX_SESSION_BYTES).then_some(Self(value)).ok_or(InvalidValue)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for SessionName {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_tuple("SessionName").field(&self.0).finish()
    }
}

impl_string_serde!(SessionName);

#[derive(Clone, PartialEq, Eq)]
pub struct AgentVersion(String);

impl AgentVersion {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let value = value.into();
        valid_text(&value, 1, MAX_AGENT_VERSION_BYTES).then_some(Self(value)).ok_or(InvalidValue)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for AgentVersion {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_tuple("AgentVersion").field(&self.0).finish()
    }
}

impl_string_serde!(AgentVersion);

#[derive(Clone)]
pub struct MachineSecret(String);

impl MachineSecret {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let mut value = value.into();
        if valid_text(&value, MIN_SECRET_BYTES, MAX_SECRET_BYTES) {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidValue)
        }
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl_redacted_secret!(MachineSecret);
impl_constant_time_eq!(MachineSecret);

#[derive(Clone)]
pub struct MigrationToken(String);

impl MigrationToken {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let mut value = value.into();
        if valid_text(&value, MIN_MIGRATION_TOKEN_BYTES, MAX_MIGRATION_TOKEN_BYTES) {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidValue)
        }
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl_redacted_secret!(MigrationToken);
impl_constant_time_eq!(MigrationToken);

#[derive(Clone)]
pub struct PairingCode(String);

impl PairingCode {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let mut value = value.into();
        let valid = !value.is_empty()
            && value.len() <= MAX_PAIRING_CODE_BYTES
            && value.trim() == value
            && value
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b' '));
        if valid {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidValue)
        }
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl_redacted_secret!(PairingCode);
impl_constant_time_eq!(PairingCode);

#[derive(Clone, PartialEq, Eq)]
pub struct ErrorCode(String);

impl ErrorCode {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidValue> {
        let value = value.into();
        valid_identifier(&value, MAX_ERROR_CODE_BYTES).then_some(Self(value)).ok_or(InvalidValue)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for ErrorCode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_tuple("ErrorCode").field(&self.0).finish()
    }
}

impl_string_serde!(ErrorCode);

#[derive(Clone, PartialEq, Eq)]
pub struct DataPayload(Vec<u8>);

impl DataPayload {
    pub fn new(mut value: Vec<u8>) -> Result<Self, InvalidValue> {
        if value.len() <= MAX_DATA_BYTES {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidValue)
        }
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    pub fn into_bytes(mut self) -> Vec<u8> {
        std::mem::take(&mut self.0)
    }
}

impl fmt::Debug for DataPayload {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "DataPayload([{} bytes])", self.0.len())
    }
}

impl Drop for DataPayload {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

const MAX_ENCODED_DATA_BYTES: usize = MAX_DATA_BYTES.div_ceil(3).saturating_mul(4);
/// Small stack buffer (512 B) covering interactive frames up to 384 raw bytes.
const SMALL_STACK_B64_MAX_RAW: usize = 384;
const SMALL_STACK_B64_BUF_LEN: usize = 512;
/// Medium stack buffer (4 KiB) covering frames up to 3 KiB before spilling to TLS scratch.
const STACK_B64_MAX_RAW: usize = 3 * 1024;
const STACK_B64_BUF_LEN: usize = 4 * 1024;

struct ZeroizeBytesOnDrop<'a>(&'a mut [u8]);

impl Drop for ZeroizeBytesOnDrop<'_> {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

thread_local! {
    static B64_ENCODE_SCRATCH: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

fn serialize_b64_slice<S: Serializer>(
    raw: &[u8],
    buf: &mut [u8],
    serializer: S,
) -> Result<S::Ok, S::Error> {
    let written = STANDARD_NO_PAD.encode_slice(raw, buf).map_err(|_| {
        serde::ser::Error::custom("machine-agent data payload encode buffer overflow")
    })?;
    let slice = buf.get_mut(..written).ok_or_else(|| {
        serde::ser::Error::custom("machine-agent data payload encode slice bounds")
    })?;
    let guard = ZeroizeBytesOnDrop(slice);
    let encoded = std::str::from_utf8(guard.0)
        .map_err(|_| serde::ser::Error::custom("base64 output was not valid utf-8"))?;
    serializer.serialize_str(encoded)
}

impl Serialize for DataPayload {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        if self.0.len() <= SMALL_STACK_B64_MAX_RAW {
            let mut stack = [0u8; SMALL_STACK_B64_BUF_LEN];
            return serialize_b64_slice(&self.0, &mut stack, serializer);
        }
        if self.0.len() <= STACK_B64_MAX_RAW {
            let mut stack = [0u8; STACK_B64_BUF_LEN];
            return serialize_b64_slice(&self.0, &mut stack, serializer);
        }
        let needed = base64::encoded_len(self.0.len(), false).unwrap_or(MAX_ENCODED_DATA_BYTES);
        B64_ENCODE_SCRATCH.with(|cell| {
            if let Ok(mut scratch) = cell.try_borrow_mut() {
                if scratch.len() < needed {
                    scratch.resize(needed, 0);
                }
                serialize_b64_slice(&self.0, &mut scratch, serializer)
            } else {
                let mut fallback = vec![0u8; needed];
                serialize_b64_slice(&self.0, &mut fallback, serializer)
            }
        })
    }
}

fn decode_data_payload<E: serde::de::Error>(encoded: &str) -> Result<DataPayload, E> {
    if encoded.len() > MAX_ENCODED_DATA_BYTES {
        return Err(E::custom("machine-agent data payload is too large"));
    }
    let mut decoded = Vec::with_capacity(encoded.len().saturating_mul(3) >> 2);
    if STANDARD_NO_PAD.decode_vec(encoded.as_bytes(), &mut decoded).is_err() {
        decoded.zeroize();
        return Err(E::custom("invalid machine-agent data payload"));
    }
    DataPayload::new(decoded).map_err(E::custom)
}

impl<'de> Deserialize<'de> for DataPayload {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct DataPayloadVisitor;

        impl serde::de::Visitor<'_> for DataPayloadVisitor {
            type Value = DataPayload;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("base64-encoded machine-agent data payload")
            }

            fn visit_str<E>(self, encoded: &str) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                decode_data_payload(encoded)
            }

            fn visit_string<E>(self, mut encoded: String) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                let result = decode_data_payload(&encoded);
                encoded.zeroize();
                result
            }
        }

        deserializer.deserialize_str(DataPayloadVisitor)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidValue;

impl fmt::Display for InvalidValue {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("invalid or oversized machine-agent protocol value")
    }
}

impl std::error::Error for InvalidValue {}

#[inline]
const fn is_identifier_byte(b: u8) -> bool {
    ((b | 0x20).wrapping_sub(b'a') < 26)
        | (b.wrapping_sub(b'0') < 10)
        | (b == b'-')
        | (b == b'_')
        | (b == b'.')
        | (b == b':')
}

#[inline]
fn valid_identifier(value: &str, maximum: usize) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= maximum
        && bytes.iter().fold(true, |ok, &b| ok & is_identifier_byte(b))
}

#[inline]
fn valid_text(value: &str, minimum: usize, maximum: usize) -> bool {
    let bytes = value.as_bytes();
    if bytes.len() < minimum || bytes.len() > maximum {
        return false;
    }
    if let (Some(&first), Some(&last)) = (bytes.first(), bytes.last())
        && first > b' '
        && first < 0x7f
        && last > b' '
        && last < 0x7f
        && bytes.iter().fold(true, |ok, &b| ok & (b.wrapping_sub(b' ') < 0x5f))
    {
        return true;
    }
    value.trim() == value && !value.chars().any(char::is_control)
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
