//! The few settings-file keys the daemon reads itself. The app owns the
//! file (it writes it, `CmuxConfigFile`); the daemon and the CLI only read
//! it, so every client that talks to this daemon gets the same value
//! (plans/cmux-next/settings-react.md: preferences belong to the config
//! layer of the machine). The managed (MDM) layer is not read here, except
//! where a reader says so (AutoCloud, the resume offer).

use std::cell::Cell;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use serde_json::Value;

/// Environment variable that names another settings file, as in the app
/// (`CmuxConfigFile.overrideKey`), so test launches never read the user's.
pub const CONFIG_OVERRIDE: &str = "CMUX_NEXT_CONFIG_FILE";

/// The app's settings file (`CmuxConfigFile.defaultURL`), under the home:
/// `.config/cmux/cmux-next.json`, in `.config/cmux-next/` on macOS
/// (`cmux_config::location`).
fn next_file(home: &Path) -> PathBuf {
    home.join(".config").join(cmux_config::NEXT_DIR).join(cmux_config::location::NEXT_FILE_NAME)
}

/// The settings file the app reads and writes: `CMUX_NEXT_CONFIG_FILE`,
/// else `<home>/.config/cmux/cmux-next.json` (`cmux-next/` on macOS). Classic
/// is imported by the app only after the person consents.
pub fn config_path() -> PathBuf {
    let env = |name: &str| std::env::var_os(name).filter(|value| !value.is_empty());
    if env(CONFIG_OVERRIDE).is_some() {
        return path_from(env);
    }
    cmux_config::location::migrate_legacy_once();
    let home = crate::platform::home_dir().unwrap_or_default();
    next_file(&home)
}

/// `CMUX_NEXT_CONFIG_FILE` (a leading `~` is the home), else the app's file
/// under `HOME`, from the environment `env`.
pub fn path_from(env: impl Fn(&str) -> Option<std::ffi::OsString>) -> PathBuf {
    if let Some(path) = env(CONFIG_OVERRIDE) {
        let path = PathBuf::from(path);
        if let Ok(rest) = path.strip_prefix("~")
            && let Some(home) = env("HOME")
        {
            return PathBuf::from(home).join(rest);
        }
        return path;
    }
    let home = env("HOME").map(PathBuf::from).unwrap_or_default();
    next_file(&home)
}

/// Settings-file `workspaces.newPlacement`: where a new workspace goes in
/// the personal sidebar order when its creator names no place. Same values
/// and default as the app's `NewWorkspacePlacement`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum NewWorkspacePlacement {
    /// First, below the home workspace's row, above every group. The default
    /// (Lawrence 2026-11-12: "by default all new workspaces should go to the
    /// top"), for every client and creator.
    #[default]
    Top,
    /// Right after the session's active workspace, in its group (`Top`
    /// when there is none, or it is the home workspace).
    AfterCurrent,
    /// After every row.
    Bottom,
}

thread_local! {
    /// A creation path that names its own place (reopen, Home): every
    /// workspace this thread creates meanwhile goes there. Unit tests set it
    /// too ([`NewWorkspacePlacement::set_for_test`]).
    static SCOPED: Cell<Option<NewWorkspacePlacement>> = const { Cell::new(None) };
}

/// The last value read, with the identity of the file it came from.
struct CachedPlacement {
    path: PathBuf,
    modified: Option<SystemTime>,
    len: u64,
    value: NewWorkspacePlacement,
}

/// So a creation only stats the file while it does not change.
static CACHE: Mutex<Option<CachedPlacement>> = Mutex::new(None);

impl NewWorkspacePlacement {
    /// The value in settings text `text`. A missing key, a value the app does
    /// not know and a file that does not parse give the default, as in the
    /// app (which reports the bad value as a diagnostic).
    pub fn from_config_text(text: &str) -> Self {
        let text = text.trim_start_matches('\u{feff}');
        let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else {
            return Self::default();
        };
        match document.pointer("/workspaces/newPlacement").and_then(Value::as_str) {
            Some("top") => Self::Top,
            Some("afterCurrent") => Self::AfterCurrent,
            Some("bottom") => Self::Bottom,
            _ => Self::default(),
        }
    }

    /// The value a `workspace.create {placement}` names (`top`,
    /// `after_current`, `bottom`); `None` for any other text.
    pub fn from_wire(value: &str) -> Option<Self> {
        match value {
            "top" => Some(Self::Top),
            "after_current" => Some(Self::AfterCurrent),
            "bottom" => Some(Self::Bottom),
            _ => None,
        }
    }

    /// The value in the settings file at `path`; the default without one.
    /// Only a regular file is read (never a FIFO or a device).
    pub fn from_config_file(path: &Path) -> Self {
        let Ok(metadata) = std::fs::metadata(path) else { return Self::default() };
        if !metadata.is_file() {
            return Self::default();
        }
        let (modified, len) = (metadata.modified().ok(), metadata.len());
        let mut cache = CACHE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(cached) = cache.as_ref()
            && cached.path == path
            && (cached.modified, cached.len) == (modified, len)
        {
            return cached.value;
        }
        let value = std::fs::read_to_string(path)
            .map(|text| Self::from_config_text(&text))
            .unwrap_or_default();
        *cache = Some(CachedPlacement { path: path.to_path_buf(), modified, len, value });
        value
    }

    /// The value a workspace this daemon creates now uses: a scoped place
    /// ([`Self::scoped`]), else the settings file, read at each creation (a
    /// change applies to the next workspace with no reload). Unit tests
    /// never read the developer's file: they get the default.
    pub fn current() -> Self {
        if let Some(scoped) = SCOPED.with(Cell::get) {
            return scoped;
        }
        if cfg!(test) { Self::default() } else { Self::from_config_file(&config_path()) }
    }

    /// Runs `body` with every workspace this thread creates placed at
    /// `self`: a creation path that names its own place.
    pub fn scoped<T>(self, body: impl FnOnce() -> T) -> T {
        let _guard = ScopedPlacement(SCOPED.with(|cell| cell.replace(Some(self))));
        body()
    }

    /// The value [`Self::current`] gives on this thread until the guard drops.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_for_test(self) -> ScopedPlacement {
        ScopedPlacement(SCOPED.with(|cell| cell.replace(Some(self))))
    }
}

/// Restores the scoped placement that was set before.
pub struct ScopedPlacement(Option<NewWorkspacePlacement>);

impl Drop for ScopedPlacement {
    fn drop(&mut self) {
        SCOPED.with(|cell| cell.set(self.0));
    }
}

/// Settings-file `sessions.resumeAgents` ("Resume Agents After Restart"):
/// whether a terminal respawned after its host died (a crash or reboot)
/// runs its agent's resume (`claude --resume <id>`, `codex resume <id>`),
/// or the resume command a program in it reported (OSC 7577,
/// docs/program-resume.md).
/// On by default. A file that does not parse, or a value that is not a
/// boolean, gives `false`: the person's choice is unknown, so the resume is
/// only shown, never run.
pub fn resume_agents_from_config_text(text: &str) -> bool {
    session_flag_from_config_text(text, "/sessions/resumeAgents")
}

/// [`resume_agents_from_config_text`] of the settings file, read at each
/// respawn (a change applies with no reload); on without a file.
pub fn resume_agents() -> bool {
    session_flag(resume_agents_from_config_text)
}

/// Settings-file `sessions.askAgentResume` ("Offer Resume for Other Agents",
/// on by default) and `sessions.agentResumeNeverAsk` (the agents the person
/// answered "Never" for): whether the app may offer to turn on the hooks of
/// agent `agent` (a cmux-tui-hooks provider id) when its CLI starts in a
/// terminal. Each key is read nested (`{"sessions": {...}}`) or flat
/// (`"sessions.askAgentResume"`). A file that does not parse, or a value of
/// the wrong type, asks nothing: the person's choice is unknown, and an offer
/// they may have refused must not come back.
pub fn agent_resume_ask_from_config_text(text: &str, agent: &str) -> bool {
    let text = text.trim_start_matches('\u{feff}');
    if text.trim().is_empty() {
        return agent_resume_ask_applied(None, None, agent);
    }
    let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else { return false };
    let forms = |key: &str| {
        [document.get(key), document.pointer(&format!("/{}", key.replace('.', "/")))]
            .into_iter()
            .flatten()
            .filter(|value| !value.is_null())
            .collect::<Vec<_>>()
    };
    // A `false` in either form wins, as the Settings switch and a hand edit can
    // each write one form.
    let asks = forms(AGENT_RESUME_ASK_KEY);
    let ask = match asks.iter().map(|value| value.as_bool()).collect::<Option<Vec<_>>>() {
        None => Some(Value::Bool(false)),
        Some(flags) if flags.is_empty() => None,
        Some(flags) => Some(Value::Bool(flags.iter().all(|on| *on))),
    };
    // The never list is every agent either form names.
    let nevers = forms(AGENT_RESUME_NEVER_KEY);
    let never = if nevers.is_empty() {
        None
    } else if nevers.iter().all(|value| value.is_array()) {
        Some(Value::Array(
            nevers.iter().filter_map(|value| value.as_array()).flatten().cloned().collect(),
        ))
    } else {
        Some(Value::String(String::new()))
    };
    agent_resume_ask_applied(ask, never, agent)
}

/// The dotted settings keys of the resume offer (schemas/settings/source/sessions.json).
pub const AGENT_RESUME_ASK_KEY: &str = "sessions.askAgentResume";
pub const AGENT_RESUME_NEVER_KEY: &str = "sessions.agentResumeNeverAsk";

/// Whether to offer `agent`, from the file's values under what an administrator set
/// ([`cmux_config::managed::applied_to`]): asks unless `askAgentResume` is not `true` or the never
/// list names the agent. A value of the wrong type asks nothing.
fn agent_resume_ask_applied(ask: Option<Value>, never: Option<Value>, agent: &str) -> bool {
    let asks = match cmux_config::managed::applied_to(AGENT_RESUME_ASK_KEY, ask) {
        None | Some(Value::Null) => true,
        Some(Value::Bool(on)) => on,
        Some(_) => false,
    };
    asks && match cmux_config::managed::applied_to(AGENT_RESUME_NEVER_KEY, never) {
        None | Some(Value::Null) => true,
        Some(Value::Array(never)) => !never.iter().any(|id| id.as_str() == Some(agent)),
        Some(_) => false,
    }
}

/// [`agent_resume_ask_from_config_text`] of the settings file, read at each
/// agent start (a change applies with no reload); without a file, only what
/// an administrator set.
pub fn agent_resume_ask(agent: &str) -> bool {
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| agent_resume_ask_from_config_text(&text, agent))
            .unwrap_or(false),
        Ok(_) => false,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            agent_resume_ask_applied(None, None, agent)
        }
        Err(_) => false,
    }
}

fn session_flag_from_config_text(text: &str, pointer: &str) -> bool {
    if text.trim().is_empty() {
        return true;
    }
    let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else { return false };
    match document.pointer(pointer) {
        None | Some(Value::Null) => true,
        Some(Value::Bool(on)) => *on,
        Some(_) => false,
    }
}

fn session_flag(read: fn(&str) -> bool) -> bool {
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => {
            std::fs::read_to_string(&path).map(|text| read(&text)).unwrap_or(false)
        }
        Ok(_) => false,
        Err(error) => error.kind() == std::io::ErrorKind::NotFound,
    }
}

/// Settings' Ultra Connection Mode (`remote.ultra`) for the WireGuard
/// tunnels this Mac starts (Cloud, `wg hub`, the terminal client).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum UltraConnection {
    /// No repair data.
    Off,
    /// The default: no extra data on a clean link; repair data within
    /// about one round trip once packets are lost (cmux-wg `UltraChoice::Auto`).
    #[default]
    Auto,
    /// Repair data on every connection, about 2-3x the bytes
    /// (cmux-wg `UltraMode::SETTING`).
    Always,
}

/// Settings' Tailscale carrier policy (`transport.tailnetCarrier`). The
/// default is off. With direct-only, the tailnet address joins the race only
/// when tailscaled's LocalAPI reports a direct path, and must win it on round
/// trip; without Tailscale it adds nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TailnetCarrier {
    /// Do not add Tailscale addresses to races.
    #[default]
    Off,
    /// Add only paths tailscaled currently reports as direct.
    DirectOnly,
    /// Accepted for forward compatibility. Relayed paths remain excluded by
    /// the race helper until their cost is measured.
    On,
}

/// Parse `transport.tailnetCarrier`, with an environment override for tests.
pub fn tailnet_carrier_from_config_text(text: &str) -> TailnetCarrier {
    let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else {
        return TailnetCarrier::default();
    };
    let value = document
        .pointer("/transport/tailnetCarrier")
        .or_else(|| document.get("transport.tailnetCarrier"));
    match value {
        None | Some(Value::Null) => TailnetCarrier::default(),
        Some(Value::String(text)) if text == "direct-only" || text == "direct_only" => {
            TailnetCarrier::DirectOnly
        }
        Some(Value::String(text)) if text == "on" => TailnetCarrier::On,
        // "off", and anything not understood.
        Some(_) => TailnetCarrier::Off,
    }
}

/// Current Tailscale carrier policy. `CMUX_TAILNET_CARRIER` wins for hermetic
/// tests and development runs.
pub fn tailnet_carrier() -> TailnetCarrier {
    if let Ok(value) = std::env::var("CMUX_TAILNET_CARRIER") {
        return match value.trim() {
            "direct-only" | "direct_only" => TailnetCarrier::DirectOnly,
            "on" => TailnetCarrier::On,
            _ => TailnetCarrier::Off,
        };
    }
    if cfg!(test) {
        return TailnetCarrier::Off;
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| tailnet_carrier_from_config_text(&text))
            .unwrap_or_default(),
        _ => TailnetCarrier::default(),
    }
}

/// [`UltraConnection`] of a settings file: `remote.ultra` (`"off"`,
/// `"auto"`, `"always"`); without it, the retired toggle `remote.ultraMode`
/// set to `true` is Always. Anything else, and a file that does not parse,
/// is the default, Auto.
pub fn ultra_from_config_text(text: &str) -> UltraConnection {
    let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else {
        return UltraConnection::default();
    };
    match document.pointer("/remote/ultra").and_then(Value::as_str) {
        Some("off") => UltraConnection::Off,
        Some("always") => UltraConnection::Always,
        Some("auto") => UltraConnection::Auto,
        _ if document.pointer("/remote/ultraMode").and_then(Value::as_bool) == Some(true) => {
            UltraConnection::Always
        }
        _ => UltraConnection::default(),
    }
}

/// [`ultra_from_config_text`] of the settings file, read when a tunnel
/// starts (a change applies to the next connection with no reload); Auto
/// without a file, and always Auto in unit tests.
pub fn ultra() -> UltraConnection {
    if cfg!(test) {
        return UltraConnection::default();
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| ultra_from_config_text(&text))
            .unwrap_or_default(),
        _ => UltraConnection::default(),
    }
}

/// The default of `remote.agentShareIdleMinutes`: sharing an owner's agent turned on turns
/// itself off after this many minutes with no viewer.
pub const AGENT_SHARE_IDLE_MINUTES_DEFAULT: u64 = 15;
/// The schema's range of `remote.agentShareIdleMinutes` (schemas/settings/source/machines.json).
pub const AGENT_SHARE_IDLE_MINUTES_RANGE: std::ops::RangeInclusive<u64> = 1..=240;

/// `remote.agentShareIdleMinutes` of a settings file: a whole number in the schema's range;
/// anything else, and a file that does not parse, is the default (15).
pub fn agent_share_idle_minutes_from_config_text(text: &str) -> u64 {
    serde_json::from_str::<Value>(&strip_jsonc(text))
        .ok()
        .and_then(|document| {
            document.pointer("/remote/agentShareIdleMinutes").and_then(Value::as_u64)
        })
        .filter(|minutes| AGENT_SHARE_IDLE_MINUTES_RANGE.contains(minutes))
        .unwrap_or(AGENT_SHARE_IDLE_MINUTES_DEFAULT)
}

/// [`agent_share_idle_minutes_from_config_text`] of the settings file, read each time an agent's
/// share arms its timer; the default without a file, and always the default in unit tests.
pub fn agent_share_idle_minutes() -> u64 {
    if cfg!(test) {
        return AGENT_SHARE_IDLE_MINUTES_DEFAULT;
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| agent_share_idle_minutes_from_config_text(&text))
            .unwrap_or(AGENT_SHARE_IDLE_MINUTES_DEFAULT),
        _ => AGENT_SHARE_IDLE_MINUTES_DEFAULT,
    }
}

/// `remote.fastRefreshWhileSharing` of a settings file (Fastest Refresh While Sharing): `true`
/// asks `cmux rd serve` to run the shared display at its fastest refresh for a session
/// (`raise_refresh` on its setup line). Anything else, and a file that does not parse, is off.
pub fn fast_refresh_while_sharing_from_config_text(text: &str) -> bool {
    serde_json::from_str::<Value>(&strip_jsonc(text))
        .ok()
        .and_then(|document| {
            document.pointer("/remote/fastRefreshWhileSharing").and_then(Value::as_bool)
        })
        .unwrap_or(false)
}

/// [`fast_refresh_while_sharing_from_config_text`] of the settings file, read as each session
/// starts; off without a file, and always off in unit tests.
pub fn fast_refresh_while_sharing() -> bool {
    if cfg!(test) {
        return false;
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| fast_refresh_while_sharing_from_config_text(&text))
            .unwrap_or(false),
        _ => false,
    }
}

/// The dotted settings key of AutoCloud (schemas/settings/source/machines.json, a hidden toggle,
/// default off): Auto may start a chat on a Cloud machine, and the hybrid chat start is on
/// (`cmux-tui` `feature_flags::hybrid_chat_start_flag`).
pub const AUTO_CLOUD_KEY: &str = "cloud.autoCloud";

/// The Labs feature flag over all of AutoCloud (schemas/settings/source/labs.json, default off):
/// AutoCloud is not ready for launch, so until a person turns this on, `cloud.autoCloud` and
/// `cloud.autoCloudEnroll` read as off everywhere, and no person- or agent-facing text offers
/// Auto (`--on auto`, `move_chat` to auto, "AutoCloud" in the agent card). Remove the gate (keep
/// `cloud.autoCloud`) when AutoCloud ships.
pub const LABS_AUTO_CLOUD_KEY: &str = "labs.autoCloud";

/// Turns the `labs.autoCloud` flag on (`1`, `true`, `on`, `yes`) or off (`0`, `false`, `off`,
/// `no`) for this process whatever the settings file says: the AutoCloud integration tests and a
/// developer's own runs. Anything else, or unset, leaves it to the file.
pub const LABS_AUTO_CLOUD_ENV: &str = "CMUX_LABS_AUTOCLOUD";

/// [`LABS_AUTO_CLOUD_ENV`] of `value`: `Some` when it says on or off.
pub fn labs_auto_cloud_env_value(value: Option<&str>) -> Option<bool> {
    match value.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("1" | "true" | "on" | "yes") => Some(true),
        Some("0" | "false" | "off" | "no") => Some(false),
        _ => None,
    }
}

/// [`LABS_AUTO_CLOUD_ENV`] of this process.
pub fn labs_auto_cloud_env() -> Option<bool> {
    labs_auto_cloud_env_value(std::env::var(LABS_AUTO_CLOUD_ENV).ok().as_deref())
}

/// Whether a parsed settings document turns the `labs.autoCloud` flag on: a JSON `true` at the
/// flat key (`"labs.autoCloud"`) or nested (`{"labs": {"autoCloud": …}}`), the flat key winning.
pub fn labs_auto_cloud_in(document: &Value) -> bool {
    labs_auto_cloud_value(document) == Some(true)
}

fn labs_auto_cloud_value(document: &Value) -> Option<bool> {
    document
        .get(LABS_AUTO_CLOUD_KEY)
        .or_else(|| document.pointer("/labs/autoCloud"))
        .and_then(Value::as_bool)
}

/// [`labs_auto_cloud_in`] of a settings file's text, under what an administrator set; a file that
/// does not parse is off. [`LABS_AUTO_CLOUD_ENV`] wins when it says on or off.
pub fn labs_auto_cloud_from_config_text(text: &str) -> bool {
    if let Some(on) = labs_auto_cloud_env() {
        return on;
    }
    let text = text.trim_start_matches('\u{feff}');
    let file = serde_json::from_str::<Value>(&strip_jsonc(text))
        .ok()
        .and_then(|document| labs_auto_cloud_value(&document))
        .map(Value::Bool);
    cmux_config::managed::applied_to(LABS_AUTO_CLOUD_KEY, file).as_ref().and_then(Value::as_bool)
        == Some(true)
}

/// `cloud.autoCloud` of a settings file, flat (`"cloud.autoCloud"`) or nested
/// (`{"cloud": {"autoCloud": …}}`), under what an administrator set
/// ([`cmux_config::managed::applied_to`]): `Some` of a boolean, a `false` in either form winning
/// over a `true` in the other; None when no form holds a boolean or the file does not parse.
/// Behind [`LABS_AUTO_CLOUD_KEY`]: with the flag off, a `true` reads as `Some(false)`.
pub fn auto_cloud_from_config_text(text: &str) -> Option<bool> {
    // labs.autoCloud gate (AutoCloud not ready for launch).
    let labs = labs_auto_cloud_from_config_text(text);
    auto_cloud_applied(auto_cloud_file_value(text)).map(|on| on && labs)
}

fn auto_cloud_file_value(text: &str) -> Option<Value> {
    let text = text.trim_start_matches('\u{feff}');
    let document = serde_json::from_str::<Value>(&strip_jsonc(text)).ok()?;
    let flat = document.get(AUTO_CLOUD_KEY).and_then(Value::as_bool);
    let nested = document.pointer("/cloud/autoCloud").and_then(Value::as_bool);
    match (flat, nested) {
        (Some(false), _) | (_, Some(false)) => Some(Value::Bool(false)),
        (flat, nested) => flat.or(nested).map(Value::Bool),
    }
}

fn auto_cloud_applied(file: Option<Value>) -> Option<bool> {
    cmux_config::managed::applied_to(AUTO_CLOUD_KEY, file).as_ref().and_then(Value::as_bool)
}

/// [`auto_cloud_from_config_text`] of the settings file at `path`; without a readable file, only
/// what an administrator set.
pub fn auto_cloud_from_config_file(path: &Path) -> Option<bool> {
    match std::fs::read_to_string(path) {
        Ok(text) => auto_cloud_from_config_text(&text),
        // labs.autoCloud gate: no file, so the flag is on only where an administrator set it.
        Err(_) => auto_cloud_applied(None).map(|on| on && labs_auto_cloud_from_config_text("")),
    }
}

/// [`auto_cloud_from_config_file`] of the app's settings file ([`config_path`]), read at each call
/// so a change applies to the next chat start with no reload; always None in unit tests.
pub fn auto_cloud() -> Option<bool> {
    if cfg!(test) {
        return None;
    }
    auto_cloud_from_config_file(&config_path())
}

/// Settings-file `agents.cmuxMcp` ("Give Agents cmux’s Tools"): whether
/// agents cmux starts get its `cmux` MCP server (which carries cmux Computer
/// Use): a Claude Code or Codex typed into a cmux terminal (the `claude` and
/// `codex` shims, each launch) and the app's agent chats (acpmux, which reads
/// the same key: `acpmux::agent_tools::agents_get_cmux`). Only through the
/// launch: cmux never writes an agent's own config. On by default (cmux's
/// tools come with the app); Settings > Agents turns it off.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AgentsCmuxMcp {
    /// The default (no value, `"on"`, or anything but `"off"`): agents cmux
    /// starts get the server, and it serves them (as `"mcp": {"enabled":
    /// true}` does, unless that key says otherwise).
    #[default]
    On,
    /// The person turned it off: agents cmux starts get no `cmux` server.
    Off,
}

impl AgentsCmuxMcp {
    /// The dotted settings key.
    pub const KEY: &'static str = "agents.cmuxMcp";

    /// The value in the settings text, flat (`"agents.cmuxMcp"`) or nested
    /// (`{"agents": {"cmuxMcp": …}}`), as the app's settings owner writes
    /// either, under what an administrator set ([`cmux_config::managed::applied_to`]).
    /// Only `"off"` is `Off`, and an `"off"` in either form wins over the
    /// other; a file that does not parse is `On`.
    pub fn from_config_text(text: &str) -> Self {
        Self::applied(Self::file_value(text))
    }

    fn file_value(text: &str) -> Option<Value> {
        let text = text.trim_start_matches('\u{feff}');
        let document = serde_json::from_str::<Value>(&strip_jsonc(text)).ok()?;
        let flat = document.get(Self::KEY).cloned();
        let nested = document.pointer("/agents/cmuxMcp").cloned();
        let off = Value::String("off".into());
        if flat.as_ref() == Some(&off) || nested.as_ref() == Some(&off) {
            return Some(off);
        }
        flat.or(nested)
    }

    fn applied(file: Option<Value>) -> Self {
        match cmux_config::managed::applied_to(Self::KEY, file).as_ref().and_then(Value::as_str) {
            Some("off") => Self::Off,
            _ => Self::On,
        }
    }

    /// The value in the settings file at `path`; `On` without one.
    pub fn from_config_file(path: &Path) -> Self {
        match std::fs::read_to_string(path) {
            Ok(text) => Self::from_config_text(&text),
            Err(_) => Self::applied(None),
        }
    }

    /// The value in the app's settings file ([`config_path`]), read at each
    /// call so a change applies to the next agent launch with no reload.
    pub fn current() -> Self {
        Self::from_config_file(&config_path())
    }

    /// The per-agent switch under the answer (cmux#49395): `agents.cmuxMcpClaude`
    /// for `claude`, `agents.cmuxMcpCodex` for `codex` (a `cmux setup mcp`
    /// client id); `None` for any other agent, which follows the answer alone.
    /// acpmux reads the same keys (`acpmux::agent_tools::agent_switch_key`).
    pub fn agent_key(agent: &str) -> Option<&'static str> {
        match agent {
            "claude" => Some("agents.cmuxMcpClaude"),
            "codex" => Some("agents.cmuxMcpCodex"),
            _ => None,
        }
    }

    /// The answer for one agent: `Off` when the answer is off or the person
    /// switched that agent off (`false` at [`Self::agent_key`]); no value,
    /// `true` or anything else keeps the answer.
    pub fn from_config_text_for(text: &str, agent: &str) -> Self {
        let choice = Self::from_config_text(text);
        if choice != Self::On {
            return choice;
        }
        let Some(key) = Self::agent_key(agent) else { return choice };
        let text = text.trim_start_matches('\u{feff}');
        let Ok(document) = serde_json::from_str::<Value>(&strip_jsonc(text)) else {
            return choice;
        };
        let pointer = format!("/{}", key.replace('.', "/"));
        let value = document.get(key).or_else(|| document.pointer(&pointer));
        if value.and_then(Value::as_bool) == Some(false) { Self::Off } else { choice }
    }

    /// [`Self::from_config_text_for`] over the settings file at `path`.
    pub fn from_config_file_for(path: &Path, agent: &str) -> Self {
        std::fs::read_to_string(path)
            .map(|text| Self::from_config_text_for(&text, agent))
            .unwrap_or_default()
    }

    /// [`Self::current`] for one agent (the `claude` and `codex` shims).
    pub fn current_for(agent: &str) -> Self {
        Self::from_config_file_for(&config_path(), agent)
    }

    /// Whether the shims pass the cmux server to an agent launched in a cmux
    /// terminal: unless the person turned it off.
    pub fn injects(self) -> bool {
        self == Self::On
    }

    /// The settings value (`on`, `off`).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::On => "on",
            Self::Off => "off",
        }
    }
}

/// JSONC to JSON (`cmux_json::strip_jsonc`, shared with the phone host).
pub use cmux_json::strip_jsonc;

#[cfg(test)]
#[path = "user_settings_tests.rs"]
mod tests;
