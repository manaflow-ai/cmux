//! git that only reads a working copy's state, bounded: the link server's
//! reads of HEAD, the branch, the index and the dirty set
//! ([`super::base_of`], `project_hot::dirty`).

use std::fs::File;
use std::io::{Seek as _, SeekFrom};
use std::path::Path;
use std::time::Duration;

use anyhow::{Context as _, bail};

/// The longest one [`bounded`] git may run. Unbounded, the server's reads of
/// HEAD ran minutes at about 1 GB each, one per nested repository, and the
/// server waited on them; in a partial clone missing HEAD's commit such a
/// read fetched it from the remote first.
pub(in crate::link::sync_cli) const READ_DEADLINE: Duration = Duration::from_secs(20);

/// Runs `git -C folder ARGS`, a git that only reads, and stops it with
/// everything it started once [`READ_DEADLINE`] passes. Confined as
/// [`cmux_git::run::confine_read`] confines its runs: no lazy fetch from a
/// promisor remote (a partial clone's missing object is an error, not a
/// download), no transport, fsmonitor or hook, no `GIT_*` of the caller's,
/// no optional lock. Its stdout and stderr go to scratch files, never into
/// memory or a pipe. Its exit code with its stdout (code 0 or 1) or its
/// stderr (any other), rewound.
pub(in crate::link::sync_cli) fn bounded(
    folder: &Path,
    args: &[&str],
) -> anyhow::Result<(i32, File)> {
    let mut out = tempfile::tempfile().context("cannot create git scratch")?;
    let mut err = tempfile::tempfile().context("cannot create git scratch")?;
    let mut command = cmux_process::Command::new(cmux_git::run::PROGRAM);
    for (name, _) in std::env::vars_os() {
        if name.as_encoded_bytes().starts_with(b"GIT_") {
            command.env_remove(name);
        }
    }
    command
        .args(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C"])
        .arg(folder)
        .args(args)
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", "")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .stdin(cmux_process::Stdio::null())
        .stdout(out.try_clone()?)
        .stderr(err.try_clone()?)
        .process_group(0);
    let name = format!("git {}", args.first().copied().unwrap_or("?"));
    let status = crate::link::spans::time(&name, || -> std::io::Result<_> {
        // It leads its own process group: a kill or drop ends what it started too.
        let mut child = command.spawn()?;
        let status = child.wait_timeout(READ_DEADLINE)?;
        if status.is_none() {
            let _ = child.kill();
            let _ = child.wait();
        }
        Ok(status)
    })
    .context("cannot run git")?;
    let Some(status) = status else {
        bail!("{name} did not finish within {} s", READ_DEADLINE.as_secs());
    };
    let code = status.code().unwrap_or(-1);
    let mut file = if matches!(code, 0 | 1) { out } else { err };
    file.seek(SeekFrom::Start(0))?;
    Ok((code, file))
}
