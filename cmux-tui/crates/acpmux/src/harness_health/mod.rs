//! Agent CLI health (hq #1875): for each harness, the program's installed
//! version, how it was installed, the newest version that channel offers,
//! whether it is signed in, and the commands that update it or sign it in.
//! Served as `_acpmux/harness/health` (`hub/health_view.rs`); checked when the
//! daemon starts and every few hours, and on request after an update.
//!
//! Sign-in is reported only from evidence: a profile's `auth.check` command,
//! else the hub's probe error naming sign-in (it can be older than a login
//! since). Without either it is `unknown`, never a guess from missing
//! credential files.

pub(crate) mod agent_files;
pub mod auto;
pub mod channel;
mod codex_provider;
mod codex_releases;
pub(crate) mod inventory;
pub(crate) mod inventory_feed;
mod inventory_refresh;
pub(crate) use inventory_refresh::INVENTORY_REFRESH_FEATURE;
mod update_plan;
pub(crate) use update_plan::UPDATE_PLAN_FEATURE;
pub(crate) mod turns;
mod update_prepare;
pub(crate) use update_prepare::UPDATE_PREPARE_FEATURE;
pub mod latest;
pub mod probe;

use channel::{Channel, UpdatePlan};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

/// How often the daemon checks again.
pub const REFRESH_EVERY: Duration = Duration::from_secs(6 * 3600);
/// A newest-version answer younger than this is reused: a little under
/// `REFRESH_EVERY`, so each periodic check asks again.
const LATEST_TTL_MS: u64 = (6 * 3600 - 600) * 1000;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Auth {
    SignedIn,
    SignedOut,
    Expired,
    Unknown,
}

/// One harness's health.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessHealth {
    pub id: String,
    /// The program as configured (the profile's first word).
    pub program: String,
    /// Where it was found.
    pub path: Option<String>,
    pub channel: Channel,
    /// The npm package or Homebrew formula behind it.
    pub package: Option<String>,
    pub version: Option<String>,
    pub latest: Option<String>,
    /// When `latest` was read (ms since the epoch).
    pub latest_checked_at: Option<u64>,
    pub outdated: bool,
    /// Visible models added to the newer Codex release, keyed by provider ID.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_codex_models: Option<BTreeMap<String, String>>,
    pub auth: Auth,
    /// Why `auth` is what it is (the probe error, or the check that ran).
    pub auth_detail: Option<String>,
    /// Human-readable credential/subscription/API key source (never secret values).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_source: Option<String>,
    /// Resolved API endpoint host or provider label (e.g. `api.anthropic.com`, `chatgpt.com`, or custom host).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    /// The command that signs it in, for a terminal tab.
    pub login: Option<String>,
    /// The command that updates it; None when only the way it was installed can.
    pub update: Option<UpdatePlan>,
    /// Why a part of the check failed (not installed, `--version` failed).
    pub problem: Option<String>,
    pub checked_at: u64,
    /// Auto-update is on for it (`auto.rs`; on unless the person turned it off).
    #[serde(default)]
    pub auto_update: bool,
    /// The last update auto-update ran for it, since the daemon started.
    #[serde(default)]
    pub last_auto_update: Option<auto::AutoUpdateResult>,
    /// Which Codex app-server a new chat starts while Labs
    /// `labs.bundledCodexAppServer` is on (`codex_bundle.rs`); absent while it is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_bundle: Option<crate::codex_bundle::Health>,
}

/// A harness to check, as the hub's configuration describes it.
#[derive(Clone, Debug)]
pub struct Subject {
    pub id: String,
    pub program: String,
    pub family: String,
    /// The profile's `auth.check` command.
    pub check: Vec<String>,
    /// The profile's env for the check (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`);
    /// values naming a secret or a login variable are left out.
    pub env: BTreeMap<String, String>,
    /// The profile's `auth.login` command.
    pub login: Option<String>,
    /// Env keys the profile sets to a value acpmux does not resolve here
    /// (`${...}`), left out of `env`.
    pub unresolved: Vec<String>,
    /// The hub's probe error for it (`Hub::probe_errors`).
    pub probe_error: Option<String>,
}

impl Subject {
    /// The harness `id` as `profile` and its profile file's `[auth]` describe
    /// it, without a probe error. None for an empty command line.
    pub fn of(
        id: &str,
        profile: &crate::config::HarnessProfile,
        auth: Option<&crate::config::profiles::AuthNotes>,
    ) -> Option<Self> {
        let (resolved, unresolved): (Vec<_>, Vec<_>) =
            profile.env.iter().partition(|(_, v)| !v.contains("${"));
        Some(Self {
            id: id.to_owned(),
            program: profile.argv.first()?.clone(),
            family: crate::config::derive_family(id, profile),
            check: auth.map(|a| a.check.clone()).unwrap_or_default(),
            env: resolved.into_iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
            login: auth.and_then(|a| a.login.clone()),
            unresolved: unresolved.into_iter().map(|(k, _)| k.clone()).collect(),
            probe_error: None,
        })
    }
}

/// Where the service asks and keeps its copy.
#[derive(Clone, Debug, Default)]
pub struct Settings {
    /// None: no newest-version lookups (the default until the daemon attaches;
    /// tests attach a loopback server).
    pub sources: Option<latest::Sources>,
    /// The saved copy (`<acpmux home>/harness-health.json`).
    pub cache: Option<PathBuf>,
    /// The user's home, where bun and the native installers live.
    pub home: PathBuf,
    /// The harnesses turned auto-update off (`<acpmux home>/harness-auto-update.json`); None: off for all.
    pub auto_update: Option<PathBuf>,
    /// A capture fixture's rows (`harness_fixture.rs`): served as every
    /// check, with nothing read from this machine and no update run.
    pub fixture: Option<Vec<HarnessHealth>>,
}

#[derive(Default)]
pub struct HealthService {
    settings: Mutex<Settings>,
    rows: Mutex<Vec<HarnessHealth>>,
    /// Successful ACP session handshakes are authentication evidence for
    /// profiles whose provider has no safe non-interactive check, keyed by
    /// harness id, with the program path the session ran (an id that later
    /// names another program does not inherit it) and the detail shown.
    acp_auth: Mutex<HashMap<String, (Option<String>, String)>>,
    inventory: inventory_feed::InventoryFeed,
    /// One check at a time.
    checking: tokio::sync::Mutex<()>,
    /// What auto-update ran, by harness id.
    ran: Mutex<HashMap<String, auto::AutoUpdateResult>>,
    /// One auto-update run at a time.
    updating: tokio::sync::Mutex<()>,
    /// People waiting behind `checking` or `updating`: a background check or update holding
    /// the lock stops queueing for background CLI slots while any wait (`background_cli`).
    person: crate::background_cli::PersonWaits,
    pub(crate) turns: turns::InstallTurns,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Login commands for the harnesses acpmux finds on PATH, which carry no
/// profile (`config/discover.rs`). A profile's `auth.login` comes first.
pub(crate) fn builtin_login(family: &str) -> Option<&'static str> {
    Some(match family {
        "codex" => "codex login",
        "claude" => "claude auth login",
        "gemini" => "gemini",
        // Muse's official CLI owns browser/API-key sign-in. The ACP adapter
        // starts that CLI, so keep the same command available to both health
        // cards and `cmux harness login muse`.
        "muse" => "muse login",
        "opencode" => "opencode auth login",
        // Cursor's CLI prints one cursor.com sign-in link (`agent_login`'s Cursor).
        "cursor" => "cursor-agent login",
        "antigravity" => "agy acp --login",
        // The bundled CLI's own sign-in: a clean Mac has no `unii` (first-run finding 2).
        "unii" => crate::uniichat_endpoint::LOGIN,
        "hermes" => "hermes model",
        "openclaw" => "openclaw onboard",
        "kiro" => "kiro-cli login",
        // oh-my-pi's terminal counterpart of `/login` (can1357/oh-my-pi
        // `docs/cli-reference.md`, `commands/login.ts`).
        "omp" => "omp login",
        _ => return None,
    })
}

/// Sign-in evidence for a harness with no `auth.check` (one acpmux found on
/// PATH), when its program is the agent itself (not a wrapper that runs it
/// elsewhere) and its home is the one named here. Read in the environment
/// the agent gets (`login_env::effective_for`: the login shell's
/// `CODEX_HOME`, `CLAUDE_CONFIG_DIR` and tokens count, hq#2569 #2).
///
/// Codex: a model provider that does not use the OpenAI sign-in (sr, a
/// router with `env_key`, a local server; `codex_provider`) decides by its
/// own credential, since `codex login status` says "Not logged in" there
/// while Codex works. Otherwise `codex login status` answers (also behind
/// codex-acp) when Codex keeps its login in a file. Claude's sign-in
/// sources (`claude_auth`) normally prove presence only. A sole, expired file login without
/// a refresh token is Expired off macOS only with complete project context; otherwise unknown.
///
/// Never the login keychain (cx-hh0vu): this check runs on its own (daemon
/// start, every few hours), and acpmux never asks the keychain on its own.
/// Claude's keychain item is not read (so `claude auth status` does not run
/// here), and `codex login status` does not run when Codex keeps its login
/// in the keychain (`cli_auth_credentials_store` `keyring` or `auto`): the
/// sign-in stays unknown. Nothing here writes a credential or starts a login.
fn builtin_auth(s: &Subject, cwd: Option<&Path>) -> Option<(Auth, Option<String>)> {
    // No credential read (Keychain, `codex login status`) while agent
    // launches are off (cx-9ettq): the sign-in stays unknown.
    if crate::launch_policy::agent_launch_disabled() {
        return None;
    }
    let program = Path::new(&s.program).file_name()?.to_string_lossy().to_lowercase();
    let home_named = |key: &str| !s.unresolved.iter().any(|k| k == key);
    match s.family.as_str() {
        "codex" if program.contains("codex") && home_named("CODEX_HOME") => {
            let env = crate::login_env::effective_for(Some("codex"), &s.env);
            // A project config can select a provider/profile the home-level probe cannot see.
            // Leave that target inconclusive so a stale OpenAI refusal never blocks its chat.
            if let Some(cwd) = cwd {
                match codex_project_config(cwd, &env) {
                    None | Some(true) => return None,
                    Some(false) => {}
                }
            }
            match codex_provider::provider_auth(&env) {
                codex_provider::ProviderAuth::Configured(detail) => {
                    return Some((Auth::SignedIn, Some(detail)));
                }
                codex_provider::ProviderAuth::Missing(detail) => {
                    return Some((Auth::Unknown, Some(detail)));
                }
                codex_provider::ProviderAuth::OpenAiLogin => {}
            }
            if !codex_login_in_file(&env) {
                return None;
            }
            // A harness whose program is `codex` itself is asked; an adapter (codex-acp) runs the
            // `codex` on its PATH, so that one is. A bare `codex` for the harness itself asked
            // another install's sign-in: a signed-out npm Codex beside python3 in /usr/local/bin
            // read a working Codex as signed out (the agent pane on Freestyle runners, 2026-11-24).
            let status = if program == "codex" {
                probe::codex_login_status_argv(
                    &[s.program.clone(), "login".into(), "status".into()],
                    &s.env,
                )
            } else {
                probe::codex_login_status(&s.env)
            };
            match status? {
                true => Some((Auth::SignedIn, Some("`codex login status` passed".into()))),
                false => {
                    Some((Auth::SignedOut, Some("`codex login status`: not logged in".into())))
                }
            }
        }
        "claude" if program.contains("claude") && home_named("CLAUDE_CONFIG_DIR") => {
            let env = crate::login_env::effective_for(Some("claude"), &s.env);
            let found = match cwd.filter(|_| s.unresolved.is_empty()) {
                Some(cwd) => crate::claude_auth::find_in(&env, cwd),
                None => crate::claude_auth::find(&env),
            };
            if found.expired_file_login {
                // An endpoint can authenticate independently, including without a client
                // token. Its auth is not established by the subscription credential file.
                if found.endpoint.is_some() {
                    return Some((
                        Auth::Unknown,
                        Some(
                            "Claude file login expired; custom endpoint credentials not verified"
                                .into(),
                        ),
                    ));
                }
                if !found.credential_sources_complete {
                    return Some((
                        Auth::Unknown,
                        Some("Claude file login expired; project credentials not verified".into()),
                    ));
                }
                return Some((
                    Auth::Expired,
                    Some("Claude file login expired; sign in again".into()),
                ));
            }
            found.signed_in().then(|| (Auth::SignedIn, Some(found.sources.join(", "))))
        }
        // UniiChat (the bundled `uniichat-agent`): the token `unii login`
        // (or `cmux harness login unii`) keeps for the server the harness env names (UNII_URL, UNII_HOME).
        "unii" => {
            use crate::uniichat_endpoint::{Endpoint, Options};
            let env = |key: &str| s.env.get(key).filter(|v| !v.is_empty()).cloned();
            let endpoint = Endpoint::resolve(
                &Options::default(),
                env("UNII_URL"),
                env("UNII_HOME"),
                env("HOME").map(PathBuf::from).or_else(dirs::home_dir),
            )
            .ok()?;
            Some(match endpoint.token() {
                Ok(_) => (
                    Auth::SignedIn,
                    Some(format!("{} holds a sign-in", endpoint.token_file.display())),
                ),
                Err(why) => (Auth::SignedOut, Some(why)),
            })
        }
        // Gemini, OpenCode, Pi, Cursor, Copilot, Grok, Muse, Antigravity, DeepSeek, Prime
        // and Hermes: their login files and keys.
        family => {
            let env = crate::login_env::effective_for(Some(family), &s.env);
            agent_files::file_auth(family, &program, &env)
        }
    }
}

/// Whether a Codex launch can inherit a project configuration from `cwd` or
/// one of its ancestors. The home-level login probe cannot account for a
/// provider selected by any of those files.
fn codex_project_config(cwd: &Path, env: &BTreeMap<String, String>) -> Option<bool> {
    let cwd = std::fs::canonicalize(cwd).ok()?;
    let home = env
        .get("HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .or_else(dirs::home_dir)
        .and_then(|path| std::fs::canonicalize(path).ok());
    let codex_home =
        codex_provider::codex_home(env).and_then(|path| std::fs::canonicalize(path).ok());
    let mut dir = Some(cwd.as_path());
    while let Some(current) = dir {
        // The Codex home itself is not a project directory. Its config controls
        // the home-level probe and must not make this target inconclusive.
        if home.as_deref() == Some(current) || codex_home.as_deref() == Some(current) {
            return Some(false);
        }
        if current.join(".codex/config.toml").is_file() {
            return Some(true);
        }
        // Do not inspect parent directories outside this project or the user's
        // home. A repository root is the highest project-scoped config level.
        if current.join(".git").exists() {
            break;
        }
        dir = current.parent();
    }
    Some(false)
}

/// Whether Codex keeps its login in `<CODEX_HOME>/auth.json`, so `codex
/// login status` reads a file and never the keychain: its config's
/// `cli_auth_credentials_store` is unset or `file` (Codex's default). A
/// config that does not parse, `keyring`, `auto` or another value: false.
fn codex_login_in_file(env: &BTreeMap<String, String>) -> bool {
    let Some(home) = codex_provider::codex_home(env) else { return false };
    let text = match std::fs::read_to_string(home.join("config.toml")) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return true,
        Err(_) => return false,
    };
    let Ok(config) = text.parse::<toml::Table>() else { return false };
    match config.get("cli_auth_credentials_store") {
        None => true,
        Some(value) => value.as_str() == Some("file"),
    }
}

/// Why the plan usage of the Codex login in `home` is not read at rest (`_acpmux/account/usage`),
/// or None: a model provider other than the OpenAI sign-in has no plan limits (`provider`), and
/// a login Codex may keep in the keychain is never asked for (`keychain`, cx-hh0vu).
pub fn codex_usage_unreadable(home: &Path) -> Option<&'static str> {
    let env = BTreeMap::from([("CODEX_HOME".to_owned(), home.display().to_string())]);
    if codex_provider::provider_auth(&env) != codex_provider::ProviderAuth::OpenAiLogin {
        return Some("provider");
    }
    (!codex_login_in_file(&env)).then_some("keychain")
}

/// Why starting harness `id` may read the login keychain, or None. A
/// caller that starts a harness to ask its sign-in (`cmux setup harness`)
/// skips it then, as this check does (cx-hh0vu): its profile env names a
/// Keychain item, it is Claude Code (whose login may be its keychain item;
/// `claude_auth` reads every other source), or it is Codex and Codex may
/// keep its login there (not `codex_login_in_file`, or a Codex home set by
/// a reference).
pub fn keychain_sign_in(id: &str, profile: &crate::config::HarnessProfile) -> Option<&'static str> {
    if crate::config::profiles::has_keychain_refs(&profile.env) {
        return Some("its profile's env names a Keychain item");
    }
    let s = Subject::of(id, profile, None)?;
    match s.family.as_str() {
        family if family.starts_with("claude") => {
            return Some("Claude Code may keep its login in its keychain item");
        }
        "codex" => {}
        _ => return None,
    }
    if s.unresolved.iter().any(|k| k == "CODEX_HOME") {
        return Some("its Codex home is not known until it starts");
    }
    let env = crate::login_env::effective_for(Some("codex"), &s.env);
    (!codex_login_in_file(&env))
        .then_some("Codex's `cli_auth_credentials_store` does not keep its login in a file")
}

/// A failed auth check is expired only when its own output says a credential expired
/// (`claude_auth::is_expired_credential`, the matcher a failed turn uses too), and unknown
/// when it says the provider had no capacity or the connection dropped: a transport error is
/// never a sign-in state (`turn_errors::says_unreachable`, as `recovery::auth_kind`).
fn auth_failure(output: &str) -> Auth {
    if crate::turn_errors::says_unreachable(output) {
        Auth::Unknown
    } else if crate::claude_auth::is_expired_credential(output) {
        Auth::Expired
    } else {
        Auth::SignedOut
    }
}

/// One harness's sign-in, asked now for `_acpmux/session/auth {refresh}` (`hub/session_auth.rs`),
/// never from the saved check: the profile's `auth.check` when starting it cannot read the login
/// keychain ([`keychain_sign_in`]), else the built-in evidence that reads only files and
/// `codex login status` with a file login ([`builtin_auth`]). `profile` carries the chat's own
/// account home. Err: nothing here could answer without the keychain, or the check failed to
/// run; a failure to run is never a sign-in state.
pub(crate) fn fresh_auth(
    id: &str,
    profile: &crate::config::HarnessProfile,
    notes: Option<&crate::config::profiles::AuthNotes>,
) -> Result<(Auth, String), String> {
    fresh_auth_in(id, profile, notes, None)
}

/// A known session directory lets the file check account for project credentials. A target
/// without a directory, or a profile supplying its own settings, remains inconclusive.
pub(crate) fn fresh_auth_in(
    id: &str,
    profile: &crate::config::HarnessProfile,
    notes: Option<&crate::config::profiles::AuthNotes>,
    cwd: Option<&Path>,
) -> Result<(Auth, String), String> {
    let s = Subject::of(id, profile, notes).ok_or("the harness has no command")?;
    let keychain = keychain_sign_in(id, profile);
    if !s.check.is_empty() && keychain.is_none() {
        let check = s.check.join(" ");
        return match probe::auth_check(&s.check, &s.env, &s.family)? {
            (true, _) => Ok((Auth::SignedIn, format!("`{check}` passed"))),
            (false, output) => Ok((auth_failure(&output), format!("`{check}` failed"))),
        };
    }
    // CLI globals can select another provider/profile or a keyring credential store.
    // File-only evidence cannot establish that effective configuration, and a plain
    // `codex login status` refusal must not override a working custom-provider chat.
    if s.family == "codex" && profile.argv.iter().skip(1).any(|arg| arg.starts_with('-')) {
        return Err(
            "Codex launch options select credentials this file-only check cannot verify".into()
        );
    }
    let custom_settings = profile.argv.iter().any(|arg| {
        arg == "--settings"
            || arg.starts_with("--settings=")
            || arg == "--setting-sources"
            || arg.starts_with("--setting-sources=")
    });
    match builtin_auth(&s, cwd.filter(|_| !custom_settings)) {
        Some((auth, detail)) if auth != Auth::Unknown => Ok((auth, detail.unwrap_or_default())),
        _ => Err(match keychain {
            Some(why) => format!("no check ran: {why}, which acpmux does not read"),
            None => "the harness has no sign-in check acpmux can run".to_owned(),
        }),
    }
}

static SIGN_IN: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
    regex::Regex::new(r"(?i)\b(not (logged|signed) in|log ?in|sign ?in|unauthenticated|authentication required|auth required|unauthorized)\b")
        .expect("sign-in pattern") // crash-allow: constant pattern
});

/// Whether a CLI's message names signing in (`_acpmux/complete` tells a
/// signed-out harness by it, as the health check does by a probe error).
pub fn names_sign_in(text: &str) -> bool {
    SIGN_IN.is_match(text)
}

impl HealthService {
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets where to ask and keep the copy, and reads the saved copy.
    pub fn attach(&self, settings: Settings) {
        if let Some(rows) = &settings.fixture {
            self.replace_rows(rows.clone());
            *self.settings.lock().unwrap_or_else(PoisonError::into_inner) = settings;
            return;
        }
        let saved = settings
            .cache
            .as_deref()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|b| serde_json::from_slice::<Vec<HarnessHealth>>(&b).ok());
        if let Some(mut rows) = saved {
            // A saved plan predates this binary's target binding. Keep its
            // observations, but do not expose an unbound npm command to any
            // consumer (including Settings' visible-terminal update path).
            for row in &mut rows {
                if row.channel == channel::Channel::Npm
                    && row.update.as_ref().is_some_and(|plan| {
                        !channel::npm_update_matches(plan, row.package.as_deref())
                    })
                {
                    row.update = None;
                }
                if row.channel == channel::Channel::Bun
                    && row.update.as_ref().is_some_and(|plan| {
                        !channel::bun::matches(plan, row.package.as_deref(), row.path.as_deref())
                    })
                {
                    row.update = None;
                }
                // A copy saved before this binary's version rules (a dev build's
                // placeholder `0.0.0-next` read as older than a release) says
                // outdated by this binary's comparison only.
                row.outdated = matches!((&row.latest, &row.version), (Some(l), Some(v)) if probe::is_newer(l, v));
            }
            self.replace_rows(rows);
        }
        *self.settings.lock().unwrap_or_else(PoisonError::into_inner) = settings;
    }

    /// Whether a capture fixture's rows stand in for this machine's.
    pub(crate) fn fixed(&self) -> bool {
        self.settings.lock().unwrap_or_else(PoisonError::into_inner).fixture.is_some()
    }

    /// The last check's rows (the saved copy until the first check).
    pub fn rows(&self) -> Vec<HarnessHealth> {
        self.rows.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Records the authentication proof returned by an ACP session handshake.
    /// A successful `session/new` or `session/load` can be stronger evidence
    /// than an unavailable provider probe (Muse has no verified status command).
    /// It holds until a later check reads that harness signed out or expired.
    pub fn record_acp_auth_success(&self, id: &str, detail: impl Into<String>) {
        if self.fixed() {
            return;
        }
        let detail = detail.into();
        let cache = self.settings.lock().unwrap_or_else(PoisonError::into_inner).cache.clone();
        self.update_rows(|rows| {
            let row = rows.iter_mut().find(|row| row.id == id);
            self.acp_auth
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(id.to_owned(), (row.as_ref().and_then(|r| r.path.clone()), detail.clone()));
            let Some(row) = row else { return };
            if row.auth == Auth::SignedIn && row.auth_detail.as_deref() == Some(detail.as_str()) {
                return;
            }
            row.auth = Auth::SignedIn;
            row.auth_detail = Some(detail);
            // The source named the old state ("Not signed in"): the next read names it
            // again for the new one (`rebind_cached_logins`).
            row.auth_source = None;
            row.checked_at = now_ms();
            if let Some(path) = cache.as_deref() {
                save(path, rows);
            }
        });
    }

    /// The first check: callers that ask before any check ended share one (the
    /// daemon's own, or the first caller's) instead of each running a full check.
    pub async fn first_check(&self, subjects: Vec<Subject>) -> Vec<HarnessHealth> {
        {
            // Someone waits on the check that may be running (the daemon's background one).
            let _waiting = self.person.wait();
            drop(self.checking.lock().await);
        }
        let rows = self.rows_for_subjects(&subjects);
        if rows.is_empty() { self.check(subjects, false).await } else { rows }
    }

    /// Cached observations with login commands from the current profiles. Never write
    /// this projection back: a check may publish newer observations concurrently.
    pub(crate) fn rows_for_subjects(&self, subjects: &[Subject]) -> Vec<HarnessHealth> {
        let mut rows = self.rows();
        if !self.fixed() {
            rebind_cached_logins(&mut rows, subjects);
        }
        rows
    }

    /// Checks every subject on this machine, and asks each channel for its
    /// newest version unless a fresh answer is kept (always with `check_latest`).
    /// For someone who waits on it: a background check holding the lock stops queueing for
    /// background CLI slots meanwhile, and this one takes none.
    pub async fn check(&self, subjects: Vec<Subject>, check_latest: bool) -> Vec<HarnessHealth> {
        self.check_as(subjects, check_latest, crate::background_cli::Asker::Person).await
    }

    /// `check` that nobody waits on (the daemon's periodic one, the one after an auto-update):
    /// each CLI it starts takes one of the daemon's background CLI slots and runs at background
    /// priority (`background_cli`).
    pub async fn check_in_background(&self, subjects: Vec<Subject>) -> Vec<HarnessHealth> {
        self.check_as(subjects, false, crate::background_cli::Asker::Background).await
    }

    async fn check_as(
        &self,
        subjects: Vec<Subject>,
        check_latest: bool,
        asker: crate::background_cli::Asker,
    ) -> Vec<HarnessHealth> {
        let waiting = (asker == crate::background_cli::Asker::Person).then(|| self.person.wait());
        let _one = self.checking.lock().await;
        drop(waiting);
        let settings = self.settings.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if settings.fixture.is_some() {
            return self.rows();
        }
        let previous = self.rows();
        // Each subject starts its CLI (`--version`, `auth.check`): a few at a time
        // (`local_check_slots`), in the background through the daemon's background CLI slots,
        // and one `--version` per program however many profiles run it.
        let versions = std::sync::Arc::new(Versions::default());
        let probes = subjects.into_iter().map(|s| {
            let home = settings.home.clone();
            let versions = versions.clone();
            move || local_with(s, &home, &versions)
        });
        let mut rows: Vec<HarnessHealth> =
            run_bounded(probes, local_check_slots(), asker, &self.person)
                .await
                .into_iter()
                .filter_map(Result::ok)
                .collect();
        let now = now_ms();
        let mut asked: HashMap<String, Option<String>> = HashMap::new();
        for row in &mut rows {
            let kept = previous.iter().find(|p| {
                p.id == row.id
                    && p.channel == row.channel
                    && p.package == row.package
                    && p.latest.is_some()
            });
            let fresh = kept.filter(|p| {
                p.latest_checked_at.is_some_and(|t| now.saturating_sub(t) < LATEST_TTL_MS)
            });
            let install = channel::Install {
                channel: row.channel,
                package: row.package.clone(),
                writes: None,
            };
            let url = settings.sources.as_ref().and_then(|s| latest::url(&install, s));
            match (fresh, url) {
                (Some(p), _) if !check_latest => {
                    row.latest = p.latest.clone();
                    row.latest_checked_at = p.latest_checked_at;
                }
                (_, Some(url)) => {
                    if !asked.contains_key(&url) {
                        let answer = match latest::fetch_json(&url).await {
                            Ok(body) => latest::parse(row.channel, &body),
                            Err(e) => {
                                tracing::info!(harness = %row.id, error = %e, "newest version not read");
                                None
                            }
                        };
                        asked.insert(url.clone(), answer);
                    }
                    match asked[&url].clone() {
                        Some(v) => (row.latest, row.latest_checked_at) = (Some(v), Some(now)),
                        None => {
                            row.latest = kept.and_then(|p| p.latest.clone());
                            row.latest_checked_at = kept.and_then(|p| p.latest_checked_at);
                        }
                    }
                }
                _ => {}
            }
            row.outdated =
                matches!((&row.latest, &row.version), (Some(l), Some(v)) if probe::is_newer(l, v));
        }
        self.apply_acp_auth(&mut rows);
        // Private registries can distribute a different binary for the same version.
        if settings.sources.as_ref().is_some_and(|s| s.npm == latest::Sources::public().npm) {
            codex_releases::fill(&mut rows, &previous).await;
        }
        self.mark_auto(&mut rows, &settings);
        if let Some(path) = settings.cache.as_deref() {
            save(path, &rows);
        }
        self.replace_rows(rows.clone());
        rows
    }

    /// A check's own verdict wins over ACP evidence: signed out or expired
    /// drops the evidence (a logout after the session started); only a row
    /// the check could not read takes it.
    fn apply_acp_auth(&self, rows: &mut [HarnessHealth]) {
        let mut evidence = self.acp_auth.lock().unwrap_or_else(PoisonError::into_inner);
        // Evidence for an id no row has any more, or one that now runs another
        // program, says nothing about what that id runs next.
        evidence.retain(|id, (path, _)| rows.iter().any(|row| &row.id == id && &row.path == path));
        for row in rows {
            match row.auth {
                Auth::SignedOut | Auth::Expired => {
                    evidence.remove(&row.id);
                }
                Auth::Unknown => {
                    if let Some((_, detail)) = evidence.get(&row.id) {
                        row.auth = Auth::SignedIn;
                        row.auth_detail = Some(detail.clone());
                    }
                }
                Auth::SignedIn => {}
            }
        }
    }
}

fn rebind_cached_logins(rows: &mut [HarnessHealth], subjects: &[Subject]) {
    for row in rows {
        let Some(subject) = subjects.iter().find(|subject| subject.id == row.id) else {
            row.login = None;
            continue;
        };
        row.login = crate::route_account::login_command(
            subject.login.clone().or_else(|| builtin_login(&subject.family).map(str::to_owned)),
            crate::route_account::home_var(&subject.family)
                .and_then(|var| subject.env.get(var).map(|home| (var, Path::new(home.as_str())))),
        );
        if row.auth_source.is_none() || row.endpoint.is_none() {
            let (source, endpoint) = transparency_for(subject, row.path.is_some(), row.auth);
            if row.auth_source.is_none() {
                row.auth_source = source;
            }
            if row.endpoint.is_none() {
                row.endpoint = endpoint;
            }
        }
    }
}

/// Human-readable `(auth_source, endpoint)` for transparency surfaces (Meet Chief, Chief Settings),
/// computed without prompting the macOS login keychain or exposing credential values.
fn transparency_for(s: &Subject, installed: bool, auth: Auth) -> (Option<String>, Option<String>) {
    let program = Path::new(&s.program)
        .file_name()
        .map(|n| n.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    if s.id == crate::config::CMUX_MODELS_PROFILE {
        let endpoint = s
            .env
            .get("ANTHROPIC_BASE_URL")
            .and_then(|raw| {
                let trimmed = raw.trim().trim_end_matches('/');
                let stripped = trimmed
                    .strip_prefix("https://")
                    .or_else(|| trimmed.strip_prefix("http://"))
                    .unwrap_or(trimmed);
                (!stripped.is_empty()).then(|| stripped.to_owned())
            })
            .unwrap_or_else(|| "cmux.com/v1/inference".to_owned());
        let auth_source = if !installed {
            None
        } else if auth == Auth::SignedOut {
            Some("Sign in to cmux".to_owned())
        } else if auth == Auth::Expired {
            Some("cmux sign-in expired".to_owned())
        } else {
            Some("cmux account (Free, Non-ZDR)".to_owned())
        };
        return (auth_source, Some(endpoint));
    }
    match s.family.as_str() {
        "claude" => {
            if program == "sr2" || crate::sr2_priority::is_sr2_launcher(&program) {
                return (
                    installed.then(|| "SR2 account pool".to_owned()),
                    Some("SR2 gateway".to_owned()),
                );
            }
            let env = crate::login_env::effective_for(Some("claude"), &s.env);
            let found = crate::claude_auth::find(&env);
            let endpoint = if let Some(host) = found.endpoint.as_deref() {
                let base_url = env.get("ANTHROPIC_BASE_URL").map(String::as_str);
                if base_url.is_some_and(crate::sr2_cost_labels::is_sr2_gateway) {
                    format!("SR2 gateway ({host})")
                } else {
                    host.to_owned()
                }
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_BEDROCK") {
                "Amazon Bedrock".to_owned()
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_VERTEX") {
                "Google Vertex AI".to_owned()
            } else if found.env_keys.iter().any(|k| k == "CLAUDE_CODE_USE_FOUNDRY") {
                "Microsoft Foundry".to_owned()
            } else {
                "api.anthropic.com".to_owned()
            };
            let auth_source = if !installed {
                None
            } else if auth == Auth::SignedOut {
                Some("Not signed in".to_owned())
            } else if auth == Auth::Expired {
                Some("Sign-in expired".to_owned())
            } else {
                Some(crate::session_status::auth_label(&found, |key| {
                    if s.env.contains_key(key) { "profile".to_owned() } else { "env".to_owned() }
                }))
            };
            (auth_source, Some(endpoint))
        }
        "codex" => {
            let env = crate::login_env::effective_for(Some("codex"), &s.env);
            let login_in_file = codex_login_in_file(&env);
            let (source, endpoint) = codex_provider::transparency(&env, auth, login_in_file);
            (installed.then_some(source), Some(endpoint))
        }
        "antigravity" => {
            let env = crate::login_env::effective_for(Some("antigravity"), &s.env);
            let auth_source = if !installed {
                None
            } else if auth == Auth::SignedOut {
                Some("Not signed in (agy acp --login)".to_owned())
            } else if auth == Auth::Expired {
                Some("Google sign-in expired".to_owned())
            } else if env.get("GEMINI_API_KEY").is_some_and(|v| !v.is_empty()) {
                Some("GEMINI_API_KEY".to_owned())
            } else {
                Some("Google account (agy)".to_owned())
            };
            (auth_source, Some("antigravity.google".to_owned()))
        }
        _ => (None, None),
    }
}

fn save(path: &Path, rows: &[HarnessHealth]) {
    let Ok(body) = serde_json::to_vec_pretty(rows) else { return };
    // Owner-only whatever the umask, through a new temporary file each time.
    // The disk writer (`disk_writer.rs`) writes it and logs a failure; the next check saves
    // again.
    crate::config::write_atomic_later(path, body);
}

/// How many subjects a check probes at once. Every subject starts its agent CLI, and the
/// daemon's first check asked them all together: on a new 2-CPU cloud VM, `claude`,
/// `cursor-agent` and three `opencode` (one per profile on it) started beside the model probes
/// held a load of 7.5 to 9 with 21 to 23 runnable tasks for the first 15 s. Half the cores,
/// one on a 2-CPU guest, at most 4.
fn local_check_slots() -> usize {
    let cores = std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get);
    (cores / 2).clamp(1, 4)
}

/// Runs `jobs` on the blocking pool, at most `slots` at once, and answers in their order. A
/// job holds its slot until it returns, even when the caller stopped waiting. A `Background`
/// job also holds one of the daemon's background CLI slots (`background_cli::GATE`), unless a
/// person comes to wait (`person`) before it got one, and starts its CLIs at background priority.
async fn run_bounded<T, J>(
    jobs: impl IntoIterator<Item = J>,
    slots: usize,
    asker: crate::background_cli::Asker,
    person: &crate::background_cli::PersonWaits,
) -> Vec<Result<T, tokio::task::JoinError>>
where
    T: Send + 'static,
    J: FnOnce() -> T + Send + 'static,
{
    use crate::background_cli::{Asker, GATE, on_this_thread};
    let gate = std::sync::Arc::new(tokio::sync::Semaphore::new(slots.max(1)));
    let runs = jobs.into_iter().map(|job| {
        let gate = gate.clone();
        async move {
            // The gate is never closed; if it ever were, the job still runs, without a slot.
            let slot = gate.acquire_owned().await.ok();
            let background = GATE.slot_unless(asker, person).await;
            // Promoted (a person now waits): it runs as theirs.
            let class = if background.is_some() { Asker::Background } else { Asker::Person };
            tokio::task::spawn_blocking(move || {
                let _slots = (slot, background);
                on_this_thread(class, job)
            })
            .await
        }
    });
    futures::future::join_all(runs).await
}

/// One check's `--version` answers by program path: profiles on the same CLI (OpenCode's
/// `github-copilot` and `openrouter` beside `opencode`) share one run. A second asker waits
/// for the first's answer.
#[derive(Default)]
struct Versions(
    Mutex<HashMap<String, std::sync::Arc<std::sync::OnceLock<Result<String, String>>>>>,
);

impl Versions {
    fn of(
        &self,
        path: &str,
        ask: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<String, String> {
        let cell = self
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(path.to_owned())
            .or_default()
            .clone();
        cell.get_or_init(|| ask(path)).clone()
    }
}

/// `local_with` with no other subject to share a `--version` answer with.
#[cfg(test)]
fn local(s: Subject, home: &Path) -> HarnessHealth {
    local_with(s, home, &Versions::default())
}

/// The part of a check that runs here: where the program is, how it was
/// installed, its version (`versions`: this check's answers so far), its sign-in,
/// and its update and login commands.
fn local_with(s: Subject, home: &Path, versions: &Versions) -> HarnessHealth {
    // Bundled or installed, while Labs `labs.bundledCodexAppServer` is on; None while off.
    let codex_bundle = (s.family == "codex")
        .then(|| {
            crate::codex_bundle::resolve_now(&[s.program.clone(), "app-server".into()]).health()
        })
        .flatten();
    let mut found = if Path::new(&s.program).is_absolute() {
        Path::new(&s.program).is_file().then(|| s.program.clone())
    } else {
        crate::config::which(&s.program)
    };
    let real = found.as_deref().and_then(|p| std::fs::canonicalize(p).ok());
    let install = channel::detect(&s.program, real.as_deref(), home);
    let mut problem = None;
    let version = match (&found, install.channel) {
        (_, Channel::Launcher) => None,
        (None, _) => {
            problem = Some(format!("`{}` is not installed", s.program));
            None
        }
        (Some(path), _) => {
            versions.of(path, probe::installed_version).map_err(|e| problem = Some(e)).ok()
        }
    };
    let update =
        channel::update_plan(&install, found.as_deref().map(Path::new), real.as_deref(), home);
    if install.channel == Channel::Bun
        && let (Some(plan), Some(path)) = (&update, &found)
    {
        found = channel::bun::recorded_path(plan, Path::new(path))
            .and_then(|path| path.to_str().map(str::to_owned));
    }
    // Without a profile check, the agent's own answer; a sign-in it proves,
    // or a provider that `codex login` cannot fix, outranks an older probe's
    // sign-in error.
    let builtin = (s.check.is_empty() && found.is_some()).then(|| builtin_auth(&s, None)).flatten();
    let (auth, auth_detail) = match &s.probe_error {
        _ if !s.check.is_empty() && found.is_some() => {
            match probe::auth_check(&s.check, &s.env, &s.family) {
                Ok((true, _)) => (Auth::SignedIn, Some(format!("`{}` passed", s.check.join(" ")))),
                Ok((false, output)) => {
                    let auth = auth_failure(&output);
                    let detail = match auth {
                        Auth::Expired => "credential expired".to_owned(),
                        Auth::Unknown => {
                            format!("`{}` could not reach its provider", s.check.join(" "))
                        }
                        _ => format!("`{}` failed", s.check.join(" ")),
                    };
                    (auth, Some(detail))
                }
                Err(e) => (Auth::Unknown, Some(e)),
            }
        }
        _ if builtin.as_ref().is_some_and(|(auth, _)| *auth != Auth::SignedOut) => {
            builtin.unwrap_or((Auth::Unknown, None))
        }
        Some(e) if SIGN_IN.is_match(e) || auth_failure(e) == Auth::Expired => {
            (auth_failure(e), Some(e.clone()))
        }
        _ => builtin.unwrap_or((Auth::Unknown, None)),
    };
    let (auth_source, endpoint) = transparency_for(&s, found.is_some(), auth);
    HarnessHealth {
        id: s.id,
        // In the account home the check read (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`), so Log In
        // signs that login in, not the default one.
        login: crate::route_account::login_command(
            s.login.or_else(|| builtin_login(&s.family).map(str::to_owned)),
            crate::route_account::home_var(&s.family)
                .and_then(|var| s.env.get(var).map(|home| (var, Path::new(home.as_str())))),
        ),
        program: s.program,
        path: found,
        channel: install.channel,
        package: install.package,
        version,
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth,
        auth_detail,
        auth_source,
        endpoint,
        update,
        problem,
        checked_at: now_ms(),
        auto_update: false,
        last_auto_update: None,
        codex_bundle,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "tests.rs"]
mod tests;
