//! `IPhonePairingSeed`: the phones a tagged test instance trusts without its person-only prompt
//! (DEBUG builds only; cmux-next-ios/SECURITY.md "Test-only pairing seed"). The app reads
//! `CMUX_NEXT_IPHONE_PAIRING_SEED` and the file; this decides whether the file trusts a request.

use std::borrow::Cow;
use std::fmt;

use serde::de::{Error, Visitor};
use serde::{Deserialize, Deserializer};

/// The pair request's fields a seed entry can name.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SeedRequest {
    pub phone_device_id: String,
    pub name: String,
    pub identity_key: String,
    pub approval_key: String,
}

struct BorrowedStr<'a>(Cow<'a, str>);

impl BorrowedStr<'_> {
    #[inline]
    fn as_str(&self) -> &str {
        self.0.as_ref()
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for BorrowedStr<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BorrowedStrVisitor;

        impl<'de> Visitor<'de> for BorrowedStrVisitor {
            type Value = BorrowedStr<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a string")
            }

            fn visit_borrowed_str<E: Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Borrowed(v)))
            }

            fn visit_str<E: Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_str(BorrowedStrVisitor)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry<'a> {
    #[serde(default, borrow)]
    id: Option<BorrowedStr<'a>>,
    #[serde(default, borrow)]
    name: Option<BorrowedStr<'a>>,
    #[serde(default, borrow)]
    identity_key: Option<BorrowedStr<'a>>,
    #[serde(default, borrow)]
    approval_key: Option<BorrowedStr<'a>>,
}

#[derive(Deserialize)]
struct File<'a> {
    #[serde(borrow)]
    devices: Vec<Entry<'a>>,
}

#[inline]
fn eq_ci(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        a.eq_ignore_ascii_case(b)
    } else {
        a.to_lowercase() == b.to_lowercase()
    }
}

#[inline]
fn eq_lower(a: &str, b_lower: &str) -> bool {
    if a.is_ascii() && b_lower.is_ascii() {
        a.eq_ignore_ascii_case(b_lower)
    } else {
        a.to_lowercase() == b_lower
    }
}

impl Entry<'_> {
    /// Every field the entry gives matches (`id` or `name` at least); an empty entry matches nothing.
    fn matches(&self, request: &SeedRequest) -> bool {
        if self.id.is_none() && self.name.is_none() {
            return false;
        }
        self.id.as_ref().is_none_or(|id| eq_ci(id.as_str(), &request.phone_device_id))
            && self.name.as_ref().is_none_or(|name| name.as_str() == request.name)
            && self
                .identity_key
                .as_ref()
                .is_none_or(|key| eq_lower(key.as_str(), &request.identity_key))
            && self
                .approval_key
                .as_ref()
                .is_none_or(|key| eq_lower(key.as_str(), &request.approval_key))
    }
}

/// Whether the seed file's text trusts `request`; an unreadable (`None`) or invalid file trusts nothing.
pub fn trusts(seed: Option<&str>, request: &SeedRequest) -> bool {
    let Some(file) = seed.and_then(|text| serde_json::from_str::<File<'_>>(text).ok()) else {
        return false;
    };
    file.devices.iter().any(|entry| entry.matches(request))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trusts_handles_borrowed_and_escaped_json_fields() {
        let seed =
            r#"{"devices":[{"id":"ABC-1","name":"Leo\u0027s iPhone","identityKey":"key1"}]}"#;
        let req = SeedRequest {
            phone_device_id: "abc-1".into(),
            name: "Leo's iPhone".into(),
            identity_key: "KEY1".into(),
            approval_key: "ap".into(),
        };
        assert!(trusts(Some(seed), &req));
        assert!(!trusts(Some(r#"{"devices":[{}]}"#), &req));
        assert!(!trusts(None, &req));
    }
}
