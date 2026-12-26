//! The names an AI provider's key or sign-in goes by, for the places that save a secret under a name
//! the person picks (the vault, a Cloud environment): `DisableAICredentialUpload` refuses these and
//! leaves every other secret alone.

const NAMES: [&str; 14] = [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "AWS_BEARER_TOKEN_BEDROCK",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CMUX_CHATGPT_ACCESS_TOKEN",
    "CMUX_CODEX_AUTH",
    "CODEX_API_KEY",
    "COPILOT_GITHUB_TOKEN",
    "GEMINI_API_KEY",
    "GROQ_API_KEY",
    "MISTRAL_API_KEY",
    "OPENAI_API_KEY",
    "OPENROUTER_API_KEY",
    "XAI_API_KEY",
];

/// Whether `name` is an AI provider's key or sign-in, in any letter case.
pub fn is_ai_credential(name: &str) -> bool {
    NAMES.iter().any(|known| known.eq_ignore_ascii_case(name.trim()))
}

/// Whether an administrator forbids saving a secret under one of `names` to cmux, read now.
pub fn upload_locked<'a>(names: impl IntoIterator<Item = &'a str>) -> bool {
    names.into_iter().any(is_ai_credential) && super::locked("DisableAICredentialUpload")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_keys_are_named_and_other_secrets_are_not() {
        for name in ["ANTHROPIC_API_KEY", "openai_api_key", " CLAUDE_CODE_OAUTH_TOKEN "] {
            assert!(is_ai_credential(name), "{name}");
        }
        for name in ["GITHUB_TOKEN", "DATABASE_URL", "ANTHROPIC_BASE_URL", ""] {
            assert!(!is_ai_credential(name), "{name}");
        }
    }
}
