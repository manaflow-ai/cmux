//! The words `cmux chief` shares with the removed `cmux chat send`: a `--timeout` value and an
//! agent chat's session id.

use std::time::Duration;

use super::UsageError;

/// Whether `word` names an agent chat by its session id: a UUID, or `acp:…`. A Chief chat is
/// named with `--to`, and `chat read|wait` words are message refs (`#SEQ`, `msg_…`), never these.
pub(super) fn is_session_id(word: &str) -> bool {
    word.starts_with("acp:") || uuid::Uuid::parse_str(word).is_ok()
}

/// `--timeout`'s value: a duration (`30s`, `5m`, `1h`, `1500ms`); a bare number is seconds, as it
/// always was (cmuxterm-hq#8621: one duration form for every `--timeout`). None is refused.
pub(super) fn timeout_value(text: &str) -> Result<Duration, UsageError> {
    super::status::duration(text).ok().filter(|timeout| !timeout.is_zero()).ok_or_else(|| {
        UsageError::new(format!(
            "--timeout takes a duration such as 30s, 5m or 1h (a bare number is seconds), not {text:?}"
        ))
    })
}

/// A Chief's `--timeout`: [`timeout_value`] in whole seconds (rounded up), `0` for none, as before.
pub(in crate::cli) fn timeout_secs(text: &str) -> Result<Option<u64>, String> {
    if text == "0" {
        return Ok(None);
    }
    let timeout = timeout_value(text).map_err(|error| error.0)?;
    Ok(Some(timeout.as_millis().div_ceil(1000).try_into().unwrap_or(u64::MAX)))
}
