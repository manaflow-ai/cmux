//! What an agent's or a Chief's `agents chat new --on cloud` needs from the start beside the
//! hybrid gate (`hybrid_start::agent_caller`, cmux#74706): a Cloud chat's session name from any
//! `--name`, and the Cloud selectors named when `--on` reads like one but is no device.

use cmux_json::JsonGet as _;
use serde_json::{Value, json};

/// Whether the start is an agent's: a chat's tool call (`CMUX_AGENT_SESSION`) or a Chief turn
/// (`CMUX_CALLER_HOME_CHAT`), the caller the app reads ([`app::caller_from`]). An agent's start is
/// the Cloud start, never the hybrid one (cmux#74706): the driver's move runs as that caller, and
/// the app lets an agent move only its own chat (`CloudMoveAsks`), so the new chat stayed here
/// with its machine paused. The Cloud start runs the chat on the machine from its first turn.
///
/// [`app::caller_from`]: super::super::app::caller_from
pub(super) fn agent_caller(env: impl Fn(&str) -> Option<String>) -> bool {
    super::super::app::caller_from(env).is_some_and(|caller| {
        caller.get("agent_session").is_some() || caller.get("home_chat").is_some()
    })
}

/// An unknown device named like a Cloud start (`--on new`, `--on new-vm`) says the selector that
/// starts one (cmux#74706: a Chief tried `--on new` and read only `unknown_device`). Any other
/// refusal is unchanged.
pub(super) fn cloud_word_hint(selector: &str, mut error: Value) -> Value {
    let word = selector.trim().to_ascii_lowercase();
    let cloudy = matches!(word.as_str(), "new" | "new-vm" | "newvm" | "vm-new" | "cloud:new");
    if !cloudy || error.get_str("code") != Some("chat_target.unknown_device") {
        return error;
    }
    let next =
        "a Cloud chat is --on cloud, --on vm:new for a new VM, or --on vm:ID|NAME for one you have";
    if let Some(map) = error.as_object_mut() {
        map.insert("message".to_owned(), json!(format!("no device is named {selector}; {next}")));
        if let Some(details) = map.get_mut("details").and_then(Value::as_object_mut) {
            details.insert("next".to_owned(), json!(next));
        }
    }
    error
}

/// `--chat-name` and the Cloud chat's session name for `name` ([`session_name_of`]), or nothing.
pub(super) fn chat_name_words(name: Option<&str>) -> Vec<String> {
    name.and_then(session_name_of)
        .map_or_else(Vec::new, |name| vec!["--chat-name".to_owned(), name])
}

/// A Cloud chat's session name for `name` (`cloud start-chat --chat-name`, which takes only
/// acpmux's session names): `name` itself when it is one, else its words joined by `-`
/// (`#123: fix the build` is `123-fix-the-build`), at most 80 characters. A chat here takes any
/// name (`agents chat new --name`), so `agents chat new --on cloud --name "#123: short words"`
/// was refused before anything started (cmux#74706). None when nothing of it is left.
pub(super) fn session_name_of(name: &str) -> Option<String> {
    if acpmux::session_name::validate(name).is_ok() {
        return Some(name.to_owned());
    }
    let mut slug = String::new();
    for character in name.chars() {
        if character.is_ascii_alphanumeric() || matches!(character, '_' | '.') {
            slug.push(character);
        } else if !slug.is_empty() && !slug.ends_with('-') {
            slug.push('-');
        }
    }
    let slug = slug.trim_start_matches(['.', '-']);
    let slug: String = slug.chars().take(80).collect();
    let slug = slug.trim_end_matches('-');
    acpmux::session_name::validate(slug).is_ok().then(|| slug.to_owned())
}

#[cfg(test)]
#[path = "agent_cloud_tests.rs"]
mod tests;
