//! The `--effort`, `--mode` and `--model` words `cloud start-chat` takes (moved from
//! cloud_start_chat.rs as is).

use super::UsageError;

/// `--effort`'s or `--mode`'s word: 1 to 64 letters, digits, `.`, `_` or `-`, not starting with
/// `-` (the ids harnesses give their efforts and modes: `high`, `xhigh`, `acceptEdits`, `plan`).
pub(in crate::cli) fn setting_word(flag: &str, word: &str) -> Result<String, UsageError> {
    let value = word.trim();
    let ok = (1..=64).contains(&value.len())
        && !value.starts_with('-')
        && value.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c));
    if ok {
        Ok(value.to_owned())
    } else {
        let example = if flag == "--effort" { "low, medium, high, xhigh or max" } else { "plan" };
        Err(UsageError::new(format!("{flag} {word:?}: a value such as {example}")))
    }
}

/// `--model`'s word, checked as the machine's daemon checks `agent-session-start`'s `model`
/// (cmux-tui-core agent_session_start.rs): 1 to 200 bytes, not starting with `-`, no space,
/// control character, quote, backslash, `$` or brace.
pub(in crate::cli) fn model_word(word: &str) -> Result<String, UsageError> {
    let model = word.trim();
    let ok = (1..=200).contains(&model.len())
        && !model.starts_with('-')
        && !model.chars().any(|c| c.is_whitespace() || c.is_control())
        // 0x22 and 0x27 are the double and single quote (as bytes: a quote character literal
        // reads as an open string to check-resource-api-boundary.py's CLI literal scan).
        && !model.bytes().any(|b| matches!(b, b'{' | b'}' | b'$' | b'\\' | 0x22 | 0x27));
    if ok {
        Ok(model.to_owned())
    } else {
        Err(UsageError::new(format!("--model {word:?}: a model id such as claude-haiku-5-5")))
    }
}
