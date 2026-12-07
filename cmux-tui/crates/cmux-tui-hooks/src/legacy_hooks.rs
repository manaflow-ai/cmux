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

use super::{Format, Provider, legacy_bare_helper_prefix};

/// The providers whose configs an older installer wrote with the bare helper.
const LEGACY_PROVIDERS: [&str; 3] = ["antigravity", "rovodev", "kimi"];

pub(super) fn has_legacy_format(provider: Provider) -> bool {
    matches!(provider.format, Format::AntigravityJson | Format::RovoYaml | Format::KimiToml)
}

/// Whether `part` (cmux's own part of `provider`'s config) holds a command of
/// the old bare-helper shape.
pub(super) fn part_holds_legacy_helper(provider: Provider, part: &str) -> bool {
    has_legacy_format(provider) && part.contains(&legacy_bare_helper_prefix(provider.id))
}

/// Whether `content` (a provider's whole config) holds, in cmux's own part, a
/// command of the old bare-helper shape for `provider`.
pub(super) fn holds_legacy_helper(provider: Provider, content: &str) -> bool {
    has_legacy_format(provider)
        && cmux_part(provider, content)
            .is_some_and(|part| part_holds_legacy_helper(provider, &part))
}

/// cmux's own part of `provider`'s config: the lines of its marked block
/// (Rovo Dev, Kimi), or its `cmux` group (Antigravity).
fn cmux_part(provider: Provider, content: &str) -> Option<String> {
    let (start, end) = match provider.format {
        Format::AntigravityJson => {
            let root: serde_json::Value = serde_json::from_str(content).ok()?;
            return root.get("cmux").map(serde_json::Value::to_string);
        }
        Format::RovoYaml => ("# cmux hooks rovodev begin", "# cmux hooks rovodev end"),
        Format::KimiToml => (
            "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin",
            "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end",
        ),
        _ => return None,
    };
    let lines = content.lines().collect::<Vec<_>>();
    let begin = lines.iter().position(|line| line.trim() == start)?;
    let length = lines[begin..].iter().position(|line| line.trim() == end)?;
    Some(lines[begin..=begin + length].join("\n"))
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
