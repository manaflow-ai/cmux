//! The MCP servers the person gave Claude Code and Codex, in those agents' own files: listed per
//! agent and scope, and added, removed, turned on and off there, as the agents' own CLIs would.
//!
//! Claude Code (2.1.322, measured 2026-11-19 with `claude mcp list` against these files):
//! - `user`: `mcpServers` of `~/.claude.json`; `local`: `projects.<folder>.mcpServers` there;
//!   `project`: `mcpServers` of `.mcp.json` in the folder or a parent (closest wins a name).
//! - A user or local server is off for one folder while `projects.<folder>.disabledMcpServers`
//!   names it ("Disabled for this project"). A project server is off while
//!   `disabledMcpjsonServers` names it, and waits for approval ("Pending approval") until
//!   `enabledMcpjsonServers` names it or `enableAllProjectMcpServers` is on (both in
//!   `projects.<folder>` of `~/.claude.json` or a settings file).
//! - The same name in several scopes runs once: local over project over user.
//!
//! Codex (0.164.0, measured with `codex mcp list --json`):
//! - `user`: `[mcp_servers.<name>]` of `$CODEX_HOME/config.toml`; `project`: the same in
//!   `.codex/config.toml` of the folder or a parent (closer over farther over user).
//! - `enabled = false` turns one off. A plugin's servers come from the plugin's own `.mcp.json`;
//!   `[plugins."<plugin>".mcp_servers.<name>] enabled` turns one on or off. Which plugins'
//!   servers Codex loads is its own business, so the plugin rows are the ones `codex mcp list
//!   --json` reports that no config file defines.
//!
//! Nothing here returns a secret: env values and header values never leave this module (only
//! their names), arguments that follow a secret-looking flag read `*****`, and a URL loses its
//! password.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::Agent;
use crate::fsio;
use crate::ojson::Json;
use crate::paths::{Paths, project_chain};

/// What a masked value reads.
pub const MASK: &str = "*****";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    /// Every folder (Claude `~/.claude.json` `mcpServers`, Codex `config.toml`).
    User,
    /// Claude only: one folder, private to this person (`projects.<folder>` of `~/.claude.json`).
    Local,
    /// One folder, in the folder (`.mcp.json`, `.codex/config.toml`).
    Project,
    /// Codex only: from an installed plugin.
    Plugin,
}

impl Scope {
    pub fn id(self) -> &'static str {
        match self {
            Scope::User => "user",
            Scope::Local => "local",
            Scope::Project => "project",
            Scope::Plugin => "plugin",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "user" | "global" => Some(Scope::User),
            "local" => Some(Scope::Local),
            "project" => Some(Scope::Project),
            "plugin" => Some(Scope::Plugin),
            _ => None,
        }
    }
}

/// One server as the agent would see it. Never holds a secret.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Server {
    pub agent: &'static str,
    pub name: String,
    pub scope: Scope,
    /// `stdio`, `http` or `sse`.
    pub transport: String,
    pub command: Option<String>,
    /// The arguments, a secret-looking flag's value masked.
    pub args: Vec<String>,
    /// The URL without its password.
    pub url: Option<String>,
    /// Whether the agent starts it (in the listed folder, for Claude's per-folder switches).
    pub enabled: bool,
    /// Claude project servers: `approved`, or `pending` until the person approves it in Claude.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub approval: Option<&'static str>,
    /// The names of the variables it is given (values never shown).
    pub env: Vec<String>,
    /// The names of the headers it sends (values never shown).
    pub headers: Vec<String>,
    /// The file that defines it.
    pub file: String,
    /// The plugin it comes from (Codex `plugin` scope), as `<plugin>@<marketplace>`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plugin: Option<String>,
    /// Another scope's server of the same name runs instead.
    pub shadowed: bool,
    /// Whether cmux can remove it (a plugin's server can only be turned off).
    pub removable: bool,
}

/// One agent's servers for one folder, and what could not be read.
#[derive(Debug, Clone, Default, Serialize)]
pub struct Listing {
    pub servers: Vec<Server>,
    /// Files that are there but could not be read, each with why.
    pub problems: Vec<String>,
}

/// How to list: the folder Claude's per-folder state and the project files are read for, and the
/// Codex CLI to ask about plugin servers (None: no plugin rows).
#[derive(Debug, Clone, Default)]
pub struct Options {
    pub project: Option<PathBuf>,
    pub codex_cli: Option<PathBuf>,
}

pub fn list(paths: &Paths, agent: Agent, options: &Options) -> Listing {
    match agent {
        Agent::Claude => claude::list(paths, options.project.as_deref()),
        Agent::Codex => codex::list(paths, options),
    }
}

/// A server to add.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewServer {
    pub name: String,
    pub transport: Transport,
    /// Variables for a stdio server, or headers for an http/sse one.
    pub env: Vec<(String, String)>,
    pub headers: Vec<(String, String)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Transport {
    Stdio { command: String, args: Vec<String> },
    Http { url: String },
    Sse { url: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Edit {
    Add(NewServer),
    Remove,
    Enable,
    Disable,
}

/// Which server an edit is for: its agent and name, its scope (None: the one the agent runs, or
/// `user` for an add) and the folder (Claude's per-folder switches and the project files).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub agent: Agent,
    pub name: String,
    pub scope: Option<Scope>,
    pub project: Option<PathBuf>,
}

/// What an edit wrote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Outcome {
    pub agent: &'static str,
    pub name: String,
    pub scope: Scope,
    pub file: String,
    /// The copy of the file before the change, when there was a file.
    pub backup: Option<String>,
    /// False when the file already said so.
    pub changed: bool,
}

/// A name either agent accepts: letters, digits, `_` and `-` (Codex refuses anything else).
pub fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

pub fn apply(
    paths: &Paths,
    target: &Target,
    edit: &Edit,
    options: &Options,
) -> Result<Outcome, String> {
    if !valid_name(&target.name) {
        return Err(format!(
            "{:?} is not a server name: use letters, digits, _ and -",
            target.name
        ));
    }
    let project = target.project.as_deref().or(options.project.as_deref());
    let scope = match (edit, target.scope) {
        (_, Some(scope)) => scope,
        (Edit::Add(_), None) => Scope::User,
        (_, None) => {
            let listing = list(
                paths,
                target.agent,
                &Options { project: project.map(Path::to_path_buf), ..options.clone() },
            );
            listing
                .servers
                .iter()
                .find(|s| s.name == target.name && !s.shadowed)
                .map(|s| s.scope)
                .ok_or_else(|| {
                format!("{} has no MCP server named {}", target.agent.id(), target.name)
            })?
        }
    };
    match (target.agent, scope) {
        (Agent::Claude, Scope::Plugin) => {
            Err("Claude Code plugin servers are not edited here".into())
        }
        (Agent::Codex, Scope::Local) => Err("Codex has no local scope: use user or project".into()),
        (Agent::Claude, _) => claude::apply(paths, &target.name, scope, project, edit),
        (Agent::Codex, _) => codex::apply(paths, &target.name, scope, project, edit, options),
    }
}

/// Masks the value after a flag that names a secret (`--api-key X`, `--token=X`) and the value
/// of a `NAME=value` argument whose name does.
pub fn mask_args(args: &[String]) -> Vec<String> {
    mask_arg_iter(args.iter().map(String::as_str), args.len())
}

fn mask_arg_iter<'a>(args: impl Iterator<Item = &'a str>, cap: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(cap);
    let mut mask_next = false;
    for arg in args {
        if mask_next {
            out.push(MASK.to_owned());
            mask_next = false;
            continue;
        }
        if let Some((key, _)) = arg.split_once('=')
            && secret_name(key)
        {
            let mut s = String::with_capacity(key.len().saturating_add(1 + MASK.len()));
            s.push_str(key);
            s.push('=');
            s.push_str(MASK);
            out.push(s);
            continue;
        }
        if arg.starts_with('-') && secret_name(arg) {
            mask_next = true;
        }
        out.push(arg.to_owned());
    }
    out
}

#[inline]
fn starts_with_ignore_ascii_case(hay: &[u8], needle: &[u8]) -> bool {
    hay.get(..needle.len()).is_some_and(|prefix| prefix.eq_ignore_ascii_case(needle))
}

fn secret_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.len() < 4 {
        return false;
    }
    for (i, &b) in bytes.iter().enumerate() {
        let tail = bytes.get(i..).unwrap_or_default();
        let matched = match b.to_ascii_lowercase() {
            b't' => starts_with_ignore_ascii_case(tail, b"token"),
            b's' => starts_with_ignore_ascii_case(tail, b"secret"),
            b'p' => {
                starts_with_ignore_ascii_case(tail, b"password")
                    || starts_with_ignore_ascii_case(tail, b"passwd")
                    || starts_with_ignore_ascii_case(tail, b"private-key")
            }
            b'a' => {
                starts_with_ignore_ascii_case(tail, b"auth")
                    || starts_with_ignore_ascii_case(tail, b"api-key")
                    || starts_with_ignore_ascii_case(tail, b"api_key")
                    || starts_with_ignore_ascii_case(tail, b"apikey")
            }
            b'b' => starts_with_ignore_ascii_case(tail, b"bearer"),
            b'c' => starts_with_ignore_ascii_case(tail, b"credential"),
            _ => false,
        };
        if matched {
            return true;
        }
    }
    false
}

/// The URL without its password (`https://user:pw@host` → `https://user:*****@host`) and without
/// query values that look secret.
pub fn mask_url(url: &str) -> String {
    let authority_split = url.split_once("://").and_then(|(scheme, rest)| {
        let (authority, tail) = match rest.find(['/', '?', '#']) {
            Some(end) => (rest.get(..end).unwrap_or(rest), rest.get(end..).unwrap_or("")),
            None => (rest, ""),
        };
        authority.rsplit_once('@').map(|(userinfo, host)| (scheme, userinfo, host, tail))
    });

    let query_tail = authority_split.map_or(url, |(_, _, _, tail)| tail);
    let has_secret_query = query_tail.split_once('?').is_some_and(|(_, query)| {
        query.split('&').any(|pair| {
            pair.split_once('=')
                .is_some_and(|(key, _)| secret_name(key) || key.eq_ignore_ascii_case("key"))
        })
    });

    if authority_split.is_none() && !has_secret_query {
        return url.to_owned();
    }

    let mut out = String::with_capacity(url.len().saturating_add(16));
    let remaining = if let Some((scheme, userinfo, host, tail)) = authority_split {
        out.push_str(scheme);
        out.push_str("://");
        match userinfo.split_once(':') {
            Some((user, _)) => {
                out.push_str(user);
                out.push(':');
                out.push_str(MASK);
            }
            None => out.push_str(MASK),
        }
        out.push('@');
        out.push_str(host);
        tail
    } else {
        url
    };

    if has_secret_query && let Some((head, query)) = remaining.split_once('?') {
        out.push_str(head);
        out.push('?');
        for (idx, pair) in query.split('&').enumerate() {
            if idx > 0 {
                out.push('&');
            }
            match pair.split_once('=') {
                Some((key, _)) if secret_name(key) || key.eq_ignore_ascii_case("key") => {
                    out.push_str(key);
                    out.push('=');
                    out.push_str(MASK);
                }
                _ => out.push_str(pair),
            }
        }
    } else {
        out.push_str(remaining);
    }
    out
}

/// Marks every server but the one that runs, for each name: the first scope in `order` wins.
fn mark_shadowed(servers: &mut [Server], order: &[Scope]) {
    if servers.len() <= 1 {
        if let Some(first) = servers.first_mut() {
            first.shadowed = false;
        }
        return;
    }
    let rank = |scope: Scope| order.iter().position(|s| *s == scope).unwrap_or(order.len());
    // Per name: the index of the server that runs and its scope's rank.
    let mut winners = vec![false; servers.len()];
    {
        let mut winner: std::collections::HashMap<&str, (usize, usize)> =
            std::collections::HashMap::with_capacity(servers.len());
        for (index, server) in servers.iter().enumerate() {
            let server_rank = rank(server.scope);
            match winner.get(server.name.as_str()) {
                Some(&(_, best_rank)) if best_rank <= server_rank => {}
                _ => {
                    winner.insert(server.name.as_str(), (index, server_rank));
                }
            }
        }
        for &(best, _) in winner.values() {
            if let Some(slot) = winners.get_mut(best) {
                *slot = true;
            }
        }
    }
    for (server, is_winner) in servers.iter_mut().zip(winners) {
        server.shadowed = !is_winner;
    }
}

mod claude;
mod codex;
mod switches;

fn outcome(agent: Agent, name: &str, scope: Scope, file: &Path, changed: bool) -> Outcome {
    let backup = fsio::backup_path(file);
    Outcome {
        agent: agent.id(),
        name: name.to_owned(),
        scope,
        file: file.display().to_string(),
        backup: (changed && backup.exists()).then(|| backup.display().to_string()),
        changed,
    }
}

/// Where the Codex CLI is: `$CMUX_CODEX_CLI`, else `codex` on `PATH` or in the usual install
/// folders (an app started from the Dock has a short `PATH`).
pub fn find_codex_cli(env: &BTreeMap<String, String>) -> Option<PathBuf> {
    if let Some(path) = env.get("CMUX_CODEX_CLI").filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(path));
    }
    let home = env.get("HOME").map(PathBuf::from);
    let mut dirs: Vec<PathBuf> =
        env.get("PATH").map(|p| std::env::split_paths(p).collect()).unwrap_or_default();
    dirs.extend(["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from));
    if let Some(home) = &home {
        dirs.push(home.join(".local/bin"));
        dirs.push(home.join(".bun/bin"));
        dirs.push(home.join(".npm-global/bin"));
        dirs.push(home.join(".cargo/bin"));
    }
    dirs.into_iter().map(|dir| dir.join("codex")).find(|file| is_executable(file))
}

fn is_executable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

#[cfg(test)]
mod tests;
