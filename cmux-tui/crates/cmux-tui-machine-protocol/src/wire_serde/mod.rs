//! Zero-DOM single-pass serde implementations for wire envelopes and scalar protocol types.
//!
//! Avoids the `serde::__private::de::Content` heap buffering imposed by `#[serde(flatten)]` and
//! `#[serde(untagged)]` on `RequestEnvelope`, `EventEnvelope`, `ProviderEvent`, `ActionValue`,
//! `Protocol`, and `ProviderErrorCode`. Canonical wire order (`"method"`/`"event"` before
//! `"params"`) decodes parameters directly from the stream; out-of-order frames fall back to a
//! lightweight `BufferedValue` holding only the `"params"` value.

mod buffered;
mod event;
mod request;

use std::fmt;

use serde::de::{self, Deserializer, Visitor};
use serde::Deserialize;

use crate::{ActionValue, PROTOCOL_NAME, Protocol, ProviderErrorCode, valid_error_code};

impl<'de> Deserialize<'de> for Protocol {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct ProtocolVisitor;

        impl Visitor<'_> for ProtocolVisitor {
            type Value = Protocol;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("machine-provider protocol name string")
            }

            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                if value == PROTOCOL_NAME {
                    Ok(Protocol)
                } else {
                    Err(E::custom(format!("unsupported protocol {value:?}")))
                }
            }
        }

        deserializer.deserialize_str(ProtocolVisitor)
    }
}

impl<'de> Deserialize<'de> for ProviderErrorCode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct ErrorCodeVisitor;

        impl ErrorCodeVisitor {
            fn match_known(value: &str) -> Option<ProviderErrorCode> {
                Some(match value {
                    "invalid_input" => ProviderErrorCode::InvalidInput,
                    "permission_denied" => ProviderErrorCode::PermissionDenied,
                    "not_found" => ProviderErrorCode::NotFound,
                    "conflict" => ProviderErrorCode::Conflict,
                    "unavailable" => ProviderErrorCode::Unavailable,
                    "timeout" => ProviderErrorCode::Timeout,
                    "unsupported_version" => ProviderErrorCode::UnsupportedVersion,
                    "version.incompatible" => ProviderErrorCode::VersionIncompatible,
                    "internal" => ProviderErrorCode::Internal,
                    _ => return None,
                })
            }
        }

        impl Visitor<'_> for ErrorCodeVisitor {
            type Value = ProviderErrorCode;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("provider error code string")
            }

            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                if let Some(known) = Self::match_known(value) {
                    return Ok(known);
                }
                if valid_error_code(value) {
                    Ok(ProviderErrorCode::Other(value.to_owned()))
                } else {
                    Err(E::custom("provider error code is invalid"))
                }
            }

            fn visit_string<E: de::Error>(self, value: String) -> Result<Self::Value, E> {
                if let Some(known) = Self::match_known(&value) {
                    return Ok(known);
                }
                if valid_error_code(&value) {
                    Ok(ProviderErrorCode::Other(value))
                } else {
                    Err(E::custom("provider error code is invalid"))
                }
            }
        }

        deserializer.deserialize_str(ErrorCodeVisitor)
    }
}

impl<'de> Deserialize<'de> for ActionValue {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct ActionValueVisitor;

        impl Visitor<'_> for ActionValueVisitor {
            type Value = ActionValue;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("string, integer, or boolean action value")
            }

            fn visit_bool<E: de::Error>(self, value: bool) -> Result<Self::Value, E> {
                Ok(ActionValue::Boolean(value))
            }

            fn visit_i64<E: de::Error>(self, value: i64) -> Result<Self::Value, E> {
                Ok(ActionValue::Integer(value))
            }

            fn visit_u64<E: de::Error>(self, value: u64) -> Result<Self::Value, E> {
                i64::try_from(value)
                    .map(ActionValue::Integer)
                    .map_err(|_| E::custom("action integer value out of i64 range"))
            }

            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(ActionValue::Text(value.to_owned()))
            }

            fn visit_string<E: de::Error>(self, value: String) -> Result<Self::Value, E> {
                Ok(ActionValue::Text(value))
            }
        }

        deserializer.deserialize_any(ActionValueVisitor)
    }
}

