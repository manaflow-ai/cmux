//! Host `git fetch` helper for `cmux ext remix` (kept in `cmux-tui` to preserve the
//! `ci-stable` `tests/test_fetch_no_recurse_submodules.py` baseline path).

use std::path::Path;

use cmux_process::{Command, Stdio};

fn git(dir: &Path) -> Command {
    let mut cmd = Command::new("git");
    cmd.arg("-C").arg(dir).env("GIT_TERMINAL_PROMPT", "0");
    cmd
}

fn run_quiet(cmd: &mut Command) -> Result<(), String> {
    let out =
        cmd.stdin(Stdio::null()).output().map_err(|error| format!("git did not start: {error}"))?;
    if out.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
    Err(if stderr.is_empty() { format!("exit {}", out.status) } else { stderr })
}

pub(crate) fn fetch(work: &Path, url: &str, rev: &str) -> Result<String, String> {
    let shallow = run_quiet(git(work).args(["fetch", "-q", "--depth", "1", "--", url, rev]));
    let target = match shallow {
        Ok(()) => "FETCH_HEAD".to_string(),
        Err(first) => {
            let is_commit = rev.len() == 40 && rev.chars().all(|c| c.is_ascii_hexdigit());
            if !is_commit {
                return Err(first);
            }
            run_quiet(git(work).args([
                "fetch",
                "--no-recurse-submodules",
                "-q",
                "--",
                url,
                "+refs/heads/*:refs/remotes/source/*",
                "+refs/tags/*:refs/tags/*",
            ]))
            .map_err(|full| format!("{first}; {full}"))?;
            rev.to_string()
        }
    };
    let out = git(work)
        .args(["rev-parse", "--verify", &format!("{target}^{{commit}}")])
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("git did not start: {error}"))?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}
