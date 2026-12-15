//! `acpmux task-wait ARGS`: the standalone `task-wait` tool, run as it is (its own process, its
//! own output, its own exit code). Hooks and guides tell agents to run `task-wait TASK_ID`, and
//! agents prefix it with `acpmux`: before this, clap refused the word ("tip: some similar
//! subcommands exist: 'a', 's', 'task'"), and in a background task
//! `acpmux task-wait bg-A bg-B --timeout 1500 2>&1 | tail -5` ended exit 0 at the `tail` while the
//! wait never happened (2026-12-15). The wait's logic stays in the one tool; this only forwards.

use anyhow::{Result, anyhow};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

/// The standalone tool's name on PATH.
pub const TOOL: &str = "task-wait";

/// The first `task-wait` on `path` that is an executable file and not `me` (this binary), so a
/// `task-wait` that links back to acpmux never forwards to itself.
pub(crate) fn find(path: Option<&OsStr>, me: Option<&Path>) -> Option<PathBuf> {
    let me = me.and_then(|m| std::fs::canonicalize(m).ok());
    std::env::split_paths(path?).map(|dir| dir.join(TOOL)).find(|candidate| {
        is_executable(candidate) && (me.is_none() || std::fs::canonicalize(candidate).ok() != me)
    })
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

/// Runs `task-wait ARGS` in place of this process: its exit is the command's.
pub fn run(args: Vec<String>) -> Result<()> {
    let me = std::env::current_exe().ok();
    let tool = find(std::env::var_os("PATH").as_deref(), me.as_deref()).ok_or_else(|| {
        anyhow!(
            "acpmux task-wait runs the standalone `{TOOL}` tool, and no `{TOOL}` is on PATH. \
             Next step: run `{TOOL} TASK_ID` where it is installed, or `acpmux bg output ID` to \
             read one task"
        )
    })?;
    let mut command = std::process::Command::new(&tool);
    command.args(&args);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let err = command.exec();
        Err(anyhow!("acpmux task-wait: could not run {}: {err}", tool.display()))
    }
    #[cfg(not(unix))]
    {
        let status = command
            .status()
            .map_err(|e| anyhow!("acpmux task-wait: could not run {}: {e}", tool.display()))?;
        std::process::exit(status.code().unwrap_or(1));
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "task_wait_tests.rs"]
mod tests;
