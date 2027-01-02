//! The names an AI provider's key or sign-in goes by, for the places that save a secret under a name
//! the person picks (the vault, a Cloud environment): `DisableAICredentialUpload` refuses these and
//! leaves every other secret alone.

const NAMES: [&str; 51] = [
    "AI_GATEWAY_API_KEY",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_FOUNDRY_API_KEY",
    "ANTHROPIC_OAUTH_TOKEN",
    "ANTHROPIC_TOKEN",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AZURE_OPENAI_API_KEY",
    "CEREBRAS_API_KEY",
    "CHATGPT_ACCESS_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CMUX_BYO_API_KEY",
    "CMUX_CHATGPT_ACCESS_TOKEN",
    "CMUX_CLAUDE_TEAM_API_KEY",
    "CMUX_COPILOT_GITHUB_TOKEN",
    "CMUX_GROK_PLAN_ACCESS_TOKEN",
    "CODEX_ACCESS_TOKEN",
    "CODEX_API_KEY",
    "COPILOT_GITHUB_TOKEN",
    "CURSOR_API_KEY",
    "CURSOR_AUTH_TOKEN",
    "DEEPINFRA_API_KEY",
    "DEEPSEEK_API_KEY",
    "FIREWORKS_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "GOOGLE_GENERATIVE_AI_API_KEY",
    "GROK_API_KEY",
    "GROK_AUTH",
    "GROK_BUILD_API_KEY",
    "GROK_CODE_XAI_API_KEY",
    "GROK_DEPLOYMENT_KEY",
    "GROQ_API_KEY",
    "HF_TOKEN",
    "KIMI_API_KEY",
    "KIRO_API_KEY",
    "META_API_KEY",
    "MINIMAX_API_KEY",
    "MISTRAL_API_KEY",
    "MOONSHOT_API_KEY",
    "MUSE_API_KEY",
    "NOUS_API_KEY",
    "OPENAI_API_KEY",
    "OPENCODE_AUTH_CONTENT",
    "OPENROUTER_API_KEY",
    "PERPLEXITY_API_KEY",
    "PRIME_API_KEY",
    "TOGETHER_AI_API_KEY",
    "TOGETHER_API_KEY",
    "XAI_API_KEY",
    "ZAI_API_KEY",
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
        for name in ["GITHUB_TOKEN", "DATABASE_URL", "CMUX_CODEX_AUTH", "ANTHROPIC_BASE_URL", ""] {
            assert!(!is_ai_credential(name), "{name}");
        }
    }
}
