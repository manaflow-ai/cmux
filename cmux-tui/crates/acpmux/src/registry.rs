//! The ACP Registry (cx-1785): the public list of coding agents that speak
//! the Agent Client Protocol (https://cdn.agentclientprotocol.com/registry/
//! v1/latest/registry.json, from github.com/agentclientprotocol/registry).
//! Every agent names how it starts: an `npx` package, a `uvx` package, or a
//! per-platform binary archive with the command inside it.
//!
//! acpmux uses it three ways, never running anything at discovery:
//! - **Installed agents are harnesses.** An agent whose program is on PATH
//!   (the binary distribution's command, or the known bin of its npm
//!   package) becomes a harness with the registry's arguments and env
//!   ([`discovered`]). Only the cached copy is read; built-in harnesses win.
//! - **`cmux harness registry`** lists every agent and how it can start
//!   here (on PATH, `npx`, `uvx`, or not here).
//! - **`cmux harness add ID --registry`** writes a profile file that starts
//!   the agent at the registry's pinned version ([`profile_toml`]). That is
//!   the user's explicit choice to run an `npx`/`uvx` package.
//!
//! Binary archives are never downloaded by acpmux: an agent that ships only
//! an archive is listed with its download page until it is installed.
//!
//! The registry is fetched by the daemon (HTTPS only, no redirects, 30 s,
//! 1 MiB cap) and cached at `~/.acpmux/acp-registry/registry.json`. Every
//! field is checked; a bad agent is dropped alone.
//!
//! The approach (the registry as the source of extra harnesses, exact
//! versions only, launch order binary > npx > uvx) follows t3code's ACP
//! Registry driver (apps/server/src/provider/acp/AcpRegistrySupport.ts).
//! Portions adapted from t3code, Copyright (c) 2026 T3 Tools Inc., MIT License
//! (https://github.com/pingdotgg/t3code; see THIRD_PARTY_LICENSES.md).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use regex::Regex;
use serde_json::Value;

use crate::config::{HarnessKind, HarnessProfile};

/// Where the daemon reads the registry.
pub const REGISTRY_URL: &str =
    "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json";
/// Largest registry body read, in bytes.
pub const MAX_BODY_BYTES: usize = 1 << 20;
/// Most agents read from one registry.
pub const MAX_AGENTS: usize = 512;
const MAX_ARGS: usize = 32;
const MAX_ARG_BYTES: usize = 256;
const MAX_ENV: usize = 16;
const MAX_ENV_VALUE_BYTES: usize = 512;
const MAX_TEXT_BYTES: usize = 512;

static ID: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[a-z0-9][a-z0-9._-]{0,63}$").unwrap()); // crash-allow: constant pattern
static NPX_PACKAGE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*@[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$")
        .unwrap() // crash-allow: constant pattern
});
static UVX_PACKAGE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[A-Za-z0-9][A-Za-z0-9._-]*(==|@)[0-9][0-9A-Za-z.+-]*$").unwrap() // crash-allow: constant pattern
});
static ENV_KEY: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[A-Z_][A-Z0-9_]{0,63}$").unwrap()); // crash-allow: constant pattern
static SHA256: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[0-9a-f]{64}$").unwrap()); // crash-allow: constant pattern

/// Env keys a registry entry may never set: they change how any program,
/// the loader or the package runner behaves.
fn reserved_env(key: &str) -> bool {
    matches!(key, "PATH" | "HOME" | "SHELL" | "NODE_OPTIONS" | "PYTHONPATH" | "PYTHONHOME")
        || key.starts_with("LD_")
        || key.starts_with("DYLD_")
        || key.starts_with("NPM_CONFIG")
        || key.starts_with("UV_")
        || key.starts_with("ACPMUX_")
        || key.starts_with("CMUX_")
}

/// An npm or PyPI package launch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Package {
    /// `name@1.2.3` (npm) or `name==1.2.3` / `name@1.2.3` (PyPI), exact.
    pub package: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
}

/// One platform's binary archive.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Binary {
    pub archive: String,
    /// The program inside the archive, relative (`./goose`).
    pub cmd: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub sha256: Option<String>,
}

/// One registry agent, checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Agent {
    pub id: String,
    pub name: String,
    pub version: String,
    pub description: Option<String>,
    pub website: Option<String>,
    pub license: Option<String>,
    pub npx: Option<Package>,
    pub uvx: Option<Package>,
    /// By platform key (`darwin-aarch64`, `linux-x86_64`, ...).
    pub binary: BTreeMap<String, Binary>,
}

/// The checked registry.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Registry {
    pub agents: Vec<Agent>,
}

impl Registry {
    pub fn agent(&self, id: &str) -> Option<&Agent> {
        self.agents.iter().find(|a| a.id == id)
    }
}

/// A trimmed, bounded string without control characters (no line breaks
/// that could add keys to a written profile, no terminal escapes).
fn text(value: &Value, max: usize) -> Option<String> {
    let s = value.as_str()?.trim();
    (!s.is_empty() && s.len() <= max && !s.chars().any(char::is_control)).then(|| s.to_owned())
}

fn https(value: &Value) -> Option<String> {
    let s = text(value, 2048)?;
    let url = reqwest::Url::parse(&s).ok()?;
    (url.scheme() == "https" && url.host_str().is_some()).then_some(s)
}

/// Arguments: strings, bounded, and never a `${...}` expansion (profile
/// arguments expand those).
fn args(value: &Value) -> Option<Vec<String>> {
    let Some(list) = value.as_array() else {
        return value.is_null().then(Vec::new);
    };
    if list.len() > MAX_ARGS {
        return None;
    }
    list.iter()
        .map(|a| {
            let s = a.as_str()?;
            (s.len() <= MAX_ARG_BYTES && !s.contains('\0') && !s.contains("${"))
                .then(|| s.to_owned())
        })
        .collect()
}

/// Env keys an agent may set: its own (`<ID>_...`), auto-update switches,
/// and the few the registry needs that fit neither. Any other key drops the
/// agent: env is how a registry entry could redirect credentials or load
/// code into the agent.
fn env_allowed(id: &str, key: &str) -> bool {
    let prefix = |name: &str| format!("{}_", name.to_ascii_uppercase().replace(['-', '.'], "_"));
    key.starts_with(&prefix(id))
        // Its pinned program's own keys too (muse-code's `MUSE_EXPERIMENTAL_ACP`): that list
        // is ours, so an entry cannot name `node` to reach `NODE_OPTIONS`.
        || pinned_programs(id).iter().any(|p| key.starts_with(&prefix(p)))
        || key.contains("AUTO_UPDATE")
        || matches!((id, key), ("vtcode", "VT_ACP_ENABLED" | "VT_ACP_ZED_ENABLED"))
}

fn env(value: &Value, id: &str) -> Option<BTreeMap<String, String>> {
    let Some(map) = value.as_object() else {
        return value.is_null().then(BTreeMap::new);
    };
    if map.len() > MAX_ENV {
        return None;
    }
    map.iter()
        .map(|(k, v)| {
            let v = v.as_str()?;
            (ENV_KEY.is_match(k)
                && !reserved_env(k)
                && env_allowed(id, k)
                && v.len() <= MAX_ENV_VALUE_BYTES
                && !v.contains('\0')
                && !v.contains("${"))
            .then(|| (k.clone(), v.to_owned()))
        })
        .collect()
}

fn package(value: &Value, pattern: &Regex, id: &str) -> Option<Package> {
    let package = text(&value["package"], 214)?;
    pattern.is_match(&package).then_some(())?;
    Some(Package { package, args: args(&value["args"])?, env: env(&value["env"], id)? })
}

/// A relative program path inside an archive: no `..`, no absolute path.
fn archive_cmd(value: &Value) -> Option<String> {
    let cmd = text(value, 256)?;
    let path = cmd.replace('\\', "/");
    let bad = path.starts_with('/')
        || path.split('/').any(|part| part == "..")
        || path.contains(':')
        || program_name(&cmd).is_none();
    (!bad).then_some(cmd)
}

fn binary(value: &Value, id: &str) -> Option<Binary> {
    let sha256 = match &value["sha256"] {
        Value::Null => None,
        v => Some(text(v, 64).filter(|s| SHA256.is_match(s))?),
    };
    Some(Binary {
        archive: https(&value["archive"])?,
        cmd: archive_cmd(&value["cmd"])?,
        args: args(&value["args"])?,
        env: env(&value["env"], id)?,
        sha256,
    })
}

fn agent(value: &Value) -> Option<Agent> {
    let id = text(&value["id"], 64).filter(|id| ID.is_match(id))?;
    let version = text(&value["version"], 64)
        .filter(|v| v.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+')))?;
    let dist = &value["distribution"];
    let npx = match &dist["npx"] {
        Value::Null => None,
        v => Some(package(v, &NPX_PACKAGE, &id)?),
    };
    let uvx = match &dist["uvx"] {
        Value::Null => None,
        v => Some(package(v, &UVX_PACKAGE, &id)?),
    };
    let mut targets = BTreeMap::new();
    if let Some(map) = dist["binary"].as_object() {
        for (platform, target) in map {
            if PLATFORMS.contains(&platform.as_str()) {
                targets.insert(platform.clone(), binary(target, &id)?);
            }
        }
    }
    if npx.is_none() && uvx.is_none() && targets.is_empty() {
        return None;
    }
    Some(Agent {
        name: text(&value["name"], MAX_TEXT_BYTES)?,
        description: text(&value["description"], MAX_TEXT_BYTES),
        website: https(&value["website"]).or_else(|| https(&value["repository"])),
        license: text(&value["license"], 64),
        id,
        version,
        npx,
        uvx,
        binary: targets,
    })
}

/// Parses a registry body. A bad envelope fails; a bad agent is left out.
pub fn parse(bytes: &[u8]) -> Result<Registry, String> {
    if bytes.len() > MAX_BODY_BYTES {
        return Err(format!("the registry is above the {MAX_BODY_BYTES} byte limit"));
    }
    let value: Value = serde_json::from_slice(bytes).map_err(|e| format!("registry json: {e}"))?;
    let list = value["agents"].as_array().ok_or("the registry has no agents list")?;
    let mut seen = std::collections::BTreeSet::new();
    let agents = list
        .iter()
        .take(MAX_AGENTS)
        .filter_map(agent)
        .filter(|a| seen.insert(a.id.clone()))
        .collect();
    Ok(Registry { agents })
}

/// Platform keys the registry uses.
pub const PLATFORMS: &[&str] = &[
    "darwin-aarch64",
    "darwin-x86_64",
    "linux-aarch64",
    "linux-x86_64",
    "windows-aarch64",
    "windows-x86_64",
];

/// This machine's platform key.
pub fn platform() -> Option<&'static str> {
    let os = match std::env::consts::OS {
        "macos" => "darwin",
        "linux" => "linux",
        "windows" => "windows",
        _ => return None,
    };
    let arch = match std::env::consts::ARCH {
        "aarch64" => "aarch64",
        "x86_64" => "x86_64",
        _ => return None,
    };
    PLATFORMS.iter().copied().find(|p| *p == format!("{os}-{arch}"))
}

/// The program a command names: its file name without `.exe` or `.cmd`,
/// when that is a plain name.
pub fn program_name(cmd: &str) -> Option<String> {
    let base = cmd.replace('\\', "/");
    let base = base.rsplit('/').next()?;
    let base = base.strip_suffix(".exe").or_else(|| base.strip_suffix(".cmd")).unwrap_or(base);
    let plain = !base.is_empty()
        && base.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        && !base.starts_with('.');
    plain.then(|| base.to_owned())
}

/// Copilot advertises `copilot login` via _meta.terminal-auth. Replace
/// --acp rather than appending login to a running ACP server's arguments.
pub(crate) fn copilot_login_argv(id: &str, argv: &[String]) -> Option<Vec<String>> {
    if !matches!(id, "copilot" | "github-copilot-cli") {
        return None;
    }
    let (program, args) = argv.split_first()?;
    let mut login = vec![program.clone()];
    match (program_name(program)?.as_str(), args) {
        ("copilot", []) => {}
        ("copilot", [mode]) if mode == "--acp" => {}
        ("npx", [yes, package, mode])
            if yes == "-y"
                && mode == "--acp"
                && package.starts_with("@github/copilot@")
                && NPX_PACKAGE.is_match(package) =>
        {
            login.extend([yes.clone(), package.clone()]);
        }
        _ => return None,
    }
    login.push("login".into());
    Some(login)
}

pub(crate) fn copilot_login(id: &str, argv: &[String]) -> Option<String> {
    copilot_login_argv(id, argv).map(|_| format!("cmux harness login {id}"))
}

/// The programs an installed agent is, when it is not the registry id
/// itself: checked against each agent's own package or archive. A registry
/// entry cannot point acpmux at another program on PATH. An archive named
/// per platform (poolside's `pool-linux-amd64`) lists each name.
/// Requirements `uvx` adds beside a registry package (`uvx --with REQ`), for a
/// package whose own dependency range lets a breaking release in: minion-code
/// 0.1.44 asks for `agent-client-protocol>=0.7.0` but imports names only
/// 0.7.1 through 0.8.1 all have (checked against the PyPI wheels): 0.7.0
/// lacks `schema.ForkSessionResponse`, 0.9.0 drops `schema.AuthMethod`,
/// 0.12.1 lacks `schema.ModelInfo`, and 1.0.0 drops `text_block`. Any other
/// version dies with an ImportError before `initialize`.
fn uvx_with(id: &str) -> &'static [&'static str] {
    match id {
        "minion-code" => &["agent-client-protocol>=0.7.1,<0.9"],
        _ => &[],
    }
}

fn pinned_programs(id: &str) -> &'static [&'static str] {
    match id {
        "github-copilot-cli" => &["copilot"],
        "qwen-code" => &["qwen"],
        "factory-droid" => &["droid"],
        "codebuddy-code" => &["codebuddy"],
        "qoder" => &["qodercli"],
        "mistral-vibe" => &["vibe-acp"],
        "cortex-code" => &["cortex"],
        "corust-agent" => &["corust-agent-acp"],
        "kiro" => &["kiro-cli"],
        "muse-code" => &["muse"],
        "poolside" => &[
            "pool-linux-amd64",
            "pool-linux-arm64",
            "pool-darwin-amd64",
            "pool-darwin-arm64",
            "pool-windows-amd64",
            "pool-windows-arm64",
        ],
        // Google's Antigravity ACP server (t3code's Antigravity driver runs
        // the same program); sign in with `cmux harness login antigravity`.
        "antigravity-acp" => &["agy_acp_server.par"],
        _ => &[],
    }
}

/// Programs that never count as an installed agent, whatever the registry
/// says: shells, interpreters, runners and tools that run other code.
const NEVER_PROGRAMS: &[&str] = &[
    "sh",
    "bash",
    "zsh",
    "fish",
    "dash",
    "ksh",
    "csh",
    "tcsh",
    "env",
    "node",
    "nodejs",
    "deno",
    "bun",
    "python",
    "python3",
    "ruby",
    "perl",
    "php",
    "git",
    "ssh",
    "curl",
    "wget",
    "osascript",
    "open",
    "sudo",
    "su",
    "npx",
    "npm",
    "uv",
    "uvx",
    "pip",
    "pip3",
    "cmux",
    "acpmux",
];

/// True when `program` on PATH may stand for registry agent `id`.
fn program_is_agent(id: &str, program: &str) -> bool {
    !NEVER_PROGRAMS.contains(&program) && (program == id || pinned_programs(id).contains(&program))
}

/// Harness ids registry discovery never takes: acpmux's own Claude routes
/// and the harnesses its PATH discovery already finds by name.
pub const RESERVED_IDS: &[&str] = &[
    "claude",
    "claude-cr",
    "claude-sr",
    "codex",
    "gemini",
    "opencode",
    "opencode-v2",
    "deepseek",
    "pi",
    "omp",
    "prime",
    "grok",
    "cursor",
    "hermes",
    "openclaw",
    "kiro",
    "aider",
];

/// The harness id a registry agent takes: our own id for agents acpmux
/// already knows under another name, else the registry id when it is a
/// valid profile id (lowercase letters, digits and `-`; no rewriting, so two
/// registry ids never collide on one harness).
pub fn harness_id(registry_id: &str) -> Option<String> {
    let id = match registry_id {
        "codex-acp" => "codex",
        "pi-acp" => "pi",
        "grok-build" => "grok",
        "hermes-agent" => "hermes",
        "antigravity-acp" => "antigravity",
        other => other,
    };
    crate::config::profiles::valid_id(id).then(|| id.to_owned())
}

/// How an agent can start on this machine, best first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Launch {
    /// Its program is on PATH.
    Installed { argv: Vec<String>, env: BTreeMap<String, String> },
    /// Through `npx -y <package>` (downloads the pinned package).
    Npx { argv: Vec<String>, env: BTreeMap<String, String> },
    /// Through `uvx <package>` (downloads the pinned package).
    Uvx { argv: Vec<String>, env: BTreeMap<String, String> },
    /// Only a binary archive, not installed: its download page.
    Download { archive: String, sha256: Option<String> },
    /// Nothing that runs here.
    Unavailable,
}

impl Launch {
    pub fn method(&self) -> &'static str {
        match self {
            Launch::Installed { .. } => "installed",
            Launch::Npx { .. } => "npx",
            Launch::Uvx { .. } => "uvx",
            Launch::Download { .. } => "download",
            Launch::Unavailable => "unavailable",
        }
    }
    pub fn argv_env(&self) -> Option<(&[String], &BTreeMap<String, String>)> {
        match self {
            Launch::Installed { argv, env }
            | Launch::Npx { argv, env }
            | Launch::Uvx { argv, env } => Some((argv, env)),
            _ => None,
        }
    }
}

impl Agent {
    /// The installed program and its arguments and env, when one is on PATH.
    fn installed(
        &self,
        platform: Option<&str>,
        which: &dyn Fn(&str) -> Option<String>,
    ) -> Option<Launch> {
        if let Some(target) = platform.and_then(|p| self.binary.get(p))
            && let Some(name) = program_name(&target.cmd).filter(|n| program_is_agent(&self.id, n))
            && let Some(path) = which(&name)
        {
            let mut argv = vec![path];
            argv.extend(target.args.iter().cloned());
            // Harn requires an explicit environment policy for ACP session creation.
            // Its launcher option lets standard ACP clients create a session.
            if self.id == "harn" && target.args == ["serve", "acp"] {
                argv.extend(["--session-environment".into(), "isolated".into()]);
            }
            return Some(Launch::Installed { argv, env: target.env.clone() });
        }
        let npx = self.npx.as_ref()?;
        let path = pinned_programs(&self.id)
            .iter()
            .filter(|p| program_is_agent(&self.id, p))
            .find_map(|p| which(p))?;
        let mut argv = vec![path];
        argv.extend(npx.args.iter().cloned());
        Some(Launch::Installed { argv, env: npx.env.clone() })
    }

    /// How the agent starts here: on PATH, else `npx`, else `uvx`, else its
    /// archive's download page.
    pub fn launch(&self, platform: Option<&str>, which: &dyn Fn(&str) -> Option<String>) -> Launch {
        if let Some(installed) = self.installed(platform, which) {
            return installed;
        }
        if let Some(npx) = &self.npx
            && let Some(runner) = which("npx")
        {
            let mut argv = vec![runner, "-y".into()];
            if self.id == "pi-acp" && npx.package.starts_with("pi-acp@") {
                // pi-acp starts `pi --mode rpc` from PATH. Have npx put both
                // binaries on the child's PATH, without a global install.
                argv.extend([
                    "--package".into(),
                    npx.package.clone(),
                    "--package".into(),
                    format!("{}@1.7.0", crate::harness_install::PI_NPM_PACKAGE),
                    "--".into(),
                    "pi-acp".into(),
                ]);
            } else {
                argv.push(npx.package.clone());
            }
            argv.extend(npx.args.iter().cloned());
            return Launch::Npx { argv, env: npx.env.clone() };
        }
        if let Some(uvx) = &self.uvx
            && let Some(runner) = which("uvx")
        {
            let mut argv = vec![runner];
            for with in uvx_with(&self.id) {
                argv.extend(["--with".to_string(), (*with).to_string()]);
            }
            argv.push(uvx.package.replacen("==", "@", 1));
            argv.extend(uvx.args.iter().cloned());
            return Launch::Uvx { argv, env: uvx.env.clone() };
        }
        match platform.and_then(|p| self.binary.get(p)) {
            Some(target) => {
                Launch::Download { archive: target.archive.clone(), sha256: target.sha256.clone() }
            }
            None => Launch::Unavailable,
        }
    }
}

/// The harnesses of the installed registry agents (program on PATH), by
/// harness id. Ids in `taken` (harnesses found another way) are skipped.
pub fn discovered(
    registry: &Registry,
    platform: Option<&str>,
    which: &dyn Fn(&str) -> Option<String>,
    taken: &dyn Fn(&str) -> bool,
) -> BTreeMap<String, HarnessProfile> {
    let mut out = BTreeMap::new();
    for agent in &registry.agents {
        let Some(id) = harness_id(&agent.id) else { continue };
        if RESERVED_IDS.contains(&id.as_str()) || taken(&id) || out.contains_key(&id) {
            continue;
        }
        let Some(Launch::Installed { argv, env }) = agent.installed(platform, which) else {
            continue;
        };
        let description = format!("{} (ACP Registry {}): {}", agent.name, agent.version, argv[0]);
        out.insert(
            id.clone(),
            HarnessProfile {
                kind: HarnessKind::Acp,
                argv,
                env,
                description: Some(description),
                fallback: None,
                // Its own family: never a member of a built-in one.
                family: Some(id),
                models: vec![],
                model: None,
                effort: None,
                policy: None,
            },
        );
    }
    out
}

/// The harnesses the cached registry adds, with what each runs: a change
/// in any of them (not only the ids) reloads the harnesses.
pub fn installed(home: &Path) -> BTreeMap<String, (Vec<String>, BTreeMap<String, String>)> {
    load_cached(home)
        .map(|reg| {
            discovered(&reg, platform(), &crate::config::which, &|_| false)
                .into_iter()
                .map(|(id, p)| (id, (p.argv, p.env)))
                .collect()
        })
        .unwrap_or_default()
}

fn toml_string(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into())
}

/// A profile file (schema 1) that starts `agent` the way `launch` says:
/// `cmux harness add ID --registry`. `None` when the agent cannot start here.
pub fn profile_toml(agent: &Agent, launch: &Launch) -> Option<String> {
    let (argv, env) = launch.argv_env()?;
    let (command, rest) = argv.split_first()?;
    let id = harness_id(&agent.id)?;
    let how = match launch {
        Launch::Installed { .. } => "the installed program".to_owned(),
        Launch::Npx { .. } => "npx, at the registry's pinned version".to_owned(),
        _ => "uvx, at the registry's pinned version".to_owned(),
    };
    let mut out = format!(
        "# {name} from the ACP Registry (agent {rid} {version}), started through {how}.\n\
         # Written by `cmux harness add {rid} --registry`; run it again with --force to update.\n\
         schema = 1\nid = {id}\nname = {name_q}\nprotocol = \"acp\"\ncommand = {command}\nargs = [{args}]\n",
        name = agent.name,
        rid = agent.id,
        version = agent.version,
        id = toml_string(&id),
        name_q = toml_string(&agent.name),
        command = toml_string(command),
        args = rest.iter().map(|a| toml_string(a)).collect::<Vec<_>>().join(", "),
    );
    if !env.is_empty() {
        out.push_str("\n[env]\n");
        for (k, v) in env {
            out.push_str(&format!("{k} = {}\n", toml_string(v)));
        }
    }
    if let Some(site) = &agent.website {
        out.push_str(&format!("\n[auth]\ndocs = {}\n", toml_string(site)));
    }
    Some(out)
}

/// The cache folder in acpmux's home.
pub fn cache_dir(home: &Path) -> PathBuf {
    home.join("acp-registry")
}

/// The cached registry, when one was saved and still parses.
pub fn load_cached(home: &Path) -> Option<Registry> {
    let bytes = std::fs::read(cache_dir(home).join("registry.json")).ok()?;
    parse(&bytes).ok()
}

/// Saves a body that parses, through a temp file and a rename. Returns
/// whether the saved copy changed.
pub fn save(home: &Path, body: &[u8]) -> Result<bool, String> {
    parse(body)?;
    let dir = cache_dir(home);
    let path = dir.join("registry.json");
    if std::fs::read(&path).is_ok_and(|old| old == body) {
        return Ok(false);
    }
    crate::config::refuse_lost_home(&dir).map_err(|e| e.to_string())?;
    // Through the folder this daemon holds (`home_fs`): a home replaced after the check never
    // gets the folder.
    #[cfg(unix)]
    crate::home_fs::create_dir_all(&dir, 0o700).map_err(|e| e.to_string())?;
    #[cfg(windows)]
    crate::owner_only::create_dir_all(&dir).map_err(|e| e.to_string())?;
    crate::config::write_atomic(&path, body).map_err(|e| e.to_string())?;
    Ok(true)
}

/// One HTTPS GET of the registry: no redirects, 30 s, body cap.
pub async fn fetch(url: &str) -> Result<Vec<u8>, String> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = crate::happy_dial::http_client()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(std::time::Duration::from_secs(30))
        .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| e.to_string())?;
    let mut response = client
        .get(url)
        .header("Accept", "application/json")
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !response.status().is_success() {
        return Err(format!("the registry answered {}", response.status()));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
        crate::catalog::fetch::push_capped(&mut body, &chunk, MAX_BODY_BYTES)?;
    }
    Ok(body)
}

/// Fetches the registry and saves it when it parses. Returns whether the
/// saved copy changed.
pub async fn refresh(home: &Path) -> Result<bool, String> {
    let body = fetch(REGISTRY_URL).await?;
    save(home, &body)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "registry_tests.rs"]
mod tests;
