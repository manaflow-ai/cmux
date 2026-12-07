//! Hook commands an older installer wrote that never reach cmux, and their
//! repair.
//!
//! Until 2026-12 the Antigravity (`agy`), Rovo Dev and Kimi configs named the
//! helper by bare name (`cmux-tui-hook antigravity Stop`), where every other
//! provider runs `$CMUX_TUI_HOOK`. No cmux puts a `cmux-tui-hook` on a
//! terminal's PATH, so each of those hooks failed: `command not found`, or a
//! stale `cargo install` of the helper that refuses the arguments. The agent
//! reported nothing: no working state, no "finished" or "needs input"
//! notification, no unread dot, no session to resume. The installer writes
//! [`super::hook_command`] now; [`refresh_legacy_hooks`] rewrites a config
//! that still holds the old commands, so the person turns nothing on again.

use super::{Format, Provider, legacy_bare_helper_prefix};

/// Whether `content` (a provider's config, or cmux's part of it) holds a
/// command of the old bare-helper shape for `provider`.
pub(super) fn holds_legacy_helper(provider: Provider, content: &str) -> bool {
    matches!(provider.format, Format::AntigravityJson | Format::RovoYaml | Format::KimiToml)
        && content.contains(&legacy_bare_helper_prefix(provider.id))
}

/// Rewrites provider `id`'s hooks when its config holds a command of the old
/// bare-helper shape, in this user's home: cmux's own entries only, as
/// `agent hook install` does. Run when a shell starts that agent's CLI,
/// before the agent reads its config. True when it rewrote them.
#[cfg(unix)]
pub fn refresh_legacy_hooks(id: &str) -> bool {
    super::Context::runtime().is_ok_and(|context| refresh_with_context(id, &context))
}

/// Coding-agent hooks are not managed on this platform.
#[cfg(not(unix))]
pub fn refresh_legacy_hooks(_id: &str) -> bool {
    false
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn refresh_with_context(id: &str, context: &super::Context) -> bool {
    let Some(provider) = super::PROVIDERS.iter().copied().find(|provider| provider.id == id) else {
        return false;
    };
    let path = context.provider_path(provider);
    let Ok(content) = std::fs::read_to_string(&path) else {
        return false;
    };
    if !holds_legacy_helper(provider, &content) {
        return false;
    }
    let plan = super::Plan { action: super::Action::Install, providers: vec![id.into()] };
    let result = super::run_with_context(&plan, context);
    !result.failed
}

#[cfg(test)]
#[path = "legacy_hooks_tests.rs"]
mod tests;
