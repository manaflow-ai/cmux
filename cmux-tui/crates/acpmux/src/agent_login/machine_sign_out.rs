//! Break glass: sign this machine out of an agent provider, and read back that no login stays
//! (`cmux vm logout`, `acpmux machine-logout`, `_acpmux/agent_login/logout`; G4 of
//! cmuxterm-hq docs/findings/2026-11-29-autocloud-first-run-cases.md).
//!
//! Leo, 2026-11-29: "then you have your claude or chatgpt or gemini go on there. and then new chats
//! the user starts would use that existing login and simply spin up another one." and "the user can
//! also have a few break glass in case of emergency type things". The login was made on the
//! person's agent VM by the provider's own CLI, and is only there; this is how the person takes
//! it off again from cmux.
//!
//! For each provider, in its store ([`Cli::store`]):
//! 1. the CLI's own logout first (`claude auth logout`, `codex logout`; Gemini CLI has none),
//!    with a sign-in of that provider still running in the store stopped before it;
//! 2. then the login files it may leave: Claude's `.credentials.json` and the API key a sign-in
//!    card saved (`settings.json` `env.ANTHROPIC_API_KEY`), Codex's `auth.json`, Gemini's
//!    `oauth_creds.json`, `google_accounts.json` and `.env`'s `GEMINI_API_KEY` line, Pi's
//!    `auth.json` (every provider it signed in; Pi's `/logout` is in its TUI only). Other
//!    settings and `.env` lines stay;
//!    Antigravity's `antigravity-acp/acp_token.json` and `antigravity-cli/antigravity-oauth-token`
//!    and the `GEMINI_API_KEY` line a sign-in card saved for it (the same `.env` line as Gemini CLI's:
//!    both CLIs read it, so taking it off signs both out); OpenCode's `opencode` and `opencode-go`
//!    entries of `auth.json`, the ones a sign-in card's key wrote (other providers stay);
//! 3. the readback: [`signed_in_at`] and every one of those files again. Anything left is an
//!    error (`still_signed_in`), naming the path, never a value. OpenCode reads back only its own
//!    entries: another provider's login in the same file is not one cmux saved.
//!
//! Before Antigravity and OpenCode were here (lifecycle audit, 2026-11-30), Settings' Antigravity
//! sign-out took the token files off and left a saved API key, so the agent stayed signed in after
//! a sign-out that answered `signedIn: false`; OpenCode had no sign-out at all. Leo, 2026-11-30:
//! "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".
//!
//! A CLI that is missing or whose logout fails does not stop the file step (a break glass works
//! when the CLI is broken), except Claude on macOS, whose login is in the Keychain and has no
//! file to read back.

use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::Value;
use zeroize::Zeroizing;

use super::{Agent, Cli, LoginError, dotenv_key, lock_table, signed_in_at, write_private};

/// `error.data.reason` when a login file is still there after the sign-out.
pub const STILL_SIGNED_IN: &str = "still_signed_in";

/// The providers `cmux vm logout --provider` names, in the order `all` signs them out.
pub const PROVIDERS: [Agent; 6] =
    [Agent::Claude, Agent::Codex, Agent::Gemini, Agent::Antigravity, Agent::OpenCode, Agent::Pi];

/// `claude|codex|gemini|antigravity|opencode|pi` as an [`Agent`]; `all` is every one of
/// [`PROVIDERS`].
pub fn providers(word: &str) -> Option<Vec<Agent>> {
    match word.trim() {
        "all" => Some(PROVIDERS.to_vec()),
        word => Agent::parse(word).filter(|a| PROVIDERS.contains(a)).map(|a| vec![a]),
    }
}

/// How the CLI's own logout went.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CliLogout {
    Ok,
    Failed,
    /// The CLI is not on this machine.
    Missing,
    /// The provider's CLI has no logout (Gemini; Pi's `/logout` is in its TUI only).
    None,
}

/// One provider's sign-out, as `_acpmux/agent_login/logout` and `machine-logout --json` give it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SignedOut {
    pub provider: &'static str,
    /// Always false: a sign-out that leaves a login is an error.
    pub signed_in: bool,
    pub cli_logout: CliLogout,
    /// Login files or entries this step took off (paths, `path#KEY` for an entry).
    pub removed: Vec<String>,
}

/// The whole files that hold `agent`'s login in its store.
fn login_files(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::Claude => &[".credentials.json"],
        Agent::Codex => &["auth.json"],
        Agent::Gemini => &["oauth_creds.json", "google_accounts.json"],
        // Pi keeps every provider's key and OAuth token in this one file.
        Agent::Pi => &["auth.json"],
        Agent::Antigravity => {
            &["antigravity-acp/acp_token.json", "antigravity-cli/antigravity-oauth-token"]
        }
        _ => &[],
    }
}

/// A login entry inside a file that holds other settings: `(file, key)`.
fn login_entry(agent: Agent) -> Option<(&'static str, &'static str)> {
    match agent {
        Agent::Claude => Some(("settings.json", "ANTHROPIC_API_KEY")),
        Agent::Gemini | Agent::Antigravity => Some((".env", "GEMINI_API_KEY")),
        _ => None,
    }
}

/// Removes the [`OPENCODE_PROVIDERS`](super::OPENCODE_PROVIDERS) entries from OpenCode's
/// `auth.json` at `path`, keeping every other provider; whether one was there. A file that is not
/// a JSON object is left alone.
fn strip_opencode(path: &Path) -> Result<bool, String> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => Zeroizing::new(bytes),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("read {}: {e}", path.display())),
    };
    let Ok(mut doc) = serde_json::from_slice::<Value>(&bytes) else { return Ok(false) };
    let Some(obj) = doc.as_object_mut() else { return Ok(false) };
    let mut removed = false;
    for provider in super::OPENCODE_PROVIDERS {
        removed |= obj.remove(*provider).is_some();
    }
    if removed {
        let out = Zeroizing::new(
            serde_json::to_vec_pretty(&doc).map_err(|e| format!("encode auth.json: {e}"))?,
        );
        write_private(path, &out).map_err(|e| format!("write {}: {e}", path.display()))?;
    }
    Ok(removed)
}

/// The [`OPENCODE_PROVIDERS`](super::OPENCODE_PROVIDERS) entries still in `path`.
fn opencode_left(path: &Path) -> Vec<String> {
    let Ok(bytes) = std::fs::read(path) else { return Vec::new() };
    let bytes = Zeroizing::new(bytes);
    let Ok(doc) = serde_json::from_slice::<Value>(&bytes) else { return Vec::new() };
    super::OPENCODE_PROVIDERS
        .iter()
        .filter(|p| doc.get(**p).is_some())
        .map(|p| format!("{}#{p}", path.display()))
        .collect()
}

/// Removes `env.KEY` from the JSON settings at `path`; whether it was there. A file that is
/// not a JSON object is left alone.
fn strip_json_env(path: &Path, key: &str) -> Result<bool, String> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => Zeroizing::new(bytes),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("read {}: {e}", path.display())),
    };
    let Ok(mut doc) = serde_json::from_slice::<Value>(&bytes) else { return Ok(false) };
    let removed = doc
        .get_mut("env")
        .and_then(Value::as_object_mut)
        .is_some_and(|env| env.remove(key).is_some());
    if removed {
        let out = Zeroizing::new(
            serde_json::to_vec_pretty(&doc).map_err(|e| format!("encode settings: {e}"))?,
        );
        write_private(path, &out).map_err(|e| format!("write {}: {e}", path.display()))?;
    }
    Ok(removed)
}

/// Removes every `KEY=` line from the dotenv at `path`, keeping the rest; whether one was there.
fn strip_dotenv(path: &Path, key: &str) -> Result<bool, String> {
    let text = match std::fs::read(path) {
        Ok(bytes) => Zeroizing::new(String::from_utf8_lossy(&bytes).into_owned()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("read {}: {e}", path.display())),
    };
    let mut kept = Zeroizing::new(String::with_capacity(text.len()));
    let mut removed = false;
    for line in text.lines() {
        if dotenv_key(line) == Some(key) {
            removed = true;
        } else {
            kept.push_str(line);
            kept.push('\n');
        }
    }
    if removed {
        write_private(path, kept.as_bytes())
            .map_err(|e| format!("write {}: {e}", path.display()))?;
    }
    Ok(removed)
}

/// Whether the entry `key` of `file` still holds a value.
fn entry_left(store: &Path, file: &str, key: &str) -> bool {
    let path = store.join(file);
    let Ok(bytes) = std::fs::read(&path) else { return false };
    let bytes = Zeroizing::new(bytes);
    if file == ".env" {
        let text = Zeroizing::new(String::from_utf8_lossy(&bytes).into_owned());
        return text.lines().any(|line| dotenv_key(line) == Some(key));
    }
    serde_json::from_slice::<Value>(&bytes)
        .ok()
        .is_some_and(|doc| doc.get("env").and_then(|env| env.get(key)).is_some())
}

/// What still holds `agent`'s login in `store`: paths, `path#KEY` for an entry.
pub fn remaining(agent: Agent, store: &Path) -> Vec<String> {
    if agent == Agent::OpenCode {
        // Its `auth.json` may hold other providers' logins (an Anthropic one for `anthropic/...`
        // models): those are not cmux's to take off, so only its own entries count.
        return opencode_left(&store.join("auth.json"));
    }
    let mut left: Vec<String> = login_files(agent)
        .iter()
        .map(|name| store.join(name))
        .filter(|path| crate::home_fs::exists_nofollow(path))
        .map(|path| path.display().to_string())
        .collect();
    if let Some((file, key)) = login_entry(agent)
        && entry_left(store, file, key)
    {
        left.push(format!("{}#{key}", store.join(file).display()));
    }
    if left.is_empty() && signed_in_at(agent, store) {
        left.push(store.display().to_string());
    }
    left
}

/// The file step: every login file and entry of `agent` in `store` off. What it took off.
pub fn remove_login(agent: Agent, store: &Path) -> Result<Vec<String>, LoginError> {
    let failed = |message: String| LoginError::new(super::reason::FAILED, message);
    let mut removed = Vec::new();
    for name in login_files(agent) {
        let path: PathBuf = store.join(name);
        match crate::home_fs::remove_file(&path) {
            Ok(()) => removed.push(path.display().to_string()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(failed(format!("remove {}: {e}", path.display()))),
        }
    }
    if agent == Agent::OpenCode {
        let path = store.join("auth.json");
        if strip_opencode(&path).map_err(failed)? {
            for p in super::OPENCODE_PROVIDERS {
                removed.push(format!("{}#{p}", path.display()));
            }
        }
    }
    if let Some((file, key)) = login_entry(agent) {
        let path = store.join(file);
        let took =
            if file == ".env" { strip_dotenv(&path, key) } else { strip_json_env(&path, key) }
                .map_err(failed)?;
        if took {
            removed.push(format!("{}#{key}", path.display()));
        }
    }
    Ok(removed)
}

/// The CLI's own logout, its sign-in in the same store stopped first.
async fn cli_logout(cli: &Cli, agent: Agent) -> CliLogout {
    if super::logout_args(agent).is_none() {
        return CliLogout::None;
    }
    let running: Vec<String> = lock_table()
        .iter()
        .filter(|((a, store), _)| *a == agent && *store == cli.store(agent))
        .map(|(_, e)| e.id.clone())
        .collect();
    for id in running {
        super::end(&id);
    }
    match super::sign_out_in(cli, agent, None).await {
        Ok(()) => CliLogout::Ok,
        Err(e) if e.reason == super::reason::CLI_MISSING => CliLogout::Missing,
        Err(_) => CliLogout::Failed,
    }
}

/// Signs `agent` out of this machine with `cli` (module docs).
pub async fn sign_out(cli: &Cli, agent: Agent) -> Result<SignedOut, LoginError> {
    if !PROVIDERS.contains(&agent) {
        let names: Vec<_> = PROVIDERS.iter().map(|a| a.name()).collect();
        return Err(LoginError::new(
            super::reason::UNSUPPORTED_AGENT,
            format!("sign out one of {} (or all), not {}", names.join(", "), agent.name()),
        ));
    }
    let _claude =
        if agent == Agent::Claude { Some(super::CLAUDE_ACCOUNT.lock().await) } else { None };
    let logout = cli_logout(cli, agent).await;
    if cfg!(target_os = "macos") && agent == Agent::Claude && logout != CliLogout::Ok {
        // Claude Code keeps its macOS login in the Keychain: nothing here could read it back.
        return Err(LoginError::new(super::reason::FAILED, "Claude Code did not sign out"));
    }
    let store = cli.store(agent);
    let mut removed = remove_login(agent, &store)?;
    let mut left = remaining(agent, &store);
    // `agy`'s own token is always under `~/.gemini`, whatever `GEMINI_HOME` moves the ACP
    // server's store to (`google_oauth_status`).
    if agent == Agent::Antigravity {
        let token = cli.home().join(".gemini/antigravity-cli/antigravity-oauth-token");
        if !token.starts_with(&store) {
            match crate::home_fs::remove_file(&token) {
                Ok(()) => removed.push(token.display().to_string()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => {
                    return Err(LoginError::new(
                        super::reason::FAILED,
                        format!("remove {}: {e}", token.display()),
                    ));
                }
            }
            if crate::home_fs::exists_nofollow(&token) {
                left.push(token.display().to_string());
            }
        }
    }
    if !left.is_empty() {
        return Err(LoginError::new(
            STILL_SIGNED_IN,
            format!("{} is still signed in here: {}", agent.name(), left.join(", ")),
        ));
    }
    Ok(SignedOut { provider: agent.name(), signed_in: false, cli_logout: logout, removed })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "machine_sign_out_tests.rs"]
mod tests;
