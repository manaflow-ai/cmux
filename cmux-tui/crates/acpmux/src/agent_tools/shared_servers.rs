//! Which of the person's own stdio MCP servers a chat reaches through the daemon's pool
//! (`mcp_pool.rs`) instead of starting its own copy.
//!
//! Only servers the person names share: the setting `agents.mcpServers.share` (`true` or `"*"`
//! for every one, or a list of names) or the profile's or daemon's `ACPMUX_MCP_SHARE` (`*`, or
//! names with commas; `0` for none). Default: none, every server runs as before. A server that
//! keeps state per client (a working folder it is told, a login per chat) is better left out.
//!
//! The entry each harness would start is read from its own config, with its own precedence:
//! Claude Code's local scope (`projects.<dir>.mcpServers` of `.claude.json`), then the project's
//! `.mcp.json` from the chat's folder up (only the servers Claude would start,
//! `project_mcp::started`), then the user scope (`mcpServers` of `.claude.json`); Codex's
//! `[mcp_servers.<name>]` of `$CODEX_HOME/config.toml`, enabled. The chat gets an entry of the
//! same name that runs `acpmux mcp-shim`: Claude Code's `--mcp-config` entry replaces the one of
//! its own config, and Codex merges the ACP entry's `command` and `args` into the person's.
//! Nothing is removed or turned off: a server this cannot share exactly as the harness would
//! start it (another type than stdio, a `${VAR}` the harness expands, a name a managed policy
//! decides, a disabled one) is left to the harness, and so is every server of a chat whose
//! daemon has no pool.
//!
//! With the tool hub on (`mcp_pool::hub`, setting `agents.mcpServers.hub` or `ACPMUX_MCP_HUB=1`)
//! the entry is an HTTP one at the daemon's gateway instead of a shim, so a chat holds no
//! process per server, and every server shares unless the share setting names fewer. Servers
//! in `agents.mcpServers.perCall` run each call in a process of their own with the chat's env
//! and folder; those in `agents.mcpServers.anyFolder` share one server across folders.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde_json::{Map, Value, json};

use super::project_mcp;
use crate::mcp_pool::Spec;

/// The setting naming the person's servers that share.
pub const SHARE_SETTING: &str = "agents.mcpServers.share";
/// The env naming them, over the setting: `*`, names with commas, or `0`.
pub const SHARE_ENV: &str = "ACPMUX_MCP_SHARE";

/// Which servers share.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Share {
    None,
    All,
    Names(BTreeSet<String>),
}

impl Share {
    pub(crate) fn takes(&self, name: &str) -> bool {
        match self {
            Share::None => false,
            Share::All => true,
            Share::Names(names) => names.contains(name),
        }
    }

    fn from_list(text: &str) -> Self {
        let text = text.trim();
        match text {
            "" | "0" | "false" => Share::None,
            "*" | "1" | "true" => Share::All,
            _ => Share::Names(
                text.split(',')
                    .map(str::trim)
                    .filter(|n| !n.is_empty())
                    .map(str::to_owned)
                    .collect(),
            ),
        }
    }

    /// The profile's env, else the daemon's, else the settings `text`.
    pub fn of(env: &BTreeMap<String, String>, settings: Option<&str>) -> Self {
        Share::named(env, settings, SHARE_ENV, SHARE_SETTING).unwrap_or(Share::None)
    }

    /// Which servers share for a chat: [`Share::of`], or every one under the tool hub when
    /// neither the env nor the setting names any.
    pub fn for_chat(env: &BTreeMap<String, String>, settings: Option<&str>, hub: bool) -> Self {
        let named = Share::named(env, settings, SHARE_ENV, SHARE_SETTING);
        named.unwrap_or(if hub { Share::All } else { Share::None })
    }

    /// The list `env_name` (profile env, then the daemon's) or `setting` names; `None` when
    /// neither is set.
    pub fn named(
        env: &BTreeMap<String, String>,
        settings: Option<&str>,
        env_name: &str,
        setting: &str,
    ) -> Option<Self> {
        if let Some(v) = env.get(env_name).cloned().or_else(|| std::env::var(env_name).ok()) {
            return Some(Share::from_list(&v));
        }
        let value = settings
            .and_then(crate::user_settings::document)
            .and_then(|doc| crate::user_settings::value(&doc, setting))?;
        Some(match value {
            Value::Bool(true) => Share::All,
            Value::String(s) => Share::from_list(&s),
            Value::Array(names) => {
                Share::Names(names.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            }
            _ => Share::None,
        })
    }
}

fn expands(text: &str) -> bool {
    text.contains("${")
}

/// The pool spec of a stdio entry `server` (`{command, args, env}` as JSON) the harness would
/// start in `cwd`, or `None` when it is not one this can start the same way.
fn spec_of(
    command: &str,
    args: &[String],
    env: Option<&Map<String, Value>>,
    cwd: &Path,
    profile_env: &BTreeMap<String, String>,
) -> Option<Spec> {
    if expands(command) || args.iter().any(|a| expands(a)) {
        return None;
    }
    let mut spec_env = BTreeMap::new();
    for (k, v) in env.into_iter().flatten() {
        let v = v.as_str()?;
        if expands(v) {
            return None;
        }
        spec_env.insert(k.clone(), v.to_owned());
    }
    // The harness finds a bare command on its own `PATH`: the server does too.
    if let Some(path) = profile_env.get("PATH").filter(|_| !spec_env.contains_key("PATH")) {
        spec_env.insert("PATH".to_owned(), path.clone());
    }
    Some(Spec {
        command: command.to_owned(),
        args: args.to_vec(),
        env: spec_env,
        cwd: Some(cwd.to_path_buf()),
    })
}

/// How a chat reaches its shared servers: the tool hub's gateway (`Some`), or a shim each.
struct Route {
    /// The gateway and the chat's session, under the tool hub.
    hub: Option<(std::sync::Arc<crate::mcp_gateway::Gateway>, String)>,
    per_call: Share,
    any_folder: Share,
}

impl Route {
    fn of(env: &BTreeMap<String, String>, settings: Option<&str>, session: &str) -> (Share, Self) {
        use crate::mcp_pool::hub;
        let gateway = crate::mcp_gateway::active().filter(|_| hub::on(env, settings));
        let share = Share::for_chat(env, settings, gateway.is_some());
        let named = |env_name, setting| {
            Share::named(env, settings, env_name, setting).unwrap_or(Share::None)
        };
        let route = Route {
            per_call: named(hub::PER_CALL_ENV, hub::PER_CALL_SETTING),
            any_folder: named(hub::ANY_FOLDER_ENV, hub::ANY_FOLDER_SETTING),
            hub: gateway.map(|g| (g, session.to_owned())),
        };
        (share, route)
    }

    /// Server `name`'s launch for the pool: a per-call or any-folder one is keyed without the
    /// chat's folder, so every folder's chat shares it.
    fn spec(&self, name: &str, spec: &Spec) -> Spec {
        let mut spec = spec.clone();
        if self.hub.is_some() && (self.per_call.takes(name) || self.any_folder.takes(name)) {
            spec.cwd = None;
        }
        spec
    }

    /// The hub's URL and Authorization for server `name` of launch `spec`, its spec kept and the
    /// chat seated; `None` without the hub or when the spec cannot be kept.
    fn http(
        &self,
        home: &Path,
        name: &str,
        spec: &Spec,
        env: &BTreeMap<String, String>,
    ) -> Option<crate::mcp_gateway::Endpoint> {
        let (gateway, session) = self.hub.as_ref()?;
        let pooled = self.spec(name, spec);
        let key = crate::mcp_pool::keep(home, &pooled)?;
        let per_call = self.per_call.takes(name).then(|| (env.clone(), spec.cwd.clone()));
        crate::mcp_pool::hub::seat(session, &key, per_call);
        Some(gateway.pool_endpoint(session, &key))
    }
}

/// The `--mcp-config` entries for a Claude Code chat `session` in `cwd` with profile env `env`:
/// each shared server of the person's, under its own name, as an `acpmux mcp-shim` entry, or an
/// HTTP entry at the tool hub. `taken`: names the chat's config already holds (cmux's own
/// servers), never replaced.
pub fn claude(
    env: &BTreeMap<String, String>,
    cwd: &Path,
    taken: &BTreeSet<String>,
    loads: impl Fn(&str) -> bool,
    home: &Path,
    session: &str,
) -> Map<String, Value> {
    let settings = crate::user_settings::text();
    let (share, route) = Route::of(env, settings.as_deref(), session);
    if share == Share::None || !crate::mcp_pool::listening() {
        return Map::new();
    }
    let claude = project_mcp::Claude::of(env, cwd);
    claude_with(&claude, &share, env, cwd, taken, loads, |name, spec| {
        if route.hub.is_some() {
            let at = route.http(home, name, spec, env)?;
            let headers = json!({"Authorization": at.authorization});
            return Some(json!({"type": "http", "url": at.url, "headers": headers}));
        }
        crate::mcp_pool::register(home, spec).map(
            |(program, args)| json!({"type": "stdio", "command": program, "args": args, "env": {}}),
        )
    })
}

/// [`claude`] over `claude`'s files, each entry made by `entry` from its spec. `loads`: whether
/// the launch loads a setting source (`user`, `project`, `local`); Claude Code starts no server
/// of one it does not.
pub fn claude_with(
    claude: &project_mcp::Claude,
    share: &Share,
    env: &BTreeMap<String, String>,
    cwd: &Path,
    taken: &BTreeSet<String>,
    loads: impl Fn(&str) -> bool,
    entry: impl Fn(&str, &Spec) -> Option<Value>,
) -> Map<String, Value> {
    let mut out = Map::new();
    if claude.managed_mcp.exists() {
        return out;
    }
    let Some(managed) = project_mcp::managed_policies(claude) else { return out };
    let real = cwd.canonicalize().unwrap_or_else(|_| cwd.to_path_buf());
    let configs: Vec<Value> =
        claude.configs.iter().filter_map(|f| project_mcp::read_json(f)).collect();
    // The project entry of the chat's folder (or the closest parent Claude keeps one for).
    let project = |config: &Value| -> Option<Value> {
        real.ancestors().find_map(|folder| {
            folder.to_str().and_then(|k| config.get("projects")?.get(k)).cloned()
        })
    };
    let projects: Vec<Value> = configs.iter().filter_map(project).collect();
    // `/mcp disable` lists a user or local server here.
    let disabled: BTreeSet<String> = projects
        .iter()
        .flat_map(|p| {
            p.get("disabledMcpServers").and_then(Value::as_array).cloned().unwrap_or_default()
        })
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect();
    // Claude's precedence: local, then project, then user. The first a name has is the one.
    let mut candidates: Vec<(String, Value)> = Vec::new();
    for p in projects.iter().filter(|_| loads("local")) {
        for (name, server) in p.get("mcpServers").and_then(Value::as_object).into_iter().flatten() {
            candidates.push((name.clone(), server.clone()));
        }
    }
    let folders: Vec<&Path> = real.ancestors().filter(|_| loads("project")).collect();
    for (name, server, _) in project_mcp::started(&real, claude, &folders) {
        candidates.push((name, server));
    }
    for config in configs.iter().filter(|_| loads("user")) {
        for (name, server) in
            config.get("mcpServers").and_then(Value::as_object).into_iter().flatten()
        {
            candidates.push((name.clone(), server.clone()));
        }
    }
    let mut seen = BTreeSet::new();
    for (name, server) in candidates {
        if !seen.insert(name.clone()) || taken.contains(&name) || !share.takes(&name) {
            continue;
        }
        if disabled.contains(&name) {
            continue;
        }
        let Some(line) = project_mcp::stdio_line(&server) else { continue };
        if !project_mcp::permitted(&managed, &name, &line) {
            continue;
        }
        let Some(spec) =
            spec_of(&line[0], &line[1..], server.get("env").and_then(Value::as_object), &real, env)
        else {
            continue;
        };
        if let Some(e) = entry(&name, &spec) {
            out.insert(name, e);
        }
    }
    out
}

/// The ACP `mcpServers` entries for a Codex chat `session` in `cwd`: each shared enabled stdio
/// server of the person's `config.toml`, under its own name, as an `acpmux mcp-shim` entry, or
/// an HTTP entry at the tool hub. `taken`: the names the chat's servers already hold.
pub fn codex(
    env: &BTreeMap<String, String>,
    cwd: &Path,
    taken: &BTreeSet<String>,
    home: &Path,
    session: &str,
) -> Vec<Value> {
    let settings = crate::user_settings::text();
    let (share, route) = Route::of(env, settings.as_deref(), session);
    if share == Share::None || !crate::mcp_pool::listening() {
        return Vec::new();
    }
    let Some(dir) = crate::harness_config::config_dir("CODEX_HOME", ".codex", &[env]) else {
        return Vec::new();
    };
    let Ok(text) = std::fs::read_to_string(dir.join("config.toml")) else { return Vec::new() };
    codex_with(&text, &share, env, cwd, taken, |name, spec| {
        if route.hub.is_some() {
            let at = route.http(home, name, spec, env)?;
            let headers = json!([{"name": "Authorization", "value": at.authorization}]);
            return Some(json!({"type": "http", "name": name, "url": at.url, "headers": headers}));
        }
        crate::mcp_pool::register(home, spec).map(|(program, args)| {
            let command = program.to_string_lossy().into_owned();
            json!({"name": name, "command": command, "args": args, "env": []})
        })
    })
}

/// [`codex`] over config `text`; `entry` gives each server's ACP entry from its name and spec.
pub fn codex_with(
    text: &str,
    share: &Share,
    env: &BTreeMap<String, String>,
    cwd: &Path,
    taken: &BTreeSet<String>,
    entry: impl Fn(&str, &Spec) -> Option<Value>,
) -> Vec<Value> {
    let Ok(table) = text.parse::<toml::Table>() else { return Vec::new() };
    let Some(servers) = table.get("mcp_servers").and_then(toml::Value::as_table) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (name, server) in servers {
        if taken.contains(name) || !share.takes(name) {
            continue;
        }
        let Some(server) = server.as_table() else { continue };
        // The ACP entry turns it on: a server the person turned off stays theirs.
        if server.get("enabled").and_then(toml::Value::as_bool) == Some(false) {
            continue;
        }
        if server.contains_key("url") {
            continue;
        }
        let Some(command) = server.get("command").and_then(toml::Value::as_str) else { continue };
        let args: Vec<String> = server
            .get("args")
            .and_then(toml::Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|a| a.as_str().map(str::to_owned))
            .collect();
        let mut server_env = Map::new();
        if let Some(table) = server.get("env").and_then(toml::Value::as_table) {
            for (k, v) in table {
                let Some(v) = v.as_str() else { continue };
                server_env.insert(k.clone(), json!(v));
            }
        }
        // `env_vars`: names Codex passes on from its own env.
        for var in server.get("env_vars").and_then(toml::Value::as_array).into_iter().flatten() {
            let Some(var) = var.as_str() else { continue };
            let v = env.get(var).cloned().or_else(|| std::env::var(var).ok());
            if let Some(v) = v.filter(|_| !server_env.contains_key(var)) {
                server_env.insert(var.to_owned(), json!(v));
            }
        }
        let folder = server.get("cwd").and_then(toml::Value::as_str).map(Path::new).unwrap_or(cwd);
        let Some(spec) = spec_of(command, &args, Some(&server_env), folder, env) else { continue };
        if let Some(e) = entry(name, &spec) {
            out.push(e);
        }
    }
    out
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "shared_servers_tests.rs"]
mod tests;
