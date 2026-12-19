//! Build the environment handed off to a durable agent host.

use super::*;

/// The full environment `cmd` gives its child (inherited, then changed).
pub(crate) fn command_env(cmd: &Command) -> Vec<(String, String)> {
    command_env_with(cmd, true)
}

/// The full environment of an `env_clear` command, for a remote durable
/// host's SpawnSpec. The caller owns the remote-origin fact; it is never
/// inferred from profile-controlled environment edits.
pub(crate) fn command_env_cleared(cmd: &Command) -> Vec<(String, String)> {
    command_env_with(cmd, false)
}

pub(in crate::agent) fn command_env_with(
    cmd: &Command,
    inherit_ambient: bool,
) -> Vec<(String, String)> {
    let changes: Vec<(String, Option<String>)> = cmd
        .as_std()
        .get_envs()
        .map(|(key, value)| {
            (
                key.to_string_lossy().into_owned(),
                value.map(|value| value.to_string_lossy().into_owned()),
            )
        })
        .collect();
    let mut env: std::collections::BTreeMap<String, String> =
        if inherit_ambient { std::env::vars().collect() } else { Default::default() };
    for (k, v) in changes {
        if k == REMOTE_ENV_CLEARED_KEY {
            continue;
        }
        match v {
            Some(v) => {
                env.insert(k, v);
            }
            None => {
                env.remove(&k);
            }
        }
    }
    env.into_iter().collect()
}
