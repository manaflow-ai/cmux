use std::time::Duration;

use cmux_process::{Command, Stdio};
use toml_edit::{DocumentMut, Item, Table, value};

use super::*;

fn read_toml(path: &Path, problems: &mut Vec<String>) -> Option<DocumentMut> {
    let text = std::fs::read_to_string(path).ok()?;
    match text.parse::<DocumentMut>() {
        Ok(doc) => Some(doc),
        Err(error) => {
            problems.push(format!(
                "{}: {}",
                path.display(),
                error.to_string().lines().next().unwrap_or("not TOML")
            ));
            None
        }
    }
}

fn server(name: &str, entry: &dyn toml_edit::TableLike, scope: Scope, file: &Path) -> Server {
    let text = |key: &str| entry.get(key).and_then(Item::as_str).map(str::to_owned);
    let strings = |key: &str| -> Vec<String> {
        entry
            .get(key)
            .and_then(Item::as_array)
            .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
            .unwrap_or_default()
    };
    let keys = |key: &str| -> Vec<String> {
        entry
            .get(key)
            .and_then(Item::as_table_like)
            .map(|t| t.iter().map(|(k, _)| k.to_owned()).collect())
            .unwrap_or_default()
    };
    let url = text("url");
    let mut env = keys("env");
    env.extend(strings("env_vars"));
    let mut headers = keys("http_headers");
    headers.extend(keys("env_http_headers"));
    if let Some(var) = text("bearer_token_env_var") {
        headers.push(format!("Authorization (${var})"));
    }
    Server {
        agent: "codex",
        name: name.to_owned(),
        scope,
        transport: if url.is_some() { "http" } else { "stdio" }.to_owned(),
        command: text("command"),
        args: mask_args(&strings("args")),
        url: url.as_deref().map(mask_url),
        enabled: entry.get("enabled").and_then(Item::as_bool).unwrap_or(true),
        approval: None,
        env,
        headers,
        file: file.display().to_string(),
        plugin: None,
        shadowed: false,
        removable: true,
    }
}

fn servers_of(doc: &DocumentMut, scope: Scope, file: &Path) -> Vec<Server> {
    let Some(table) = doc.get("mcp_servers").and_then(Item::as_table_like) else {
        return Vec::new();
    };
    table
        .iter()
        .filter_map(|(name, item)| {
            item.as_table_like().map(|entry| server(name, entry, scope, file))
        })
        .collect()
}

/// The project layers, closest first: `.codex/config.toml` of the folder and its parents.
fn project_files(paths: &Paths, project: &Path) -> Vec<PathBuf> {
    project_chain(project, &paths.home)
        .into_iter()
        .map(|folder| folder.join(".codex").join("config.toml"))
        .filter(|file| *file != paths.codex_config())
        .collect()
}

pub(super) fn list(paths: &Paths, options: &Options) -> Listing {
    let mut listing = Listing::default();
    let user_file = paths.codex_config();
    let user = read_toml(&user_file, &mut listing.problems);
    if let Some(project) = &options.project {
        let mut seen = BTreeSet::new();
        for file in project_files(paths, project) {
            let Some(doc) = read_toml(&file, &mut listing.problems) else { continue };
            for row in servers_of(&doc, Scope::Project, &file) {
                if seen.insert(row.name.clone()) {
                    listing.servers.push(row);
                }
            }
        }
    }
    if let Some(doc) = &user {
        listing.servers.extend(servers_of(doc, Scope::User, &user_file));
    }
    mark_shadowed(&mut listing.servers, &[Scope::Project, Scope::User]);
    if let Some(cli) = &options.codex_cli {
        let defined: BTreeSet<String> = listing.servers.iter().map(|s| s.name.clone()).collect();
        match cli_servers(cli, paths, options.project.as_deref()) {
            Ok(reported) => {
                let index = plugin_index(paths);
                for entry in reported {
                    let Some(name) = entry.get("name").and_then(serde_json::Value::as_str) else {
                        continue;
                    };
                    if defined.contains(name) {
                        continue;
                    }
                    listing.servers.push(plugin_server(name, &entry, index.get(name), paths));
                }
            }
            Err(why) => listing.problems.push(why),
        }
    }
    listing
}

/// A server `codex mcp list --json` reports that no config file defines: a plugin's.
fn plugin_server(
    name: &str,
    entry: &serde_json::Value,
    plugin: Option<&(String, PathBuf)>,
    paths: &Paths,
) -> Server {
    let transport = &entry["transport"];
    let strings = |value: &serde_json::Value| -> Vec<String> {
        match value {
            serde_json::Value::Array(items) => {
                items.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect()
            }
            serde_json::Value::Object(map) => map.keys().cloned().collect(),
            _ => Vec::new(),
        }
    };
    let mut env = strings(&transport["env"]);
    env.extend(strings(&transport["env_vars"]));
    let url = transport["url"].as_str();
    let mut headers = strings(&transport["http_headers"]);
    headers.extend(strings(&transport["env_http_headers"]));
    Server {
        agent: "codex",
        name: name.to_owned(),
        scope: Scope::Plugin,
        transport: match transport["type"].as_str() {
            Some("stdio") => "stdio",
            Some("sse") => "sse",
            _ if url.is_some() => "http",
            _ => "stdio",
        }
        .to_owned(),
        command: transport["command"].as_str().map(str::to_owned),
        args: mask_args(&strings(&transport["args"])),
        url: url.map(mask_url),
        enabled: entry["enabled"].as_bool().unwrap_or(true),
        approval: None,
        env,
        headers,
        file: plugin
            .map(|(_, file)| file.display().to_string())
            .unwrap_or_else(|| paths.codex_plugin_cache().display().to_string()),
        plugin: plugin.map(|(id, _)| id.clone()),
        shadowed: false,
        removable: false,
    }
}

/// Each server name a cached plugin defines, with its plugin (`<plugin>@<marketplace>`) and
/// `.mcp.json`: `plugins/cache/<marketplace>/<plugin>/<version>/.mcp.json`, the newest
/// version's file when there are several.
fn plugin_index(paths: &Paths) -> BTreeMap<String, (String, PathBuf)> {
    let mut out: BTreeMap<String, (String, PathBuf, std::time::SystemTime)> = BTreeMap::new();
    let dirs = |path: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(path)
            .map(|it| it.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect())
            .unwrap_or_default()
    };
    for market in dirs(&paths.codex_plugin_cache()) {
        for plugin in dirs(&market) {
            for version in dirs(&plugin) {
                let file = version.join(".mcp.json");
                let Ok(text) = std::fs::read_to_string(&file) else { continue };
                let Ok(json) = Json::parse(&text) else { continue };
                let stamp = std::fs::metadata(&file)
                    .and_then(|m| m.modified())
                    .unwrap_or(std::time::UNIX_EPOCH);
                let id = format!(
                    "{}@{}",
                    plugin.file_name().unwrap_or_default().to_string_lossy(),
                    market.file_name().unwrap_or_default().to_string_lossy()
                );
                for (name, _) in
                    json.get("mcpServers").and_then(Json::as_object).unwrap_or_default()
                {
                    let newer = out.get(name).is_none_or(|(_, _, seen)| stamp > *seen);
                    if newer {
                        out.insert(name.clone(), (id.clone(), file.clone(), stamp));
                    }
                }
            }
        }
    }
    out.into_iter().map(|(name, (id, file, _))| (name, (id, file))).collect()
}

/// `codex mcp list --json` in `project` (its project layers count there), for at most 15 s.
/// Its output goes to a private temporary file, so no reader thread is needed.
fn cli_servers(
    cli: &Path,
    paths: &Paths,
    project: Option<&Path>,
) -> Result<Vec<serde_json::Value>, String> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let out_path = std::env::temp_dir()
        .join(format!("cmux-codex-mcp-list-{}-{nanos}.json", std::process::id()));
    let out = std::fs::File::create(&out_path).map_err(|e| format!("codex mcp list: {e}"))?;
    let result = (|| {
        let mut command = Command::new(cli);
        command
            .args(["mcp", "list", "--json"])
            .env("CODEX_HOME", &paths.codex_home)
            .stdin(Stdio::null())
            .stdout(out)
            .stderr(Stdio::null());
        if let Some(project) = project.filter(|p| p.is_dir()) {
            command.current_dir(project);
        }
        let mut child = command.spawn().map_err(|e| format!("{} mcp list: {e}", cli.display()))?;
        // timeout: the bound on one `codex mcp list` (0.1 s measured); a hung CLI loses only its plugin rows.
        let status = match child.wait_timeout(Duration::from_secs(15)) {
            Ok(Some(status)) => status,
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("codex mcp list did not answer in 15 s; plugin servers are not listed"
                    .to_owned());
            }
        };
        if !status.success() {
            return Err(format!(
                "codex mcp list exited with {status}; plugin servers are not listed"
            ));
        }
        let bytes = std::fs::read(&out_path).unwrap_or_default();
        match serde_json::from_slice::<serde_json::Value>(&bytes) {
            Ok(serde_json::Value::Array(items)) => Ok(items),
            _ => {
                Err("codex mcp list --json printed no list; plugin servers are not listed"
                    .to_owned())
            }
        }
    })();
    let _ = std::fs::remove_file(&out_path);
    result
}

fn parse_or_new(text: Option<&str>, path: &Path) -> Result<DocumentMut, String> {
    match text {
        None => Ok(DocumentMut::new()),
        Some(text) => text.parse::<DocumentMut>().map_err(|e| {
            format!(
                "{} is not TOML ({}); nothing was written",
                path.display(),
                e.to_string().lines().next().unwrap_or("")
            )
        }),
    }
}

fn new_table(server: &NewServer) -> Table {
    let mut table = Table::new();
    match &server.transport {
        Transport::Stdio { command, args } => {
            table.insert("command", value(command.as_str()));
            let mut list = toml_edit::Array::new();
            for arg in args {
                list.push(arg.as_str());
            }
            table.insert("args", value(list));
            if !server.env.is_empty() {
                let mut env = toml_edit::InlineTable::new();
                for (k, v) in &server.env {
                    env.insert(k, v.as_str().into());
                }
                table.insert("env", value(env));
            }
        }
        Transport::Http { url } | Transport::Sse { url } => {
            table.insert("url", value(url.as_str()));
            if !server.headers.is_empty() {
                let mut headers = toml_edit::InlineTable::new();
                for (k, v) in &server.headers {
                    headers.insert(k, v.as_str().into());
                }
                table.insert("http_headers", value(headers));
            }
        }
    }
    table
}

/// The `mcp_servers` table, made (as a header-less parent, `[mcp_servers.x]` style) when absent.
fn servers_table(doc: &mut DocumentMut) -> Result<&mut dyn toml_edit::TableLike, String> {
    if doc.get("mcp_servers").is_none() {
        let mut parent = Table::new();
        parent.set_implicit(true);
        doc.insert("mcp_servers", Item::Table(parent));
    }
    doc.get_mut("mcp_servers")
        .and_then(Item::as_table_like_mut)
        .ok_or_else(|| "mcp_servers is not a table".to_owned())
}

pub(super) fn apply(
    paths: &Paths,
    name: &str,
    scope: Scope,
    project: Option<&Path>,
    edit: &Edit,
    options: &Options,
) -> Result<Outcome, String> {
    let mut plugin_id = None;
    let file = match scope {
        Scope::User => paths.codex_config(),
        Scope::Plugin => {
            if matches!(edit, Edit::Add(_) | Edit::Remove) {
                return Err(format!(
                    "{name} comes from a Codex plugin: it can be turned off, not removed"
                ));
            }
            let listing = list(
                paths,
                &Options {
                    project: project.map(Path::to_path_buf),
                    codex_cli: options.codex_cli.clone(),
                },
            );
            plugin_id = listing
                .servers
                .iter()
                .find(|s| s.name == name && s.scope == Scope::Plugin)
                .and_then(|s| s.plugin.clone());
            if plugin_id.is_none() {
                plugin_id = plugin_index(paths).remove(name).map(|(id, _)| id);
            }
            if plugin_id.is_none() {
                return Err(format!("no installed Codex plugin defines {name}"));
            }
            paths.codex_config()
        }
        Scope::Project => {
            let project =
                project.ok_or("a Codex project server needs the folder (--project DIR)")?;
            let files = project_files(paths, project);
            let existing = files.iter().find(|file| {
                std::fs::read_to_string(file)
                    .ok()
                    .and_then(|t| t.parse::<DocumentMut>().ok())
                    .is_some_and(|doc| {
                        doc.get("mcp_servers")
                            .and_then(Item::as_table_like)
                            .is_some_and(|t| t.contains_key(name))
                    })
            });
            match (existing, edit) {
                (Some(file), _) => file.clone(),
                (None, Edit::Add(_)) => project.join(".codex").join("config.toml"),
                (None, _) => {
                    return Err(format!(
                        "Codex has no project server named {name} for {}",
                        project.display()
                    ));
                }
            }
        }
        Scope::Local => return Err("Codex has no local scope".into()),
    };
    // The lock every cmux writer of a codex config.toml takes (cmux-tui-platform).
    let _lock = file.parent().and_then(|dir| {
        cmux_tui_platform::codex_config_lock::lock(
            &dir.join(cmux_tui_platform::codex_config_lock::LOCK_FILE),
        )
    });
    let missing =
        || format!("Codex has no {} server named {name} in {}", scope.id(), file.display());
    let changed = fsio::update(&file, |old| {
        let mut doc = parse_or_new(old, &file)?;
        match (edit, &plugin_id) {
            (Edit::Enable | Edit::Disable, Some(id)) => {
                let on = matches!(edit, Edit::Enable);
                let plugins = table_at(doc.as_table_mut(), "plugins")?;
                let plugin = table_at(plugins, id)?;
                let servers = table_at(plugin, "mcp_servers")?;
                let entry = table_at(servers, name)?;
                entry.insert("enabled", value(on));
            }
            (Edit::Add(server), _) => {
                let servers = servers_table(&mut doc)?;
                if servers.contains_key(name) {
                    // Never replaces the person's own entry (its env and args would go).
                    return Err(format!(
                        "Codex already has a {} server named {name} in {}: remove it first",
                        scope.id(),
                        file.display()
                    ));
                }
                servers.insert(name, Item::Table(new_table(server)));
            }
            (Edit::Remove, _) => {
                if servers_table(&mut doc)?.remove(name).is_none() {
                    return Err(missing());
                }
            }
            (Edit::Enable | Edit::Disable, None) => {
                let servers = servers_table(&mut doc)?;
                let Some(entry) = servers.get_mut(name).and_then(Item::as_table_like_mut) else {
                    return Err(missing());
                };
                // On is Codex's default: the switch goes, as if it had never been off,
                // unless the person had written it before cmux's last write (then it is set
                // back to true in place, its comment kept).
                let theirs = || {
                    std::fs::read_to_string(fsio::backup_path(&file))
                        .ok()
                        .and_then(|prior| prior.parse::<DocumentMut>().ok())
                        .is_some_and(|prior| {
                            prior
                                .get("mcp_servers")
                                .and_then(|s| s.get(name))
                                .and_then(|e| e.get("enabled"))
                                .is_some()
                        })
                };
                let on = matches!(edit, Edit::Enable);
                if on && entry.get("enabled").is_some() && !theirs() {
                    entry.remove("enabled");
                } else if let Some(existing) = entry.get_mut("enabled").and_then(Item::as_value_mut)
                {
                    let decor = existing.decor().clone();
                    *existing = toml_edit::Value::from(on);
                    *existing.decor_mut() = decor;
                } else if !on {
                    entry.insert("enabled", value(false));
                }
            }
        }
        Ok(doc.to_string())
    })?;
    Ok(outcome(Agent::Codex, name, scope, &file, changed))
}

/// The table at `key` under `parent`, made (header-less when it only holds tables) when absent.
fn table_at<'a>(parent: &'a mut Table, key: &str) -> Result<&'a mut Table, String> {
    if !parent.contains_key(key) {
        let mut table = Table::new();
        table.set_implicit(true);
        parent.insert(key, Item::Table(table));
    }
    parent.get_mut(key).and_then(Item::as_table_mut).ok_or_else(|| format!("{key} is not a table"))
}
