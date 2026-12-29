//! Opaque public terminal and workspace identifier validation matching
//! `cmux-tui-core::resource` (`term_<32 lowercase hex>`, `ws_<32 lowercase hex>`).

use std::fmt;

macro_rules! client_public_id {
    ($name:ident, $prefix:literal) => {
        #[derive(Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub(crate) struct $name(String);

        impl $name {
            pub(crate) fn parse(value: impl Into<String>) -> Result<Self, String> {
                let value = value.into();
                let Some(payload) = value.strip_prefix(concat!($prefix, "_")) else {
                    return Err(format!("invalid {} {value:?}", stringify!($name)));
                };
                if payload.len() != 32
                    || !payload
                        .bytes()
                        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
                {
                    return Err(format!("invalid {} {value:?}", stringify!($name)));
                }
                Ok(Self(value))
            }

            pub(crate) fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl fmt::Debug for $name {
            fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.debug_tuple(stringify!($name)).field(&self.0).finish()
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str(&self.0)
            }
        }
    };
}

client_public_id!(TerminalPublicId, "term");
client_public_id!(WorkspacePublicId, "ws");

impl TerminalPublicId {
    /// Placeholder for a client that has not attached a terminal yet.
    pub(crate) fn unattached() -> Self {
        Self("term_00000000000000000000000000000000".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_canonical_ids_and_rejects_malformed() {
        let term = TerminalPublicId::parse("term_0123456789abcdef0123456789abcdef").unwrap();
        assert_eq!(term.as_str(), "term_0123456789abcdef0123456789abcdef");
        let ws = WorkspacePublicId::parse("ws_00112233445566778899aabbccddeeff").unwrap();
        assert_eq!(ws.as_str(), "ws_00112233445566778899aabbccddeeff");
        assert!(TerminalPublicId::parse("ws_0123456789abcdef0123456789abcdef").is_err());
        assert!(TerminalPublicId::parse("term_0123456789ABCDEF0123456789abcdef").is_err());
        assert!(TerminalPublicId::parse("term_short").is_err());
        assert!(WorkspacePublicId::parse("current").is_err());
    }
}
