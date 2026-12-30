//! Host `git fetch` helper for `cmux ext add` cached clones (kept in `cmux-tui` to
//! preserve the `ci-stable` `tests/test_fetch_no_recurse_submodules.py` baseline path).

use std::path::Path;

use cmux_process::{Command, Stdio};

fn git<const N: usize>(dir: &Path, args: [&str; N]) -> Result<(), String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .env("GIT_TERMINAL_PROMPT", "0")
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| error.to_string())?;
    if out.status.success() {
        Ok(())
    } else {
        Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }
}

pub(crate) fn fetch_origin(clone: &Path, url: &str) -> Result<(), String> {
    git(clone, ["fetch", "--quiet", "--tags", "--force", "--prune", "origin"])
        .map_err(|said| format!("git fetch {url} failed: {said}"))
}
