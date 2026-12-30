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
pub const TOKEN_PREFIXES: &[&str] = &["sk-", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "xox"];

#[inline]
fn starts_with_ignore_ascii_case(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.get(..needle.len()).is_some_and(|prefix| prefix.eq_ignore_ascii_case(needle))
}

pub fn names_secret(key: &str) -> bool {
    let bytes = key.as_bytes();
    if bytes.len() < 3 {
        return false;
    }
    for (idx, &byte) in bytes.iter().enumerate() {
        let Some(tail) = bytes.get(idx..) else {
            break;
        };
        let matched = match byte.to_ascii_uppercase() {
            b'T' => starts_with_ignore_ascii_case(tail, b"TOKEN"),
            b'K' => starts_with_ignore_ascii_case(tail, b"KEY"),
            b'S' => starts_with_ignore_ascii_case(tail, b"SECRET"),
            b'P' => starts_with_ignore_ascii_case(tail, b"PASSWORD"),
            b'A' => starts_with_ignore_ascii_case(tail, b"AUTH"),
            b'C' => {
                starts_with_ignore_ascii_case(tail, b"COOKIE")
                    || starts_with_ignore_ascii_case(tail, b"CREDENTIAL")
            }
            _ => false,
        };
        if matched {
            return true;
        }
    }
    false
}

/// Checks whether `[head, args...]` satisfies the [`stored_argv`] policy
/// without cloning or building a temporary `Vec<String>`.
pub(crate) fn argv_is_storable(head: &str, arguments: &[String]) -> bool {
    if head.chars().any(char::is_control)
        || arguments
            .iter()
            .any(|argument| argument.chars().any(char::is_control) || carries_secret(argument))
    {
        return false;
    }
    struct HeadAndArgs<'a>(&'a str, &'a [String]);
    impl serde::Serialize for HeadAndArgs<'_> {
        fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
            use serde::ser::SerializeSeq;
            let mut seq = serializer.serialize_seq(Some(self.1.len().saturating_add(1)))?;
            seq.serialize_element(self.0)?;
            for item in self.1 {
                seq.serialize_element(item)?;
            }
            seq.end()
        }
    }
    let size =
        crate::json_bytes::serialized_bytes(&HeadAndArgs(head, arguments)).unwrap_or(usize::MAX);
    size <= ARGV_CAP
}

/// `argv` as a relaunch record keeps it, whole or not at all: None when any
/// argument looks like it carries a credential ([`carries_secret`]) or
/// holds a control character, for an empty argv, and for one over
/// [`ARGV_CAP`].
pub fn stored_argv(argv: &[String]) -> Option<Vec<String>> {
    let (head, arguments) = argv.split_first()?;
    argv_is_storable(head, arguments).then(|| argv.to_vec())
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
    let mut words = argument.split_whitespace();
    if let Some(first) = words.next()
        && let Some(second) = words.next()
        && (first == "Bearer"
            || first == "Basic"
            || second == "Bearer"
            || second == "Basic"
            || words.any(|word| word == "Bearer" || word == "Basic")
            || names_secret(argument))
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
    if value.len() <= 32 {
        return false;
    }
    let mut counts = [0u32; 128];
    let mut flags = 0u8;
    for &byte in value.as_bytes() {
        if byte.is_ascii_uppercase() {
            flags |= 1;
        } else if byte.is_ascii_lowercase() {
            flags |= 2;
        } else if byte.is_ascii_digit() {
            flags |= 4;
        } else if !matches!(byte, b'+' | b'=' | b'_' | b'.' | b'-') {
            return false;
        }
        if let Some(slot) = counts.get_mut(usize::from(byte)) {
            *slot = slot.saturating_add(1);
        }
    }
    if flags != 7 {
        return false;
    }
    let length = value.len() as f64;
    let mut entropy = 0.0_f64;
    if let Some(range) = counts.get(usize::from(b'+')..=usize::from(b'z')) {
        for &count in range {
            if count > 0 {
                let share = f64::from(count) / length;
                entropy += -share * share.log2();
            }
        }
    }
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

#[cfg(test)]
mod secret_and_credential_tests {
    use super::*;

    #[test]
    fn names_secret_matches_case_insensitive_words() {
        for secret in [
            "TOKEN",
            "api_key",
            "MySecretValue",
            "DB_PASSWORD_FILE",
            "X-Auth-Header",
            "session_cookie",
            "google_credential_json",
        ] {
            assert!(names_secret(secret), "expected secret match for {secret}");
        }
        for safe in ["", "k", "ke", "PATH", "HOME", "TERM_PROGRAM", "CMUX_SESSION_DIR", "RUST_LOG"]
        {
            assert!(!names_secret(safe), "unexpected secret match for {safe}");
        }
    }

    #[test]
    fn looks_like_credential_matches_prefixes_and_entropy_bounds() {
        assert!(looks_like_credential("sk-test123"));
        assert!(looks_like_credential("ghp_abc"));
        assert!(looks_like_credential("aB3cD4eF5gH6iJ7kL8mN9oP0qR1sT2uV3wX4yZ5+6=7_8"));
        assert!(!looks_like_credential("shortAb1"));
        assert!(!looks_like_credential("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
        assert!(!looks_like_credential(
            "/Users/alice/Projects/cmux/cmux-tui/crates/cmux-tui-stores"
        ));
        assert!(!looks_like_credential("aB3cD4eF5gH6iJ7kL8mN9oP0qR1sT2uV3wX4yZ5!"));
    }

    #[test]
    fn argv_is_storable_matches_stored_argv_and_is_program_edges() {
        let args = vec!["--model".to_string(), "opus".to_string()];
        assert!(argv_is_storable("claude", &args));
        let with_secret = vec!["--api-key".to_string(), "val".to_string()];
        assert!(!argv_is_storable("claude", &with_secret));
        let with_ctl = vec!["ok".to_string(), "bad\nline".to_string()];
        assert!(!argv_is_storable("claude", &with_ctl));
        assert!(!argv_is_storable("bad\0head", &args));

        assert!(agent_launch::is_program("codex", "/usr/local/lib/codex.js"));
        assert!(!agent_launch::is_program("codex", "/usr/local/lib/codex.jsx"));
        assert!(agent_launch::is_program("claude", "/opt/claude-code/cli.js"));
        assert!(agent_launch::is_program("muse", "/home/u/.local/bin/muse-bin-1.0"));
    }
}
