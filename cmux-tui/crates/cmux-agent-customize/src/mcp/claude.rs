use super::*;

const MCP_JSON: &str = ".mcp.json";

fn read_json(path: &Path, problems: &mut Vec<String>) -> Option<Json> {
    let text = std::fs::read_to_string(path).ok()?;
    match Json::parse(&text) {
        Ok(json) => Some(json),
        Err(error) => {
            problems.push(format!("{}: {error}", path.display()));
            None
        }
    }
}

/// Claude's key for a folder in `projects`: the path as given; a folder reached through a
/// link is also found under its real path.
fn project_entry<'a>(config: &'a Json, project: &Path) -> Option<&'a Json> {
    let projects = config.get("projects")?;
    let key = project.to_string_lossy();
    projects.get(&key).or_else(|| {
        let real = std::fs::canonicalize(project).ok()?;
        projects.get(&real.to_string_lossy())
    })
}

fn project_key(config: &Json, project: &Path) -> String {
    let given = project.to_string_lossy().into_owned();
    if config.get("projects").and_then(|p| p.get(&given)).is_some() {
        return given;
    }
    if let Ok(real) = std::fs::canonicalize(project) {
        let real = real.to_string_lossy().into_owned();
        if config.get("projects").and_then(|p| p.get(&real)).is_some() {
            return real;
        }
        return real;
    }
    given
}

fn server(name: &str, entry: &Json, scope: Scope, file: &Path) -> Server {
    let url = entry.get("url").and_then(Json::as_str);
    let transport = match entry.get("type").and_then(Json::as_str) {
        Some("http") | Some("streamable-http") | Some("streamable_http") => "http",
        Some("sse") => "sse",
        Some(_) | None if url.is_some() && entry.get("command").is_none() => "http",
        _ => "stdio",
    };
    let names = |key: &str| -> Vec<String> {
        entry
            .get(key)
            .and_then(Json::as_object)
            .map(|pairs| pairs.iter().map(|(k, _)| k.clone()).collect())
            .unwrap_or_default()
    };
    let args = entry
        .get("args")
        .and_then(Json::as_array)
        .map(|items| mask_arg_iter(items.iter().filter_map(Json::as_str), items.len()))
        .unwrap_or_default();
    Server {
        agent: "claude",
        name: name.to_owned(),
        scope,
        transport: transport.to_owned(),
        command: entry.get("command").and_then(Json::as_str).map(str::to_owned),
        args,
        url: url.map(mask_url),
        enabled: true,
        approval: None,
        env: names("env"),
        headers: names("headers"),
        file: file.display().to_string(),
        plugin: None,
        shadowed: false,
        removable: true,
    }
}

/// The project-server switches from `~/.claude.json`'s folder entry and the settings files.
#[derive(Default)]
pub(super) struct Switches {
    pub(super) disabled_servers: BTreeSet<String>,
    pub(super) disabled_json: BTreeSet<String>,
    pub(super) enabled_json: BTreeSet<String>,
    pub(super) enable_all: bool,
}

use super::switches::read_settings_switches;

fn switches(
    paths: &Paths,
    config: Option<&Json>,
    project: Option<&Path>,
    problems: &mut Vec<String>,
) -> Switches {
    let mut out = Switches {
        disabled_servers: BTreeSet::new(),
        disabled_json: BTreeSet::new(),
        enabled_json: BTreeSet::new(),
        enable_all: false,
    };
    let mut absorb = |json: &Json, servers: bool| {
        if servers {
            out.disabled_servers
                .extend(json.get("disabledMcpServers").map(Json::strings).unwrap_or_default());
        }
        out.disabled_json
            .extend(json.get("disabledMcpjsonServers").map(Json::strings).unwrap_or_default());
        out.enabled_json
            .extend(json.get("enabledMcpjsonServers").map(Json::strings).unwrap_or_default());
        out.enable_all |=
            json.get("enableAllProjectMcpServers").and_then(Json::as_bool).unwrap_or(false);
    };
    if let (Some(config), Some(project)) = (config, project)
        && let Some(entry) = project_entry(config, project)
    {
        absorb(entry, true);
    }
    let mut settings = vec![paths.claude_dir.join("settings.json")];
    if let Some(project) = project {
        settings.push(project.join(".claude").join("settings.json"));
        settings.push(project.join(".claude").join("settings.local.json"));
    }
    for file in settings {
        read_settings_switches(&file, &mut out, problems);
    }
    out
}

pub(super) fn list(paths: &Paths, project: Option<&Path>) -> Listing {
    let mut listing = Listing::default();
    let config = read_json(&paths.claude_json, &mut listing.problems);
    let switches = switches(paths, config.as_ref(), project, &mut listing.problems);
    if let Some(config) = &config {
        for (name, entry) in config.get("mcpServers").and_then(Json::as_object).unwrap_or_default()
        {
            let mut row = server(name, entry, Scope::User, &paths.claude_json);
            row.enabled = !switches.disabled_servers.contains(name);
            listing.servers.push(row);
        }
        if let Some(project) = project
            && let Some(entry) = project_entry(config, project)
        {
            for (name, entry) in
                entry.get("mcpServers").and_then(Json::as_object).unwrap_or_default()
            {
                let mut row = server(name, entry, Scope::Local, &paths.claude_json);
                row.enabled = !switches.disabled_servers.contains(name);
                listing.servers.push(row);
            }
        }
    }
    if let Some(project) = project {
        let mut seen = BTreeSet::new();
        for folder in project_chain(project, &paths.home) {
            let file = folder.join(MCP_JSON);
            let Some(json) = read_json(&file, &mut listing.problems) else { continue };
            for (name, entry) in
                json.get("mcpServers").and_then(Json::as_object).unwrap_or_default()
            {
                if !seen.insert(name.clone()) {
                    continue;
                }
                let mut row = server(name, entry, Scope::Project, &file);
                row.enabled = !switches.disabled_json.contains(name);
                row.approval =
                    Some(if switches.enable_all || switches.enabled_json.contains(name) {
                        "approved"
                    } else {
                        "pending"
                    });
                listing.servers.push(row);
            }
        }
    }
    mark_shadowed(&mut listing.servers, &[Scope::Local, Scope::Project, Scope::User]);
    listing
}

fn parse_or_new(text: Option<&str>, path: &Path) -> Result<Json, String> {
    match text {
        None => Ok(Json::object()),
        Some(text) if text.trim().is_empty() => Ok(Json::object()),
        Some(text) => {
            let json = Json::parse(text).map_err(|e| {
                format!("{} is not JSON ({e}); nothing was written", path.display())
            })?;
            if !matches!(json, Json::Object(_)) {
                return Err(format!(
                    "{} is not a JSON object; nothing was written",
                    path.display()
                ));
            }
            Ok(json)
        }
    }
}

/// The text to write back: two-space JSON as Claude writes it, ending as the old text ended.
fn render(json: &Json, old: Option<&str>) -> String {
    let mut text = json.pretty();
    if old.is_none_or(|old| old.ends_with('\n')) {
        text.push('\n');
    }
    text
}

fn entry(server: &NewServer) -> Json {
    let pairs = |items: &[(String, String)]| {
        Json::Object(items.iter().map(|(k, v)| (k.clone(), Json::String(v.clone()))).collect())
    };
    let mut out = Json::object();
    match &server.transport {
        Transport::Stdio { command, args } => {
            out.set("type", Json::String("stdio".into()));
            out.set("command", Json::String(command.clone()));
            out.set("args", Json::Array(args.iter().cloned().map(Json::String).collect()));
            out.set("env", pairs(&server.env));
        }
        Transport::Http { url } | Transport::Sse { url } => {
            let kind =
                if matches!(server.transport, Transport::Sse { .. }) { "sse" } else { "http" };
            out.set("type", Json::String(kind.into()));
            out.set("url", Json::String(url.clone()));
            if !server.headers.is_empty() {
                out.set("headers", pairs(&server.headers));
            }
        }
    }
    out
}

/// Adds or drops `name` in the string array `key` of `holder`. `prior` is the same holder
/// before cmux's last write: when the array comes back to the names it held there, it takes
/// their order (an off then on never reorders the person's list), and an emptied array the
/// person did not have goes.
fn toggle_in(
    holder: &mut Json,
    prior: Option<&Json>,
    key: &str,
    name: &str,
    present: bool,
) -> Result<(), String> {
    let mut items = holder.get(key).map(Json::strings).unwrap_or_default();
    let had = items.iter().any(|item| item == name);
    if present && !had {
        items.push(name.to_owned());
    } else if !present && had {
        items.retain(|item| item != name);
    } else {
        return Ok(());
    }
    let before = prior.and_then(|p| p.get(key)).map(Json::strings);
    if let Some(before) = &before {
        let same = |a: &[String], b: &[String]| {
            a.iter().collect::<BTreeSet<_>>() == b.iter().collect::<BTreeSet<_>>()
        };
        if before.len() == items.len() && same(before, &items) {
            items = before.clone();
        }
    }
    if items.is_empty() && before.is_none() && prior.is_some() {
        holder.remove(key);
        return Ok(());
    }
    if !holder.set(key, Json::Array(items.into_iter().map(Json::String).collect())) {
        return Err(format!("{key} is not in an object"));
    }
    Ok(())
}

pub(super) fn apply(
    paths: &Paths,
    name: &str,
    scope: Scope,
    project: Option<&Path>,
    edit: &Edit,
) -> Result<Outcome, String> {
    let needs_project = matches!(scope, Scope::Local | Scope::Project)
        || matches!(edit, Edit::Enable | Edit::Disable);
    let project = match project {
        Some(project) => Some(project.to_path_buf()),
        None if needs_project => {
            return Err(format!(
                "Claude Code keeps {} per folder: give the folder (--project DIR)",
                if matches!(scope, Scope::User) {
                    "a server's on/off switch"
                } else {
                    "this scope"
                }
            ));
        }
        None => None,
    };
    // A switch names a server Claude Code has: an unknown name would only leave a stray entry.
    if matches!(edit, Edit::Enable | Edit::Disable)
        && !list(paths, project.as_deref())
            .servers
            .iter()
            .any(|server| server.name == name && server.scope == scope)
    {
        return Err(format!("Claude Code has no {} server named {name}", scope.id()));
    }
    // Which file the edit writes: a project server's definition lives in `.mcp.json`, its
    // switches and every other scope's state in `~/.claude.json`.
    let file = match (scope, edit) {
        (Scope::Project, Edit::Add(_) | Edit::Remove) => {
            let project = project.as_deref().unwrap_or(Path::new("."));
            project_chain(project, &paths.home)
                .into_iter()
                .map(|folder| folder.join(MCP_JSON))
                .find(|file| {
                    matches!(edit, Edit::Remove)
                        && std::fs::read_to_string(file)
                            .ok()
                            .and_then(|t| Json::parse(&t).ok())
                            .is_some_and(|j| {
                                j.get("mcpServers").and_then(|m| m.get(name)).is_some()
                            })
                })
                .unwrap_or_else(|| project.join(MCP_JSON))
        }
        _ => paths.claude_json.clone(),
    };
    // An add never replaces a server the person already has under that name (its env and
    // args would be lost): they remove it first, as `claude mcp add` asks.
    let taken =
        || format!("Claude Code already has a {} server named {name}: remove it first", scope.id());
    let mut missing = false;
    let changed = fsio::update(&file, |old| {
        let mut json = parse_or_new(old, &file)?;
        missing = false;
        let key = project.as_deref().map(|p| project_key(&json, p));
        match (scope, edit) {
            (Scope::User | Scope::Project, Edit::Add(server)) => {
                let servers = json.object_at("mcpServers").ok_or("mcpServers is not an object")?;
                if servers.get(name).is_some() {
                    return Err(taken());
                }
                servers.set(name, entry(server));
            }
            (Scope::Local, Edit::Add(server)) => {
                let key = key.unwrap_or_default();
                let projects = json.object_at("projects").ok_or("projects is not an object")?;
                let folder =
                    projects.object_at(&key).ok_or("the folder's entry is not an object")?;
                let servers =
                    folder.object_at("mcpServers").ok_or("mcpServers is not an object")?;
                if servers.get(name).is_some() {
                    return Err(taken());
                }
                servers.set(name, entry(server));
            }
            (Scope::User | Scope::Project, Edit::Remove) => {
                missing = json.get_mut("mcpServers").and_then(|m| m.remove(name)).is_none();
            }
            (Scope::Local, Edit::Remove) => {
                let key = key.unwrap_or_default();
                missing = json
                    .get_mut("projects")
                    .and_then(|p| p.get_mut(&key))
                    .and_then(|f| f.get_mut("mcpServers"))
                    .and_then(|m| m.remove(name))
                    .is_none();
            }
            (_, Edit::Enable | Edit::Disable) => {
                let off = matches!(edit, Edit::Disable);
                let key = key.unwrap_or_default();
                // The folder's entry before cmux's last write, for an undo to restore.
                let prior = std::fs::read_to_string(fsio::backup_path(&file))
                    .ok()
                    .and_then(|text| Json::parse(&text).ok());
                let prior = prior
                    .as_ref()
                    .and_then(|p| p.get("projects"))
                    .and_then(|p| p.get(&key))
                    .cloned();
                let prior = if off { None } else { prior };
                let projects = json.object_at("projects").ok_or("projects is not an object")?;
                let folder =
                    projects.object_at(&key).ok_or("the folder's entry is not an object")?;
                if scope == Scope::Project {
                    toggle_in(folder, prior.as_ref(), "disabledMcpjsonServers", name, off)?;
                    toggle_in(folder, prior.as_ref(), "enabledMcpjsonServers", name, !off)?;
                } else {
                    toggle_in(folder, prior.as_ref(), "disabledMcpServers", name, off)?;
                }
            }
            (Scope::Plugin, _) => {
                return Err("Claude Code plugin servers are not edited here".into());
            }
        }
        if missing {
            return Err(format!(
                "Claude Code has no {} server named {name} in {}",
                scope.id(),
                file.display()
            ));
        }
        Ok(render(&json, old))
    })?;
    Ok(outcome(Agent::Claude, name, scope, &file, changed))
}
