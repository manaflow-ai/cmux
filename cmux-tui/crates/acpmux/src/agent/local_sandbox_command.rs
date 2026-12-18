use crate::config::HarnessProfile;
use anyhow::Result;
use std::collections::BTreeMap;
use std::path::Path;
use tokio::process::Command;

pub(super) fn apply(
    mut cmd: Command,
    profile: &HarnessProfile,
    cwd: &Path,
    session: Option<(&str, &str)>,
    scope_env: &BTreeMap<String, String>,
    remote_environment: bool,
) -> Result<Command> {
    let sandbox_session =
        profile.kind == crate::config::HarnessKind::ClaudeStdio && session.is_some();
    if sandbox_session && !remote_environment {
        let final_env = super::command_env(&cmd);
        let mut final_env_map: BTreeMap<_, _> = final_env.iter().cloned().collect();
        let final_args: Vec<String> =
            cmd.as_std().get_args().map(|arg| arg.to_string_lossy().into_owned()).collect();
        crate::local_sandbox::capture_flag_origin(&final_args, cwd, &mut final_env_map);
        if let Some((sandbox_program, sandbox_args)) =
            crate::local_sandbox::prefix(&final_args, cwd, &final_env_map)?
        {
            cmd = wrap_local_sandbox_command(
                cmd,
                sandbox_program,
                sandbox_args,
                session.map(|(id, _)| id),
                scope_env,
                &final_env,
            );
        }
    }
    Ok(cmd)
}

/// Prefix a launch with the local sandbox while preserving the exact environment the
/// unwrapped command would receive. Reconstructing only `get_envs()` leaves a wrapper
/// dependent on whatever ambient environment happens to be present when it starts.
pub(crate) fn wrap_local_sandbox_command(
    cmd: Command,
    sandbox_program: &str,
    sandbox_args: Vec<String>,
    session: Option<&str>,
    scope_env: &BTreeMap<String, String>,
    final_env: &[(String, String)],
) -> Command {
    let program = cmd.as_std().get_program().to_owned();
    let args: Vec<_> = cmd.as_std().get_args().map(|arg| arg.to_owned()).collect();
    let mut wrapped = crate::session_scope::command(sandbox_program, session, scope_env, false);
    wrapped.env_clear();
    wrapped
        .args(sandbox_args)
        .arg(program)
        .args(args)
        .envs(final_env.iter().map(|(key, value)| (key, value)));
    wrapped
}
