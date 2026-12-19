//! Part of `Hub`; see `hub/mod.rs`. The `_acpmux/harnesses` reply.

use super::*;

use crate::config::folder_profiles::{self, FolderProfile};
use cmux_json::JsonSet as _;

#[cfg(test)]
thread_local! {
    /// How many times this thread walked every chat in a daemon for a harness's `reported` row.
    pub(super) static SESSION_WALKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

impl Hub {
    /// Every configured harness: its profile, family, defaults, launcher and
    /// probe problems, and a profile file's display, capability, auth and
    /// sessions data; plus the profile sources' diagnostics.
    pub async fn harnesses_view(&self) -> Value {
        #[cfg(unix)]
        self.retry_chief_model().await;
        // Before the config lock: the table reads it with `try_read`.
        let web_modes = self.web_modes();
        let cfg = self.config.read().await;
        let chats = self.sessions_by_harness();
        let mut agents = serde_json::Map::new();
        for (name, p) in &cfg.harnesses {
            let mut v = serde_json::to_value(p).unwrap_or(Value::Null);
            if let Some(o) = v.as_object_mut() {
                let family = crate::config::derive_family(name, p);
                // The one icon every client draws (`config/harness_icon.rs`).
                let meta = cfg.profile_meta.get(name);
                let icon = crate::config::harness_icon::resolve(
                    name,
                    meta.and_then(|m| m.display_name.as_deref()),
                    p,
                    &family,
                    meta.map(|m| &m.loaded_icon),
                );
                o.insert("iconSpec".into(), json!(icon));
                o.insert("family".into(), json!(family));
                if crate::byo_endpoint::Kind::of_env(&p.env).is_some() {
                    o.insert("endpoint".into(), json!(true));
                }
                // Particle's inference: the app lists it only while Particle's release gate is open.
                if crate::byo_endpoint::is_particle(name, p) {
                    o.insert("particle".into(), json!(true));
                }
                // What a remote device (a phone) may start with it: the modes
                // a session it starts runs in, the start mode first, or why
                // not (`web_modes::remote_start`, the remote guard's rules).
                let remote = match crate::web_modes::remote_start(&web_modes, name, p) {
                    Ok(modes) => json!({"startable": true, "modes": modes}),
                    Err(reason) => json!({"startable": false, "reason": reason}),
                };
                o.insert("remote".into(), remote);
                if let Some(r) = cfg.unavailable.get(name) {
                    o.insert("unavailable".into(), json!(r));
                }
                let (probe_error, confirmed, checking) = self.probe_view(name);
                if let Some(r) = probe_error {
                    // A sign-in the agent's login clears: the picker offers that login.
                    if crate::recovery::probe_wants_sign_in(&r) {
                        o.insert("probeSignIn".into(), json!(true));
                    }
                    o.insert("probeError".into(), json!(r));
                    if confirmed {
                        o.insert("probeErrorConfirmed".into(), json!(true));
                    }
                } else if checking {
                    o.insert("probeChecking".into(), json!(true));
                }
                let d = cfg.defaults_for(name);
                if !d.is_empty() {
                    o.insert("defaults".into(), json!(d));
                }
                // What a new chat here starts on (start_defaults.rs), for the composer's chip.
                if let Some(start) = self.start_view(&cfg, name, p) {
                    o.insert("start".into(), start);
                }
                // The modes and options its chats report (`start_mode.rs` `reported_options`):
                // a new chat's Mode and option pickers before any chat of it is open.
                if let Some(reported) =
                    self.reported_options(chats.get(name).map_or(&[], Vec::as_slice), name, p)
                {
                    o.insert("reported".into(), reported);
                }
                // A profile file's display, capability, auth and sessions data.
                if let Some(Value::Object(meta)) =
                    cfg.profile_meta.get(name).and_then(|m| serde_json::to_value(m).ok())
                {
                    for (k, x) in meta {
                        o.insert(k, x);
                    }
                }
            }
            agents.insert(name.clone(), v);
        }
        let mut view = json!({"harnesses": agents, "defaultHarness": cfg.default_harness, "families": cfg.families(), "defaults": cfg.defaults, "presets": cfg.presets, "diagnostics": cfg.profile_diagnostics, "catalog": self.catalog_harnesses(&cfg)});
        // The agent and model the person's app picked last for a new chat
        // (`_acpmux/new_chat_picks_set`): a remote device's New Agent Chat
        // starts there, as the app's does.
        if let Some(picks) = self.person.new_chat_picks() {
            view.set("lastPicks", picks);
        }
        view
    }
}

impl Hub {
    /// `_acpmux/harnesses {cwd?}`: the catalog (`harnesses_view`) and, with an
    /// absolute `cwd`, `folderProfiles`: the folder profiles a chat there
    /// sees, with their state (`folder_profile_row`). A Web or peer
    /// connection (`remote`) never gets them: a folder file is not catalog
    /// data, and its rows must not reach another device.
    pub async fn harnesses_reply(&self, params: &Value, remote: bool) -> Result<Value, RpcError> {
        let cwd = params.get("cwd").and_then(Value::as_str).filter(|c| !c.is_empty());
        let cwd = match cwd.map(PathBuf::from) {
            Some(cwd) if !cwd.is_absolute() => {
                return Err(RpcError::invalid_params("cwd must be an absolute path"));
            }
            other => other,
        };
        // Chief asks this before each text-only summary. The vault and
        // launcher checks finish after catalog discovery. Use the same
        // readiness barrier as session/new, without walking any chats.
        if let Some((key, dirs)) = ["opencodeCompaction", "piCompaction"]
            .into_iter()
            .find_map(|key| params.get(key).map(|dirs| (key, dirs)))
        {
            let pi = key == "piCompaction";
            let denied = json!({(key): false});
            if remote || !dirs.is_object() {
                return Ok(denied);
            }
            self.wait_spawn_ready_within(super::startup::NEW_SESSION_STARTUP_WAIT).await?;
            let exe = {
                let cfg = self.config.read().await;
                let locked = crate::lockdown::current().is_some();
                let command =
                    if pi { plain_pi(&cfg, locked) } else { plain_opencode(&cfg, locked) };
                let Some(exe) = command else {
                    return Ok(denied);
                };
                exe.to_owned()
            };
            // Read machine, vault and agent settings outside the config
            // lock. Never return a path or a credential to the caller.
            let expected = tokio::task::spawn_blocking(move || {
                if pi { current_pi_dirs(&exe) } else { current_opencode_dirs(&exe) }
            })
            .await
            .ok()
            .flatten();
            return Ok(json!({(key): expected.as_ref() == Some(dirs)}));
        }
        // Until startup has read the login shell, PATH is the app's bare one and
        // the catalog lacks every harness installed under the person's home. Not
        // the rest of startup: launcher checks can take seconds each.
        let _ = self.catalog_ready.subscribe().wait_for(|ready| *ready).await;
        // A start's own read (`forStart`, cmux-tui's `ready_catalog`) resolves the harness it will
        // start as `session/new` does (`rediscover.rs`): the start refuses `harness_missing` from
        // this reply before `session/new` runs, so a Claude the bare startup PATH missed (the 3 s
        // login shell read failed on a just-created Cloud machine) refused the chat although
        // `session/new` would have found it (prod app-chat probe, 5 starts in 24 h, 11-24).
        if params.get("forStart").and_then(Value::as_bool) == Some(true) {
            let harness = params.get("harness").and_then(Value::as_str).filter(|h| !h.is_empty());
            self.rediscover_head(harness, None).await;
        }
        let mut view = self.harnesses_view().await;
        let Some(cwd) = cwd.filter(|_| !remote) else { return Ok(view) };
        let cfg = self.config.read().await.clone();
        let rows = tokio::task::spawn_blocking(move || match cfg.folder_gate.as_ref() {
            Some(gate) => folder_profiles::scan_for_cwd(&cfg, gate, &cwd)
                .iter()
                .map(folder_profile_row)
                .collect(),
            None => Vec::new(),
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
        view.set("folderProfiles", Value::Array(rows));
        Ok(view)
    }
}

/// One `folderProfiles` row: id, folder, path, state, diagnostics, and when
/// the file parsed displayName?, icon?, kind and family. Never the command
/// line or env.
fn folder_profile_row(fp: &FolderProfile) -> Value {
    let mut row = json!({
        "id": fp.id,
        "folder": fp.folder,
        "path": fp.path,
        "state": fp.state,
        "diagnostics": fp.diagnostics,
    });
    if let Some(meta) = &fp.meta {
        if let Some(name) = &meta.display_name {
            row.set("displayName", json!(name));
        }
        if let Some(icon) = &meta.icon {
            row.set("icon", json!(icon));
        }
    }
    if let Some(profile) = &fp.profile {
        row.set("kind", json!(profile.kind));
        row.set("family", json!(crate::config::derive_family(&fp.id, profile)));
    }
    row
}

/// A named wrapper, launcher override, profile file, preferred account or
/// custom session settings must still be resolved by the agent. Chief
/// explicitly supplies the model, so only the default model is immaterial.
fn plain_opencode(cfg: &Config, locked: bool) -> Option<&str> {
    plain_compactor(cfg, locked, "opencode", "opencode", &["acp"])
}

fn plain_pi(cfg: &Config, locked: bool) -> Option<&str> {
    plain_compactor(cfg, locked, "pi", "pi-acp", &[])
}

fn plain_compactor<'a>(
    cfg: &'a Config,
    locked: bool,
    name: &str,
    executable: &str,
    arguments: &[&str],
) -> Option<&'a str> {
    let profile = cfg.harnesses.get(name)?;
    let (exe, args) = profile.argv.split_first()?;
    let mut defaults = cfg.defaults_for(name);
    defaults.model = None;
    (!locked
        && profile.kind == crate::config::HarnessKind::Acp
        && std::path::Path::new(exe).file_name().is_some_and(|s| s == executable)
        && args == arguments
        && profile.env.is_empty()
        && profile.fallback.is_none()
        && !cfg.profile_meta.contains_key(name)
        && !cfg.unavailable.contains_key(name)
        && cfg.family(name).as_deref() == Some(name)
        && defaults.is_empty())
    .then_some(exe.as_str())
}

/// The stock pi-acp executable is a package symlink. Shell wrappers and
/// custom binaries keep their own provider and credential resolution.
fn stock_pi(exe: &str) -> bool {
    let program = std::path::Path::new(exe);
    if !program.is_absolute() {
        return false;
    }
    let Ok(path) = program.canonicalize() else { return false };
    if !path.is_file() || !path.ends_with("node_modules/pi-acp/dist/index.js") {
        return false;
    }
    let Some(package) = path.parent().and_then(std::path::Path::parent) else { return false };
    let Ok(bytes) = std::fs::read(package.join("package.json")) else { return false };
    let Ok(manifest) = serde_json::from_slice::<Value>(&bytes) else { return false };
    manifest.get("name").and_then(Value::as_str) == Some("pi-acp")
        && manifest.pointer("/bin/pi-acp").and_then(Value::as_str) == Some("dist/index.js")
}

fn current_pi_dirs(exe: &str) -> Option<Value> {
    if !stock_pi(exe) {
        return None;
    }
    let env = crate::login_env::effective_for(Some("pi"), &Default::default());
    let dirs = pi_dirs(&env, &crate::agent_env::AgentEnv::current())?;
    stock_pi_companion(env.get("PATH")?).then_some(dirs)
}

/// The stock adapter itself resolves a second executable. A work account
/// wrapper called "pi" may use a different registry even with the same HOME.
fn stock_pi_companion(path: &str) -> bool {
    if std::env::split_paths(path).any(|p| !p.is_absolute()) {
        return false;
    }
    let Some(exe) = crate::config::which_in(path.as_ref(), "pi") else { return false };
    let Ok(script) = std::path::Path::new(&exe).canonicalize() else { return false };
    for name in ["@earendil-works/pi-coding-agent", "@mariozechner/pi-coding-agent"] {
        for bin in ["dist/bundle/cli.js", "dist/cli.js"] {
            let suffix = PathBuf::from("node_modules").join(name).join(bin);
            if !script.ends_with(&suffix) {
                continue;
            }
            let Some(root) = script.ancestors().nth(std::path::Path::new(bin).components().count())
            else {
                return false;
            };
            let Ok(bytes) = std::fs::read(root.join("package.json")) else { return false };
            let Ok(manifest) = serde_json::from_slice::<Value>(&bytes) else { return false };
            return manifest.get("name").and_then(Value::as_str) == Some(name)
                && manifest.pointer("/bin/pi").and_then(Value::as_str) == Some(bin);
        }
    }
    false
}

fn pi_dirs(
    env: &std::collections::BTreeMap<String, String>,
    settings: &crate::agent_env::AgentEnv,
) -> Option<Value> {
    if env.contains_key("PI_CODING_AGENT_DIR")
        || env.contains_key("PI_ACP_PI_COMMAND")
        || ["HOME", "PATH", "PI_ACP_PI_COMMAND", "PI_CODING_AGENT_DIR"].into_iter().any(|key| {
            settings.set.contains_key(key) || crate::agent_env::excluded(key, &settings.exclude)
        })
    {
        return None;
    }
    let home = PathBuf::from(env.get("HOME")?);
    home.is_absolute().then(|| json!({"home": home}))
}

/// Resolve symlinks before recognizing a standard installation. An arbitrary
/// company wrapper can itself be called "opencode" and supply an endpoint.
fn stock_opencode(exe: &str, home: &std::path::Path) -> bool {
    use std::io::Read as _;
    let program = std::path::Path::new(exe);
    if !program.is_absolute() {
        return false;
    }
    let Ok(path) = program.canonicalize() else { return false };
    // Even a standard path can be a launch script that sets its own
    // environment. Only use a regular native installation directly.
    let mut prefix = [0; 2];
    if !path.is_file()
        || std::fs::File::open(&path).and_then(|mut f| f.read_exact(&mut prefix)).is_err()
        || &prefix == b"#!"
    {
        return false;
    }
    home.canonicalize().is_ok_and(|h| path == h.join(".opencode/bin/opencode"))
        || path.ends_with("node_modules/opencode-ai/bin/opencode.exe")
        || path.ends_with("node_modules/opencode-ai/bin/opencode")
        || path == std::path::Path::new("/usr/bin/opencode")
        || ((path.starts_with("/opt/homebrew/Cellar/opencode")
            || path.starts_with("/usr/local/Cellar/opencode"))
            && path.ends_with("bin/opencode"))
}

fn current_opencode_dirs(exe: &str) -> Option<Value> {
    let env = crate::login_env::effective_for(Some("opencode"), &Default::default());
    if !stock_opencode(exe, std::path::Path::new(env.get("HOME")?)) {
        return None;
    }
    opencode_dirs(&env, &crate::agent_env::AgentEnv::current())
}

fn opencode_dirs(
    env: &std::collections::BTreeMap<String, String>,
    settings: &crate::agent_env::AgentEnv,
) -> Option<Value> {
    let customized = |key: &str| {
        settings.set.contains_key(key) || crate::agent_env::excluded(key, &settings.exclude)
    };
    if [
        "OPENCODE_CONFIG",
        "OPENCODE_CONFIG_DIR",
        "OPENCODE_CONFIG_CONTENT",
        "OPENCODE_PROJECT_CONFIG",
        "OPENCODE_TEST_MANAGED_CONFIG_DIR",
        "OPENCODE_DB",
        "OPENCODE_AUTH_CONTENT",
    ]
    .iter()
    .any(|key| env.contains_key(*key) || customized(key))
        || ["HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME"].into_iter().any(customized)
    {
        return None;
    }
    let home = PathBuf::from(env.get("HOME")?);
    let root = |key: &str, default: &str| {
        env.get(key).map(PathBuf::from).unwrap_or_else(|| home.join(default)).join("opencode")
    };
    let config = root("XDG_CONFIG_HOME", ".config");
    let data = root("XDG_DATA_HOME", ".local/share");
    (home.is_absolute() && config.is_absolute() && data.is_absolute())
        .then(|| json!({"home": home, "config": config, "data": data}))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "harness_view_tests.rs"]
mod tests;
