//! `cmux move SESSION --to cloud|here` on the store handoff: the move `cmux chat move --on
//! cloud|local` already makes (acpmux `chat_place.rs`, `_acpmux/chat_move`). The machine starts
//! the chat the way it starts any Cloud chat, on its own login and in a folder on its own disk,
//! and resumes the agent's conversation from the carried transcript; nothing of the Mac's login
//! or folder is carried live. Leo, 2026-12-05: "why does it seem more cumbersome than autocloud?"
//! and "ok yeah we can just keep iterating and re-iterating on stuff".
//!
//! Behind `--via handoff` or the setting `cloud.moveViaHandoff` (default off: it replaces the app
//! path [`super::super::agent_move_cloud`] for these moves, so it stays flagged until measured on the
//! bench). `--via app` keeps the app path whatever the setting says. Env
//! `CMUX_MOVE_VIA_HANDOFF=1|0` wins over the setting, for the bench.

use super::UsageError;

/// The setting that sends `cmux move --to cloud|here` through the handoff.
pub(super) const SETTING: &str = "cloud.moveViaHandoff";
/// The bench's override of [`SETTING`].
const ENV: &str = "CMUX_MOVE_VIA_HANDOFF";

/// What `--via` asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Via {
    /// No `--via`: the setting decides.
    Default,
    Handoff,
    App,
}

pub(super) fn via_of(options: &[String]) -> Result<Via, UsageError> {
    let Some(at) = options.iter().position(|option| option == "--via") else {
        return Ok(Via::Default);
    };
    match options.get(at + 1).map(|value| value.to_ascii_lowercase()).as_deref() {
        Some("handoff") => Ok(Via::Handoff),
        Some("app") => Ok(Via::App),
        other => Err(UsageError::new(format!(
            "move: --via takes handoff or app (got {})",
            other.unwrap_or("nothing")
        ))),
    }
}

/// Whether the setting (or its env override) is on now; anything but a literal `true` is off.
pub(super) fn setting_on() -> bool {
    if let Some(on) = env_on(std::env::var(ENV).ok().as_deref()) {
        return on;
    }
    use acpmux::user_settings::{self, Settings};
    matches!(user_settings::read(), Settings::Parsed(doc)
        if user_settings::value(&doc, SETTING) == Some(serde_json::Value::Bool(true)))
}

fn env_on(value: Option<&str>) -> Option<bool> {
    match value?.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "on" | "yes" => Some(true),
        "0" | "false" | "off" | "no" => Some(false),
        _ => None,
    }
}

/// The place `chat move --on` takes for a move to `target`, when it goes through the handoff:
/// `cloud` or `local`. None for any other move (a named machine, `auto`, an ssh peer, `--from`,
/// `--all-idle`), which stays as it was.
pub(super) fn place(
    target: &str,
    from: Option<&str>,
    all_idle: bool,
    via: Via,
    setting: impl FnOnce() -> bool,
) -> Option<&'static str> {
    if from.is_some() || all_idle || via == Via::App {
        return None;
    }
    let on = match target.to_ascii_lowercase().as_str() {
        "cloud" => "cloud",
        "local" | "here" => "local",
        _ => return None,
    };
    (via == Via::Handoff || setting()).then_some(on)
}

/// Options the handoff does not take, with why; `--via`, `--dry-run`, `--yes` and
/// `--timings` are this verb's own.
pub(super) fn refuses_option(option: &str) -> Option<&'static str> {
    match option {
        "--after-turn" | "--interrupt" | "--leave-dirty" | "--carry-changes" | "--cwd" => Some(
            "the handoff stops a running turn, carries the folder's changes and continues where \
             the chat lands; drop the option, or `--via app` for the app's move",
        ),
        _ => None,
    }
}

#[cfg(test)]
#[path = "agent_move_handoff_tests.rs"]
mod tests;
