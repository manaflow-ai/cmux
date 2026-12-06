//! `acpmux send --notice`: a tool's or reconciler's notice (`_meta.acpmux.notice`,
//! `prompt_provenance::notice_of`; manaflow-ai/cmux "notice prompt kind"). The CLI checks it as
//! the daemon will, names its sender as `fromAgent` too (so a daemon that knows no notice still
//! records a named sender's message, never the person's) and sends the rendered text
//! (`prompt_provenance::notice_text`) as the prompt, so the agent and any old page read it.

use serde_json::{Value, json};

/// A checked notice: `{sender, host?, severity, title, links?}`.
#[derive(Debug, Clone, PartialEq)]
pub struct Notice(pub Value);

impl Notice {
    pub fn sender(&self) -> &str {
        self.0.get("sender").and_then(Value::as_str).unwrap_or_default()
    }
}

/// The session name an agent's environment carries (`agent/command.rs`).
const SESSION_NAME_ENV: &str = "ACPMUX_SESSION_NAME";

/// The sender a notice names with no `--sender`: `from` (`--from`), `ACPMUX_FROM`, else the
/// calling session's name.
pub fn default_sender(
    from: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Option<String> {
    let set = |v: Option<String>| v.map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
    set(from.map(str::to_owned))
        .or_else(|| set(env(crate::cli::sender::FROM_ENV)))
        .or_else(|| set(env(SESSION_NAME_ENV)))
}

/// A notice's fields checked as the daemon checks them (`prompt_provenance::notice_of`); its
/// refusal names the field.
pub fn checked(raw: Value) -> Result<Notice, String> {
    let params = json!({"_meta": {"acpmux": {"notice": raw}}});
    match crate::prompt_provenance::notice_of(&params) {
        Ok(Some(notice)) => Ok(Notice(notice)),
        Ok(None) => Err("notice is empty".to_owned()),
        Err(e) => Err(e.message),
    }
}

/// The prompt's text: the rendered notice over `body`, or `body` itself for no notice.
pub fn text(notice: Option<&Notice>, body: &str) -> String {
    match notice {
        Some(notice) => crate::prompt_provenance::notice_text(&notice.0, body),
        None => body.to_owned(),
    }
}
