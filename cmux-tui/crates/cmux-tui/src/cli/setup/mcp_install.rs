//! `cmux mcp status | install | uninstall | verify`: put cmux's MCP server (`cmux mcp serve`)
//! into the coding agents a person runs in a plain terminal (Claude Code, Codex, OpenCode, Gemini
//! CLI, Cursor, Qwen Code), show exactly what that changes first, take it back out, and check
//! that it connects. Settings > Agents > "Use cmux in your terminal agents" runs these same
//! commands (`SettingsTerminalAgentsMcp`), so the card and a terminal do one thing.
//!
//! Agents cmux starts already get the server through their launch (`setup/mcp.rs`); this is for
//! the agents it does not start. Nothing here writes on its own: only `install` and `uninstall`
//! write, each when a person runs it (in a terminal, or with a click in Settings after the card
//! showed the diff `install --dry-run` printed).
//!
//! What it writes is the very entry `cmux setup mcp`'s manual line adds (`{command: <this cmux>,
//! args: ["mcp", "serve"]}`, named `cmux`, no env), so that report takes it for the person's
//! own, never for a leftover. Each agent's user config, in its own format:
//!
//! - Claude Code: `claude mcp add-json --scope user` (Claude Code rewrites `~/.claude.json`
//!   itself, so cmux never writes that file).
//! - Codex: `[mcp_servers.cmux]` in `$CODEX_HOME/config.toml`, under the Codex config lock.
//! - OpenCode: `mcp.cmux` (`type: local`, `command` one array) in `~/.config/opencode/opencode.json`.
//! - Gemini CLI, Qwen Code and Cursor (its CLI `cursor-agent` and the editor share the file):
//!   `mcpServers.cmux` in `~/.gemini/settings.json`, `~/.qwen/settings.json`, `~/.cursor/mcp.json`.
//!
//! Every file edit goes through acpmux's config editors (`desktop_link_write.rs`: another
//! writer's text is never lost), and the file as it was is kept beside it as
//! `<file>.cmux-backup`. An entry named `cmux` is replaced or removed only when it runs cmux's
//! server ([`super::cmux_serve`]) with nothing cmux could not put back, or is the guest entry
//! `cmux acp desktop link` wrote; any other is left alone and named.

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use acpmux::desktop_link::GUEST_ENV as LINK_GUEST_ENV;
use acpmux::desktop_link::write::server::{self as desktop_link, ServerFile};
use serde_json::{Value, json};

use super::super::agents_doctor::on_path;
use super::super::fix_command::quote_arg;
use crate::cli::{GlobalArgs, OutputMode};

#[path = "mcp_install_verify.rs"]
mod verify;

/// The server's name in every agent's config: the tools show as `mcp__cmux__…`.
const NAME: &str = "cmux";
/// What the entry runs after the cmux binary.
const SERVE: [&str; 2] = ["mcp", "serve"];
/// The suffix of the copy kept of a file before cmux changes it.
const BACKUP_SUFFIX: &str = ".cmux-backup";
/// The env key of the guest entry `cmux acp desktop link` writes (acpmux `desktop_link.rs`).
const GUEST_ENV: &str = LINK_GUEST_ENV;
/// The longest a `claude mcp` call may take.
const CLI_TIMEOUT: Duration = Duration::from_secs(30);

const USAGE: &str = "usage: cmux mcp status | install [AGENT ...] [--dry-run] [--yes] | uninstall [AGENT ...] [--dry-run] | verify AGENT
  status     Which terminal agents are on this Mac and which have cmux's MCP server
  install    Add cmux's MCP server (cmux mcp serve) to each agent's own config; no AGENT: every
             agent found. Shows the change first and asks (--yes: do not ask; --dry-run: only show)
  uninstall  Remove the entry install wrote (and only an entry that runs cmux's server)
  verify     Start the server exactly as AGENT's config holds it, list its tools, and check it
             reaches the running cmux app
AGENT: claude-code, codex, opencode, gemini, cursor, qwen";

/// A coding agent a person may run in a terminal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::cli) enum Agent {
    ClaudeCode,
    Codex,
    OpenCode,
    Gemini,
    Cursor,
    Qwen,
}

impl Agent {
    pub(in crate::cli) const ALL: [Agent; 6] = [
        Agent::ClaudeCode,
        Agent::Codex,
        Agent::OpenCode,
        Agent::Gemini,
        Agent::Cursor,
        Agent::Qwen,
    ];

    pub(in crate::cli) fn id(self) -> &'static str {
        match self {
            Agent::ClaudeCode => "claude-code",
            Agent::Codex => "codex",
            Agent::OpenCode => "opencode",
            Agent::Gemini => "gemini",
            Agent::Cursor => "cursor",
            Agent::Qwen => "qwen",
        }
    }

    /// The product's own name, never translated.
    fn name(self) -> &'static str {
        match self {
            Agent::ClaudeCode => "Claude Code",
            Agent::Codex => "Codex",
            Agent::OpenCode => "OpenCode",
            Agent::Gemini => "Gemini CLI",
            Agent::Cursor => "Cursor",
            Agent::Qwen => "Qwen Code",
        }
    }

    /// Its terminal command.
    fn binary(self) -> &'static str {
        match self {
            Agent::ClaudeCode => "claude",
            Agent::Codex => "codex",
            Agent::OpenCode => "opencode",
            Agent::Gemini => "gemini",
            Agent::Cursor => "cursor-agent",
            Agent::Qwen => "qwen",
        }
    }

    pub(in crate::cli) fn parse(id: &str) -> Option<Agent> {
        let id = id.trim().to_ascii_lowercase();
        let id = match id.as_str() {
            "claude" => "claude-code",
            "cursor-agent" => "cursor",
            "gemini-cli" => "gemini",
            other => other,
        };
        Agent::ALL.into_iter().find(|agent| agent.id() == id)
    }

    fn file(self) -> ServerFile {
        match self {
            Agent::Codex => ServerFile::Toml,
            Agent::OpenCode => ServerFile::Json("mcp"),
            _ => ServerFile::Json("mcpServers"),
        }
    }

    /// When a change reaches the agent.
    fn takes_effect(self) -> &'static str {
        match self {
            Agent::ClaudeCode => "New Claude Code sessions have it; run /mcp in one to see it.",
            Agent::Codex => "New Codex sessions have it; restart the Codex app if it is open.",
            Agent::OpenCode => "New OpenCode sessions have it.",
            Agent::Gemini => "New Gemini CLI sessions have it; /mcp lists it.",
            Agent::Cursor => "New Cursor agent sessions have it; the editor picks it up too.",
            Agent::Qwen => "New Qwen Code sessions have it.",
        }
    }
}

/// Where the agents keep their config, the PATH they are found on, and the cmux the entry runs.
/// [`Env::current`] for this process; tests build one over a scratch home.
#[derive(Clone, Debug)]
pub(in crate::cli) struct Env {
    pub home: PathBuf,
    pub path: Option<std::ffi::OsString>,
    pub claude_config_dir: Option<PathBuf>,
    pub codex_home: Option<PathBuf>,
    pub xdg_config_home: Option<PathBuf>,
    pub gemini_home: Option<PathBuf>,
    /// This cmux binary, links followed: the entry's command.
    pub cli: String,
}

impl Env {
    pub(in crate::cli) fn current() -> Result<Env, String> {
        let var = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
        let home = var("HOME").ok_or("no home folder (HOME is not set)")?;
        let cli = std::env::current_exe()
            .map(|exe| exe.canonicalize().unwrap_or(exe).to_string_lossy().into_owned())
            .map_err(|error| format!("no path to this cmux: {error}"))?;
        Ok(Env {
            home,
            path: std::env::var_os("PATH"),
            claude_config_dir: var("CLAUDE_CONFIG_DIR"),
            codex_home: var("CODEX_HOME"),
            xdg_config_home: var("XDG_CONFIG_HOME"),
            gemini_home: var("GEMINI_CLI_HOME"),
            cli,
        })
    }

    pub(in crate::cli) fn config(&self, agent: Agent) -> PathBuf {
        match agent {
            Agent::ClaudeCode => {
                self.claude_config_dir.as_ref().unwrap_or(&self.home).join(".claude.json")
            }
            Agent::Codex => self
                .codex_home
                .clone()
                .unwrap_or_else(|| self.home.join(".codex"))
                .join("config.toml"),
            Agent::OpenCode => self
                .xdg_config_home
                .clone()
                .unwrap_or_else(|| self.home.join(".config"))
                .join("opencode/opencode.json"),
            Agent::Gemini => {
                self.gemini_home.as_ref().unwrap_or(&self.home).join(".gemini/settings.json")
            }
            Agent::Cursor => self.home.join(".cursor/mcp.json"),
            Agent::Qwen => self.home.join(".qwen/settings.json"),
        }
    }

    fn cli_of(&self, agent: Agent) -> Option<PathBuf> {
        on_path(self.path.as_deref(), agent.binary())
    }

    /// On this Mac: its command is on PATH, or its config (Claude Code: the file; the others: the
    /// folder) is there.
    fn installed(&self, agent: Agent, cli: Option<&Path>) -> bool {
        if cli.is_some() {
            return true;
        }
        let config = self.config(agent);
        match agent {
            Agent::ClaudeCode => config.is_file() || self.home.join(".claude").is_dir(),
            _ => config.parent().is_some_and(Path::is_dir),
        }
    }

    /// `path` with the home folder as `~`, for display.
    fn shown(&self, path: &Path) -> String {
        match path.strip_prefix(&self.home) {
            Ok(rest) => format!("~/{}", rest.display()),
            Err(_) => path.display().to_string(),
        }
    }

    /// The entry as `agent`'s config spells it.
    pub(in crate::cli) fn native_entry(&self, agent: Agent) -> Value {
        match agent {
            Agent::ClaudeCode => json!({"type": "stdio", "command": self.cli, "args": SERVE}),
            Agent::OpenCode => json!({
                "type": "local",
                "command": [self.cli.as_str(), SERVE[0], SERVE[1]],
                "enabled": true,
            }),
            _ => json!({"command": self.cli, "args": SERVE}),
        }
    }

    /// The one terminal line that does the same install by hand.
    fn manual(&self, agent: Agent) -> String {
        let cli = quote_arg(&self.cli);
        match agent {
            Agent::ClaudeCode => format!("claude mcp add --scope user {NAME} -- {cli} mcp serve"),
            Agent::Codex => format!("codex mcp add {NAME} -- {cli} mcp serve"),
            Agent::Gemini => format!("gemini mcp add --scope user {NAME} {cli} mcp serve"),
            Agent::Qwen => format!("qwen mcp add --scope user {NAME} {cli} mcp serve"),
            Agent::OpenCode | Agent::Cursor => format!("cmux mcp install {}", agent.id()),
        }
    }
}

/// An agent's entry as found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::cli) enum State {
    NotInstalled,
    Absent,
    Connected,
    /// cmux's entry for another cmux binary, or the older guest entry: install replaces it.
    Outdated,
    /// An entry named `cmux` cmux will not touch.
    Foreign,
    Unreadable,
}

impl State {
    fn id(self) -> &'static str {
        match self {
            State::NotInstalled => "notInstalled",
            State::Absent => "absent",
            State::Connected => "connected",
            State::Outdated => "outdated",
            State::Foreign => "foreign",
            State::Unreadable => "unreadable",
        }
    }

    /// Whether cmux may replace or remove the entry.
    fn ours(self) -> bool {
        matches!(self, State::Connected | State::Outdated)
    }
}

/// An entry as `{command, args, env}`, whatever the agent's format (OpenCode's one `command`
/// array and `environment`).
pub(in crate::cli) fn canonical(agent: Agent, entry: &Value) -> Value {
    if agent == Agent::OpenCode
        && let Some(line) = entry.get("command").and_then(Value::as_array)
    {
        let mut value = json!({
            "command": line.first().cloned().unwrap_or(Value::Null),
            "args": line.get(1..).unwrap_or_default(),
        });
        if let Some(env) = entry.get("environment") {
            value["env"] = env.clone();
        }
        return value;
    }
    entry.clone()
}

/// cmux's own `env` keys an entry of its may carry, none of them a secret (as `setup/mcp.rs`
/// `RESTORABLE_ENV`): any other key may hold one, so its entry is never cmux's to replace.
const RESTORABLE_ENV: [&str; 4] =
    ["CMUX_NEXT_CONFIG_FILE", "CMUX_TAG", "CMUX_BUNDLE_ID", "CMUX_TUI_SOCKET"];
/// The env keys of the guest entry `cmux acp desktop link` writes.
const GUEST_KEYS: [&str; 2] = [GUEST_ENV, "ACPMUX_HOME"];

/// The keys an entry of cmux's has in `agent`'s config: what install writes again. Any other
/// (Codex `enabled_tools` or `startup_timeout_sec`, Gemini `trust`, a `cwd`) is the person's
/// setting, and an entry with one is never replaced or removed.
fn known_keys(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::OpenCode => &["type", "command", "environment", "enabled"],
        _ => &["type", "command", "args", "env"],
    }
}

/// What an entry named `cmux` is, for this cmux (`cli`). Cmux's own (`Connected`, `Outdated`)
/// only when it runs cmux's server (or is the guest entry) and holds nothing cmux would drop or
/// could not put back: no other key, no env key but cmux's own, no other argument (a token in
/// one, `--all-tools`), not turned off.
pub(in crate::cli) fn classify(agent: Agent, raw: &Value, cli: &str) -> State {
    let Some(fields) = raw.as_object() else { return State::Foreign };
    if fields.keys().any(|k| !known_keys(agent).contains(&k.as_str()))
        || fields.get("enabled").is_some_and(|on| on != &Value::Bool(true))
        || fields.get("type").is_some_and(|t| t != "stdio" && t != "local")
    {
        return State::Foreign;
    }
    let entry = canonical(agent, raw);
    let env = entry.get("env").and_then(Value::as_object);
    if env.into_iter().flatten().any(|(_, v)| !v.is_string()) {
        return State::Foreign;
    }
    let keys_in =
        |allowed: &[&str]| env.into_iter().flatten().all(|(k, _)| allowed.contains(&k.as_str()));
    if env.is_some_and(|env| env.contains_key(GUEST_ENV)) {
        return if keys_in(&GUEST_KEYS) { State::Outdated } else { State::Foreign };
    }
    let Some(command) = entry.get("command").and_then(Value::as_str) else {
        return State::Foreign;
    };
    let args: Vec<String> = entry
        .get("args")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|a| a.as_str().map(str::to_owned))
        .collect();
    if args != SERVE
        || super::cmux_serve::cmux_serve(command, &args).is_none()
        || !keys_in(&RESTORABLE_ENV)
    {
        return State::Foreign;
    }
    if env.is_none_or(serde_json::Map::is_empty) && same_file(command, cli) {
        State::Connected
    } else {
        State::Outdated
    }
}

fn same_file(command: &str, cli: &str) -> bool {
    let canonical = |path: &str| std::fs::canonicalize(path).ok();
    command == cli || canonical(command).is_some_and(|c| Some(c) == canonical(cli))
}

/// One agent as found, before any change.
struct Found {
    agent: Agent,
    cli: Option<PathBuf>,
    config: PathBuf,
    state: State,
    /// The entry as stored (canonical), when there is one.
    entry: Option<Value>,
    detail: Option<String>,
}

fn find(env: &Env, agent: Agent) -> Found {
    let cli = env.cli_of(agent);
    let config = env.config(agent);
    let mut found = Found { agent, cli, config, state: State::Absent, entry: None, detail: None };
    if !env.installed(agent, found.cli.as_deref()) {
        found.state = State::NotInstalled;
        return found;
    }
    match desktop_link::read_server(&found.config, agent.file(), NAME) {
        Ok(None) => {}
        Ok(Some(entry)) => {
            found.state = classify(agent, &entry, &env.cli);
            if found.state == State::Foreign {
                found.detail = Some(format!(
                    "{} already has an MCP server named {NAME} with settings cmux did not write; it is left alone",
                    env.shown(&found.config)
                ));
            }
            found.entry = Some(canonical(agent, &entry));
        }
        Err(error) => {
            found.state = State::Unreadable;
            found.detail = Some(format!("{error:#}"));
        }
    }
    found
}

fn row(env: &Env, found: &Found) -> Value {
    json!({
        "id": found.agent.id(),
        "name": found.agent.name(),
        "cli": found.cli.as_ref().map(|p| p.display().to_string()),
        "config": env.shown(&found.config),
        "state": found.state.id(),
        "detail": found.detail,
        "command": env.manual(found.agent),
    })
}

/// The unified diff from `before` to `after`, headed by the file's name.
fn diff(file: &str, before: &str, after: &str) -> String {
    let patch = diffy::create_patch(before, after).to_string();
    let body = patch.lines().skip_while(|line| line.starts_with("---") || line.starts_with("+++"));
    let mut out = format!("--- {file}\n+++ {file}\n");
    for line in body {
        out.push_str(line);
        out.push('\n');
    }
    out
}

/// What `install` (entry Some) or `uninstall` (None) would change, as `{file, diff, command}`.
fn preview(env: &Env, found: &Found, entry: Option<&Value>) -> Result<Value, String> {
    let file = env.shown(&found.config);
    if found.agent == Agent::ClaudeCode {
        // Claude Code writes its own file; the change is the one `mcpServers` entry.
        let doc = |entry: Option<&Value>| {
            let servers = entry.map_or_else(|| json!({}), |e| json!({ NAME: e }));
            let mut text =
                serde_json::to_string_pretty(&json!({"mcpServers": servers})).unwrap_or_default();
            text.push('\n');
            text
        };
        let mut lines = Vec::new();
        if found.state.ours() {
            lines.push(format!("claude mcp remove --scope user {NAME}"));
        }
        if let Some(entry) = entry {
            lines.push(format!(
                "claude mcp add-json --scope user {NAME} {}",
                quote_arg(&entry.to_string())
            ));
        }
        return Ok(json!({
            "file": file,
            "diff": diff(&file, &doc(found.entry.as_ref()), &doc(entry)),
            "command": lines.join(" && "),
        }));
    }
    let before = match std::fs::read_to_string(&found.config) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(format!("reading {file}: {e}")),
    };
    let allowed = allow(env, found.agent);
    let after = desktop_link::render_server(
        &found.config,
        found.agent.file(),
        &before,
        NAME,
        entry,
        &allowed,
    )
    .map_err(|error| why(env, found, &error))?;
    Ok(json!({"file": file, "diff": diff(&file, &before, &after), "command": Value::Null}))
}

fn allow(env: &Env, agent: Agent) -> impl Fn(&Value) -> bool + '_ {
    move |entry: &Value| classify(agent, entry, &env.cli).ours()
}

fn why(env: &Env, found: &Found, error: &anyhow::Error) -> String {
    if desktop_link::is_foreign(error) {
        format!(
            "{} has an MCP server named {NAME} that cmux did not write; it was left alone",
            env.shown(&found.config)
        )
    } else {
        format!("{error:#}")
    }
}

/// Keeps the file beside it before cmux first changes it (a later change keeps that copy); the
/// copy's path, or None when there was no file.
fn backup(path: &Path) -> Result<Option<PathBuf>, String> {
    if !path.is_file() {
        return Ok(None);
    }
    let mut copy = path.as_os_str().to_owned();
    copy.push(BACKUP_SUFFIX);
    let copy = PathBuf::from(copy);
    // The first copy stays: the file as it was before cmux first changed it.
    if copy.exists() {
        return Ok(Some(copy));
    }
    std::fs::copy(path, &copy).map_err(|e| format!("keeping a copy as {}: {e}", copy.display()))?;
    Ok(Some(copy))
}

/// Run `install` (`entry` Some) or `uninstall` for one agent: its row, with `changed`, `preview`
/// and `backup`, and the refusal when it did not happen.
fn change(env: &Env, agent: Agent, install: bool, dry_run: bool) -> (Value, Option<String>) {
    let found = find(env, agent);
    let entry = install.then(|| env.native_entry(agent));
    let mut out = row(env, &found);
    out["changed"] = json!(false);
    let refuse = |out: Value, why: String| (out, Some(format!("{}: {why}", agent.id())));
    match found.state {
        State::NotInstalled => return refuse(out, format!("{} is not on this Mac", agent.name())),
        State::Foreign | State::Unreadable => {
            let why = found.detail.clone().unwrap_or_default();
            return refuse(out, why);
        }
        State::Connected if install => {
            out["detail"] = json!("Already connected.");
            return (out, None);
        }
        State::Absent if !install => return (out, None),
        _ => {}
    }
    let shown = match preview(env, &found, entry.as_ref()) {
        Ok(shown) => shown,
        Err(why) => return refuse(out, why),
    };
    out["preview"] = shown.clone();
    if dry_run {
        return (out, None);
    }
    let written = if agent == Agent::ClaudeCode {
        claude_write(env, &found, entry.as_ref())
    } else {
        backup(&found.config).and_then(|copy| {
            desktop_link::edit_server(
                &found.config,
                agent.file(),
                NAME,
                entry.as_ref(),
                &allow(env, agent),
            )
            .map(|()| copy)
            .map_err(|error| why(env, &found, &error))
        })
    };
    match written {
        Ok(copy) => {
            let after = find(env, agent);
            let mut out = row(env, &after);
            out["changed"] = json!(true);
            out["preview"] = shown;
            out["backup"] = json!(copy.map(|c| env.shown(&c)));
            out["detail"] = json!(agent.takes_effect());
            (out, None)
        }
        Err(why) => refuse(out, why),
    }
}

/// Claude Code's own CLI, which writes `~/.claude.json`: the old entry of ours out, the new in.
/// The entry is read again just before (one that is no longer cmux's is left alone), the file is
/// kept as `.cmux-backup` first, and an add that fails after the remove puts the old entry back.
fn claude_write(
    env: &Env,
    found: &Found,
    entry: Option<&Value>,
) -> Result<Option<PathBuf>, String> {
    let Some(claude) = &found.cli else {
        return Err(format!(
            "the claude command is not on PATH; run it yourself: {}",
            env.manual(Agent::ClaudeCode)
        ));
    };
    let now = find(env, Agent::ClaudeCode);
    if now.state == State::Foreign || now.state == State::Unreadable {
        return Err(now.detail.unwrap_or_else(|| "the entry changed; it was left alone".into()));
    }
    let copy = backup(&found.config)?;
    let old = now.entry.filter(|_| now.state.ours());
    if old.is_some() {
        run_bounded(claude, &["mcp", "remove", "--scope", "user", NAME])?;
    }
    if let Some(entry) = entry
        && let Err(why) =
            run_bounded(claude, &["mcp", "add-json", "--scope", "user", NAME, &entry.to_string()])
    {
        let back = old.map(|old| {
            run_bounded(claude, &["mcp", "add-json", "--scope", "user", NAME, &old.to_string()])
        });
        return Err(match back {
            Some(Err(lost)) => format!("{why}; putting the old entry back failed too: {lost}"),
            Some(Ok(())) => format!("{why}; the old entry was put back"),
            None => why,
        });
    }
    Ok(copy)
}

/// Runs `program` with `args` within [`CLI_TIMEOUT`] (`cmux_process`: at the bound its process
/// group is ended); its stderr's last line is the error.
fn run_bounded(program: &Path, args: &[&str]) -> Result<(), String> {
    let line = std::iter::once(program.display().to_string())
        .chain(args.iter().map(|a| quote_arg(a)))
        .collect::<Vec<_>>()
        .join(" ");
    let out = cmux_process::Command::new(program)
        .args(args)
        .output_within(CLI_TIMEOUT)
        .map_err(|error| format!("`{line}`: {error}"))?;
    if out.status.success() {
        return Ok(());
    }
    let text = String::from_utf8_lossy(&out.stderr);
    let last = text.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim().to_owned();
    Err(format!("`{line}` failed ({}): {last}", out.status))
}

/// The report of `status`.
pub(in crate::cli) fn status(env: &Env) -> Value {
    let agents: Vec<Value> = Agent::ALL.iter().map(|a| row(env, &find(env, *a))).collect();
    json!({"server": server(env), "agents": agents, "errors": []})
}

fn server(env: &Env) -> Value {
    json!({"command": env.cli, "args": SERVE})
}

/// The agents a write acts on: the ones named, or (none named) every one on this Mac whose
/// entry the write would change.
fn targets(env: &Env, named: &[Agent], install: bool) -> Vec<Agent> {
    if !named.is_empty() {
        return named.to_vec();
    }
    Agent::ALL
        .into_iter()
        .filter(|agent| {
            let state = find(env, *agent).state;
            if install { matches!(state, State::Absent | State::Outdated) } else { state.ours() }
        })
        .collect()
}

/// The report of `install` or `uninstall`.
pub(in crate::cli) fn write(env: &Env, named: &[Agent], install: bool, dry_run: bool) -> Value {
    let mut agents = Vec::new();
    let mut errors = Vec::new();
    for agent in targets(env, named, install) {
        let (row, error) = change(env, agent, install, dry_run);
        agents.push(row);
        errors.extend(error);
    }
    json!({"server": server(env), "agents": agents, "errors": errors, "dryRun": dry_run})
}

// MARK: The command

struct Request {
    verb: String,
    agents: Vec<Agent>,
    dry_run: bool,
    yes: bool,
}

fn parse(args: &[String]) -> Result<Request, String> {
    let (verb, rest) = args.split_first().ok_or_else(|| "give a verb".to_owned())?;
    let mut request =
        Request { verb: verb.clone(), agents: Vec::new(), dry_run: false, yes: false };
    for arg in rest {
        match arg.as_str() {
            "--dry-run" => request.dry_run = true,
            "--yes" | "-y" => request.yes = true,
            flag if flag.starts_with('-') => return Err(format!("unknown option {flag}")),
            id => {
                let agent = Agent::parse(id).ok_or_else(|| {
                    format!("no agent {id}: one of {}", Agent::ALL.map(Agent::id).join(", "))
                })?;
                if !request.agents.contains(&agent) {
                    request.agents.push(agent);
                }
            }
        }
    }
    Ok(request)
}

/// `cmux mcp …`: these commands, else `serve` and `tools` (`fallback`, cli/mcp.rs).
pub(in crate::cli) fn run_or(
    global: GlobalArgs,
    args: &[String],
    fallback: impl FnOnce(GlobalArgs, &[String]) -> i32,
) -> i32 {
    if owns(args) { run(&global, args) } else { fallback(global, args) }
}

/// Whether `args` (after `mcp`) is one of these commands.
fn owns(args: &[String]) -> bool {
    args.first()
        .is_some_and(|verb| matches!(verb.as_str(), "status" | "install" | "uninstall" | "verify"))
}

/// `cmux [global options] mcp status|install|uninstall|verify …`.
fn run(global: &GlobalArgs, args: &[String]) -> i32 {
    let json_out = matches!(global.output, OutputMode::Json | OutputMode::JsonLines);
    if args.iter().any(|a| matches!(a.as_str(), "-h" | "--help")) {
        println!("{USAGE}");
        return 0;
    }
    let request = match parse(args) {
        Ok(request) => request,
        Err(why) => {
            eprintln!("cmux: mcp: {why}\n{USAGE}");
            return 2;
        }
    };
    let env = match Env::current() {
        Ok(env) => env,
        Err(why) => {
            eprintln!("cmux: mcp: {why}");
            return 1;
        }
    };
    let report = match request.verb.as_str() {
        "status" => status(&env),
        "verify" => {
            let [agent] = request.agents.as_slice() else {
                eprintln!("cmux: mcp: verify takes one agent\n{USAGE}");
                return 2;
            };
            let report = verify::verify(&env, *agent);
            return finish(global, &report, report["ok"] == json!(true), json_out, human_verify);
        }
        "install" | "uninstall" => {
            let install = request.verb == "install";
            let ask = install && !request.dry_run && !request.yes && !json_out;
            if ask {
                let plan = write(&env, &request.agents, true, true);
                print_human_write(&plan, true);
                if plan["agents"].as_array().is_none_or(Vec::is_empty) {
                    return 0;
                }
                if !confirm() {
                    println!("Nothing changed.");
                    return 1;
                }
            }
            write(&env, &request.agents, install, request.dry_run)
        }
        other => {
            eprintln!("cmux: mcp: unknown command {other}\n{USAGE}");
            return 2;
        }
    };
    let ok = report["errors"].as_array().is_none_or(Vec::is_empty);
    finish(global, &report, ok, json_out, |report| match request.verb.as_str() {
        "status" => print_human_status(report),
        _ => print_human_write(report, request.dry_run),
    })
}

fn finish(
    _global: &GlobalArgs,
    report: &Value,
    ok: bool,
    json_out: bool,
    human: impl Fn(&Value),
) -> i32 {
    if json_out {
        let mut out = std::io::stdout().lock();
        let _ = serde_json::to_writer(&mut out, report);
        let _ = writeln!(out);
    } else {
        human(report);
    }
    if ok { 0 } else { 1 }
}

/// Asks on the terminal; anything but yes (or no terminal) is no.
fn confirm() -> bool {
    use std::io::IsTerminal as _;
    if !std::io::stdin().is_terminal() {
        eprintln!("cmux: mcp: not a terminal; run again with --yes to make these changes");
        return false;
    }
    print!("Make these changes? [y/N] ");
    let _ = std::io::stdout().flush();
    let mut answer = String::new();
    if std::io::stdin().read_line(&mut answer).is_err() {
        return false;
    }
    matches!(answer.trim().to_ascii_lowercase().as_str(), "y" | "yes")
}

fn state_words(state: &str) -> &'static str {
    match state {
        "connected" => "connected",
        "absent" => "not connected",
        "outdated" => "update available",
        "foreign" => "another server named cmux",
        "unreadable" => "config can't be read",
        _ => "not found",
    }
}

fn print_human_status(report: &Value) {
    let agents = report["agents"].as_array().cloned().unwrap_or_default();
    let found: Vec<&Value> = agents.iter().filter(|a| a["state"] != "notInstalled").collect();
    if found.is_empty() {
        println!(
            "No terminal agents found. cmux looks for Claude Code, Codex, OpenCode, Gemini CLI, \
             Cursor and Qwen Code."
        );
        return;
    }
    for agent in &found {
        println!(
            "{:<12} {:<26} {}",
            agent["name"].as_str().unwrap_or_default(),
            state_words(agent["state"].as_str().unwrap_or_default()),
            agent["config"].as_str().unwrap_or_default()
        );
    }
    let missing: Vec<&str> = agents
        .iter()
        .filter(|a| a["state"] == "notInstalled")
        .filter_map(|a| a["name"].as_str())
        .collect();
    if !missing.is_empty() {
        println!("\nNot on this Mac: {}", missing.join(", "));
    }
    if found.iter().any(|a| a["state"] == "absent" || a["state"] == "outdated") {
        println!("\nRun `cmux mcp install` to connect them.");
    }
}

fn print_human_write(report: &Value, dry_run: bool) {
    let agents = report["agents"].as_array().cloned().unwrap_or_default();
    if agents.is_empty() {
        println!("Nothing to change: every agent found already has cmux, or none was found.");
        println!("`cmux mcp status` lists them.");
    }
    for agent in &agents {
        let name = agent["name"].as_str().unwrap_or_default();
        if let Some(shown) = agent.get("preview").filter(|p| p.is_object()) {
            let verb = if dry_run { "would change" } else { "changed" };
            println!("{name} {verb} {}:", shown["file"].as_str().unwrap_or_default());
            for line in shown["diff"].as_str().unwrap_or_default().lines().skip(2) {
                println!("  {line}");
            }
            if let Some(command) = shown["command"].as_str() {
                println!("  (through: {command})");
            }
        }
        if let Some(copy) = agent["backup"].as_str() {
            println!("  The file as it was is kept as {copy}");
        }
        if let Some(detail) = agent["detail"].as_str() {
            println!("  {detail}");
        }
        println!();
    }
    for error in report["errors"].as_array().into_iter().flatten() {
        eprintln!("cmux: mcp: {}", error.as_str().unwrap_or_default());
    }
}

fn human_verify(report: &Value) {
    let name = report["name"].as_str().unwrap_or_default();
    if report["ok"] == json!(true) {
        println!(
            "{name}: connected. cmux's server started, offered {} tools, and reached cmux in {} ms.",
            report["tools"], report["ms"]
        );
    } else {
        println!("{name}: not working: {}", report["error"].as_str().unwrap_or("unknown"));
    }
}

#[cfg(all(test, unix))]
#[path = "mcp_install_tests.rs"]
mod tests;
