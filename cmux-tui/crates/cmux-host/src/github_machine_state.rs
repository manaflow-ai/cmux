//! What a Cloud machine knows about its cmux team's GitHub connection, checked as the machine
//! comes up (`cmux github check [OWNER/NAME]`, which the bootstrap runner starts with the create,
//! beside the repo step) and kept in the work user's [`FILE`]: connected or not, the account, and
//! whether the create's repository got its first token.
//!
//! The check also mints that first token (the push permission set `credential get` asks for a
//! push) and drops it: the API's mint cache then answers the first `git push` warm. The file
//! holds no token, ever: only the fields below, each checked, so a snapshot or fork of the machine
//! carries nothing a later git call could use, and its own agent mints afresh.
//!
//! An agent that starts or arrives on the machine (acpmux) reads it: when GitHub is not connected
//! for the team, or the cmux GitHub App is not installed on the repository's owner, the chat's
//! first turn carries [`note`] in plain words with the connect action. The machine is created and
//! usable either way; a later token that works marks the file connected again
//! ([`after_mint`]).

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::cloud::github::{DENY_REASONS, TokenAsk, valid_repo};
use crate::cloud::github_status::valid_login;
use crate::github_cli::{GitOp, Refused, credential_asks};
use crate::github_connect::CONNECT_GITHUB;

/// The state file, under the work user's home.
pub const FILE: &str = ".cmux/github-state.json";

/// The team's GitHub connection as the machine's agent read it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Connection {
    Connected,
    NotConnected,
    /// The read did not answer (an outage, an older image): nothing is said to the agent.
    Unknown,
}

/// The machine's GitHub state ([`FILE`]).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineGitHub {
    pub connection: Connection,
    /// The connected account (a user or an organization).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login: Option<String>,
    /// The create's repository, `owner/name`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    /// Its first token mint: `ok`, or the refusal's code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_access: Option<String>,
    /// A `policy.denied`'s reason (`owner_not_connected`, ...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Unix seconds.
    pub checked_at: u64,
}

/// Codes that mean the team has no usable GitHub connection at all.
fn not_connected_code(code: &str) -> bool {
    matches!(code, "integration.not_found" | "github.not_connected" | "needs_reauth")
}

/// A refusal code as the file keeps it: the API's own characters only.
fn plain_code(code: &str) -> Option<String> {
    (!code.is_empty()
        && code.len() <= 64
        && code.bytes().all(|b| b.is_ascii_lowercase() || b"._".contains(&b)))
    .then(|| code.to_owned())
}

/// The ask the check mints for `repo`: the first one a push asks (`credential get`), so the
/// first `git push` finds the same permission set's token minted.
pub fn warm_ask(repo: &str) -> Option<TokenAsk> {
    if !valid_repo(repo) {
        return None;
    }
    credential_asks(repo, GitOp::Push, false).into_iter().next()
}

/// The state from the agent's two answers: its `github_status` reply (`{ok, connected, login?}`,
/// or a refusal) and, with a repository, the warm mint's outcome.
pub fn from_answers(
    status: Result<Value, Refused>,
    mint: Option<(&str, Result<(), Refused>)>,
    now: u64,
) -> MachineGitHub {
    // The agent answers a refusal as `{ok: false, error: {code}}` on the same line.
    let refusal = match &status {
        Ok(reply) if reply.get("ok").and_then(Value::as_bool) != Some(true) => {
            reply.pointer("/error/code").and_then(Value::as_str).map(str::to_owned)
        }
        Ok(_) => None,
        Err(e) => Some(e.code.clone()),
    };
    let (mut connection, login) = match (&status, refusal) {
        (_, Some(code)) if not_connected_code(&code) => (Connection::NotConnected, None),
        (_, Some(_)) | (Err(_), None) => (Connection::Unknown, None),
        (Ok(reply), None) => {
            let login = reply.get("login").and_then(Value::as_str).filter(|l| valid_login(l));
            if reply.get("connected").and_then(Value::as_bool) == Some(true) && login.is_some() {
                (Connection::Connected, login.map(str::to_owned))
            } else {
                (Connection::NotConnected, None)
            }
        }
    };
    let mut state = MachineGitHub {
        connection,
        login,
        repo: None,
        repo_access: None,
        reason: None,
        checked_at: now,
    };
    if let Some((repo, minted)) = mint.filter(|(repo, _)| valid_repo(repo)) {
        state.repo = Some(repo.to_owned());
        match minted {
            Ok(_) => {
                state.repo_access = Some("ok".to_owned());
                // A token for the repo: the team's connection works, whatever the read said.
                connection = Connection::Connected;
            }
            Err(e) => {
                state.repo_access = plain_code(&e.code);
                state.reason = e.reason.filter(|r| DENY_REASONS.contains(&r.as_str()));
                if not_connected_code(&e.code) {
                    connection = Connection::NotConnected;
                }
            }
        }
        state.connection = connection;
    }
    state
}

/// What an agent on the machine is told, in plain words with the connect action, or `None`
/// when GitHub works (or the check could not tell).
pub fn note(state: &MachineGitHub) -> Option<String> {
    let after = "Everything else on this machine works. Once it is connected, git and gh here \
                 work with no sign-in or setup on this machine; tell the person this if they ask \
                 for anything on GitHub.";
    if state.connection == Connection::NotConnected {
        return Some(format!(
            "GitHub is not connected for this person's cmux team, so git on this Cloud machine \
             cannot push or clone private repositories yet. To connect it: {CONNECT_GITHUB}. \
             {after}"
        ));
    }
    let repo = state.repo.as_deref().filter(|r| valid_repo(r))?;
    let owner = repo.split_once('/').map_or(repo, |(owner, _)| owner);
    match (state.repo_access.as_deref(), state.reason.as_deref()) {
        (Some("policy.denied"), Some("owner_not_connected")) => Some(format!(
            "cmux's GitHub App is not installed on {owner}, so git on this Cloud machine cannot \
             push to {repo} (or clone it, if it is private). To fix it: {CONNECT_GITHUB}, and \
             install the App on {owner} with {repo}. {after}"
        )),
        (Some("policy.denied"), Some("repo_not_granted")) => Some(format!(
            "The cmux team's GitHub connection does not include {repo}, so git on this Cloud \
             machine cannot push to it. To fix it: {CONNECT_GITHUB}, and pick {repo} on \
             GitHub's page. {after}"
        )),
        _ => None,
    }
}

/// [`FILE`] under `home`.
pub fn path(home: &Path) -> PathBuf {
    home.join(FILE)
}

/// The state in `home`, when the file is there and reads.
pub fn read(home: &Path) -> Option<MachineGitHub> {
    let text = std::fs::read_to_string(path(home)).ok()?;
    serde_json::from_str(&text).ok()
}

/// Writes the state into `home`, whole or not at all (a temp file renamed over it).
pub fn write(home: &Path, state: &MachineGitHub) -> std::io::Result<()> {
    let file = path(home);
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = file.with_extension(format!("json.{}", std::process::id()));
    let text = serde_json::to_string(state).map_err(std::io::Error::other)?;
    std::fs::write(&tmp, format!("{text}\n"))?;
    std::fs::rename(&tmp, &file)
}

/// After `credential get` minted a token for `repo`: a file that said GitHub was not connected
/// (or the App not installed on that repo's owner) is marked connected, so an agent arriving later
/// is not told a stale "not connected". Nothing changes for a file that already says connected.
pub fn after_mint(state: &MachineGitHub, repo: &str, now: u64) -> Option<MachineGitHub> {
    note(state)?;
    let owner = |r: &str| r.split_once('/').map(|(o, _)| o.to_ascii_lowercase());
    let same_owner = state.repo.as_deref().and_then(owner) == owner(repo);
    if state.connection != Connection::NotConnected && !same_owner {
        return None;
    }
    let mut fixed = state.clone();
    fixed.connection = Connection::Connected;
    if same_owner {
        fixed.repo = Some(repo.to_owned());
        fixed.repo_access = Some("ok".to_owned());
        fixed.reason = None;
    }
    fixed.checked_at = now;
    Some(fixed)
}

/// How long the check waits for the agent's status read (one platform read).
const STATUS_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// `cmux github check [OWNER/NAME]`: the agent's `github_status` read over `socket` and, with a
/// repository, its first push token minted at the same time (and dropped), recorded in `home`.
/// A file that cannot be written changes nothing else: the answer is still returned.
pub fn check(socket: &Path, home: &Path, repo: Option<&str>) -> MachineGitHub {
    let ask = repo.and_then(warm_ask);
    let line = serde_json::json!({ crate::cloud::github_status::REQUEST_KEY: {} }).to_string();
    // The status read and the warm mint go at once; the scope ends both before the state is written.
    let (status, minted) = std::thread::scope(|scope| {
        let mint = ask
            .as_ref()
            .map(|ask| scope.spawn(move || crate::github_cli::ask_agent(socket, ask).map(drop)));
        let status = crate::github_cli::agent_reply(socket, &line, STATUS_WAIT);
        let minted = mint.map(|thread| {
            thread.join().unwrap_or_else(|_| {
                Err(crate::github_cli::refused("vm.agent_bad_answer", "the token ask ended early"))
            })
        });
        (status, minted)
    });
    let state = from_answers(status, repo.zip(minted), now());
    if let Err(e) = write(home, &state) {
        eprintln!("cmux github check: {} not written: {e}", path(home).display());
    }
    state
}

/// After `credential get` answered git's `input` (`minted`: with a token): a state that said
/// GitHub was not connected is marked connected ([`after_mint`]).
pub fn after_credential(input: &str, minted: bool) {
    let Some(home) = home().filter(|_| minted) else { return };
    let Some(state) = read(&home) else { return };
    let desc = crate::github_cli::parse_credential_input(input);
    let path = desc.get("path").and_then(Value::as_str);
    let Some(repo) = path.and_then(crate::github_cli::repo_from) else { return };
    if let Some(fixed) = after_mint(&state, &repo, now()) {
        let _ = write(&home, &fixed);
    }
}

/// `cmux github check [OWNER/NAME]`: one line on stdout, the agents' note when there is one.
/// Exit 0 whatever the team's connection: the machine is usable without GitHub.
pub fn command(args: &[String]) -> u8 {
    let repo = match args {
        [] => None,
        [repo] if valid_repo(repo) => Some(repo.as_str()),
        _ => return crate::github_cli::usage("check takes one OWNER/NAME at most"),
    };
    let Some(home) = home() else { return crate::github_cli::usage("check needs HOME") };
    let state = check(Path::new(crate::cloud::wire::AGENT_SOCKET), &home, repo);
    match note(&state) {
        Some(note) => println!("cmux github check: {note}"),
        None => {
            let login = state.login.as_deref().map(|l| format!(" as {l}")).unwrap_or_default();
            let access = state.repo_access.as_deref().unwrap_or("unknown");
            let repo =
                state.repo.as_deref().map(|r| format!("; {r}: {access}")).unwrap_or_default();
            println!("cmux github check: {:?}{login}{repo}", state.connection);
        }
    }
    0
}

fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from)
}

/// Unix seconds now.
pub fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

#[cfg(test)]
#[path = "github_machine_state_tests.rs"]
mod tests;
