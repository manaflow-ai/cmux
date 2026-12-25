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

/// The profile's env with its `${keychain:…}` and `${env:…}` references
/// resolved (`config::profiles`). The secret store is asked only when a
/// value holds a reference; the lookup blocks, so a multi-thread runtime
/// moves it off its worker first.
pub(crate) fn resolved_profile_env(
    profile: &HarnessProfile,
) -> Result<std::collections::BTreeMap<String, String>> {
    let mut env = profile.env.clone();
    if !crate::config::profiles::has_env_refs(&env) {
        return Ok(env);
    }
    let resolve = |env: &mut std::collections::BTreeMap<String, String>| {
        crate::config::profiles::resolve_env_refs(
            env,
            &crate::login_env::reference_var,
            &crate::config::profiles::keychain_lookup,
        )
    };
    let multi_thread = tokio::runtime::Handle::try_current()
        .is_ok_and(|h| h.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread);
    let result = if multi_thread {
        tokio::task::block_in_place(|| resolve(&mut env))
    } else {
        resolve(&mut env)
    };
    result.map_err(|e| anyhow!(e))?;
    Ok(env)
}
