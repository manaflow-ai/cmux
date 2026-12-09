//! Which agent CLI a command started, for the app's offer to turn on its
//! hooks ("Turn on resume for Antigravity?"): with them the agent reports its
//! session, so a terminal brought back after a crash or restart resumes it.
//!
//! The daemon calls [`resume_offer_agent`] with the program word of each
//! command a shell starts (OSC 133 `C`), then [`resume_offer_needed`] for a
//! match, off the terminal's reader. Claude Code and Codex are never offered:
//! the cmux `claude` and `codex` shims add the hooks to each session they
//! start. An agent whose hooks are installed, or whose config file holds
//! something cmux did not write (`agent hook install` would refuse it), is
//! not offered either.

use std::path::Path;

use super::{Context, PROVIDERS, provider_status, status_conflict::conflict_row};

/// An agent CLI the offer can name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResumeOfferAgent {
    /// The provider id `agent hook install` takes (`antigravity` for `agy`).
    pub id: &'static str,
    /// The agent's own name, for the offer's text.
    pub name: &'static str,
}

/// The agents whose shims already hook every session cmux starts.
const SHIMMED: &[&str] = &["claude", "codex"];

/// The provider a command's program word starts, when the offer covers it:
/// the word's file name is a provider's binary (`agy`, `/opt/bin/gemini`),
/// and the provider is not one the cmux shims hook. Pure: no file is read.
pub fn resume_offer_agent(program: &str) -> Option<ResumeOfferAgent> {
    let name = Path::new(program).file_name()?.to_str()?;
    let provider = PROVIDERS.iter().find(|provider| provider.binary == name)?;
    if SHIMMED.contains(&provider.id) {
        return None;
    }
    Some(ResumeOfferAgent { id: provider.id, name: display_name(provider.id) })
}

/// Whether provider `id` has hooks to turn on in this user's home: its
/// status is `absent` or `partial`. `installed`, a file cmux did not create
/// in the way, an unreadable config or an unknown id: no offer.
#[cfg(unix)]
pub fn resume_offer_needed(id: &str) -> bool {
    Context::runtime().is_ok_and(|context| needs_offer(id, &context))
}

/// Coding-agent hooks are not managed on this platform: never offered.
#[cfg(not(unix))]
pub fn resume_offer_needed(_id: &str) -> bool {
    false
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn needs_offer(id: &str, context: &Context) -> bool {
    let Some(provider) = PROVIDERS.iter().copied().find(|provider| provider.id == id) else {
        return false;
    };
    if SHIMMED.contains(&provider.id) {
        return false;
    }
    let path = context.provider_path(provider);
    if conflict_row(provider, &path).is_some() {
        return false;
    }
    // The person turned these hooks on with an older installer; cmux rewrites
    // them itself (`refresh_legacy_hooks`), so there is nothing to offer.
    if super::legacy_hooks::has_legacy_format(provider)
        && std::fs::read_to_string(&path)
            .is_ok_and(|content| super::legacy_hooks::holds_legacy_helper(provider, &content))
    {
        return false;
    }
    let from_env_override = context.provider_path_from_env_override(provider);
    matches!(provider_status(provider, &path, from_env_override), Ok(("absent" | "partial", _)))
}

/// The agent's own name (not translated: a product name).
fn display_name(id: &str) -> &'static str {
    match id {
        "gemini" => "Gemini CLI",
        "muse" => "Muse Code",
        "cursor" => "Cursor Agent",
        "grok" => "Grok",
        "hermes-agent" => "Hermes",
        "omp" => "OMP",
        "campfire" => "Campfire",
        "kiro" => "Kiro",
        "antigravity" => "Antigravity",
        "rovodev" => "Rovo Dev",
        "copilot" => "GitHub Copilot",
        "codebuddy" => "CodeBuddy",
        "factory" => "Factory Droid",
        "qoder" => "Qoder",
        "kimi" => "Kimi",
        "opencode" => "OpenCode",
        "amp" => "Amp",
        "pi" => "Pi",
        _ => "this agent",
    }
}

/// Every provider the offer covers has a name of its own.
#[cfg(test)]
pub(super) fn offered_providers() -> impl Iterator<Item = &'static super::Provider> {
    PROVIDERS.iter().filter(|provider| !SHIMMED.contains(&provider.id))
}

#[cfg(test)]
#[path = "resume_offer_tests.rs"]
mod tests;
