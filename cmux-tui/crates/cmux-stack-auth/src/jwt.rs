//! When an access token needs a refresh: its JWT `exp` and `iat`, read without checking the
//! signature (the server checks it; this only decides whether to ask for a new one). The SDK's
//! `isTokenExpired` and `isTokenFreshEnough` (APIClient.swift).

use std::fmt;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

/// The smallest refresh lead, so a token is never handed out with only seconds left.
pub const MINIMUM_REFRESH_LEAD: Duration = Duration::from_secs(20);

/// Stack buffer for decoding typical JWT payloads without a heap allocation.
const STACK_DECODE_CAP: usize = 2048;

/// A token's `exp` and `iat`, in seconds since the epoch.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Claims {
    exp: Option<f64>,
    iat: Option<f64>,
}

/// Parses a JSON number as `Some(f64)` and ignores any other valid JSON value as `None`,
/// matching `serde_json::Value::as_f64` without building a `Value` DOM.
struct OptF64(Option<f64>);

impl<'de> Deserialize<'de> for OptF64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptF64Visitor;

        impl<'de> Visitor<'de> for OptF64Visitor {
            type Value = OptF64;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }

            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }

            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v)))
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }

            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }

            fn visit_bytes<E>(self, _: &[u8]) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }

            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }

            fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
                let _ = IgnoredAny::deserialize(d)?;
                Ok(OptF64(None))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptF64(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptF64(None))
            }
        }

        deserializer.deserialize_any(OptF64Visitor)
    }
}

enum ClaimField {
    Exp,
    Iat,
    Ignore,
}

impl<'de> Deserialize<'de> for ClaimField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;

        impl Visitor<'_> for FieldVisitor {
            type Value = ClaimField;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JWT claim key")
            }

            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(match value {
                    "exp" => ClaimField::Exp,
                    "iat" => ClaimField::Iat,
                    _ => ClaimField::Ignore,
                })
            }

            fn visit_bytes<E: de::Error>(self, value: &[u8]) -> Result<Self::Value, E> {
                Ok(match value {
                    b"exp" => ClaimField::Exp,
                    b"iat" => ClaimField::Iat,
                    _ => ClaimField::Ignore,
                })
            }
        }

        deserializer.deserialize_identifier(FieldVisitor)
    }
}

impl<'de> Deserialize<'de> for Claims {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ClaimsVisitor;

        impl<'de> Visitor<'de> for ClaimsVisitor {
            type Value = Claims;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JWT claims object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut exp = None;
                let mut iat = None;
                while let Some(field) = map.next_key::<ClaimField>()? {
                    match field {
                        ClaimField::Exp => exp = map.next_value::<OptF64>()?.0,
                        ClaimField::Iat => iat = map.next_value::<OptF64>()?.0,
                        ClaimField::Ignore => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Claims { exp, iat })
            }
        }

        deserializer.deserialize_map(ClaimsVisitor)
    }
}

fn claims(token: &str) -> Option<Claims> {
    let payload = token.split('.').nth(1)?;
    // base64url, with or without padding (the SDK also took plain base64).
    let payload = payload.trim_end_matches('=');
    if base64::decoded_len_estimate(payload.len()) <= STACK_DECODE_CAP {
        let mut stack_buf = [0_u8; STACK_DECODE_CAP];
        let written = URL_SAFE_NO_PAD
            .decode_slice(payload, &mut stack_buf)
            .or_else(|_| STANDARD_NO_PAD.decode_slice(payload, &mut stack_buf))
            .ok()?;
        let decoded = stack_buf.get(..written)?;
        return serde_json::from_slice(decoded).ok();
    }
    let bytes =
        URL_SAFE_NO_PAD.decode(payload).or_else(|_| STANDARD_NO_PAD.decode(payload)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn now_seconds(now: SystemTime) -> f64 {
    now.duration_since(UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64())
}

/// Milliseconds until `exp` (infinite with no `exp`, 0 once past it).
fn expires_in_ms(claims: Claims, now: SystemTime) -> f64 {
    match claims.exp {
        None => f64::INFINITY,
        Some(exp) => (exp * 1000.0 - now_seconds(now) * 1000.0).max(0.0),
    }
}

/// Whether `token` is missing, undecodable or past its `exp`.
pub fn is_token_expired(token: Option<&str>, now: SystemTime) -> bool {
    match token.and_then(claims) {
        None => true,
        Some(claims) => expires_in_ms(claims, now) <= 0.0,
    }
}

/// Whether `token` may be used without a refresh: it is more than `lead` from its `exp`. The
/// lead is capped at half the token's lifetime (`exp - iat`), so a short-lived token is not
/// refreshed the moment it arrives, and floored at [`MINIMUM_REFRESH_LEAD`].
///
/// The upstream SDK also treated every token issued more than 75 s ago as stale, so each Mac
/// refreshed about every 90 s and many Macs behind one office IP hit Stack's per-IP limit; the
/// cmux fork dropped that rule and so does this.
pub fn is_token_fresh_enough(token: Option<&str>, lead: Duration, now: SystemTime) -> bool {
    let Some(claims) = token.and_then(claims) else { return false };
    let mut lead_ms = lead.as_secs_f64() * 1000.0;
    if let (Some(exp), Some(iat)) = (claims.exp, claims.iat)
        && exp > iat
    {
        lead_ms = lead_ms.min((exp - iat) * 1000.0 / 2.0);
    }
    lead_ms = lead_ms.max(MINIMUM_REFRESH_LEAD.as_secs_f64() * 1000.0);
    expires_in_ms(claims, now) > lead_ms
}

#[cfg(test)]
#[path = "jwt_tests.rs"]
mod tests;
