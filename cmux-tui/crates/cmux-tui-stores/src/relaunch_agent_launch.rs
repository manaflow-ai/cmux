//! Secret-redacting argv filtering and agent CLI relaunch argument extraction
//! extracted from `cmux-tui-core::workspace_registry::relaunch_store`.

use std::path::Path;

pub mod agent_launch;

/// Words that mark a key as a secret, matched case-insensitively anywhere in
/// the key. A matching key is never stored, even when it is allowlisted.
pub const SECRET_WORDS: &[&str] =
    &["TOKEN", "KEY", "SECRET", "PASSWORD", "AUTH", "COOKIE", "CREDENTIAL"];

/// The largest argv (as JSON) a relaunch record stores; a longer one keeps
/// only its program name.
pub const ARGV_CAP: usize = 64 * 1024;

/// Prefixes of well-known tokens (OpenAI and Anthropic `sk-`, GitHub,
/// Slack `xox?-`). An argument or `name=value` value starting with one is
/// never stored.
pub const TOKEN_PREFIXES: &[&str] =
    &["sk-", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "xox"];

pub fn names_secret(key: &str) -> bool {
    let key = key.to_ascii_uppercase();
    SECRET_WORDS.iter().any(|word| key.contains(word))
}

/// `argv` as a relaunch record keeps it, whole or not at all: None when any
/// argument looks like it carries a credential ([`carries_secret`]) or
/// holds a control character, for an empty argv, and for one over
/// [`ARGV_CAP`].
pub fn stored_argv(argv: &[String]) -> Option<Vec<String>> {
    let (_, arguments) = argv.split_first()?;
    if argv.iter().any(|argument| argument.chars().any(char::is_control))
        || arguments.iter().any(|argument| carries_secret(argument))
    {
        return None;
    }
    let size = crate::json_bytes::serialized_bytes(argv).unwrap_or(usize::MAX);
    (size <= ARGV_CAP).then(|| argv.to_vec())
}

pub fn carries_secret(argument: &str) -> bool {
    if argument.starts_with('-') && names_secret(argument.trim_start_matches('-')) {
        return true;
    }
    if let Some((name, value)) = argument.split_once('=')
        && (names_secret(name.trim_start_matches('-')) || looks_like_credential(value))
    {
        return true;
    }
    if looks_like_credential(argument) {
        return true;
    }
    if argument.split_whitespace().nth(1).is_some()
        && (names_secret(argument)
            || argument.split_whitespace().any(|word| word == "Bearer" || word == "Basic"))
    {
        return true;
    }
    argument.split("://").skip(1).any(|rest| {
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        authority.rsplit_once('@').is_some_and(|(user, _)| user.contains(':'))
    })
}

pub fn looks_like_credential(value: &str) -> bool {
    if TOKEN_PREFIXES.iter().any(|prefix| value.starts_with(prefix)) {
        return true;
    }
    if value.len() <= 32
        || !value.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"+=_.-".contains(&byte))
        || !value.bytes().any(|byte| byte.is_ascii_uppercase())
        || !value.bytes().any(|byte| byte.is_ascii_lowercase())
        || !value.bytes().any(|byte| byte.is_ascii_digit())
    {
        return false;
    }
    let mut counts = [0usize; 256];
    value.bytes().for_each(|byte| counts[usize::from(byte)] += 1);
    let length = value.len() as f64;
    let entropy: f64 = counts
        .iter()
        .filter(|&&count| count > 0)
        .map(|&count| {
            let share = count as f64 / length;
            -share * share.log2()
        })
        .sum();
    entropy >= 4.0
}

pub fn basename(path: &str) -> String {
    Path::new(path)
        .file_name()
        .map_or_else(|| path.to_string(), |name| name.to_string_lossy().into_owned())
}

pub fn absolute(path: &str) -> Option<String> {
    Path::new(path).is_absolute().then(|| path.to_string())
}
