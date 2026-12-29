//! Every git call of the seed plan. Each one turns off fsmonitor, refuses
//! implicit bare repositories, reads no system config, runs no hook, starts
//! no background gc, signs nothing and reads nothing from stdin but what
//! [`output_fed`] gives it. Caller environment that would point git at
//! another repository, index or object store is dropped; the plan sets its
//! own where it needs one.

use std::ffi::{OsStr, OsString};
use std::io::{Seek as _, Write as _};
use std::path::Path;
use std::process::Output;

use cmux_process::{Child, Stdio};

/// The command type every plan git call is built on, backed by `cmux_process::Command`
/// (descriptor-safe spawn) while recording arguments for [`crate::spans::git_name`].
pub(super) struct GitCommand {
    inner: cmux_process::Command,
    args: Vec<OsString>,
}

impl GitCommand {
    fn new(program: impl AsRef<OsStr>) -> Self {
        Self { inner: cmux_process::Command::new(program), args: Vec::new() }
    }

    pub(super) fn arg(&mut self, arg: impl AsRef<OsStr>) -> &mut Self {
        self.args.push(arg.as_ref().to_os_string());
        self.inner.arg(arg);
        self
    }

    pub(super) fn args<I, S>(&mut self, args: I) -> &mut Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<OsStr>,
    {
        for arg in args {
            self.arg(arg);
        }
        self
    }

    pub(super) fn env(&mut self, key: impl AsRef<OsStr>, val: impl AsRef<OsStr>) -> &mut Self {
        self.inner.env(key, val);
        self
    }

    pub(super) fn env_remove(&mut self, key: impl AsRef<OsStr>) -> &mut Self {
        self.inner.env_remove(key);
        self
    }

    pub(super) fn stdin(&mut self, cfg: impl Into<Stdio>) -> &mut Self {
        self.inner.stdin(cfg);
        self
    }

    pub(super) fn stdout(&mut self, cfg: impl Into<Stdio>) -> &mut Self {
        self.inner.stdout(cfg);
        self
    }

    pub(super) fn stderr(&mut self, cfg: impl Into<Stdio>) -> &mut Self {
        self.inner.stderr(cfg);
        self
    }

    pub(super) fn spawn(&mut self) -> std::io::Result<Child> {
        self.inner.spawn()
    }

    pub(super) fn output(&mut self) -> std::io::Result<Output> {
        self.inner.output()
    }
}

/// git with the plan's fixed settings and no `-C` or `--git-dir` yet.
fn base() -> GitCommand {
    let mut command = GitCommand::new("git");
    command.args([
        "-c",
        "core.fsmonitor=false",
        "-c",
        "safe.bareRepository=explicit",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "gc.auto=0",
        "-c",
        "maintenance.auto=false",
        "-c",
        "commit.gpgSign=false",
        "-c",
        "core.splitIndex=false",
        "-c",
        "i18n.commitEncoding=UTF-8",
    ]);
    command
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        // `status` and friends never refresh the person's index.
        .env("GIT_OPTIONAL_LOCKS", "0")
        // A partial clone never fetches a missing blob from here.
        .env("GIT_NO_LAZY_FETCH", "1")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_COMMON_DIR")
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_OBJECT_DIRECTORY")
        .env_remove("GIT_ALTERNATE_OBJECT_DIRECTORIES")
        .env_remove("GIT_NAMESPACE")
        .env_remove("GIT_LITERAL_PATHSPECS")
        .env_remove("GIT_GLOB_PATHSPECS")
        .env_remove("GIT_NOGLOB_PATHSPECS")
        .env_remove("GIT_ICASE_PATHSPECS")
        .stdin(Stdio::null());
    command
}

/// git in the working copy (or any folder) at `folder`.
pub(super) fn at(folder: &Path) -> GitCommand {
    let mut command = base();
    command.arg("-C").arg(folder);
    command
}

/// git in the bare repository at `git_dir`.
pub(super) fn bare(git_dir: &Path) -> GitCommand {
    let mut command = base();
    command.arg("--git-dir").arg(git_dir);
    command
}

/// Feed a batch from an anonymous file, as the LFS scan does. Git can read and write in
/// either order without filling a pipe or needing a second thread.
pub(super) fn output_fed(command: &mut GitCommand, input: &[u8]) -> Result<Vec<u8>, String> {
    let mut file = tempfile::tempfile().map_err(|error| error.to_string())?;
    file.write_all(input).and_then(|()| file.rewind()).map_err(|error| error.to_string())?;
    output(command.stdin(file))
}

/// stdout of a successful run, else git's stderr (or why it did not run).
pub(super) fn output(command: &mut GitCommand) -> Result<Vec<u8>, String> {
    let out = {
        let name = super::super::spans::git_name(command.args.iter().map(OsString::as_os_str));
        super::super::spans::time(&name, || command.output())
    }
    .map_err(|error| format!("cannot run git: {error}"))?;
    if out.status.success() {
        Ok(out.stdout)
    } else {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        Err(if stderr.is_empty() { format!("git exited with {}", out.status) } else { stderr })
    }
}

/// stdout of a successful run as text, without its trailing newline.
pub(super) fn text(command: &mut GitCommand) -> Result<String, String> {
    let bytes = output(command)?;
    let text = String::from_utf8_lossy(&bytes);
    Ok(text.trim_end_matches(['\n', '\r']).to_string())
}

/// stdout of a successful run with any output; None on failure or nothing.
pub(super) fn optional(command: &mut GitCommand) -> Option<String> {
    text(command).ok().filter(|line| !line.is_empty())
}
