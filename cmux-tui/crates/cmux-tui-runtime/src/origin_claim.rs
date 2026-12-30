//! Request origin and envelope claim types (`cmux.protocol/2`).

use serde::{Deserialize, Serialize};

/// The origin of one request, least to most trusted.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RequestOrigin {
    Page,
    Agent,
    App,
    User,
}

impl RequestOrigin {
    pub const fn wire_name(self) -> &'static str {
        match self {
            Self::Page => "page",
            Self::Agent => "agent",
            Self::App => "app",
            Self::User => "user",
        }
    }
}

/// The role a connection fixes with `client-hello`; `Legacy` without one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum HelloRole {
    #[default]
    Legacy,
    Main,
    PageRelay,
}

impl HelloRole {
    /// A role a client may declare (`main` or `page_relay`).
    pub fn declared(value: &str) -> Option<Self> {
        match value {
            "main" => Some(Self::Main),
            "page_relay" => Some(Self::PageRelay),
            _ => None,
        }
    }
}

/// `install_id`: 1 to 128 characters of `[A-Za-z0-9_-]`.
pub fn valid_install_id(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
}

/// The envelope's optional `origin` member.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OriginClaim {
    pub claim: RequestOrigin,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confirmation: Option<String>,
}
