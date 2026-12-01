//! The Home rules (`cmux-home-rules`) for the phones: one call, `home_json(op, request)`, answers the
//! same `AREA.NAME` ops the Mac asks through `cmux_home_call` (cmux-app-ffi `src/home.rs`). Both end in
//! `cmux_home_rules::call_json`, so a thought's headline or the Chiefs that answer a message cannot
//! differ between the Mac and a phone (plans/cmux-next/mobile-rust-core.md, slice 2).

use std::fmt;

/// Why `home_json` gave no answer.
#[derive(Debug, PartialEq, Eq, uniffi::Error)]
pub enum HomeJsonError {
    /// No Home rules op of that name.
    UnknownOperation { operation: String },
    // Not `message`: Kotlin errors extend Throwable, which owns `message`.
    /// The request is not the op's JSON.
    Invalid { detail: String },
}

impl fmt::Display for HomeJsonError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownOperation { operation } => write!(f, "unknown home op {operation:?}"),
            Self::Invalid { detail } => write!(f, "invalid home request: {detail}"),
        }
    }
}

impl std::error::Error for HomeJsonError {}

/// Answers one Home rules op (`chat.thoughtHeadline`, `chat.chiefResponders`, ...): `request` (a JSON
/// object) and the answer are the op's JSON.
#[uniffi::export]
pub fn home_json(operation: String, request: String) -> Result<String, HomeJsonError> {
    use cmux_home_rules::{OpError, call_json};
    match call_json(&operation, request.as_bytes()) {
        Ok(bytes) => String::from_utf8(bytes)
            .map_err(|error| HomeJsonError::Invalid { detail: error.to_string() }),
        Err(OpError::Unknown) => Err(HomeJsonError::UnknownOperation { operation }),
        Err(OpError::Invalid(detail)) => Err(HomeJsonError::Invalid { detail }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn answers_like_the_mac_channel() {
        let answer = home_json(
            "chat.thoughtHeadline".into(),
            r#"{"text":"**Checking the tests**\n\nThe suite is slow."}"#.into(),
        )
        .unwrap();
        let answer: serde_json::Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer, serde_json::json!({"headline": "Checking the tests"}));
    }

    #[test]
    fn refuses_unknown_and_bad_requests() {
        assert_eq!(
            home_json("chat.nope".into(), "{}".into()),
            Err(HomeJsonError::UnknownOperation { operation: "chat.nope".into() })
        );
        assert!(matches!(
            home_json("chat.thoughtHeadline".into(), "[".into()),
            Err(HomeJsonError::Invalid { .. })
        ));
        assert!(matches!(
            home_json("chat.chiefResponders".into(), "{}".into()),
            Err(HomeJsonError::Invalid { .. })
        ));
    }
}
