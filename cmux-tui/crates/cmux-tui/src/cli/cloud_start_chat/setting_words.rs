//! The `--effort`, `--mode`, `--model` and `--connection` words `cloud start-chat` takes, the
//! folder flags' refusal and the shell word its printed commands use (moved from
//! cloud_start_chat.rs as is; `connection_word` is new).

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

/// `--connection`'s word: a Cloud connection id, 1 to 128 letters, digits, `.`, `-`, `_`, `:`
/// or `@`.
pub(in crate::cli) fn connection_word(id: String) -> Result<String, UsageError> {
    let ok = (1..=128).contains(&id.len())
        && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || b".-_:@".contains(&byte));
    if ok {
        Ok(id)
    } else {
        Err(UsageError::new("--connection CONNECTION: a valid Cloud connection id"))
    }
}

pub(in crate::cli) const NO_FOLDER_WITH_FOLDER: &str = "--no-folder starts the chat in a fresh folder of its own on the machine; not with --cwd or \
     --from-folder";

/// One word for a POSIX shell. A word that starts with `=` is quoted too:
/// zsh expands a bare `=name` to the path of `name`.
pub(in crate::cli) fn shell_quote(text: &str) -> String {
    if !text.is_empty()
        && !text.starts_with('=')
        && text.chars().all(|ch| ch.is_ascii_alphanumeric() || "-_./:@=+,".contains(ch))
    {
        return text.to_owned();
    }
    format!("'{}'", text.replace('\'', "'\\''"))
}
