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
//!
//! Only cmux's own part of a config is read (its marked block, or its `cmux`
//! group): a person's own hook that happens to call `cmux-tui-hook` by name is
//! theirs, and install would never remove it, so it must not keep the hooks
//! `partial` or start a rewrite on every launch.

use super::owned_scan::{contains_legacy_bare_helper, string_holds_legacy_bare_helper};
use super::{Format, Provider};

/// The providers whose configs an older installer wrote with the bare helper.
const LEGACY_PROVIDERS: [&str; 3] = ["antigravity", "rovodev", "kimi"];

pub(super) fn has_legacy_format(provider: Provider) -> bool {
    matches!(provider.format, Format::AntigravityJson | Format::RovoYaml | Format::KimiToml)
}

/// Whether `part` (cmux's own part of `provider`'s config) holds a command of
/// the old bare-helper shape.
pub(super) fn part_holds_legacy_helper(provider: Provider, part: &str) -> bool {
    has_legacy_format(provider) && contains_legacy_bare_helper(part, provider.id)
}

/// Zero-alloc recursive check equivalent to `value.to_string().contains("\"cmux-tui-hook <id> ")`.
fn value_holds_legacy_helper(value: &serde_json::Value, provider_id: &str) -> bool {
    match value {
        serde_json::Value::String(s) => string_holds_legacy_bare_helper(s, provider_id),
        serde_json::Value::Array(items) => {
            items.iter().any(|item| value_holds_legacy_helper(item, provider_id))
        }
        serde_json::Value::Object(map) => map.iter().any(|(k, v)| {
            string_holds_legacy_bare_helper(k, provider_id)
                || value_holds_legacy_helper(v, provider_id)
        }),
        _ => false,
    }
}

/// Whether `content` (a provider's whole config) holds, in cmux's own part, a
/// command of the old bare-helper shape for `provider`.
pub(super) fn holds_legacy_helper(provider: Provider, content: &str) -> bool {
    let (start, end) = match provider.format {
        Format::AntigravityJson => {
            // Fast path: without backslash escapes, any JSON string starting with the
            // legacy helper must appear verbatim with its opening quote in `content`.
            if !content.contains('\\') && !contains_legacy_bare_helper(content, provider.id) {
                return false;
            }
            let Ok(root) = serde_json::from_str::<serde_json::Value>(content) else {
                return false;
            };
            return root
                .get("cmux")
                .is_some_and(|cmux| value_holds_legacy_helper(cmux, provider.id));
        }
        Format::RovoYaml => ("# cmux hooks rovodev begin", "# cmux hooks rovodev end"),
        Format::KimiToml => (
            "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin",
            "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end",
        ),
        _ => return false,
    };
    if !contains_legacy_bare_helper(content, provider.id) {
        return false;
    }
    let mut found = false;
    for line in content.lines().skip_while(|line| line.trim() != start) {
        if !found && contains_legacy_bare_helper(line, provider.id) {
            found = true;
        }
        if line.trim() == end {
            return found;
        }
    }
    false
}

/// Rewrites provider `id`'s hooks, in the background, when cmux's part of its
/// config holds a command of the old bare-helper shape: cmux's own entries
/// only, as `agent hook install` does. Run when a shell starts that agent's
/// CLI. The agent may read its config before the rewrite lands, so that one
/// session can still miss its hooks; [`refresh_all_legacy_hooks`] at daemon
/// start covers the next. True when a check was started.
#[cfg(unix)]
pub fn refresh_legacy_hooks(id: &str) -> bool {
    // Every other agent's start returns here, before any read: the check runs
    // on the terminal publisher's thread.
    if !super::PROVIDERS.iter().any(|provider| provider.id == id && has_legacy_format(*provider)) {
        return false;
    }
    let id = id.to_owned();
    std::thread::Builder::new()
        .name("cmux-legacy-hooks".into())
        .spawn(move || refresh_in_runtime(&id))
        .is_ok()
}

/// Coding-agent hooks are not managed on this platform.
#[cfg(not(unix))]
pub fn refresh_legacy_hooks(_id: &str) -> bool {
    false
}

/// [`refresh_legacy_hooks`] for each provider an older installer wrote, in
/// the background: run once at daemon start, ahead of the agent's next launch.
#[cfg(unix)]
pub fn refresh_all_legacy_hooks() {
    let _ = std::thread::Builder::new().name("cmux-legacy-hooks".into()).spawn(|| {
        for id in LEGACY_PROVIDERS {
            refresh_in_runtime(id);
        }
    });
}

/// Coding-agent hooks are not managed on this platform.
#[cfg(not(unix))]
pub fn refresh_all_legacy_hooks() {}

#[cfg(unix)]
fn refresh_in_runtime(id: &str) -> bool {
    super::Context::runtime()
        .is_ok_and(|context| refresh_with_context(id, &context.with_bundled_helper_only()))
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn refresh_with_context(id: &str, context: &super::Context) -> bool {
    let Some(provider) = super::PROVIDERS
        .iter()
        .copied()
        .find(|provider| provider.id == id && has_legacy_format(*provider))
    else {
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
