//! The Chief's built-in presets (P0 after cx-1l61, chief decision on
//! manaflow-ai/cmux#13742). A Chief host started outside the cmux app (the
//! always-on brain's LaunchAgent, `cmux chief -p`) is not the person, so it
//! may not set a preset's spawn env. It names a built-in preset instead and
//! sends no env; acpmux fills the env from this definition, never from the
//! client:
//!
//! - fixed flags (literal keys and values);
//! - cache keys derived from the name (`optchat-<home id>-<role>`);
//! - codex paths derived from this daemon's own Chief home
//!   (`ACPMUX_CHIEF_MUX_HOME` at launch or a matching daemon handoff) and bundle, the same
//!   paths optchat-chief's `Paths` uses (`$MUX_HOME/optchat/...`);
//! - a subagent's cmux sockets from this daemon's own environment (what
//!   launchd, the app or the Chief host started it with) and PATH = the
//!   daemon's bundle directory first, then its login PATH.
//!
//! Names (the home id is 8 lowercase hex, the slot 0 to 63):
//! `optchat-chief-<id>`, `optchat-chief-codex-<id>`, `optchat-chief-other-<id>`,
//! `optchat-chief-<brain>-<id>` for each open-source brain in [`BRAINS`] (turns),
//! `optchat-compact-<id>-slot-<k>` (compactor slots), `optchat-sub-<id>`,
//! `optchat-sub-<id>-claude`, `optchat-sub-<id>-codex`, `optchat-sub-<id>-other` (subagents).
//! Any env a client sends (a built-in name included) stays the person's to
//! set (`hub/person.rs`). Always the isolated layout: optchat-chief's
//! `OPTCHAT_CHIEF_ISOLATE=0` variant is not built in.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub mod cloud;
#[cfg(unix)]
pub(crate) mod handoff;

/// The daemon's own environment key that names the Chief home whose codex
/// homes built-in codex presets use.
pub const CHIEF_MUX_HOME_ENV: &str = "ACPMUX_CHIEF_MUX_HOME";

/// The cmux keys a built-in subagent preset copies from this daemon's own
/// environment when present (optchat-chief `cmux_env::pinned_subset`).
pub const SUBAGENT_PINNED_KEYS: [&str; 7] = [
    "CMUX_TUI_SOCKET",
    "CMUX_MUX_SOCKET",
    // The socket path of the Chief's owner daemon: a route, not a
    // credential (any same-uid process can reach that socket); copied only
    // when this daemon itself was started with it.
    "CMUX_CHIEF_OWNER_SOCKET",
    "CMUX_BUNDLED_CLI_PATH",
    "CMUX_SOCKET_PATH",
    "CMUX_APP_DAEMON_SOCKET",
    "CMUX_CHIEF_APP_SOCKET",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TurnKind {
    Default,
    Codex,
    Other,
    Brain,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Role {
    Turn(TurnKind),
    Compact(u8),
    Sub { other: bool },
}

/// The open-source brains a Chief turn can run on (chief-cohesion OSS-LOCAL-BRAINS.md): the
/// acpmux family, and the env key that points the brain at its own home. The Chief owns that
/// home (`$MUX_HOME/optchat/brains/<family>`, optchat-chief `brain_home.rs`): it writes the
/// brain's config there (models through the team gateway, the brain's own scheduler and chat
/// channels off), so the person's own `~/.hermes` or `~/.openclaw` never runs a Chief turn and
/// a turn never changes them.
pub const BRAINS: [(&str, &str); 2] = [("hermes", "HERMES_HOME"), ("openclaw", "OPENCLAW_HOME")];

/// The `initialize` feature that says this daemon defines the brain turn presets and their
/// homes: a Chief puts a turn on a brain only on a daemon that has it, since an older one would
/// start the brain with the person's own home.
pub const BRAIN_PRESETS_FEATURE: &str = "chiefBrainPresets";

/// The brain home env of a turn or subagent of `family` for the Chief at `chief`, when the
/// family is an open-source brain ([`BRAINS`]).
/// Env a brain's processes need beside its home, from the home's path. Hermes keeps one gateway
/// daemon per OS user per host and serves every profile from it, found through
/// `HERMES_GATEWAY_LOCK_DIR` (default `$XDG_STATE_HOME/hermes/gateway-locks`): without its own
/// dir the Chief's Hermes attached to whatever Hermes gateway the user had (their own, with their
/// config and keys, or one left from an earlier Chief whose home is gone: every session/new then
/// answered storage_unavailable). optchat-chief `brain_gateway.rs` gives its gateway the same
/// dir, `<HERMES_HOME>/gateway-locks`.
pub fn brain_side_env(family: &str, home_dir: &str) -> Vec<(String, String)> {
    match family {
        "hermes" => vec![(
            "HERMES_GATEWAY_LOCK_DIR".to_owned(),
            Path::new(home_dir).join("gateway-locks").display().to_string(),
        )],
        _ => Vec::new(),
    }
}

pub fn brain_home_env(family: &str, chief: &Path) -> Option<(String, String)> {
    BRAINS.iter().find(|(f, _)| *f == family).map(|(f, key)| {
        ((*key).to_owned(), chief.join("optchat").join("brains").join(f).display().to_string())
    })
}

/// The home of the Chief whose record id is `chief` under the Chief home `root` (cmux-tui
/// `chief_brains::brain_home`: `c/<last 8 of the id, lowercased>`, whose `chief-id` file names
/// it); the Chief home itself for the default Chief, a new Chief (no id yet) or an id with no
/// directory of its own here.
fn chief_dir(root: &Path, chief: Option<&str>) -> PathBuf {
    let Some(id) = chief.map(str::trim).filter(|id| !id.is_empty()) else {
        return root.to_path_buf();
    };
    let tail = id.get(id.len().saturating_sub(8)..).unwrap_or(id).to_ascii_lowercase();
    let dir = root.join("c").join(tail);
    let owner = std::fs::read_to_string(dir.join("chief-id")).unwrap_or_default();
    if owner.trim() == id { dir } else { root.to_path_buf() }
}

/// The env a Chief editor's check of brain `family` runs with (`_acpmux/harness/doctor
/// {chief: true}`): this daemon's Chief home's brain home and the person's provider keys
/// blanked, as a Chief turn on it runs. None: `family` is no brain. Err: this daemon has no
/// Chief home, or the Chief has not written the brain's home yet (it does at each start).
pub fn brain_check_env(
    family: &str,
    ctx: &Context,
    chief: Option<&str>,
) -> Option<Result<BTreeMap<String, String>, String>> {
    BRAINS.iter().find(|(f, _)| *f == family)?;
    let Some(root) = ctx.chief_home.as_ref() else {
        return Some(Err(format!(
            "this acpmux has no Chief home ({CHIEF_MUX_HOME_ENV}); restart the Chief"
        )));
    };
    let home = &chief_dir(root, chief);
    let (key, dir) = brain_home_env(family, home)?;
    if !Path::new(&dir).is_dir() {
        return Some(Err(format!(
            "the Chief has not written its {family} home yet ({dir}); restart the Chief, then check again"
        )));
    }
    let mut env = BTreeMap::from([("MUX_HOME".to_owned(), home.display().to_string())]);
    env.extend(brain_side_env(family, &dir));
    env.insert(key, dir);
    for key in crate::login_env::PROVIDER_KEYS {
        env.insert(key.to_owned(), String::new());
    }
    Some(Ok(env))
}

/// A parsed built-in preset name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Builtin {
    role: Role,
    home_id: String,
}

/// optchat-chief `paths::home_id`: FNV-1a (32 bit) of the path's bytes,
/// 8 lowercase hex digits.
fn path_home_id(home: &Path) -> String {
    let mut hash: u32 = 0x811c_9dc5;
    for b in home.as_os_str().as_encoded_bytes() {
        hash ^= u32::from(*b);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    format!("{hash:08x}")
}

fn home_id(text: &str) -> Option<String> {
    (text.len() == 8 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
        .then(|| text.to_owned())
}

pub(super) const CODEX_SUGGESTIONS_ENV: &str = "CODEX_ACP_PROMPT_SUGGESTIONS";

/// Match the per-role key issued here and by older Chief hosts.
pub(super) fn is_chief_codex_cache_key(key: &str) -> bool {
    let Some((id, role)) = key.strip_prefix("optchat-").and_then(|s| s.split_once('-')) else {
        return false;
    };
    matches!(role, "turn" | "compact" | "sub") && home_id(id).is_some()
}

impl Builtin {
    pub(crate) fn default_turn(&self, root: &Path) -> bool {
        matches!(self.role, Role::Turn(_)) && self.home_id == path_home_id(root)
    }

    #[cfg(unix)]
    fn requires_home(&self) -> bool {
        matches!(self.role, Role::Turn(TurnKind::Codex | TurnKind::Brain))
    }

    /// A subagent preset (`optchat-sub-<id>`, `-claude`, `-codex`, `-other`): its chats start at
    /// the person's start level, as a plain chat does (`hub/start_mode.rs`, cmux#27847).
    pub fn is_subagent(&self) -> bool {
        matches!(self.role, Role::Sub { .. })
    }
}

/// The built-in preset `name` names, if any.
pub fn parse(name: &str) -> Option<Builtin> {
    if let Some(rest) = name.strip_prefix("optchat-chief-codex-") {
        return home_id(rest).map(|home_id| Builtin { role: Role::Turn(TurnKind::Codex), home_id });
    }
    if let Some(rest) = name.strip_prefix("optchat-chief-other-") {
        return home_id(rest).map(|home_id| Builtin { role: Role::Turn(TurnKind::Other), home_id });
    }
    for (brain, _) in BRAINS {
        if let Some(rest) = name
            .strip_prefix("optchat-chief-")
            .and_then(|r| r.strip_prefix(brain)?.strip_prefix('-'))
        {
            return home_id(rest)
                .map(|home_id| Builtin { role: Role::Turn(TurnKind::Brain), home_id });
        }
    }
    if let Some(rest) = name.strip_prefix("optchat-chief-") {
        return home_id(rest)
            .map(|home_id| Builtin { role: Role::Turn(TurnKind::Default), home_id });
    }
    if let Some(rest) = name.strip_prefix("optchat-compact-") {
        let (id, slot) = rest.split_once("-slot-")?;
        let slot = (1..=2).contains(&slot.len()).then_some(slot)?;
        let k: u8 = slot.bytes().all(|b| b.is_ascii_digit()).then(|| slot.parse().ok())??;
        if k > 63 || (slot.len() == 2 && slot.starts_with('0')) {
            return None;
        }
        return home_id(id).map(|home_id| Builtin { role: Role::Compact(k), home_id });
    }
    if let Some(rest) = name.strip_prefix("optchat-sub-") {
        let (id, other) = if let Some(id) = rest.strip_suffix("-other") {
            (id, true)
        } else {
            let id = rest
                .strip_suffix("-claude")
                .or_else(|| rest.strip_suffix("-codex"))
                .unwrap_or(rest);
            (id, false)
        };
        return home_id(id).map(|home_id| Builtin { role: Role::Sub { other }, home_id });
    }
    None
}

/// Use only our launch configuration or this daemon home's restart binding.
pub(crate) fn chief_home() -> Option<PathBuf> {
    if let Some(value) = std::env::var_os(CHIEF_MUX_HOME_ENV) {
        return value.into_string().ok().map(PathBuf::from).filter(|p| p.is_absolute());
    }
    #[cfg(unix)]
    return handoff::restored();
    #[cfg(not(unix))]
    None
}

/// The built-in inbox relay connects to the same profile as its daemon,
/// even if a different bundle restored the daemon. Only pass its home,
/// never the permission marker or credentials of a Chief turn.
#[cfg(unix)]
pub(crate) fn relay_home(required: bool) -> Result<Option<PathBuf>, String> {
    if let Some(root) = chief_home() {
        handoff::check_owner()?;
        return Ok(Some(root));
    }
    if required || std::env::var_os(CHIEF_MUX_HOME_ENV).is_some() {
        return Err("The Chief inbox lost its home. Reconnect the Chief to resume delivery.".into());
    }
    Ok(None)
}

/// A launch-only marker. Never accept this from a profile or a client.
pub(crate) const APP_ROUTE: &str = "ACPMUX_INTERNAL_CHIEF_APP_ROUTE";
pub(crate) const COMPACTOR: &str = "ACPMUX_INTERNAL_CHIEF_COMPACTOR";

/// The browser workspace is per agent. A launcher terminal is never
/// the subagent's terminal. Use an explicit empty value for stdio
/// launchers that would otherwise inherit a workspace from the shell.
pub const BROWSER_WORKSPACE: &str = "CMUX_CHIEF_BROWSER_WORKSPACE";

pub(crate) fn bind_workspace(env: &mut Vec<(String, String)>, session: &BTreeMap<String, String>) {
    env.retain(|(k, _)| {
        !matches!(k.as_str(), "CMUX_WORKSPACE_ID" | "CMUX_TUI_TERMINAL_ID" | BROWSER_WORKSPACE)
    });
    let workspace =
        session.get("CMUX_WORKSPACE_ID").filter(|id| crate::session_env::is_workspace_id(id));
    if let Some(id) = workspace {
        env.push(("CMUX_WORKSPACE_ID".into(), id.clone()));
    }
    env.push((BROWSER_WORKSPACE.into(), workspace.cloned().unwrap_or_default()));
}

/// Only the built-in cmux server gets the complete app route. Its stdio
/// launcher may discard everything outside the server's own env.
pub(crate) const ROUTE_KEYS: &[&str] = &[
    "CMUX_CHIEF_APP_SOCKET",
    "CMUX_SOCKET_PATH",
    "CMUX_APP_DAEMON_SOCKET",
    "CMUX_TUI_SOCKET",
    "CMUX_MUX_SOCKET",
    "CMUX_CHIEF_OWNER_SOCKET",
    "CMUX_CHIEF_HOME",
    "CMUX_TAG",
    "CMUX_BUNDLE_ID",
    "CMUX_BUNDLED_CLI_PATH",
    "CMUX_TUI_CLI",
    "CMUX_BIN",
    "CMUX_BROWSER_HOST_SOCKET",
];

/// The decision to install app links and the decision to pass them
/// to the next daemon must agree, even with a private home layout.
#[cfg(unix)]
fn app_launch(
    root: &Path,
    pinned: &BTreeMap<String, String>,
    links: &cmux_home_rules::chief_home::acpmux::Links,
) -> bool {
    if links.host_environment.iter().all(|(k, v)| pinned.get(k) == Some(v)) {
        return true;
    }
    // The shared daemon can predate the host. The app may name a
    // direct control socket. The CLI starts with all sockets cleared.
    // Require the exact matching home in both cases and preserve a
    // standalone launch that explicitly pinned another daemon.
    (pinned.contains_key("CMUX_SOCKET_PATH")
        || (!pinned.contains_key("CMUX_TUI_SOCKET") && !pinned.contains_key("CMUX_MUX_SOCKET")))
        && !pinned.contains_key("CMUX_APP_DAEMON_SOCKET")
        && !pinned.contains_key("CMUX_CHIEF_OWNER_SOCKET")
        && dirs::home_dir()
            .and_then(|user| handoff::candidate(&crate::config::home(), &user))
            .as_deref()
            == Some(root)
}

/// A neutral restart can run inside a terminal of another cmux build.
/// Its CLI and sockets must not redirect a restored Chief's commands.
/// Apply at spawn, including for presets installed before handoff.
#[cfg(unix)]
pub(crate) fn restore_app_route(
    name: &str,
    env: &mut BTreeMap<String, String>,
) -> Result<(), String> {
    let Some(builtin) = parse(name) else { return Ok(()) };
    if matches!(builtin.role, Role::Compact(_)) {
        // Deny-all summaries never use an app link or session credential.
        env.insert(COMPACTOR.into(), "1".into());
        env.insert("ACPMUX_AGENT_TOOLS".into(), "0".into());
        return Ok(());
    }
    restore_owner_link(name, &builtin, env)
}

/// An account-backed summarizer needs the same model issuer as the
/// owner. This temporary map remains in the daemon: the compactor
/// never gets the app, tools or turn environment.
#[cfg(unix)]
pub(crate) fn compactor_route(name: &str) -> Result<BTreeMap<String, String>, String> {
    let builtin = parse(name)
        .filter(|b| matches!(b.role, Role::Compact(_)))
        .ok_or("missing Chief compactor binding")?;
    let mut env = BTreeMap::new();
    restore_owner_link(name, &builtin, &mut env)?;
    if !env.contains_key(APP_ROUTE) {
        return Err("no owning app for the Chief cmux model".into());
    }
    Ok(env)
}

#[cfg(unix)]
fn restore_owner_link(
    name: &str,
    builtin: &Builtin,
    env: &mut BTreeMap<String, String>,
) -> Result<(), String> {
    let ctx = Context::current();
    let Some(root) = &ctx.chief_home else {
        // A standalone non-Codex preset can be installed without a
        // home. A saved, home-bound one cannot run in that context.
        if env.contains_key("MUX_HOME")
            || builtin.requires_home()
            || std::env::var_os(CHIEF_MUX_HOME_ENV).is_some()
            || handoff::was_bound(&builtin.home_id)
        {
            return Err(format!("missing Chief home ({CHIEF_MUX_HOME_ENV}) for {name}"));
        }
        return Ok(());
    };
    let home = ctx.chief(&builtin.home_id)?;
    if env.get("MUX_HOME").is_some_and(|v| Path::new(v) != home) {
        return Err("session belongs to another Chief home".to_owned());
    }
    env.insert("MUX_HOME".into(), home.display().to_string());
    let links = cmux_home_rules::chief_home::acpmux::links(&root.to_string_lossy());
    handoff::check_owner()?;
    let restored = handoff::restored().is_some();
    // Apply an explicit standalone owner's pins on the first launch
    // as well as after a handoff. A daemon's own environment is never
    // passed implicitly to other agents sharing this daemon.
    let direct = !restored && !app_launch(root, &ctx.pinned, &links);
    if direct && !ctx.pinned.contains_key("CMUX_CHIEF_OWNER_SOCKET") {
        return Ok(());
    }
    env.insert(APP_ROUTE.into(), "1".into());
    // Only a host which actually chose the diagnostics relay can
    // supply this pin. A saved turn or a client cannot select it.
    env.remove("CMUX_CHIEF_APP_SOCKET");
    if let Some(pins) = handoff::standalone().or(direct.then_some(&ctx.pinned)) {
        restore_standalone(pins, &home, env)?;
    } else {
        env.extend(links.host_environment);
        for key in ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET"] {
            env.insert(key.to_owned(), links.daemon_link.clone());
        }
        // The owner is also the CLI's Chief permissions marker.
        let owner = if restored { None } else { ctx.pinned.get("CMUX_CHIEF_OWNER_SOCKET") };
        let owner =
            owner.cloned().unwrap_or_else(|| home.join("optchat/owner.sock").display().to_string());
        env.insert("CMUX_CHIEF_OWNER_SOCKET".into(), owner);
    }
    env.insert("CMUX_CHIEF_HOME".into(), root.display().to_string());
    // Never carry another launcher's team, account or API into a
    // restored Chief. The owner record is empty for a shared Nightly.
    for key in cloud::LAUNCHER_KEYS {
        env.remove(*key);
    }
    let app = cloud::App::from_env(|k| env.get(k).cloned()).ok_or("missing Chief app route")?;
    if let Some(space) = app.child_space() {
        env.insert(cmux_build_space::ENV.into(), space);
    }
    for key in ["CMUX_BUNDLE_ID", "CMUX_TAG", "CMUX_BROWSER_HOST_SOCKET"] {
        env.insert(key.to_owned(), String::new());
    }
    // Use the daemon's configured tools directory, which may
    // override a sibling cmux that lacks MCP support.
    let original = ctx
        .pinned
        .get(crate::login_env::BUNDLED_CLI_ENV)
        .filter(|_| !restored || handoff::standalone().is_some());
    let cli =
        crate::agent_tools::chief_cli(crate::agent_tools::cmux_cli(), original.map(String::as_str))
            .map(|cli| cli.display().to_string())
            .unwrap_or_default();
    for key in ["CMUX_TUI_CLI", "CMUX_BUNDLED_CLI_PATH", "CMUX_BIN"] {
        env.insert(key.to_owned(), cli.clone());
    }
    Ok(())
}

/// Unlike an app, a standalone Chief supplies its own sockets. Both
/// roles must keep these pins through credentials, MCP and screenshots.
#[cfg(unix)]
fn restore_standalone(
    pins: &BTreeMap<String, String>,
    home: &Path,
    env: &mut BTreeMap<String, String>,
) -> Result<(), String> {
    let owner = pins
        .get("CMUX_CHIEF_OWNER_SOCKET")
        .cloned()
        .unwrap_or_else(|| home.join("optchat/owner.sock").display().to_string());
    let tui = pins
        .get("CMUX_TUI_SOCKET")
        .or_else(|| pins.get("CMUX_MUX_SOCKET"))
        .or_else(|| pins.get("CMUX_APP_DAEMON_SOCKET"))
        .unwrap_or(&owner);
    let app = pins.get("CMUX_APP_DAEMON_SOCKET").unwrap_or(tui);
    // A missing control pin must not cause a CLI to discover another
    // running build. No app publishes a socket in the brain directory.
    let control = pins
        .get("CMUX_SOCKET_PATH")
        .cloned()
        .unwrap_or_else(|| home.join("optchat/no-app.sock").display().to_string());
    let mux = pins.get("CMUX_MUX_SOCKET").unwrap_or(tui);
    if pins.get("CMUX_CHIEF_APP_SOCKET") == Some(&control) {
        env.insert("CMUX_CHIEF_APP_SOCKET".into(), control.clone());
    }
    for (key, path) in [
        ("CMUX_TUI_SOCKET", tui),
        ("CMUX_MUX_SOCKET", mux),
        ("CMUX_APP_DAEMON_SOCKET", app),
        ("CMUX_SOCKET_PATH", &control),
        ("CMUX_CHIEF_OWNER_SOCKET", &owner),
    ] {
        if !Path::new(path).is_absolute() {
            return Err(format!("Standalone Chief requires an absolute {key}"));
        }
        env.insert(key.to_owned(), path.clone());
    }
    Ok(())
}

/// Only the owning daemon may supply a missing route on a launch
/// recovered from disk. Never take the location from a chat request.
#[cfg(unix)]
pub(crate) fn kept_route(
    preset: Option<&str>,
    remote: bool,
    requested: &BTreeMap<String, String>,
) -> Result<Option<BTreeMap<String, String>>, String> {
    if remote {
        return Ok(None);
    }
    let Some(name) = preset else { return Ok(None) };
    let Some(builtin) = parse(name) else { return Ok(None) };
    if !matches!(builtin.role, Role::Turn(_) | Role::Sub { .. }) {
        return Ok(None);
    }
    // Match a fresh launch, including a standalone non-Codex preset
    // that never had an app owner. No caller-supplied socket survives.
    let mut env = BTreeMap::new();
    if let Some(home) = requested.get("MUX_HOME") {
        env.insert("MUX_HOME".to_owned(), home.clone());
    }
    restore_app_route(name, &mut env)?;
    if !env.contains_key(APP_ROUTE) {
        // An explicitly configured standalone daemon keeps its own routes.
        return Ok(None);
    }
    Ok(Some(env))
}

/// What the definition reads from this daemon (never from a client).
pub struct Context {
    /// The Chief home this daemon was launched for.
    pub chief_home: Option<PathBuf>,
    /// The directory this daemon's binary is in (the app's or the brain's bin).
    pub bundle: Option<PathBuf>,
    /// The PATH this daemon's children get (its login PATH once imported).
    pub path: String,
    /// `SUBAGENT_PINNED_KEYS` present in this daemon's own environment.
    pub pinned: BTreeMap<String, String>,
}

impl Context {
    /// This daemon's own context.
    pub fn current() -> Self {
        let own = |key: &str| {
            #[cfg(unix)]
            if let Some(pins) = handoff::standalone() {
                return pins.get(key).cloned();
            }
            std::env::var(key).ok().filter(|v| !v.is_empty())
        };
        Self {
            chief_home: chief_home(),
            bundle: std::env::current_exe()
                .ok()
                .and_then(|exe| exe.parent().map(Path::to_path_buf)),
            path: crate::login_env::path()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| "/usr/bin:/bin".into()),
            pinned: SUBAGENT_PINNED_KEYS
                .iter()
                .filter_map(|key| own(key).map(|v| ((*key).to_owned(), v)))
                .collect(),
        }
    }

    /// The home of the Chief with `home_id`: the Chief home itself when the
    /// id is its own (the default Chief, and a daemon of one Chief, whose
    /// host hashes the same path string) or one of its `c/<id tail>`
    /// directories whose path has that id (the Chiefs the daemon's
    /// supervisor starts on the Chief home's shared acpmux, hq-6d
    /// 2026-10-14; the same path string the supervisor gives the Chief as
    /// `MUX_HOME`, so the ids match). An id of neither is refused: a preset
    /// must never borrow another Chief's homes (hq-6d 2026-10-14, fail
    /// closed). None: this daemon has no Chief home.
    fn home_of(&self, home_id: &str) -> Option<Result<PathBuf, String>> {
        let home = self.chief_home.as_ref()?;
        if path_home_id(home) == home_id {
            return Some(Ok(home.clone()));
        }
        let other = std::fs::read_dir(home.join("c")).ok().and_then(|entries| {
            entries
                .flatten()
                .map(|entry| home.join("c").join(entry.file_name()))
                .find(|dir| dir.is_dir() && path_home_id(dir) == home_id)
        });
        Some(other.ok_or_else(|| {
            format!(
                "built-in Chief preset: home id {home_id} is not a Chief of this daemon's Chief home {}",
                home.display()
            )
        }))
    }

    /// The home of the Chief with `home_id` ([`Context::home_of`]), refused
    /// when this daemon has no Chief home.
    fn chief(&self, home_id: &str) -> Result<PathBuf, String> {
        self.home_of(home_id).unwrap_or_else(|| {
            Err(format!(
                "a built-in codex preset needs {CHIEF_MUX_HOME_ENV} in this daemon's own environment"
            ))
        })
    }

    /// optchat-chief `Paths::root` of the Chief at `home`: `<home>/optchat`.
    fn optchat(home: &Path) -> PathBuf {
        home.join("optchat")
    }

    /// optchat-chief `chief_codex_in`: the Chief's own codex binary, else
    /// the one bundled next to this daemon. Never a PATH lookup.
    fn codex(&self, home: &Path) -> Option<String> {
        let own = home.join("optchat/codex/bin/codex");
        let bundled = self.bundle.as_ref().map(|b| b.join("chief-codex/codex"));
        std::iter::once(own).chain(bundled).find(|p| p.is_file()).map(|p| p.display().to_string())
    }

    /// `path` with the bundle directory first, once.
    fn subagent_path(&self) -> String {
        let Some(first) = self.bundle.as_ref().map(|b| b.display().to_string()) else {
            return self.path.clone();
        };
        std::iter::once(first.clone())
            .chain(self.path.split(':').filter(|d| !d.is_empty() && *d != first).map(str::to_owned))
            .collect::<Vec<_>>()
            .join(":")
    }
}

/// Claude Code's switch for auto mode's server-side safety check
/// (2.1.319), at `0` in every Claude preset here: Claude Code's local
/// classifier judges each tool call. With the server check, a response
/// that carried no verdict (`server_no_result`) denied the call ("auto mode
/// has no safety result for this call"), with no local classifier to fall
/// back to, and a Chief ran none of its commands
/// (https://github.com/manaflow-ai/cmux/issues/37356). optchat-chief's
/// `session_dir::claude_session_env` sends the same to an older daemon.
pub const AUTO_MODE_SERVER_ENV: &str = "CLAUDE_CODE_AUTO_MODE_SERVER";

fn flags(env: &mut BTreeMap<String, String>, keys: &[&str], value: &str) {
    for key in keys {
        env.insert((*key).to_owned(), value.to_owned());
    }
}

/// The env of built-in `b` for a harness of `family` (`codex`, `claude`, `gemini`, ...).
pub fn env(b: &Builtin, family: &str, ctx: &Context) -> Result<BTreeMap<String, String>, String> {
    let other_preset = matches!(b.role, Role::Turn(TurnKind::Other) | Role::Sub { other: true });
    let codex =
        !other_preset && (matches!(b.role, Role::Turn(TurnKind::Codex)) || family == "codex");
    // An open-source brain takes neither Claude Code's nor codex's settings: its home (below)
    // holds its own. A generic non-Claude/non-Codex Chief preset (`optchat-chief-other-<id>`,
    // `optchat-sub-<id>-other`) never takes a brain home or blanks provider keys.
    let brain = !other_preset && BRAINS.iter().any(|(f, _)| *f == family);
    let claude = !other_preset && !codex && !brain && family == "claude";
    let key = |role: &str| format!("optchat-{}-{role}", b.home_id);
    let mut env = BTreeMap::new();
    if codex {
        // External codex-acp can sample the whole thread again after a turn to
        // suggest the next prompt. Chief never displays those predictions.
        env.insert(CODEX_SUGGESTIONS_ENV.into(), "false".into());
    }
    // The Chief the name's home id names: an id of no Chief of this
    // daemon's Chief home refuses the preset (fail closed).
    let home = ctx.home_of(&b.home_id).transpose()?;
    // A brain without the Chief's own home would run on the person's own (their keys, their
    // jobs): refused (fail closed).
    if brain && matches!(b.role, Role::Compact(_)) {
        return Err(format!("an open-source brain ({family}) does not run the Chief's compactor"));
    }
    if brain && matches!(b.role, Role::Turn(_) | Role::Sub { .. }) && home.is_none() {
        return Err(format!(
            "a built-in {family} preset needs {CHIEF_MUX_HOME_ENV} in this daemon's own environment"
        ));
    }
    // A turn or subagent of a Chief on the Chief home's shared acpmux gets
    // its own Chief's MUX_HOME (`chief agents`, the `chief` tools), never
    // that of whoever started this daemon.
    if matches!(b.role, Role::Turn(_) | Role::Sub { .. })
        && let Some(home) = &home
    {
        env.insert("MUX_HOME".into(), home.display().to_string());
        if brain && let Some((k, v)) = brain_home_env(family, home) {
            env.extend(brain_side_env(family, &v));
            env.insert(k, v);
            // A brain's models go through the gateway its home names, never a key of the
            // person's: every provider key the daemon would hand a multi-provider harness is
            // blanked (Hermes' side models fall back to OpenRouter or OpenAI when one is set).
            for key in crate::login_env::PROVIDER_KEYS {
                env.insert(key.to_owned(), String::new());
            }
        }
    }
    match b.role {
        Role::Turn(_) => {
            // Keep cmux and the folded acpmux coordinator tools: computer
            // use, secrets and session offers are subagent work, and their
            // tool names and instructions came after the turn's cache mark.
            env.insert(crate::agent_tools::SERVERS_ENV.into(), "cmux,acpmux".into());
            // That server lists only the Chief's tools and refuses the rest,
            // `cmux_exec` scripts included (fail closed without the Chief's env).
            env.insert(
                crate::agent_tools::MCP_TOOLS_ENV.into(),
                crate::agent_tools::CHIEF_TURN_TOOLS.into(),
            );
            if codex {
                flags(&mut env, &["CLAUDE_CODE_DISABLE_AUTO_MEMORY"], "1");
                env.insert("CODEX_PROMPT_CACHE_KEY".into(), key("turn"));
                // The host can fence a text interruption only at the
                // server's own pipes. Chief already has its own login
                // directory and keeps this turn server across messages.
                env.insert(crate::codex_pool::SWITCH_ENV.into(), "0".into());
                let chief = ctx.chief(&b.home_id)?;
                env.insert(
                    "CODEX_HOME".into(),
                    Context::optchat(&chief).join("turn-codex").display().to_string(),
                );
                if let Some(path) = ctx.codex(&chief) {
                    env.insert("CODEX_PATH".into(), path);
                }
            } else if claude {
                flags(
                    &mut env,
                    &[
                        "CLAUDE_CODE_DISABLE_AUTO_MEMORY",
                        "DISABLE_AUTOUPDATER",
                        "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
                    ],
                    "1",
                );
                env.insert(AUTO_MODE_SERVER_ENV.into(), "0".into());
                env.insert("SUBROUTER_SESSION_KEY".into(), key("turn"));
                env.insert("SUBROUTER_SESSION_HEADER".into(), "1".into());
            }
        }
        Role::Compact(k) => {
            env.insert("ACPMUX_AGENT_TOOLS".into(), "0".into());
            if codex {
                let chief = ctx.chief(&b.home_id)?;
                let base = Context::optchat(&chief).join("compactor-codex");
                env.insert("HOME".into(), base.join("home").display().to_string());
                env.insert(
                    "CODEX_HOME".into(),
                    base.join(format!("slot-{k}")).display().to_string(),
                );
                env.insert("CODEX_PROMPT_CACHE_KEY".into(), key("compact"));
                if let Some(path) = ctx.codex(&chief) {
                    env.insert("CODEX_PATH".into(), path);
                }
            } else if claude {
                flags(
                    &mut env,
                    &[
                        "CLAUDE_CODE_DISABLE_AUTO_MEMORY",
                        "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
                        "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS",
                        "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK",
                        "DISABLE_AUTOUPDATER",
                    ],
                    "1",
                );
                env.insert(AUTO_MODE_SERVER_ENV.into(), "0".into());
                env.insert("SUBROUTER_SESSION_KEY".into(), key("compact"));
                env.insert("SUBROUTER_SESSION_HEADER".into(), "1".into());
            }
        }
        Role::Sub { .. } => {
            env.insert("OPTCHAT_SUBAGENT".into(), "1".into());
            if codex {
                env.insert("CLAUDE_CODE_DISABLE_AUTO_MEMORY".into(), "1".into());
                env.insert("CODEX_PROMPT_CACHE_KEY".into(), key("sub"));
            } else if claude {
                flags(&mut env, &["CLAUDE_CODE_DISABLE_AUTO_MEMORY", "DISABLE_AUTOUPDATER"], "1");
                env.insert(AUTO_MODE_SERVER_ENV.into(), "0".into());
                env.insert("SUBROUTER_SESSION_KEY".into(), key("sub"));
            }
            env.extend(ctx.pinned.clone());
            env.insert("PATH".into(), ctx.subagent_path());
        }
    }
    Ok(env)
}
