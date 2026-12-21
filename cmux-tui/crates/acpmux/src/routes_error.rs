//! Typed errors for model route loading, validation, and switching (`crate::routes`).

#[derive(Debug, PartialEq)]
pub enum RouteError {
    BadParams(String),
    Exists(String),
    NotFound(String),
    SecretInline(String),
    Unavailable(String),
    AccountHomeMismatch(String),
    ChatgptAppServerRequired,
    Failed(String),
}

impl RouteError {
    pub fn message(&self) -> &str {
        match self {
            Self::BadParams(m)
            | Self::Exists(m)
            | Self::NotFound(m)
            | Self::SecretInline(m)
            | Self::Unavailable(m)
            | Self::AccountHomeMismatch(m)
            | Self::Failed(m) => m,
            Self::ChatgptAppServerRequired => {
                "ChatGPT connections require a codex app-server harness."
            }
        }
    }

    /// The `error.data.reason` the RPC carries.
    pub fn reason(&self) -> Option<&'static str> {
        match self {
            Self::Exists(_) => Some("route.exists"),
            Self::NotFound(_) => Some("route.not_found"),
            Self::SecretInline(_) => Some("route.secret_inline"),
            Self::Unavailable(_) => Some("route.unavailable"),
            Self::AccountHomeMismatch(_) => Some("route.account_home_mismatch"),
            Self::ChatgptAppServerRequired => Some("chatgpt.app_server_required"),
            Self::BadParams(_) => Some("route.invalid"),
            Self::Failed(_) => None,
        }
    }
}

impl std::fmt::Display for RouteError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}
