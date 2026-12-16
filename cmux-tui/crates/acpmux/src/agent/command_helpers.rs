use tokio::process::Command;

/// OpenCode asked to ask (`opencode_ask.rs`): the `OPENCODE_CONFIG_CONTENT`
/// `cmd` gives its agent (the profile's, else the inherited one) asks before
/// every tool. One that is not a JSON object is kept, with a warning; the chat
/// logs `policy_unenforced` either way (`hub/policy_mode.rs`).
pub(super) fn ask_opencode(cmd: &mut Command, name: &str, inherit_ambient: bool) {
    use crate::opencode_ask::{CONFIG_ENV, asking_config};
    let existing = super::command_env_with(cmd, inherit_ambient)
        .into_iter()
        .find(|(key, _)| key == CONFIG_ENV)
        .map(|(_, value)| value);
    match asking_config(existing.as_deref()) {
        Some(config) => {
            cmd.env(CONFIG_ENV, config);
        }
        None => tracing::warn!(
            harness = %name,
            "{CONFIG_ENV} is not a JSON object: kept as it is, so OpenCode is not asked to ask before each tool"
        ),
    }
}

/// Whether `program` (or a profile name) is the subrouter launcher: `sr` (`sr claude ...`) or
/// the `claude-sr` profile named for it, which runs through the subrouter gateway.
pub(super) fn is_sr_launcher(program: &str) -> bool {
    let base = std::path::Path::new(program.trim()).file_name().and_then(|n| n.to_str());
    base.is_some_and(|b| b == "sr" || b == "claude-sr")
}
