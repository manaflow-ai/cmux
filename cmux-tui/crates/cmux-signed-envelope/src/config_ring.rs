//! The signed config ring (cmuxterm-hq docs/rfd/0224-one-update-system.md, "Hot patches"):
//! one file per ring, this crate's envelope around a payload with purpose [`PURPOSE`], that
//! sets feature flags without a new build. Flipping a flag here is the default fix for a bad
//! feature, so a reader must never take a file that turns an old flag state back on:
//!
//! ```json
//! {"schema": 1, "purpose": "cmux-config-ring", "ring": "lane-vms", "seq": 7,
//!  "issued_at": 1795341681, "expires_at": 1797936518,
//!  "flags": {"chat.fast_resume": false, "update.rollout_pct": 25, "web.banner": "…"}}
//! ```
//!
//! [`verify`] opens the envelope with the caller's trusted keys before it reads a field
//! ([`trusted_keys`] for the shipped key), then holds the file to the reader: the ring must be
//! the one the reader asked for, the file must not have expired, and `seq` must not be lower than
//! the last one the reader applied, so a replayed older file (one that turned a flag back on) is
//! refused even though its signature is good. An equal `seq` is the same file fetched again.
//!
//! A flag's value is a JSON scalar (bool, number or string): a flag is a switch or a setting,
//! never a document. Names are lower case `[a-z0-9._-]`, at most [`MAX_NAME`] bytes, so a ring
//! cannot carry a name no reader could have asked for.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;
use std::path::Path;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

use crate::Key;

/// The payload's `purpose`: no other signed file says it, so none stands in for a ring.
pub const PURPOSE: &str = "cmux-config-ring";
/// The payload schema this reader knows.
pub const PAYLOAD_SCHEMA: u64 = 1;
/// A ring file is a few kilobytes.
pub const MAX_RING_BYTES: usize = 64 * 1024;
/// More flags than this is a mistake, not a config.
pub const MAX_FLAGS: usize = 512;
/// The longest flag or ring name.
pub const MAX_NAME: usize = 64;
/// The longest string value.
pub const MAX_STRING: usize = 1024;

/// The keys a ring file may be signed with: `(id, base64 raw ed25519 key)`. It starts as the
/// web update key, as the Linux release file does (the test `keys_are_the_web_update_keys` keeps
/// them equal). To rotate, add the next key here and ship it before CI signs with it.
pub const KEYS: &[(&str, &str)] =
    &[("e5d7bbcacc70703d", "uroy2ajE6JWnMjkx3FNdn88SJN4DCMfLpqZjkwx45WY=")];

/// [`KEYS`], decoded.
pub fn trusted_keys() -> Vec<Key> {
    KEYS.iter()
        .filter_map(|(id, b64)| {
            let raw = crate::decode_ed25519_key(b64).ok()?;
            Some(((*id).to_owned(), raw))
        })
        .collect()
}

/// A flag's value.
#[derive(Clone, Debug, PartialEq)]
pub enum FlagValue {
    Bool(bool),
    Number(f64),
    String(String),
}

/// A verified ring: what a reader applies, and the `seq` it records as applied.
#[derive(Clone, Debug, PartialEq)]
pub struct Ring {
    pub ring: String,
    pub seq: u64,
    pub issued_at: u64,
    pub expires_at: u64,
    pub flags: BTreeMap<String, FlagValue>,
}

impl Ring {
    /// The flag `name` when it is a bool; `None` when absent or another kind, so the caller's
    /// built-in default holds.
    pub fn bool(&self, name: &str) -> Option<bool> {
        match self.flags.get(name)? {
            FlagValue::Bool(value) => Some(*value),
            _ => None,
        }
    }

    /// The flag `name` when it is a number.
    pub fn number(&self, name: &str) -> Option<f64> {
        match self.flags.get(name)? {
            FlagValue::Number(value) => Some(*value),
            _ => None,
        }
    }

    /// The flag `name` when it is a string.
    pub fn string(&self, name: &str) -> Option<&str> {
        match self.flags.get(name)? {
            FlagValue::String(value) => Some(value),
            _ => None,
        }
    }
}

enum RawFlag {
    Bool(bool),
    Number(f64),
    NumberOutOfRange,
    String(String),
    Invalid,
}

impl<'de> Deserialize<'de> for RawFlag {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawFlagVisitor;

        impl<'de> Visitor<'de> for RawFlagVisitor {
            type Value = RawFlag;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON value")
            }

            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(RawFlag::Bool(v))
            }

            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(RawFlag::Number(v as f64))
            }

            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(RawFlag::Number(v as f64))
            }

            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                if v.is_finite() { Ok(RawFlag::Number(v)) } else { Ok(RawFlag::NumberOutOfRange) }
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(RawFlag::String(v.to_owned()))
            }

            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(RawFlag::String(v))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(RawFlag::Invalid)
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(RawFlag::Invalid)
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(RawFlag::Invalid)
            }
        }

        deserializer.deserialize_any(RawFlagVisitor)
    }
}

enum RawFlagError {
    InvalidName,
    NumberOutOfRange,
    StringTooLong,
    InvalidType,
}

struct RawFlags {
    good: BTreeMap<String, FlagValue>,
    bad: BTreeMap<String, RawFlagError>,
}

impl<'de> Deserialize<'de> for RawFlags {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawFlagsVisitor;

        impl<'de> Visitor<'de> for RawFlagsVisitor {
            type Value = RawFlags;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a map of flags")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut good = BTreeMap::new();
                let mut bad = BTreeMap::new();
                while let Some((name, raw)) = map.next_entry::<String, RawFlag>()? {
                    let parsed = if !valid_name(&name) {
                        Err(RawFlagError::InvalidName)
                    } else {
                        match raw {
                            RawFlag::Bool(value) => Ok(FlagValue::Bool(value)),
                            RawFlag::Number(value) => Ok(FlagValue::Number(value)),
                            RawFlag::NumberOutOfRange => Err(RawFlagError::NumberOutOfRange),
                            RawFlag::String(text) if text.len() <= MAX_STRING => {
                                Ok(FlagValue::String(text))
                            }
                            RawFlag::String(_) => Err(RawFlagError::StringTooLong),
                            RawFlag::Invalid => Err(RawFlagError::InvalidType),
                        }
                    };
                    match parsed {
                        Ok(value) => {
                            if !bad.is_empty() {
                                bad.remove(&name);
                            }
                            good.insert(name, value);
                        }
                        Err(err) => {
                            if !good.is_empty() {
                                good.remove(&name);
                            }
                            bad.insert(name, err);
                        }
                    }
                }
                Ok(RawFlags { good, bad })
            }
        }

        deserializer.deserialize_map(RawFlagsVisitor)
    }
}

#[derive(Deserialize)]
struct Payload<'a> {
    schema: u64,
    #[serde(borrow)]
    purpose: Cow<'a, str>,
    ring: String,
    seq: u64,
    issued_at: u64,
    expires_at: u64,
    flags: RawFlags,
}

/// A ring or flag name a reader could ask for.
pub fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_NAME
        && name.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-')
        })
}

/// The ring in `body` when a `keys` signature covers it and it is `ring`'s, unexpired at `now`
/// (unix seconds) and not older than `last_seq` (the reader's last applied, `None` before its
/// first); else why not.
pub fn verify(
    body: &[u8],
    keys: &[Key],
    ring: &str,
    now: u64,
    last_seq: Option<u64>,
) -> Result<Ring, String> {
    verify_at(body, keys, ring, now, last_seq, None)
}

/// [`verify`] using an isolated persistent post-quantum ratchet at `ratchet_path` when provided.
pub fn verify_at(
    body: &[u8],
    keys: &[Key],
    ring: &str,
    now: u64,
    last_seq: Option<u64>,
    ratchet_path: Option<&Path>,
) -> Result<Ring, String> {
    if body.len() > MAX_RING_BYTES {
        return Err(format!("the ring file is {} bytes, over {MAX_RING_BYTES}", body.len()));
    }
    let bytes = crate::open_with_partners_and_ratchet(body, keys, &[], ratchet_path)?;
    let payload: Payload<'_> = serde_json::from_slice(&bytes)
        .map_err(|err| format!("the ring payload is not a ring: {err}"))?;
    if payload.purpose != PURPOSE {
        return Err(format!("the payload's purpose is {:?}, not {PURPOSE:?}", payload.purpose));
    }
    if payload.schema != PAYLOAD_SCHEMA {
        return Err(format!("unknown ring payload schema {}", payload.schema));
    }
    if payload.ring != ring {
        return Err(format!("the file is ring {:?}, not {ring:?}", payload.ring));
    }
    if payload.issued_at > payload.expires_at {
        return Err("the ring expires before it was issued".to_owned());
    }
    if now >= payload.expires_at {
        return Err(format!("the ring expired at {} (now {now})", payload.expires_at));
    }
    if let Some(last) = last_seq
        && payload.seq < last
    {
        return Err(format!(
            "the ring's seq {} is older than the applied {last}: a replayed file is refused",
            payload.seq
        ));
    }
    let total_flags = payload.flags.good.len() + payload.flags.bad.len();
    if total_flags > MAX_FLAGS {
        return Err(format!("the ring has {total_flags} flags, over {MAX_FLAGS}"));
    }
    if let Some((name, err)) = payload.flags.bad.into_iter().next() {
        return Err(match err {
            RawFlagError::InvalidName => {
                format!("flag name {name:?} is not [a-z0-9._-] of at most {MAX_NAME}")
            }
            RawFlagError::NumberOutOfRange => format!("flag {name}: the number is out of range"),
            RawFlagError::StringTooLong => {
                format!("flag {name}: the string is over {MAX_STRING} bytes")
            }
            RawFlagError::InvalidType => {
                format!("flag {name}: the value is not a bool, number or string")
            }
        });
    }
    Ok(Ring {
        ring: payload.ring,
        seq: payload.seq,
        issued_at: payload.issued_at,
        expires_at: payload.expires_at,
        flags: payload.flags.good,
    })
}

#[cfg(test)]
#[path = "config_ring_tests.rs"]
mod tests;
