//! A work VM never holds a harness login (RFD 0144: one agent VM, separate work VMs; cmuxterm-hq
//! docs/findings/2026-11-29-autocloud-subscription-login-terms.md). A Claude, ChatGPT/Codex or
//! Gemini login lives only on its person's agent VM, made there by the provider's own sign-in run
//! by the unmodified CLI. Anthropic's Claude Code legal page: "developers may not collect, store,
//! or intermediate Claude.ai credentials or session tokens".
//!
//! A run VM ([`super::run_vm`]) is a copy-on-write fork of the agent VM, so its home directory
//! starts with the agent VM's login files. Before a run VM's command starts, the fork runs
//! [`scrub`] on itself (`acpmux sub-fork-job`, [`super::sub_fork_run::job_main`]): it removes
//! every [`LOGIN_FILES`] entry under the home and in a moved config folder. No process is
//! signalled by name (cmux-next never scans processes): a run VM is a fork of the disk, and the
//! command's own shell is the only process acpmux starts there. A
//! scrub that fails answers an error frame before any output, so the caller runs the command on
//! the agent VM and deletes the fork: never a command on a work VM that still holds a login.
//!
//! The environment half is `run_vm_env.rs` ([`super::run_vm_env::DROPPED`]): no variable that
//! carries a login ([`LOGIN_VARIABLES`]) is forwarded. cmux-platform's
//! test/node/no-workload-logins.test.ts (`HarnessLoginScrub.ts`) is the same rule for the forks
//! the platform makes; `work_vm_login_tests.rs` holds this one to it.

use std::path::{Path, PathBuf};

/// The login files a harness writes in a home directory, relative to it: Claude Code's OAuth
/// login, Codex's ChatGPT login, Gemini CLI's Google login, and Antigravity's Google login.
pub const LOGIN_FILES: &[&str] = &[
    ".claude/.credentials.json",
    ".codex/auth.json",
    ".gemini/oauth_creds.json",
    ".gemini/antigravity-acp/acp_token.json",
    ".gemini/antigravity-cli/antigravity-oauth-token",
];

/// The variables a harness reads a subscription login from. None reaches a work VM: each is held
/// back by [`super::run_vm_env::dropped`].
pub const LOGIN_VARIABLES: &[&str] =
    &["CLAUDE_CODE_OAUTH_TOKEN", "CMUX_CHATGPT_ACCESS_TOKEN", "GEMINI_API_KEY", "GOOGLE_API_KEY"];

/// The variables that move a harness's config folder away from the home's default, and the login
/// file inside that folder.
const CONFIG_DIR_VARIABLES: &[(&str, &str)] =
    &[("CLAUDE_CONFIG_DIR", ".credentials.json"), ("CODEX_HOME", "auth.json")];

/// Every login file to remove for `home` and the environment `var` reads: the home's default
/// paths, then those inside a moved config folder.
pub fn login_paths(home: &Path, var: impl Fn(&str) -> Option<String>) -> Vec<PathBuf> {
    let mut paths: Vec<PathBuf> = LOGIN_FILES.iter().map(|f| home.join(f)).collect();
    for (name, file) in CONFIG_DIR_VARIABLES {
        if let Some(dir) = var(name).filter(|d| !d.is_empty()) {
            let path = Path::new(&dir).join(file);
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
    }
    paths
}

/// What a scrub did: the login files it removed (those that were there).
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Scrubbed {
    pub removed: Vec<PathBuf>,
}

/// Remove `paths` (a missing one is not an error; any other failure is). An `Err` means a login
/// may still be on this machine.
pub fn scrub_paths(paths: &[PathBuf]) -> Result<Scrubbed, String> {
    let mut done = Scrubbed::default();
    for path in paths {
        match std::fs::remove_file(path) {
            Ok(()) => done.removed.push(path.clone()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("removing {}: {e}", path.display())),
        }
        if std::fs::symlink_metadata(path).is_ok() {
            return Err(format!("{} is still there", path.display()));
        }
    }
    Ok(done)
}

/// Scrub this machine, the work VM a command is about to run on: this user's home and moved
/// config folders.
pub fn scrub() -> Result<Scrubbed, String> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty()).ok_or("HOME is not set")?;
    let paths = login_paths(Path::new(&home), |k| std::env::var(k).ok());
    scrub_paths(&paths)
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "work_vm_login_tests.rs"]
mod tests;
