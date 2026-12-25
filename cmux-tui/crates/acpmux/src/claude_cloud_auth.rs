//! Claude's model-plane pair on a cmux Cloud machine, for the launches acpmux makes itself.
//!
//! A login shell on the image (`agent-config.sh`, `cmux_claude_set_team_env_aside`) keeps the
//! model plane's `ANTHROPIC_BASE_URL` / `ANTHROPIC_API_KEY` out of the shell, under
//! `CMUX_CLAUDE_TEAM_*`, so the pair never outranks a person's own Claude sign-in. The image's
//! launcher (`/etc/cmux/claude`, `agent-auth.sh` `cmux_claude_apply_auth_mode`) puts it back in team
//! mode. acpmux starts Claude itself, and its login-env import keeps no `CMUX_` name, so a Claude
//! with no sign-in got neither and answered "Not logged in · Please run /login", through the
//! inference gateway too (gateway E2E on development and production, 2026-11-10).
//!
//! [`team_pair`] is that rule for an owner machine with that script (`codex_cloud_auth` has the
//! same one for Codex): `CMUX_CLAUDE_AUTH=own|team` pins it, then `cr use`'s recorded choice; a
//! sign-in of its own keeps own. That is any source `claude_auth::find_in` sees in the launch's
//! effective env (the login values, the vault, `machine.env`, then the profile, as
//! `login_env::effective_for` layers them; for a remote-origin launch, which gets none of those,
//! only the host base and the profile: [`launch_env_now`]): a key or token, settings env or a
//! helper, the `.claude.json` API key or the saved sign-in;
//! no `https://` team origin, or one that does not resolve, keeps own, and a launch with no
//! sign-in of its own then refuses with no route ([`cloud_without_route`]). Otherwise team: the
//! pair the shell set aside, read from the model-plane env file it was persisted to, or the origin and the
//! public placeholder. A pair the person set themselves stays.
//!
//! Claude applies its settings files' `env` over its process env, and a `--settings` flag over
//! those (Claude Code 2.1.322: a `settings.json` `ANTHROPIC_AUTH_TOKEN` reached the endpoint next
//! to the pair, and a later `--settings` replaces an earlier one whole). So the launch's own
//! `--settings` counts as a sign-in source ([`flag_settings`]), and team mode ([`apply_team`])
//! ends the command line with one `--settings`, the launch's own merged with the pair and
//! [`TEAM_CLEARS`] set empty, so no user, project or local settings file moves the endpoint or
//! adds a credential. The image's launcher does the same (`cmux-claude`).

use std::collections::BTreeMap;
use std::path::Path;

use serde_json::{Map, Value};

use crate::codex_cloud_auth::{Inputs, PLACEHOLDER_KEY};

/// Persisted in the session env by the owner start RPC, separate from a profile's team preference.
pub(crate) const REQUIRED_TEAM: &str = "ACPMUX_CLAUDE_TEAM_REQUIRED";

/// The session env key naming a start's explicit Claude auth choice (`own` or `team`).
pub(crate) const AUTH: &str = "CMUX_CLAUDE_AUTH";

/// The session env a start's explicit Claude auth choice asks (`claudeMachineLogin` or
/// `claudeTeamRoute` in its `_meta.acpmux`), checked as `session/new` checks it. One reader for
/// `session/new` and `_acpmux/prewarm`, so a Cloud chat's warmed agent keys as its start does.
pub(crate) fn requested_env(
    meta: Option<&Value>,
    credential: bool,
) -> Result<BTreeMap<String, String>, crate::rpc::RpcError> {
    use crate::rpc::RpcError;
    let flag = |k: &str| meta.and_then(|m| m.get(k)) == Some(&Value::Bool(true));
    let (own, team) = (flag("claudeMachineLogin"), flag("claudeTeamRoute"));
    if (own || team) && credential {
        return Err(RpcError::invalid_params(
            "an explicit Claude auth choice cannot carry a delivered credential",
        ));
    }
    if own && team {
        return Err(RpcError::invalid_params("conflicting Claude auth choices"));
    }
    let mut env = BTreeMap::new();
    if own {
        env.insert(AUTH.to_owned(), "own".to_owned());
    } else if team {
        env.insert(AUTH.to_owned(), "team".to_owned());
        env.insert(REQUIRED_TEAM.to_owned(), "1".to_owned());
    }
    Ok(env)
}

/// Whether a session env holds nothing beyond an explicit Claude auth choice
/// ([`requested_env`]): such a start can take a pooled agent warmed with the same choice.
pub(crate) fn only_auth_choice(env: &BTreeMap<String, String>) -> bool {
    env.keys().all(|k| k == AUTH || k == REQUIRED_TEAM)
}

/// The model-plane pair to add to a Claude launch in team mode, or None (own mode, a pair already
/// set, or not an owner Cloud image). `env` is the launch's effective env (`inputs.var` reads the
/// same), `cwd` its project for project settings, and `resolves` answers whether the team
/// origin's host resolves.
/// `flag` is the launch's own `--settings` ([`flag_settings`]).
pub async fn team_pair<F, Fut>(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
    resolves: F,
) -> Option<[(String, String); 2]>
where
    F: FnOnce(String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    if !inputs.owner_cloud_image() || !chooses_team(inputs, env, flag, cwd, true) {
        return None;
    }
    let origin = inputs.team_origin()?;
    let base = inputs.model_plane_var("ANTHROPIC_BASE_URL").unwrap_or_else(|| origin.clone());
    let key =
        inputs.model_plane_var("ANTHROPIC_API_KEY").unwrap_or_else(|| PLACEHOLDER_KEY.to_owned());
    cloud_pair(origin, base, key, resolves).await
}

/// An explicit Cloud start uses the image's team plane even if the profile carries a personal key.
/// Managed settings can outrank our settings flag, so refuse if they control provider selection.
/// A refusal names its gate (`claude.team.*`), which the start's error carries as `gate`: every
/// gate here once refused with the same `route.unavailable` and a failed probe could not say
/// which (production probe, 2026-11-29 00:52Z).
pub(crate) async fn required_team_pair<F, Fut>(
    inputs: &Inputs<'_>,
    resolves: F,
) -> Result<[(String, String); 2], &'static str>
where
    F: FnOnce(String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    if !inputs.root.join("etc/cmux/agent-auth.sh").is_file() {
        return Err("claude.team.no_agent_auth");
    }
    let path = inputs.root.join("etc/cmux/model-plane.env");
    let owner = inputs.owner_cloud_image();
    let var = |key| {
        if owner {
            inputs.model_plane_var(key)
        } else {
            crate::codex_cloud_auth::file_var(&path, key)
        }
    };
    // An owner image takes the origin as [`team_pair`] does (`team_origin`): a per-home file that
    // kept only the OpenAI pair hides the image's origin from `model_plane_var`, and every
    // explicit Cloud start refused with no route (production probe, 2026-11-28 07:45Z on).
    let origin = if owner { inputs.team_origin() } else { var("CMUX_CODEROUTER_URL") }
        .filter(|origin| origin.starts_with("https://"))
        .ok_or(if owner { "claude.team.no_owner_origin" } else { "claude.team.no_origin" })?;
    // A cmux Cloud image installs its edge route as managed settings (cmux-vm bake.ts
    // `agentModelRouteFiles`) wherever the edge resolves: that is this very team route, not a
    // provider that outranks it. Refusing it refused every explicit Cloud start on a gateway
    // team's machine (production replies probe, 2026-11-29 00:52Z, image a41b4e66).
    if managed_provider_override(inputs.root) && !managed_is_team_route(inputs.root, &origin) {
        return Err("claude.team.managed_override");
    }
    let base = var("ANTHROPIC_BASE_URL").unwrap_or_else(|| origin.clone());
    let key = var("ANTHROPIC_API_KEY").unwrap_or_else(|| PLACEHOLDER_KEY.to_owned());
    cloud_pair(origin, base, key, resolves).await.ok_or("claude.team.host_unresolved")
}

async fn cloud_pair<F, Fut>(
    origin: String,
    base: String,
    key: String,
    resolves: F,
) -> Option<[(String, String); 2]>
where
    F: FnOnce(String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let host = origin.trim_start_matches("https://").split(['/', '?', '#']).next()?.to_owned();
    if host.is_empty() || !resolves(host).await {
        return None;
    }
    Some([("ANTHROPIC_BASE_URL".to_owned(), base), ("ANTHROPIC_API_KEY".to_owned(), key)])
}

/// Claude team mode on a machine joined to the cmux hub that is not a Cloud image
/// (`joined_model_plane.rs`): [`team_pair`]'s rules, but with no pin or `cr use` choice it stays
/// own. `join` is the machine's join now (`joined_model_plane::now`); `resolves` answers whether
/// the hub's host resolves. The pair is the hub origin and the public placeholder key; the
/// machine credential goes in a header the egress proxy fills (`joined_model_plane::claude_headers`).
pub async fn joined_pair<F, Fut>(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
    join: Option<&crate::joined_model_plane::Join>,
    resolves: F,
) -> Option<[(String, String); 2]>
where
    F: FnOnce(String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let join = join.filter(|_| !inputs.owner_cloud_image())?;
    if !chooses_team(inputs, env, flag, cwd, false) || !resolves(join.host().to_owned()).await {
        return None;
    }
    Some([
        ("ANTHROPIC_BASE_URL".to_owned(), join.origin().to_owned()),
        ("ANTHROPIC_API_KEY".to_owned(), PLACEHOLDER_KEY.to_owned()),
    ])
}

/// Why a joined launch that chose team still keeps own on purpose: a pair it sets itself, a
/// managed credential, or an `own` pin over the choice ([`joined_pair`]'s rules before the hub's
/// host is resolved). None: a [`joined_pair`] of None means the host did not resolve.
pub(crate) fn joined_own_reason(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
) -> Option<&'static str> {
    team_or_own(inputs, env, flag, cwd, false).err()
}

/// The `--settings` flag's `env`, which Claude applies over the process env.
fn flag_settings_env(flag: Option<&Map<String, Value>>) -> BTreeMap<String, String> {
    // A JSON `true` or number
    // (`"CLAUDE_CODE_USE_BEDROCK": true`) is the value Claude reads, as the launcher's check
    // (`agent-auth.sh` `cmux_claude_settings_has`) counts it.
    flag.and_then(|s| s.get("env"))
        .and_then(Value::as_object)
        .map(|e| {
            e.iter()
                .filter_map(|(k, v)| {
                    let v = match v {
                        Value::String(s) => s.clone(),
                        Value::Bool(b) => b.to_string(),
                        Value::Number(n) => n.to_string(),
                        _ => return None,
                    };
                    Some((k.clone(), v))
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Whether a launch signs in by itself without a pair in its env: a helper in its flag settings,
/// or a sign-in or personal endpoint `claude_auth::find_in` reads (a key, token, settings env,
/// the `.claude.json` API key or the saved login). A personal endpoint in a settings file (a
/// proxy that signs requests itself) is the person's too, as one in the env or the flag is.
fn saved_sign_in(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag_env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
) -> bool {
    let mut env = env.clone();
    env.entry("HOME".to_owned()).or_insert_with(|| inputs.home.to_string_lossy().into_owned());
    env.extend(flag_env.clone());
    let flag_helper = flag
        .is_some_and(|s| HELPERS.iter().any(|h| s.get(*h).is_some_and(|v| v.as_str() != Some(""))));
    let found = crate::claude_auth::find_in(&env, cwd);
    flag_helper || found.signed_in() || found.endpoint.is_some()
}

/// Whether a Claude session started on this machine from another one fails at create with
/// `joined_model_plane::remote_no_sign_in` (`hub/spawn.rs` `claude_remote_joined`): a joined
/// machine (`joined`) that is no owner Cloud image and not macOS (its keychain sign-in is never
/// read), with no sign-in of its own in this daemon's env (`var`) or `home`. Host health publishes
/// it (`signIn.claude.remote`), so the automatic pick leaves the host out of a Claude start
/// (`placement::claude_signin_refusal`). `root`: the folder `etc/cmux` is read under.
pub(crate) fn remote_sign_in_missing(
    root: &Path,
    home: &Path,
    var: &(dyn Fn(&str) -> Option<String> + Sync),
    joined: bool,
) -> bool {
    if cfg!(target_os = "macos") || !joined || crate::codex_cloud_auth::owner_cloud_image_at(root) {
        return false;
    }
    let inputs = Inputs { root, home, var, broker: false };
    // A team choice is a sign-in: the chain takes the route by the forwarder (`joined_forward.rs`).
    if crate::joined_model_plane::opted_in(&inputs, "CMUX_CLAUDE_AUTH", "claude") {
        return false;
    }
    let env = BTreeMap::from([("HOME".to_owned(), home.to_string_lossy().into_owned())]);
    remote_joined_without_sign_in(&inputs, &env, None, home)
}

/// [`remote_sign_in_missing`] for this machine now: a few stats and the join record's read.
pub(crate) fn remote_sign_in_missing_here() -> bool {
    let home = dirs::home_dir().unwrap_or_default();
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    remote_sign_in_missing(Path::new("/"), &home, &var, crate::joined_model_plane::now().is_some())
}

/// Whether a remote-origin Claude launch (created over the WebSocket listener: a peer's
/// `acpmux new --machine`, a remote device) on a joined machine has nothing to sign in with.
/// One that chose team takes the hub's route by the forwarder on its API port
/// (`joined_forward.rs`; the spawn checks this only for an unchosen launch); one with no pair,
/// key, managed credential or saved sign-in of its own would start Direct and answer "Not logged
/// in" every turn (2026-11-28: lane hosts started from a peer).
pub(crate) fn remote_joined_without_sign_in(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
) -> bool {
    without_sign_in(inputs, env, flag, cwd)
}

/// Whether a Claude launch on a cmux Cloud machine that got no team pair ([`team_pair`] found
/// no `https://` origin, or one that does not resolve) has nothing else to reach a model with:
/// no pair, key, managed credential or saved sign-in of its own. Launched anyway, it started
/// with no `ANTHROPIC_BASE_URL` and the chat died on "Not logged in · Please run /login"
/// (2026-11-29 06:33Z and 07:04Z); the start refuses with no route instead.
/// A flag that could not be read (`Err`) refuses nothing here: the launch reports it itself.
pub(crate) fn cloud_without_route(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: &Result<Option<Map<String, Value>>, String>,
    cwd: &Path,
    session: &str,
) -> bool {
    let Ok(flag) = flag else { return false };
    let refuses = without_sign_in(inputs, env, flag.as_ref(), cwd);
    if refuses {
        tracing::warn!(%session, code = "claude.cloud.no_route", "claude on this Cloud machine has no model route and no sign-in of its own; refusing the start");
    }
    refuses
}

fn without_sign_in(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
) -> bool {
    let flag_env = flag_settings_env(flag);
    let set = |k: &str| {
        (inputs.var)(k).is_some_and(|v| !v.is_empty())
            || flag_env.get(k).is_some_and(|v| !v.is_empty())
    };
    !set("ANTHROPIC_BASE_URL")
        && !set("ANTHROPIC_API_KEY")
        && !managed_credential(&inputs.root.join(MANAGED_SETTINGS))
        && !saved_sign_in(inputs, env, &flag_env, flag, cwd)
}

/// Whether a Claude launch on a joined machine has nothing to sign in with: no
/// `CMUX_CLAUDE_AUTH` pin, no `cr use` choice, and no sign-in of its own, the one a Cloud image
/// would send to its team plane ([`chooses_team`]'s unchosen rule). The joined plane is opt-in,
/// so this launch would reach Claude's own host with no credential.
pub(crate) fn joined_without_sign_in(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
) -> bool {
    let pinned =
        matches!((inputs.var)("CMUX_CLAUDE_AUTH").as_deref().map(str::trim), Some("own" | "team"));
    !pinned && inputs.choice_for("claude").is_none() && chooses_team(inputs, env, flag, cwd, true)
}

/// Whether a Claude launch takes a team plane (module docs; [`team_pair`] and [`joined_pair`]):
/// never over a pair the launch sets or a managed credential; then `CMUX_CLAUDE_AUTH=own|team`,
/// then `cr use`'s choice; with neither, `unchosen_team` and no sign-in of its own.
fn chooses_team(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
    unchosen_team: bool,
) -> bool {
    team_or_own(inputs, env, flag, cwd, unchosen_team).is_ok()
}

/// [`chooses_team`] with the reason a launch keeps own, in words for a log.
fn team_or_own(
    inputs: &Inputs<'_>,
    env: &BTreeMap<String, String>,
    flag: Option<&Map<String, Value>>,
    cwd: &Path,
    unchosen_team: bool,
) -> Result<(), &'static str> {
    let var = |k: &str| (inputs.var)(k).filter(|v| !v.is_empty());
    let flag_env = flag_settings_env(flag);
    let set = |k: &str| var(k).is_some() || flag_env.get(k).is_some_and(|v| !v.is_empty());
    // A pair in the launch already (the person's, or a route's) wins, as in the launcher.
    if set("ANTHROPIC_BASE_URL") {
        return Err("the launch sets ANTHROPIC_BASE_URL itself");
    }
    if set("ANTHROPIC_API_KEY") {
        return Err("the launch sets ANTHROPIC_API_KEY itself");
    }
    // Managed settings outrank every `--settings`, so team mode cannot empty a credential there:
    // keep own mode, whatever was chosen, rather than send it to the team endpoint.
    if managed_credential(&inputs.root.join(MANAGED_SETTINGS)) {
        return Err("a managed settings file holds a credential");
    }
    let pinned = match var("CMUX_CLAUDE_AUTH").as_deref().map(str::trim) {
        Some("own") => return Err("CMUX_CLAUDE_AUTH pins own"),
        Some("team") => true,
        _ => false,
    };
    if !pinned {
        match inputs.choice_for("claude") {
            Some("own") => return Err("the recorded choice is own"),
            Some(_) => {}
            None if !unchosen_team => return Err("no choice is recorded"),
            None => {
                if saved_sign_in(inputs, env, &flag_env, flag, cwd) {
                    return Err("the launch has a sign-in of its own");
                }
            }
        }
    }
    Ok(())
}

/// The env Claude's sign-in check reads for one launch with the resolved profile env `profile`,
/// over the daemon's own env `daemon` (less `machine.env`'s names), the vault's entries `vault`
/// and `machine.env`'s values `machine` (`provider_cloud_auth::LaunchEnv::new`). A `remote`
/// (remote-origin) launch starts from the fixed host base `daemon` and its profile only, so a
/// vault or `machine.env` value is no sign-in of its own (#43821).
#[cfg(test)]
pub(crate) fn launch_env(
    profile: BTreeMap<String, String>,
    daemon: BTreeMap<String, String>,
    vault: Vec<(String, String)>,
    machine: BTreeMap<String, String>,
    remote: bool,
) -> BTreeMap<String, String> {
    crate::provider_cloud_auth::LaunchEnv::new(
        "claude",
        profile,
        daemon,
        vault,
        machine,
        Vec::new(),
        remote,
    )
    .into_env()
}

/// The env Claude's sign-in check reads for one launch (`hub/spawn.rs`): this daemon's env, vault
/// and `machine.env` now under the resolved profile, or for a `remote` launch only the host base
/// it starts from and the profile (`provider_cloud_auth::LaunchEnv::now`; tests: `launch_env`).
pub(crate) fn launch_env_now(
    profile: BTreeMap<String, String>,
    remote: bool,
) -> BTreeMap<String, String> {
    crate::provider_cloud_auth::LaunchEnv::now("claude", profile, remote).into_env()
}

/// Claude's managed settings on Linux, under the machine root.
const MANAGED_SETTINGS: &str = "etc/claude-code/managed-settings.json";

/// Whether the managed settings at `path` name a credential, endpoint, provider switch or
/// helper. Claude applies them over every other source, `--settings` included, so team mode
/// could not clear one. A file that exists but does not read counts (fail safe: own mode).
fn managed_credential(path: &Path) -> bool {
    provider_settings_at(path, false)
}

/// An app-issued model token may only reach that same app's endpoint.
/// Managed settings outrank launch flags, including an injected auth
/// header. Check both the main file and the managed JSON fragments.
pub(crate) fn managed_model_override(
    root: &Path,
    env: &BTreeMap<String, String>,
    cwd: &Path,
) -> bool {
    let prefs = root.join("Library/Managed Preferences");
    let plist = "com.anthropic.claudecode.plist";
    let mut files = vec![prefs.join(plist)];
    // A profile can change USER or HOME. Include the machine account's
    // policy as well as any additional launch-local sources.
    let user_home = dirs::home_dir();
    for user in [
        env.get("USER").cloned(),
        std::env::var("USER").ok(),
        user_home.as_deref().and_then(Path::file_name).and_then(|s| s.to_str()).map(str::to_owned),
    ]
    .into_iter()
    .flatten()
    {
        if !user.is_empty() && !user.contains('/') && user != "." && user != ".." {
            files.push(prefs.join(user).join(plist));
        }
    }
    for home in [
        crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[env]),
        crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[]),
        user_home.map(|p| p.join(".claude")),
        env.get("HOME").filter(|s| !s.is_empty()).map(|s| Path::new(s).join(".claude")),
    ]
    .into_iter()
    .flatten()
    {
        files.push(cwd.join(home).join("remote-settings.json"));
    }
    files.sort();
    files.dedup();
    if files.iter().any(|path| provider_settings_at(path, true)) {
        return true;
    }

    ["etc/claude-code", "Library/Application Support/ClaudeCode"].into_iter().any(|base| {
        let dir = root.join(base);
        if provider_settings_at(&dir.join("managed-settings.json"), true) {
            return true;
        }
        let entries = match std::fs::read_dir(dir.join("managed-settings.d")) {
            Ok(entries) => entries,
            Err(e) => return e.kind() != std::io::ErrorKind::NotFound,
        };
        entries.into_iter().any(|entry| {
            let Ok(entry) = entry else { return true };
            let path = entry.path();
            path.extension().is_some_and(|ext| ext == "json") && provider_settings_at(&path, true)
        })
    })
}

fn plist_value_to_json(value: plist::Value) -> Option<Value> {
    match value {
        plist::Value::Array(items) => {
            items.into_iter().map(plist_value_to_json).collect::<Option<Vec<_>>>().map(Value::Array)
        }
        plist::Value::Dictionary(dict) => {
            let mut map = serde_json::Map::with_capacity(dict.len());
            for (k, v) in dict {
                map.insert(k, plist_value_to_json(v)?);
            }
            Some(Value::Object(map))
        }
        plist::Value::Boolean(b) => Some(Value::Bool(b)),
        plist::Value::String(s) => Some(Value::String(s)),
        plist::Value::Integer(i) => {
            i.as_signed().map(Value::from).or_else(|| i.as_unsigned().map(Value::from))
        }
        plist::Value::Real(r) => {
            Some(serde_json::Number::from_f64(r).map_or(Value::Null, Value::Number))
        }
        plist::Value::Data(bytes) => {
            Some(Value::Array(bytes.into_iter().map(Value::from).collect()))
        }
        plist::Value::Date(d) => Some(Value::String(d.to_xml_format())),
        plist::Value::Uid(u) => Some(Value::from(u.get())),
        _ => None,
    }
}

fn provider_settings_at(path: &Path, include_headers: bool) -> bool {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) => return e.kind() != std::io::ErrorKind::NotFound,
    };
    let value = if path.extension().is_some_and(|s| s == "plist") {
        plist::Value::from_reader(std::io::Cursor::new(&bytes)).ok().and_then(plist_value_to_json)
    } else {
        serde_json::from_slice::<Value>(&bytes).ok()
    };
    let Some(Value::Object(settings)) = value else {
        return true;
    };
    let on = |v: &Value| match v {
        Value::String(s) => {
            let s = s.trim();
            !s.is_empty() && s != "0" && !s.eq_ignore_ascii_case("false")
        }
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|f| f != 0.0),
        _ => false,
    };
    let mut keys = ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL"]
        .into_iter()
        .chain(TEAM_CLEARS.into_iter().filter(|k| include_headers || *k != HEADERS));
    let env = settings.get("env").and_then(Value::as_object);
    keys.any(|k| env.and_then(|e| e.get(k)).is_some_and(on))
        || HELPERS.iter().any(|h| settings.get(*h).is_some_and(on))
}

/// Managed provider settings outrank the endpoint's launch environment.
pub(crate) fn managed_provider_override(root: &Path) -> bool {
    managed_credential(&root.join(MANAGED_SETTINGS))
}

/// Whether the managed settings route Claude to the team `origin` only: their
/// `ANTHROPIC_BASE_URL` is on the origin's host, any key is the edge placeholder (as a value or
/// the image's `printf` helper), and they set no other credential, header, provider switch or
/// helper. The image's own managed route is exactly that; anything else outranks team mode.
pub(crate) fn managed_is_team_route(root: &Path, origin: &str) -> bool {
    let Ok(text) = std::fs::read_to_string(root.join(MANAGED_SETTINGS)) else { return false };
    let Ok(Value::Object(settings)) = serde_json::from_str::<Value>(&text) else { return false };
    let host = |url: &str| {
        url.strip_prefix("https://")
            .and_then(|rest| rest.split(['/', '?', '#']).next())
            .filter(|h| !h.is_empty() && !h.contains('@'))
            .map(str::to_ascii_lowercase)
    };
    let Some(team_host) = host(origin) else { return false };
    let env = settings.get("env").and_then(Value::as_object);
    let set = |k: &str| {
        env.and_then(|e| e.get(k)).is_some_and(|v| {
            !matches!(v, Value::Null) && v.as_str().is_none_or(|s| !s.trim().is_empty())
        })
    };
    let base_ok = env
        .and_then(|e| e.get("ANTHROPIC_BASE_URL"))
        .and_then(Value::as_str)
        .and_then(|b| host(b.trim()))
        .is_some_and(|h| h == team_host);
    let key_ok = env
        .and_then(|e| e.get("ANTHROPIC_API_KEY"))
        .is_none_or(|v| v.as_str() == Some(PLACEHOLDER_KEY));
    let placeholder_helper = format!("printf %s '{PLACEHOLDER_KEY}'");
    let helpers_ok = HELPERS.iter().all(|h| match settings.get(*h) {
        None => true,
        Some(v) => *h == "apiKeyHelper" && v.as_str() == Some(placeholder_helper.as_str()),
    });
    base_ok && key_ok && helpers_ok && !TEAM_CLEARS.iter().any(|k| set(k))
}

/// Keep the endpoint credential's launch independent of file and profile settings.
pub(crate) fn isolate_endpoint_settings(argv: &mut Vec<String>) {
    let Some((program, args)) = argv.split_first() else { return };
    let mut isolated = vec![program.clone(), "--setting-sources".to_owned(), String::new()];
    let (args, _) = settings_args(args);
    let mut words = args.into_iter();
    while let Some(word) = words.next() {
        if word == "--setting-sources" {
            words.next();
        } else if word == "--" {
            isolated.push(word);
            isolated.extend(words);
            break;
        } else if !word.starts_with("--setting-sources=") {
            isolated.push(word);
        }
    }
    *argv = isolated;
}

/// Start on the CLI's machine-wide account, clearing credentials from the profile, inherited
/// environment and Claude settings. The OAuth store remains in the same home as auth status.
pub(crate) fn apply_machine_login(
    env: &mut BTreeMap<String, String>,
    argv: &mut Vec<String>,
    mut account: BTreeMap<String, String>,
    generated_settings: Option<&Map<String, Value>>,
) -> bool {
    let at = argv.iter().position(|arg| arg == "--").unwrap_or(argv.len());
    // Claude takes only the last flag. Keep file settings in place, including policy rules,
    // and refuse a launch that would require copying an existing flag's settings into argv.
    if argv.iter().take(at).any(|arg| arg == "--settings" || arg.starts_with("--settings=")) {
        return false;
    }
    let clears = [
        ("ANTHROPIC_BASE_URL".to_owned(), String::new()),
        ("ANTHROPIC_API_KEY".to_owned(), String::new()),
    ];
    argv.splice(at..at, ["--settings".to_owned(), team_settings(generated_settings, &clears, "")]);
    let unset = TEAM_CLEARS
        .into_iter()
        .chain([
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_BASE_URL",
            "CMUX_CLAUDE_TEAM_API_KEY",
            "CMUX_CLAUDE_TEAM_BASE_URL",
            "HOME",
            "CLAUDE_CONFIG_DIR",
            TEAM_MARKER,
            crate::routes::NAME_KEY,
            crate::routes::PROFILE_ROUTE_KEY,
            crate::byo_endpoint::OWN_ENDPOINT_KEY,
        ])
        .chain(env.get(crate::routes::UNSET_KEY).into_iter().flat_map(|list| list.split(',')))
        .filter(|key| !key.is_empty())
        .map(str::to_owned)
        .collect();
    account.insert("CMUX_CLAUDE_AUTH".into(), "own".into());
    crate::routes::apply(env, &crate::routes::RouteEnv { set: account, unset });
    true
}

/// The key itself stays in the process environment. The last settings overlay
/// pins the official origin and disables competing credential sources.
pub(crate) fn isolate_api_key_settings(argv: &mut Vec<String>) {
    isolate_endpoint_settings(argv);
    let at = argv.iter().position(|arg| arg == "--").unwrap_or(argv.len());
    argv.splice(at..at, ["--settings".to_owned(), api_key_settings(None)]);
}

pub(crate) fn api_key_settings(settings: Option<&Map<String, Value>>) -> String {
    team_settings(
        settings,
        &[
            ("ANTHROPIC_BASE_URL".to_owned(), "https://api.anthropic.com".to_owned()),
            ("CLAUDE_CODE_USE_BEDROCK".to_owned(), String::new()),
        ],
        "",
    )
}

/// The credentials and provider switches team mode must not keep, as the image's launcher clears
/// them for a shared machine (`agent-auth.sh`): a personal token next to the pair would be sent to
/// the team's endpoint (`ANTHROPIC_AUTH_TOKEN` outranks `ANTHROPIC_API_KEY`), and a provider switch
/// would route the launch away from it. `ANTHROPIC_CUSTOM_HEADERS` keeps only its usage attribution
/// lines ([`cmux_headers`]).
pub(crate) const TEAM_CLEARS: [&str; 6] = [
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "ANTHROPIC_CUSTOM_HEADERS",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
];

/// The profile-env marker of a team-mode launch, for the remote chain's settings; never in the
/// child's env (`agent/command.rs` removes it).
pub(crate) const TEAM_MARKER: &str = "ACPMUX_CLAUDE_TEAM_PLANE";

/// The extra request headers team mode keeps: the usage attribution lines (`x-cmux-workspace-id`,
/// `x-cmux-surface-id`; `agent-config.sh` sets them in every cmux terminal), never a person's own.
pub(crate) const HEADERS: &str = "ANTHROPIC_CUSTOM_HEADERS";

/// The lines of a `ANTHROPIC_CUSTOM_HEADERS` value team mode keeps, one per line: the `x-cmux-*`
/// usage attribution and the call's priority line, which names no person and carries no
/// credential. fleet-only-ok: every gateway call of every user already carries the priority line
/// (`via_gateway`, kept by the 2026-11-26 cut); team mode is a gateway call that dropped it, so a
/// person's Cloud chat queued as background work: held 60 s, answered 503, retried
/// (cloud-journey-prod run 46297436549: first text 117 s, model request out at +107.8 s).
pub(crate) fn cmux_headers(value: &str) -> String {
    value
        .lines()
        .filter(|l| {
            let l = l.trim_start().to_ascii_lowercase();
            // fleet-only-ok: the gateway priority line every user's gateway call already sends.
            l.starts_with("x-cmux-") || l.starts_with("x-subrouter-priority:")
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// fleet-only-ok: same all-user gateway priority line as [`cmux_headers`].
/// `kept` with the priority line the hub decided at spawn ([`crate::subrouter_priority::ENV`]
/// in the profile env) in place of any it had. The launch adds that line to
/// `ANTHROPIC_CUSTOM_HEADERS` only after this (`agent/command.rs`), and team mode's `--settings`
/// env outranks the process env, so it never reached a team-mode call.
fn with_spawn_priority(kept: String, env: &BTreeMap<String, String>) -> String {
    let get = |k: &str| match k {
        HEADERS => Some(kept.clone()),
        // The team endpoint is a gateway: the header always goes.
        "ANTHROPIC_BASE_URL" => Some("https://team-gateway.invalid".to_owned()),
        _ => env.get(k).cloned(),
    };
    // fleet-only-ok: the all-user gateway priority line (see cmux_headers).
    crate::subrouter_priority::custom_headers(get, true).unwrap_or(kept)
}

/// The team pair of a profile env [`apply_team`] marked, or None.
pub(crate) fn marked_pair(env: &BTreeMap<String, String>) -> Option<[(String, String); 2]> {
    env.get(TEAM_MARKER)?;
    let get = |k: &str| Some((k.to_owned(), env.get(k)?.clone()));
    Some([get("ANTHROPIC_BASE_URL")?, get("ANTHROPIC_API_KEY")?])
}

/// Whether `argv` starts Claude Code itself, not a launcher that picks Claude's provider on its
/// own (`claude-sr`'s `sr claude proxy`, `claude-cr`'s `cr <route>`, any wrapper of that kind).
/// Team mode is only for the former: its `--settings` env outranks the env such a launcher
/// exports, so it would send a route the person chose to the team's model plane.
pub(crate) fn launches_claude_itself(argv: &[String]) -> bool {
    argv.first()
        .and_then(|program| Path::new(program).file_name())
        .is_some_and(|name| name == "claude")
}

/// The settings keys that run a credential helper (`claude_auth.rs` counts the same).
const HELPERS: [&str; 3] = ["apiKeyHelper", "awsCredentialExport", "awsAuthRefresh"];

/// The flag settings Claude would read from `argv` (after its program): the value of its last
/// `--settings` (or `--settings=`), inline JSON or a file relative to `cwd`, as Claude takes it.
/// `Ok(None)` without one; `Err` when it cannot be read as a JSON object, so a caller keeps own.
pub(crate) fn flag_settings(
    argv: &[String],
    cwd: &Path,
) -> Result<Option<Map<String, Value>>, String> {
    let Some(value) = settings_args(argv).1 else { return Ok(None) };
    let text = if value.trim_start().starts_with('{') {
        value
    } else {
        let path = cwd.join(&value);
        std::fs::read_to_string(&path).map_err(|e| format!("--settings {}: {e}", path.display()))?
    };
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Object(map)) => Ok(Some(map)),
        Ok(_) => Err("--settings is not a JSON object".to_owned()),
        Err(e) => Err(format!("--settings: {e}")),
    }
}

/// Whether the last settings flag references a file.
pub(crate) fn has_file_flag_settings(argv: &[String]) -> bool {
    settings_args(argv).1.is_some_and(|value| !value.trim_start().starts_with('{'))
}

/// `argv` without any `--settings` (before a `--`): the rest of its words, in order.
pub(crate) fn without_settings(argv: &[String]) -> Vec<String> {
    settings_args(argv).0
}

/// `argv` without any `--settings` (before a `--`), and the last one's value.
pub(crate) fn settings_args(argv: &[String]) -> (Vec<String>, Option<String>) {
    let mut rest = Vec::with_capacity(argv.len());
    let mut last = None;
    let mut words = argv.iter();
    while let Some(word) = words.next() {
        // Positional words follow `--`: none is a flag.
        if word == "--" {
            rest.push(word.clone());
            rest.extend(words.cloned());
            break;
        }
        if word == "--settings" {
            last = words.next().cloned().or(last);
        } else if let Some(value) = word.strip_prefix("--settings=") {
            last = Some(value.to_owned());
        } else {
            rest.push(word.clone());
        }
    }
    (rest, last)
}

/// The one `--settings` a team-mode launch ends with: `flag` (the launch's own) with the pair
/// and every [`TEAM_CLEARS`] name set empty in its `env`, over any settings file's.
/// `headers` is the launch's `ANTHROPIC_CUSTOM_HEADERS`, of which only [`cmux_headers`] stays.
pub(crate) fn team_settings(
    flag: Option<&Map<String, Value>>,
    pair: &[(String, String); 2],
    headers: &str,
) -> String {
    Value::Object(team_settings_map(flag, pair, headers)).to_string()
}

/// Check only the parts of a settings file that survive the team overlay.
pub(crate) fn team_settings_would_copy_secret(flag: &Map<String, Value>) -> bool {
    let blank_pair = [
        ("ANTHROPIC_BASE_URL".to_owned(), String::new()),
        ("ANTHROPIC_API_KEY".to_owned(), String::new()),
    ];
    let settings = Value::Object(team_settings_map(Some(flag), &blank_pair, ""));
    contains_settings_secret(&settings, false)
}

fn contains_settings_secret(value: &Value, sensitive: bool) -> bool {
    match value {
        Value::Object(fields) => fields.iter().any(|(key, value)| {
            !crate::secret_scan::find(key).is_empty()
                || contains_settings_secret(
                    value,
                    sensitive
                        || crate::config::profiles::secret_looking(key)
                        || key.eq_ignore_ascii_case("headers"),
                )
        }),
        Value::Array(items) => items.iter().any(|item| contains_settings_secret(item, sensitive)),
        Value::String(text) => {
            !text.trim().is_empty() && (sensitive || !crate::secret_scan::find(text).is_empty())
        }
        Value::Number(_) => sensitive,
        Value::Null | Value::Bool(_) => false,
    }
}

pub(crate) fn team_settings_map(
    flag: Option<&Map<String, Value>>,
    pair: &[(String, String); 2],
    headers: &str,
) -> Map<String, Value> {
    let mut settings = flag.cloned().unwrap_or_default();
    let env = settings.entry("env").or_insert_with(|| Value::Object(Map::new()));
    if !env.is_object() {
        *env = Value::Object(Map::new());
    }
    if let Value::Object(env) = env {
        for key in TEAM_CLEARS {
            env.insert(key.to_owned(), Value::String(String::new()));
        }
        env.insert(HEADERS.to_owned(), Value::String(cmux_headers(headers)));
        for (k, v) in pair {
            env.insert(k.clone(), Value::String(v.clone()));
        }
    }
    // No personal credential helper answers the team endpoint, whatever a settings file names;
    // the pair's key alone does not guarantee that.
    for helper in HELPERS {
        settings.insert(helper.to_owned(), Value::String(String::new()));
    }
    settings
}

/// Put team mode in a Claude launch: the pair in the profile env, without [`TEAM_CLEARS`] there,
/// and with them on the list the launch removes from the inherited env (`routes::UNSET_KEY`, read
/// by `agent/command.rs`); and `argv`'s `--settings` replaced by [`team_settings`] at its end, so
/// no settings file adds one either.
/// A remote chain's command line refuses a profile `--settings` and ends with its own
/// (`hub/remote_sandbox.rs`), so `remote` leaves `argv` alone: the chain merges
/// [`team_settings`] into its own when the profile env carries [`TEAM_MARKER`].
pub(crate) fn apply_team(
    env: &mut BTreeMap<String, String>,
    argv: &mut Vec<String>,
    flag: Option<&Map<String, Value>>,
    pair: [(String, String); 2],
    headers: &str,
    remote: bool,
) {
    env.insert(TEAM_MARKER.to_owned(), "1".to_owned());
    let kept = with_spawn_priority(cmux_headers(headers), env);
    if !remote && let Some((program, args)) = argv.split_first() {
        let mut rest = settings_args(args).0;
        let at = rest.iter().position(|arg| arg == "--").unwrap_or(rest.len());
        rest.splice(at..at, ["--settings".to_owned(), team_settings(flag, &pair, &kept)]);
        rest.insert(0, program.clone());
        *argv = rest;
    }
    let mut unset: Vec<String> = env
        .get(crate::routes::UNSET_KEY)
        .map(|list| list.split(',').filter(|k| !k.is_empty()).map(str::to_owned).collect())
        .unwrap_or_default();
    for key in TEAM_CLEARS {
        env.remove(key);
        // The kept usage headers replace the inherited value (the profile env goes on after it);
        // an unset name would remove them too.
        if key == HEADERS && !kept.is_empty() {
            unset.retain(|k| k != key);
            env.insert(key.to_owned(), kept.clone());
        } else if !unset.iter().any(|k| k == key) {
            unset.push(key.to_owned());
        }
    }
    env.insert(crate::routes::UNSET_KEY.to_owned(), unset.join(","));
    env.extend(pair);
}

/// The Claude pair the machine plane would fill (`cloud_model_plane::fill_*`) for an own-mode
/// launch on a Cloud machine, put on the launch's unset list so it keeps its own sign-in. The
/// plane resolves on any machine made with the team's edge rule, a spare readied while the team
/// was in gateway mode too, so the fill would route a person who chose own (or whose team turned
/// gateway mode off before they claimed it) through the gateway (cloud-journey-prod run
/// 46180763455). As the image launcher's own mode (`cmux_agent_drop_model_plane_env`), only a
/// name the profile does not set and whose value the launch would get is the plane's (or none).
pub(crate) fn drop_plane_pair(
    env: &mut BTreeMap<String, String>,
    effective: &BTreeMap<String, String>,
    plane: &BTreeMap<String, String>,
) {
    let mut unset: Vec<String> = env
        .get(crate::routes::UNSET_KEY)
        .map(|list| list.split(',').filter(|k| !k.is_empty()).map(str::to_owned).collect())
        .unwrap_or_default();
    let before = unset.len();
    for key in ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY"] {
        let Some(planed) = plane.get(key).filter(|v| !v.is_empty()) else { continue };
        if env.contains_key(key) || unset.iter().any(|k| k == key) {
            continue;
        }
        let theirs = effective.get(key).filter(|v| !v.is_empty());
        // The plane's value, or (a base URL) any URL on the plane's host, as a gateway-mode
        // prime may write it with a path or a trailing slash.
        let plane_value = |v: &String| {
            v == planed
                || (key == "ANTHROPIC_API_KEY" && v == crate::cloud_model_plane::PLACEHOLDER)
                || (key == "ANTHROPIC_BASE_URL" && crate::cloud_model_plane::same_host(v, planed))
        };
        if theirs.is_none_or(plane_value) {
            unset.push(key.to_owned());
        }
    }
    if unset.len() != before {
        env.insert(crate::routes::UNSET_KEY.to_owned(), unset.join(","));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "claude_cloud_auth_tests.rs"]
mod tests;
