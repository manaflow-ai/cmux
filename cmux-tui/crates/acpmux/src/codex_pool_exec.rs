//! The relay's fallback (`codex_pool.rs`): the chat's own `codex app-server` in this process's
//! place, the same pid and pipes. An `exec` starts no process, so there is none to own.

use anyhow::anyhow;

use super::THREAD_ENV;

/// Run the chat's own `codex app-server` in this process's place.
pub(super) fn exec_own(program: &str, launch: &[String]) -> anyhow::Error {
    use std::os::unix::process::CommandExt as _;
    let error = std::process::Command::new(program).args(launch).env_remove(THREAD_ENV).exec();
    anyhow!("could not run {program}: {error}")
}
