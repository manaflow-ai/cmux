//! `acpmux harness install ID`: put a coding agent's CLI on this machine through its vendor's own
//! installer, when the person asked for it (the first-run Install button, or this command). Nothing
//! here runs on its own: an agent is installed only by an explicit call.
//!
//! - `claude`: Claude Code's official native installer (`https://claude.ai/install.sh`, the one
//!   `machine-join.sh` runs on a joined machine), which puts `claude` in `~/.local/bin`.
//! - `codex`: cmux's managed Codex runtime (`managed_codex`: the pinned official release, its
//!   SHA-256 checked), on macOS and Linux.
//! - `antigravity`: Google's own Antigravity CLI installer, which puts `agy` in `~/.local/bin`.
//! - `muse`: Meta's official installer, which puts `muse` in `~/.local/bin`.
//! - `opencode`, `pi`: their npm packages with `npm install -g` where npm is on this machine;
//!   without npm, OpenCode's own installer script. Pi is two packages: the `pi` CLI and the
//!   `pi-acp` adapter its profile starts.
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
    ("muse", "Muse Code", "https://dev.meta.ai/docs/muse-code"),
    ("opencode", "OpenCode", "https://opencode.ai/docs"),
    ("pi", "Pi", "https://github.com/earendil-works/pi"),
    ("deepseek", "DeepSeek", "https://github.com/deepseek-ai/deepseek-harness"),
    ("openclaw", "OpenClaw", "https://github.com/openclaw/openclaw"),
    ("kiro", "Kiro", "https://kiro.dev/docs/cli/acp/"),
];

/// The npm packages an install of `id` puts on this machine, each with the program it provides;
/// the last program is the one the harness profile starts (`config/discover.rs`).
pub fn npm_packages(id: &str) -> &'static [(&'static str, &'static str)] {
    match id {
        "opencode" => &[("opencode", "opencode-ai")],
        // pi-acp spawns `pi --mode rpc`: the adapter alone does not run.
        "pi" => &[("pi", "@earendil-works/pi-coding-agent"), ("pi-acp", "pi-acp")],
        // Every dsh release is a prerelease: only its dist-tag names one (npm's `*` matches none).
        "deepseek" => &[("dsh", "@deepseek-ai/dsh@latest")],
        "openclaw" => &[("openclaw", "openclaw")],
        _ => &[],
    }
}

/// OpenCode's own installer, for a machine with no npm (it puts `opencode` in `~/.opencode/bin`;
/// it redirects to raw.githubusercontent.com, measured 2026-11-30).
const OPENCODE_INSTALLER: &str = "https://opencode.ai/install";

const CLAUDE_INSTALLER: &str = "https://claude.ai/install.sh";
/// Every hop [`CLAUDE_INSTALLER`] takes: it redirects to its bootstrap here (2026-11-29), and
/// the egress gate refuses a redirect to a host docs/privacy.md does not list.
#[cfg(test)]
const CLAUDE_INSTALLER_HOPS: &[&str] =
    &[CLAUDE_INSTALLER, "https://downloads.claude.ai/claude-code-releases/bootstrap.sh"];
/// Google's own Antigravity CLI installer: it reads a release manifest, checks the build's
/// sha512, and puts `agy` in `~/.local/bin` (read 2026-11-30). Answers 200 itself, no redirect.
const ANTIGRAVITY_INSTALLER: &str = "https://antigravity.google/cli/install.sh";
/// Meta's own Muse Code installer, which installs the native ACP-capable CLI.
const MUSE_INSTALLER: &str = "https://dev.meta.ai/install.sh";
/// Kiro CLI's official installer: verifies checksums and puts `kiro-cli` in `~/.local/bin`
/// (downloads from `prod.download.cli.kiro.dev`). Answers 200 itself, no redirect.
const KIRO_INSTALLER: &str = "https://cli.kiro.dev/install";
/// An installer downloads a native build (and Hermes a Python runtime and its tools): bounded so a
/// stalled download fails with a reason. A full Hermes install took 570 s (install sweep,
/// 2026-12-13), so the bound leaves room past that: 20 minutes.
const INSTALL_LIMIT: Duration = Duration::from_secs(20 * 60);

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
    let fail = |what: String| anyhow!("{name} did not install: {what}. Install it from {page}");
    match id {
        "claude" => {
            if let Some(path) = claude_path() {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return result_line(id, &path);
            }
            step("download", "running", CLAUDE_INSTALLER);
            let script = fetch(CLAUDE_INSTALLER).await.map_err(|e| fail(format!("{e:#}")))?;
            step("download", "done", &format!("{} bytes", script.len()));
            step("install", "running", "the official installer");
            run_installer(&script).await.map_err(|e| fail(format!("{e:#}")))?;
            let path = claude_path()
                .ok_or_else(|| fail("the installer finished but no claude was found".into()))?;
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
                return result_line(id, &path);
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
        "muse" => {
            if let Some(path) = local_bin_path("muse") {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return result_line(id, &path);
            }
            step("download", "running", MUSE_INSTALLER);
            let script = fetch(MUSE_INSTALLER).await.map_err(|e| fail(format!("{e:#}")))?;
            step("download", "done", &format!("{} bytes", script.len()));
            step("install", "running", "the official installer");
            run_installer(&script).await.map_err(|e| fail(format!("{e:#}")))?;
            let path = local_bin_path("muse")
                .ok_or_else(|| fail("the installer finished but no muse was found".into()))?;
            step("install", "done", &path.display().to_string());
            result_line(id, &path)
        }
        "kiro" => {
            if let Some(path) = local_bin_path("kiro-cli") {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return result_line(id, &path);
            }
            step("download", "running", KIRO_INSTALLER);
            let script = fetch(KIRO_INSTALLER).await.map_err(|e| fail(format!("{e:#}")))?;
            step("download", "done", &format!("{} bytes", script.len()));
            step("install", "running", "the official installer");
            run_installer_args(&script, &["-s", "--", "--force"])
                .await
                .map_err(|e| fail(format!("{e:#}")))?;
            let path = local_bin_path("kiro-cli")
                .ok_or_else(|| fail("the installer finished but no kiro-cli was found".into()))?;
            step("install", "done", &path.display().to_string());
            result_line(id, &path)
        }
        "opencode" | "pi" | "deepseek" | "openclaw" => {
            let packages = npm_packages(id);
            let (program, _) = packages[packages.len() - 1];
            if packages.iter().all(|(bin, _)| local_bin_path(bin).is_some())
                && let Some(path) = local_bin_path(program)
            {
                step(
                    "check",
                    "done",
                    &format!("{name} is already installed at {}", path.display()),
                );
                return result_line(id, &path);
            }
            if let Some(npm) = local_bin_path("npm") {
                let names: Vec<&str> = packages.iter().map(|(_, pkg)| *pkg).collect();
                step("install", "running", &format!("npm install -g {}", names.join(" ")));
                let mut args = vec!["install", "-g"];
                args.extend(&names);
                run_program(&npm, &args).await.map_err(|e| fail(format!("{e:#}")))?;
            } else if id == "opencode" {
                step("download", "running", OPENCODE_INSTALLER);
                let script = fetch(OPENCODE_INSTALLER).await.map_err(|e| fail(format!("{e:#}")))?;
                step("download", "done", &format!("{} bytes", script.len()));
                step("install", "running", "the official installer");
                run_installer(&script).await.map_err(|e| fail(format!("{e:#}")))?;
            } else {
                return Err(fail(
                    "it installs with npm, and this machine has no npm (install Node.js first)"
                        .into(),
                ));
            }
            let path = installed_path(program, &npm_global_bin().await)
                .ok_or_else(|| fail(format!("the install finished but no {program} was found")))?;
            step("install", "done", &path.display().to_string());
            result_line(id, &path)
        }
        "codex" => {
            step("download", "running", "the pinned official Codex release");
            let ready =
                crate::managed_codex::install().await.map_err(|e| fail(format!("{e:#}")))?;
            step("install", "done", ready.get("path").and_then(Value::as_str).unwrap_or_default());
            result_line(id, &crate::managed_codex::managed_path())
        }
        // agent() admits only AGENTS, so no other id gets here.
        other => bail!("acpmux harness install has no installer for `{other}`"),
    }
}

fn result_line(id: &str, path: &Path) -> Result<Value> {
    use crate::harness_health::probe;
    // pi-acp speaks ACP on stdin. Its companion CLI owns the version.
    let cli = if id == "pi" {
        let sibling = path.with_file_name("pi");
        if is_executable(&sibling) {
            sibling
        } else {
            local_bin_path("pi").ok_or_else(|| anyhow!("pi-acp needs the pi CLI"))?
        }
    } else {
        path.to_owned()
    };
    let program = cli.to_string_lossy();
    let version = match id {
        "claude" | "codex" => probe::installed_version(&program).ok(),
        _ => Some(probe::verified_install_version(&program).map_err(anyhow::Error::msg)?),
    };
    Ok(json!({"id": id, "installed": true, "path": path, "version": version}))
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

/// `program` where an install just put it: PATH, `~/.local/bin`, npm's global bin, or OpenCode's
/// installer folder `~/.opencode/bin`.
fn installed_path(program: &str, npm_bin: &Option<PathBuf>) -> Option<PathBuf> {
    local_bin_path(program).or_else(|| {
        let home = dirs::home_dir();
        npm_bin
            .iter()
            .cloned()
            .chain(home.map(|h| h.join(".opencode/bin")))
            .map(|dir| dir.join(program))
            .find(|path| is_executable(path))
    })
}

/// The folder `npm install -g` puts programs in (`npm prefix -g`/bin), when npm answers.
async fn npm_global_bin() -> Option<PathBuf> {
    let npm = local_bin_path("npm")?;
    let out = tokio::time::timeout(
        // timeout: one local `npm prefix -g`; past it the install looks in its other folders.
        Duration::from_secs(20),
        tokio::process::Command::new(npm).args(["prefix", "-g"]).output(),
    )
    .await
    .ok()?
    .ok()?;
    let prefix = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    (out.status.success() && !prefix.is_empty()).then(|| PathBuf::from(prefix).join("bin"))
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
    run_installer_args(script, &["-s"]).await
}

#[cfg(not(unix))]
async fn run_installer_args(_script: &str, _args: &[&str]) -> Result<()> {
    bail!("this installer is a shell script for macOS and Linux")
}

#[cfg(unix)]
async fn run_installer_args(script: &str, args: &[&str]) -> Result<()> {
    run_bounded("the installer", Path::new("/bin/bash"), args, Some(script)).await
}

/// `program ARGS` with no terminal, bounded as [`run_installer`] is; its own output is kept for
/// the error.
#[cfg(not(unix))]
async fn run_program(_program: &Path, _args: &[&str]) -> Result<()> {
    bail!("this install runs on macOS and Linux")
}

#[cfg(unix)]
async fn run_program(program: &Path, args: &[&str]) -> Result<()> {
    run_bounded(&program.display().to_string(), program, args, None).await
}

/// `program ARGS`, with `stdin` written to it (else no stdin), in a process group of its own; the
/// limit covers the whole run: past it, the group (the program and anything it started) is
/// killed, so nothing outlives the command. A failure names its last line of output.
#[cfg(unix)]
async fn run_bounded(
    label: &str,
    program: &Path,
    args: &[&str],
    stdin: Option<&str>,
) -> Result<()> {
    use tokio::io::AsyncWriteExt as _;
    let mut child = tokio::process::Command::new(program)
        .args(args)
        .stdin(if stdin.is_some() {
            std::process::Stdio::piped()
        } else {
            std::process::Stdio::null()
        })
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()?;
    let group = child.id();
    let input = match stdin {
        Some(text) => Some((
            child.stdin.take().ok_or_else(|| anyhow!("no stdin for {label}"))?,
            text.to_owned(),
        )),
        None => None,
    };
    let run = async move {
        if let Some((mut pipe, text)) = input {
            pipe.write_all(text.as_bytes()).await?;
            drop(pipe);
        }
        anyhow::Ok(child.wait_with_output().await?)
    };
    let out = match tokio::time::timeout(INSTALL_LIMIT, run).await {
        Ok(out) => out?,
        Err(_) => {
            if let Some(group) = group {
                // SAFETY: killpg signals only the group this function started (process_group(0)).
                unsafe { libc::killpg(group as i32, libc::SIGKILL) };
            }
            bail!("{label} did not finish in {} s", INSTALL_LIMIT.as_secs())
        }
    };
    if !out.status.success() {
        bail!("{label} exited with {}: {}", out.status, last_line(&out.stderr, &out.stdout))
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
