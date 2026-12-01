//! `acpmux harness install ID`: put a coding agent's CLI on this machine through its vendor's own
//! installer, when the person asked for it (the first-run Install button, or this command). Nothing
//! here runs on its own: an agent is installed only by an explicit call.
//!
//! - `claude`: Claude Code's official native installer (`https://claude.ai/install.sh`, the one
//!   `machine-join.sh` runs on a joined machine), which puts `claude` in `~/.local/bin`.
//! - `codex`: cmux's managed Codex runtime (`managed_codex`: the pinned official release, its
//!   SHA-256 checked), on macOS and Linux.
//!
//! Each step is one JSON line on stdout with `--json` (`{"step", "state", "detail"}`), so a caller
//! can draw progress; the last line is the result (`{"id", "installed", "path", "version"}`), or the
//! command fails with what went wrong and the vendor's install page to try instead.

use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The agents this command installs, with the page a person can install them from by hand.
pub const AGENTS: &[(&str, &str, &str)] = &[
    ("claude", "Claude Code", "https://docs.anthropic.com/en/docs/claude-code/setup"),
    ("codex", "Codex", "https://developers.openai.com/codex/cli"),
    // Google Antigravity's CLI, `agy` (speaks ACP as `agy acp`), not the Gemini CLI.
    ("antigravity", "Antigravity CLI", "https://antigravity.google/docs"),
];

const CLAUDE_INSTALLER: &str = "https://claude.ai/install.sh";
/// Every hop [`CLAUDE_INSTALLER`] takes: it redirects to its bootstrap here (2026-11-29), and
/// the egress gate refuses a redirect to a host docs/privacy.md does not list.
#[cfg(test)]
const CLAUDE_INSTALLER_HOPS: &[&str] =
    &[CLAUDE_INSTALLER, "https://downloads.claude.ai/claude-code-releases/bootstrap.sh"];
/// Google's own Antigravity CLI installer: it reads a release manifest, checks the build's
/// sha512, and puts `agy` in `~/.local/bin` (read 2026-11-30). Answers 200 itself, no redirect.
const ANTIGRAVITY_INSTALLER: &str = "https://antigravity.google/cli/install.sh";
/// Claude's installer downloads a native build: bounded so a stalled download fails with a reason.
const CLAUDE_INSTALL_LIMIT: Duration = Duration::from_secs(600);

/// `ID`'s display name and install page, or the error that names the ids this command installs.
pub fn agent(id: &str) -> Result<(&'static str, &'static str)> {
    AGENTS
        .iter()
        .find(|(known, _, _)| *known == id)
        .map(|(_, name, page)| (*name, *page))
        .ok_or_else(|| {
            let ids = AGENTS.iter().map(|(id, _, _)| *id).collect::<Vec<_>>().join(", ");
            anyhow!("acpmux harness install installs {ids}; `{id}` is not one of them")
        })
}

/// Runs `ID`'s installer, reporting each step through `step`, and answers the result line.
pub async fn install(id: &str, mut step: impl FnMut(&str, &str, &str)) -> Result<Value> {
    let (name, page) = agent(id)?;
    use crate::harness_health::install_route::{Phase, classify_failure};
    // A failure names its phase and the one action that fixes its cause (`install_route`).
    let fail = |phase: Phase, what: String| {
        let recovery = classify_failure(phase, &what, page);
        anyhow!("{name} did not install ({phase:?}): {what}. {}", recovery.action)
    };
    let result = match id {
        "claude" => {
            if let Some(path) = claude_path() {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return Ok(result_line(id, &path));
            }
            step("download", "running", CLAUDE_INSTALLER);
            let script = fetch(CLAUDE_INSTALLER)
                .await
                .map_err(|e| fail(Phase::Download, format!("{e:#}")))?;
            step("download", "done", &format!("{} bytes", script.len()));
            step("install", "running", "the official installer");
            run_installer(&script).await.map_err(|e| fail(Phase::Install, format!("{e:#}")))?;
            let path = claude_path().ok_or_else(|| {
                fail(Phase::Verify, "the installer finished but no claude was found".into())
            })?;
            step("install", "done", &path.display().to_string());
            result_line(id, &path)
        }
        "antigravity" => {
            if let Some(path) = local_bin_path("agy") {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return Ok(result_line(id, &path));
            }
            step("download", "running", ANTIGRAVITY_INSTALLER);
            let script = fetch(ANTIGRAVITY_INSTALLER).await.map_err(|e| fail(format!("{e:#}")))?;
            step("download", "done", &format!("{} bytes", script.len()));
            step("install", "running", "the official installer");
            run_installer(&script).await.map_err(|e| fail(format!("{e:#}")))?;
            let path = local_bin_path("agy")
                .ok_or_else(|| fail("the installer finished but no agy was found".into()))?;
            step("install", "done", &path.display().to_string());
            result_line(id, &path)
        }
        "codex" => {
            step("download", "running", "the pinned official Codex release");
            let ready = crate::managed_codex::install()
                .await
                .map_err(|e| fail(Phase::Install, format!("{e:#}")))?;
            step("install", "done", ready.get("path").and_then(Value::as_str).unwrap_or_default());
            result_line(id, &crate::managed_codex::managed_path())
        }
        // agent() admits only AGENTS, so no other id gets here.
        other => bail!("acpmux harness install has no installer for `{other}`"),
    };
    Ok(result)
}

fn result_line(id: &str, path: &Path) -> Value {
    let version = crate::harness_health::probe::installed_version(&path.display().to_string()).ok();
    json!({"id": id, "installed": true, "path": path, "version": version})
}

/// `claude` on PATH, else the native installer's `~/.local/bin/claude` (`machine-join.sh`'s `find_claude`).
fn claude_path() -> Option<PathBuf> {
    local_bin_path("claude")
}

/// `program` on PATH, else in `~/.local/bin`, where Claude Code's and Antigravity's own
/// installers put it.
fn local_bin_path(program: &str) -> Option<PathBuf> {
    which_on_path(program).or_else(|| {
        let local = dirs::home_dir()?.join(".local/bin").join(program);
        is_executable(&local).then_some(local)
    })
}

pub(crate) fn which_on_path(program: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")
        .into_iter()
        .flat_map(|paths| std::env::split_paths(&paths).collect::<Vec<_>>())
        .map(|dir| dir.join(program))
        .find(|path| is_executable(path))
}

/// A file someone may run: a stale or non-executable `claude` is no installed CLI.
#[cfg(unix)]
pub(crate) fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    path.metadata().is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
pub(crate) fn is_executable(path: &Path) -> bool {
    path.is_file()
}

async fn fetch(url: &str) -> Result<String> {
    // The workspace builds reqwest with `rustls-no-provider` (as `managed_codex::install`).
    let _ = rustls::crypto::ring::default_provider().install_default();
    // HTTPS only, redirects included: the body runs as bash, so no hop may be plaintext.
    let client = crate::happy_dial::http_client().https_only(true).build()?;
    let text = client.get(url).send().await?.error_for_status()?.text().await?;
    if !text.starts_with("#!") {
        bail!("{url} did not answer with an installer script")
    }
    Ok(text)
}

/// The installer script on bash's stdin, with no terminal: its own output is kept for the error.
/// It runs in a process group of its own, and the limit covers the whole run: past it, the
/// group (bash and anything the installer started) is killed, so nothing outlives the command.
#[cfg(not(unix))]
async fn run_installer(_script: &str) -> Result<()> {
    bail!("this installer is a shell script for macOS and Linux")
}

#[cfg(unix)]
async fn run_installer(script: &str) -> Result<()> {
    use tokio::io::AsyncWriteExt as _;
    let mut child = tokio::process::Command::new("/bin/bash")
        .arg("-s")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()?;
    let group = child.id();
    let mut stdin = child.stdin.take().ok_or_else(|| anyhow!("no stdin for bash"))?;
    let script = script.to_owned();
    let run = async move {
        stdin.write_all(script.as_bytes()).await?;
        drop(stdin);
        anyhow::Ok(child.wait_with_output().await?)
    };
    let out = match tokio::time::timeout(CLAUDE_INSTALL_LIMIT, run).await {
        Ok(out) => out?,
        Err(_) => {
            if let Some(group) = group {
                // SAFETY: killpg signals only the group this function started (process_group(0)).
                unsafe { libc::killpg(group as i32, libc::SIGKILL) };
            }
            bail!("the installer did not finish in {} s", CLAUDE_INSTALL_LIMIT.as_secs())
        }
    };
    if !out.status.success() {
        bail!("the installer exited with {}: {}", out.status, last_line(&out.stderr, &out.stdout))
    }
    Ok(())
}

/// The installer's last non-empty line: from stderr, else stdout (an installer may report its
/// failure on either).
fn last_line(stderr: &[u8], stdout: &[u8]) -> String {
    [stderr, stdout]
        .iter()
        .find_map(|pipe| {
            let text = String::from_utf8_lossy(pipe);
            text.lines().rev().map(str::trim).find(|line| !line.is_empty()).map(str::to_owned)
        })
        .unwrap_or_else(|| "no output".to_owned())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "harness_install_tests.rs"]
mod tests;
