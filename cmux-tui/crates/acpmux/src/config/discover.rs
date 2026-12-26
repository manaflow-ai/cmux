//! Harness discovery: `~/.acpx/config.json` entries and adapters on PATH.

use std::collections::BTreeMap;

use super::{HarnessKind, HarnessProfile, cursor_agent_launcher, which};

/// Look for agent adapters in the acpx config and on PATH.
pub fn discover_harnesses() -> BTreeMap<String, HarnessProfile> {
    let acpx = dirs::home_dir()
        .and_then(|home| std::fs::read_to_string(home.join(".acpx").join("config.json")).ok());
    let mut found = discover_harnesses_from(acpx.as_deref(), &which);
    add_uniichat(&mut found, self_argv());
    add_ollama(&mut found, self_argv(), crate::ollama::available());
    add_chief(&mut found, self_exe(), &|path| path.is_file());
    // Cloud is cloud-ts: the bridge is offered whenever it is here. The `cloud.backend` setting and
    // the `CMUX_CLOUD_V2` switch that chose the Cloud before it are gone (2026-12-04).
    {
        let env = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
        let beside =
            self_exe().and_then(|(exe, _)| exe.parent().map(|d| d.join(CLOUD_V2_BRIDGE_BIN)));
        let bridge = cloud_v2_bridge(env(CLOUD_V2_BRIDGE_ENV), beside, &which, &|p| p.is_file());
        let cli = crate::login_env::cmux_cli().to_string_lossy().into_owned();
        add_cloud_v2(&mut found, bridge, &cli, env(CLOUD_V2_TOKEN_ENV).is_some());
        add_cmux_models(
            &mut found,
            which("claude"),
            &cli,
            cmux_cloud_client::backend::platform_origin_env(),
        );
        #[cfg(unix)]
        super::chief_builtins::handoff::restore_model(&mut found);
    }
    found
}

/// The profile name of the built-in cmux models harness: Claude Code on cmux's own model router,
/// signed in as the person's cmux account. The picker shows it as the cmux entry (webviews acpmux
/// `cloudV2Inference.ts` `isLocalCmuxId`), under Antigravity and over OpenCode in the rail.
pub const CMUX_MODELS_PROFILE: &str = "cmux";

/// The model the built-in cmux models harness starts on: Particle-1, free for everyone signed in
/// (cmux-platform `SignedInFree.ts`; cmux issue https://github.com/manaflow-ai/cmux/issues/74496).
pub const CMUX_MODELS_DEFAULT_MODEL: &str = "particle-ai/particle-1";

/// The Particle catalog exposed by the built-in cmux models harness. Keep this list in the
/// daemon profile as well as the webview's live offer list so ACP accepts every model the picker
/// can start locally, including after a restart before the webview has refreshed its status.
pub const CMUX_MODELS_MODELS: [&str; 4] = [
    "particle-ai/particle-1",
    "deepseek-ai/deepseek-v41-flash-1017",
    "moonshotai/kimi-k3.1-pro",
    "particle-ai/glm-5.3-flash",
];

/// Adds `cmux`: the cmux models endpoint (`byo_endpoint`'s cmux models) built in, so a person
/// signed in to cmux has cmux's own models on this Mac with nothing to add (Austin, 2026-12-08:
/// "particle must also be able to run on cmux as well... also on local"). It is the profile
/// Settings > Agents > Add > Endpoint > cmux models writes: Claude Code (`claude` on PATH, `None`:
/// nothing added) at `<platform>/v1/inference`, each request signed with a short-lived cmux access
/// token through `cmux auth token --inference` (`apiKeyHelper`), so no key or token is in the profile, an env
/// or on disk; a signed-out person's turn is refused with the sign-in fix, and the router admits
/// only a cmux client's token (the install grant). `platform` is the cmux platform the app runs
/// against (`CMUX_PLATFORM_ORIGIN`, which the app sets from its Cloud selection): only one of the
/// three cmux platforms, else nothing is added (a local stack has no such router). A profile
/// named `cmux` still wins, and the config drops this one when the person has a cmux models
/// endpoint of their own (`Config::join_discovered`).
pub fn add_cmux_models(
    found: &mut BTreeMap<String, HarnessProfile>,
    claude: Option<String>,
    cmux_cli: &str,
    platform: Option<String>,
) {
    use crate::byo_endpoint as byo;
    if found.contains_key(CMUX_MODELS_PROFILE) {
        return;
    }
    let Some(claude) = claude else { return };
    let Some(origin) = platform
        .filter(|origin| cmux_cloud_client::backend::Backend::of_platform(origin).is_some())
    else {
        return;
    };
    let models = CMUX_MODELS_MODELS.iter().map(|model| (*model).to_owned()).collect::<Vec<_>>();
    let mut env: BTreeMap<String, String> =
        byo::claude_env(&byo::cmux_models_base(&origin), &models)
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect();
    env.insert(byo::CMUX_HELPER_TTL_ENV.to_owned(), byo::CMUX_HELPER_TTL_MS.to_owned());
    env.insert(byo::OWN_ENDPOINT_KEY.to_owned(), byo::Kind::Anthropic.marker().to_owned());
    let settings = byo::cmux_models_settings(&byo::cmux_models_helper(cmux_cli));
    found.insert(
        CMUX_MODELS_PROFILE.to_owned(),
        HarnessProfile {
            kind: HarnessKind::ClaudeStdio,
            argv: vec![claude, "--settings".into(), settings],
            env,
            description: Some("cmux models, signed in as your cmux account".into()),
            fallback: None,
            family: None,
            models: CMUX_MODELS_MODELS
                .iter()
                .map(|model| super::DeclaredModel::Id((*model).to_owned()))
                .collect(),
            model: Some(CMUX_MODELS_DEFAULT_MODEL.to_owned()),
            effort: None,
            policy: None,
        },
    );
}

/// The profile name of the built-in Cloud v2 bridge harness (cloud-ts/apps/cmux-bridge
/// `HARNESS_ID`). The chat page starts a Cloud pick on it when the catalog lists it
/// (webviews acpmux `cloudV2.ts`), so listing it is what turns Cloud v2 on.
pub const CLOUD_V2_PROFILE: &str = "cloud-v2";

/// The bridge to run: a program, or a `.ts`/`.js` entry run with `bun`.
pub const CLOUD_V2_BRIDGE_ENV: &str = "CMUX_CLOUD_V2_BRIDGE";

/// A token for the control plane, given outright. The bridge inherits it (and
/// `CMUX_CLOUD_V2_URL`) from this daemon's environment; with none it signs in as the cmux account.
pub const CLOUD_V2_TOKEN_ENV: &str = "CMUX_CLOUD_V2_TOKEN";

/// The bridge's program name, beside this binary or on PATH.
pub const CLOUD_V2_BRIDGE_BIN: &str = "cmux-cloud-v2-bridge";

/// The bridge's argv: what [`CLOUD_V2_BRIDGE_ENV`] names (a script runs with `bun`), else
/// `cmux-cloud-v2-bridge` beside this binary, else that name on PATH. None: no bridge here.
pub fn cloud_v2_bridge(
    named: Option<String>,
    beside: Option<std::path::PathBuf>,
    which: &dyn Fn(&str) -> Option<String>,
    is_file: &dyn Fn(&std::path::Path) -> bool,
) -> Option<Vec<String>> {
    if let Some(path) = named {
        let script = [".ts", ".js", ".mjs"].iter().any(|ext| path.ends_with(*ext));
        return if script { Some(vec![which("bun")?, path]) } else { Some(vec![path]) };
    }
    if let Some(beside) = beside.filter(|p| is_file(p)) {
        return Some(vec![beside.to_string_lossy().into_owned()]);
    }
    which(CLOUD_V2_BRIDGE_BIN).map(|bin| vec![bin])
}

/// Adds `cloud-v2`: the Cloud v2 bridge (cloud-ts/apps/cmux-bridge), an ACP harness whose
/// chats run on a Cloud v2 machine. With no token given it signs in as the cmux account, by the
/// path this daemon uses for Cloud v1: `cmux --json auth token` through `cmux_cli`, which the
/// bridge runs itself so a token is never kept in a profile. A profile file named `cloud-v2`
/// (`cmux-cloud-v2 enable`) still wins, and no bridge on this computer offers nothing.
pub fn add_cloud_v2(
    found: &mut BTreeMap<String, HarnessProfile>,
    bridge: Option<Vec<String>>,
    cmux_cli: &str,
    token_given: bool,
) {
    if found.contains_key(CLOUD_V2_PROFILE) {
        return;
    }
    let Some(argv) = bridge else { return };
    // Bun reads BUN_OPTIONS as arguments: a person's value must not reach the bridge.
    let mut env = BTreeMap::from([("BUN_OPTIONS".to_owned(), String::new())]);
    if !token_given {
        let command = serde_json::json!([cmux_cli, "--json", "auth", "token"]);
        env.insert("CMUX_CLOUD_V2_TOKEN_COMMAND".to_owned(), command.to_string());
    }
    found.insert(
        CLOUD_V2_PROFILE.to_owned(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv,
            env,
            description: Some("Chats on cmux Cloud v2 (experimental)".into()),
            fallback: None,
            family: Some(CLOUD_V2_PROFILE.into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
}

/// Whether `argv` is the Cloud v2 bridge that ships beside this binary, and nothing else: the one
/// harness this daemon reads a connection's credential for (`hub/permissions.rs`). A bridge
/// named by [`CLOUD_V2_BRIDGE_ENV`], found on PATH, or set in a profile file is not it.
pub fn bundled_cloud_v2(argv: &[String]) -> bool {
    let beside = self_exe().and_then(|(exe, _)| exe.parent().map(|d| d.join(CLOUD_V2_BRIDGE_BIN)));
    match (argv, beside) {
        ([program], Some(beside)) => program.as_str() == beside.to_string_lossy().as_ref(),
        _ => false,
    }
}

/// Whether PATH discovery adds a harness `head` names (a profile or a family) once its program is
/// installed: `claude`, `codex`, `gemini`... A new session's start reads PATH again only
/// for such a name (`hub/rediscover.rs`); any other name (a typo) keeps its refusal at once.
pub fn discoverable(head: &str) -> bool {
    // Installing Claude Code also makes the built-in endpoint discoverable. The rescan still
    // requires the app's own platform and never overrides an existing profile.
    if head == CMUX_MODELS_PROFILE {
        return true;
    }
    static NAMES: std::sync::OnceLock<std::collections::BTreeSet<String>> =
        std::sync::OnceLock::new();
    NAMES
        .get_or_init(|| {
            // Every program found: what discovery adds on a host that has them all.
            let every = |bin: &str| Some(format!("/{bin}"));
            let found = discover_harnesses_from(None, &every);
            let families: Vec<String> =
                found.iter().map(|(name, p)| super::derive_family(name, p)).collect();
            let ollama = crate::ollama::PROFILE.to_owned();
            families.into_iter().chain(found.into_keys()).chain([ollama]).collect()
        })
        .contains(head)
}

/// Muse Code in a terminal tab, when `muse` itself is the ACP harness.
pub const MUSE_TERMINAL: &str = "muse-terminal";

/// The profile name of the built-in UniiChat harness.
pub const UNIICHAT_PROFILE: &str = "unii";

/// This process's own binary and the prefix that reaches its subcommands
/// (`cmux acp …` when acpmux runs inside cmux): the bundled adapter.
fn self_argv() -> Option<Vec<String>> {
    let this = crate::self_command::SelfCommand::current().ok()?;
    let mut argv = vec![this.exe.to_string_lossy().into_owned()];
    argv.extend(this.args_lossy::<&str>(&[]));
    Some(argv)
}

/// Adds `unii`: a Chief or chat on UniiChat (uniichat.com, or the server
/// `$UNII_URL` names) through the bundled `uniichat-agent` adapter, which
/// speaks UniiChat's own protocol with the sign-in `unii login` keeps. It
/// needs no program on PATH, so it is always offered; a missing sign-in
/// fails the session with the setup steps. A profile file named `unii`
/// (the old `cli-agent` one) still wins.
pub fn add_uniichat(found: &mut BTreeMap<String, HarnessProfile>, self_argv: Option<Vec<String>>) {
    if found.contains_key(UNIICHAT_PROFILE) {
        return;
    }
    let Some(mut argv) = self_argv else { return };
    argv.push("uniichat-agent".into());
    found.insert(
        UNIICHAT_PROFILE.to_owned(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv,
            env: BTreeMap::new(),
            description: Some("UniiChat: one chat that never ends (uniichat.com)".into()),
            fallback: None,
            family: Some("unii".into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
}

/// Adds `ollama` when `available` (Ollama is installed, or the person named a server or a key):
/// this binary's own agent on Ollama's models (`ollama.rs`). A profile file named `ollama` wins.
pub fn add_ollama(
    found: &mut BTreeMap<String, HarnessProfile>,
    self_argv: Option<Vec<String>>,
    available: bool,
) {
    if !available || found.contains_key(crate::ollama::PROFILE) {
        return;
    }
    let Some(mut argv) = self_argv else { return };
    argv.push("ollama-agent".into());
    found.insert(
        crate::ollama::PROFILE.to_owned(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv,
            env: BTreeMap::new(),
            description: Some("Ollama's local and cloud models".into()),
            fallback: None,
            family: Some(crate::ollama::PROFILE.into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
}

/// The profile name of the built-in Chief harness.
pub const CHIEF_PROFILE: &str = "chief";

/// The Chief harness's family: the Chief's own brains refuse it (optchat-chief
/// `harness_gate`), since a Chief turn on it would message that Chief as the person.
pub const CHIEF_FAMILY: &str = "chief";

/// This process's executable, and whether it runs acpmux as `cmux-tui acp …`
/// (a prefix before acpmux's words).
fn self_exe() -> Option<(std::path::PathBuf, bool)> {
    let this = crate::self_command::SelfCommand::current().ok()?;
    Some((this.exe, !this.prefix.is_empty()))
}

/// Adds `chief`: the person's Chief as an agent chat, through `cmux-tui chief acp`
/// (the ACP adapter over the Chief conversation Home shows). The CLI is the
/// multicall binary acpmux is part of: this binary itself when it runs as
/// `cmux-tui acp …`, else the `cmux-tui` beside it (the app bundle links both
/// names to one binary). Never a `cmux` found on PATH, which can be another
/// app's CLI; a standalone acpmux with no `cmux-tui` beside it offers no Chief.
/// A profile file named `chief` wins.
pub fn add_chief(
    found: &mut BTreeMap<String, HarnessProfile>,
    exe: Option<(std::path::PathBuf, bool)>,
    is_file: &dyn Fn(&std::path::Path) -> bool,
) {
    if found.contains_key(CHIEF_PROFILE) {
        return;
    }
    let Some((exe, in_cmux_tui)) = exe else { return };
    let cli = if in_cmux_tui {
        exe
    } else {
        let Some(beside) = exe.parent().map(|dir| dir.join("cmux-tui")) else { return };
        if !is_file(&beside) {
            return;
        }
        beside
    };
    found.insert(
        CHIEF_PROFILE.to_owned(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![cli.to_string_lossy().into_owned(), "chief".into(), "acp".into()],
            env: BTreeMap::new(),
            description: Some("Your Chief: the same chat as Home".into()),
            fallback: None,
            family: Some(CHIEF_FAMILY.into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
}

/// `discover_harnesses` over an `~/.acpx/config.json` text and a PATH lookup.
pub fn discover_harnesses_from(
    acpx: Option<&str>,
    which: &dyn Fn(&str) -> Option<String>,
) -> BTreeMap<String, HarnessProfile> {
    let mut agents = BTreeMap::new();
    if let Some(text) = acpx
        && let Ok(v) = serde_json::from_str::<serde_json::Value>(text)
        && let Some(map) = v.get("agents").and_then(|a| a.as_object())
    {
        for (name, profile) in map {
            if let Some(argv) = profile.get("argv").and_then(|a| a.as_array()) {
                let argv: Vec<String> =
                    argv.iter().filter_map(|s| s.as_str().map(str::to_owned)).collect();
                if !argv.is_empty() {
                    agents.insert(
                        name.clone(),
                        HarnessProfile {
                            kind: HarnessKind::Acp,
                            argv,
                            env: BTreeMap::new(),
                            description: Some("imported from ~/.acpx".into()),
                            fallback: None,
                            family: None,
                            models: vec![],
                            model: None,
                            effort: None,
                            policy: None,
                        },
                    );
                }
            }
        }
    }
    // A `codex` the user imported from ~/.acpx stays theirs, except the retired cmux ACP
    // installer's own adapter (`~/.local/share/cmux-acp/`): it ran another model than the
    // config named and titled every chat on a second model, so the in-process bridge takes
    // `codex` and the adapter stays as `codex-acp` (user 2026-10-20).
    if agents
        .get("codex")
        .is_some_and(|p| p.argv.first().is_some_and(|a| a.contains("/.local/share/cmux-acp/")))
        && let Some(adapter) = agents.remove("codex")
    {
        agents.entry(CODEX_ACP.to_owned()).or_insert(adapter);
    }
    let codex_imported = agents.contains_key("codex");
    for (name, bin) in [
        ("codex", "codex-acp"),
        ("claude", "claude"),
        ("gemini", "gemini"),
        ("opencode", "opencode"),
        ("github-copilot-cli", "copilot"),
        ("opencode-v2", "opencode2"),
        ("deepseek", "dsh"),
        // pi (earendil-works/pi) speaks ACP through the pi-acp adapter,
        // which spawns `pi --mode rpc`: `bun add -g pi-acp`.
        ("pi", "pi-acp"),
        // Claude through the subrouter account pool: `sr claude proxy`.
        // Only when a user names `claude-sr`; never a default or fallback.
        ("claude-sr", "sr"),
        // oh-my-pi (can1357/oh-my-pi), a pi fork with a native ACP server.
        ("omp", "omp"),
        // Prime Agent (PrimeIntellect-ai/prime-agent), a pi fork: `--mode acp`.
        ("prime", "prime-agent"),
        // Grok (xAI's grok CLI) speaks ACP itself: `grok agent stdio`.
        ("grok", "grok"),
        // Cursor's CLI speaks ACP itself: `cursor-agent acp` (newer installs
        // name the launcher `agent`; see cursor_agent_launcher below).
        ("cursor", "cursor-agent"),
        // Hermes Agent (NousResearch/hermes-agent) speaks ACP itself:
        // `hermes acp`. Its provider and model come from ~/.hermes
        // (`hermes model`).
        ("hermes", "hermes"),
        // OpenClaw (openclaw/openclaw): `openclaw acp`, a bridge to its own Gateway. Its bridge
        // refuses per-session MCP servers (`agent_tools::NO_SESSION_MCP_FAMILIES`); a Chief turn
        // reaches it through the Chief's own OpenClaw home (optchat-chief `brain_home.rs`).
        ("openclaw", "openclaw"),
        // Google Antigravity's CLI speaks ACP itself since 1.5: `agy acp`
        // (antigravity.google/docs/ide/extensions/acp). Without `agy`, the
        // ACP Registry's `agy_acp_server.par` still takes `antigravity`.
        ("antigravity", "agy"),
        // Kiro CLI (Amazon's `kiro-cli`) speaks ACP itself: `kiro-cli acp`
        // (kiro.dev/docs/cli/acp/).
        ("kiro", "kiro-cli"),
    ] {
        // An ~/.acpx entry keeps its name, except the reserved Claude names:
        // `claude` and `claude-sr` are acpmux's own Claude Code adapter
        // whenever their binary is on PATH (an ~/.acpx `claude` is usually
        // the claude-acp ACP adapter). Only config.json can rebind them.
        let reserved = matches!(name, "claude" | "claude-sr");
        if agents.contains_key(name) && !reserved {
            continue;
        }
        if let Some(path) = which(bin) {
            // Grok installs a cursor-agent compatibility link. It still answers
            // ACP as Grok (grok.com), not as Cursor (cursor_login).
            if name == "cursor"
                && std::fs::canonicalize(&path).ok().is_some_and(|target| {
                    target
                        .file_name()
                        .and_then(|name| name.to_str())
                        .is_some_and(|name| name == "agent-host" || name.starts_with("agent-host-"))
                })
            {
                continue;
            }
            if reserved && agents.contains_key(name) {
                tracing::info!(
                    agent = name,
                    "acpmux's own Claude Code adapter replaces the ~/.acpx entry"
                );
            }
            let (kind, argv) = match bin {
                "claude" => (HarnessKind::ClaudeStdio, vec![path]),
                "sr" => (HarnessKind::ClaudeStdio, vec![path, "claude".into(), "proxy".into()]),
                "copilot" => (HarnessKind::Acp, vec![path, "--acp".into()]),
                "omp" => (HarnessKind::Acp, vec![path, "acp".into()]),
                "prime-agent" => (HarnessKind::Acp, vec![path, "--mode".into(), "acp".into()]),
                "grok" => (HarnessKind::Acp, vec![path, "agent".into(), "stdio".into()]),
                "cursor-agent" | "hermes" | "agy" | "openclaw" | "kiro-cli" => {
                    (HarnessKind::Acp, vec![path, "acp".into()])
                }
                "gemini" => (HarnessKind::Acp, vec![path, "--experimental-acp".into()]),
                "opencode" | "opencode2" => (HarnessKind::Acp, vec![path, "acp".into()]),
                "dsh" => (HarnessKind::Acp, vec![path, "--profile".into(), "acp".into()]),
                _ => (HarnessKind::Acp, vec![path]),
            };
            agents.insert(
                name.to_owned(),
                HarnessProfile {
                    kind,
                    argv,
                    env: BTreeMap::new(),
                    description: Some(if bin == "sr" {
                        "Claude through the subrouter account pool".into()
                    } else {
                        "found on PATH".into()
                    }),
                    fallback: None,
                    family: if matches!(bin, "dsh" | "opencode2" | "openclaw") {
                        Some(name.into())
                    } else {
                        None
                    },
                    models: vec![],
                    model: None,
                    effort: None,
                    policy: None,
                },
            );
        }
    }
    // Each uses OpenCode's ACP transport with a distinct provider and model namespace.
    if let Some(opencode) = agents.get("opencode").cloned() {
        for (id, model) in [
            ("github-copilot", "github-copilot/gpt-5-mini"),
            ("openrouter", "openrouter/openai/gpt-5.4-mini"),
        ] {
            agents.entry(id.to_owned()).or_insert_with(|| HarnessProfile {
                family: Some(id.to_owned()),
                model: Some(model.to_owned()),
                ..opencode.clone()
            });
        }
    }
    // Cursor's installer links `~/.local/bin/agent` into its install
    // (`.../cursor-agent/versions/<v>/cursor-agent`). `agent` is too common a
    // name to trust by itself: only a launcher that resolves there counts.
    if !agents.contains_key("cursor")
        && let Some(path) = which("agent").filter(|p| cursor_agent_launcher(p))
    {
        agents.insert(
            "cursor".to_owned(),
            HarnessProfile {
                kind: HarnessKind::Acp,
                argv: vec![path, "acp".into()],
                env: BTreeMap::new(),
                description: Some("found on PATH".into()),
                fallback: None,
                family: None,
                models: vec![],
                model: None,
                effort: None,
                policy: None,
            },
        );
    }
    // Muse Code 1.4+ speaks ACP natively (`muse acp`). Prefer that command so
    // an ordinary Muse install works in agent chats without a separately
    // installed adapter. Keep the older cmux-muse-acp bridge as a fallback for
    // older Muse releases, and retain a terminal profile for every install.
    if let Some(muse) = which("muse") {
        let terminal = HarnessProfile {
            kind: HarnessKind::Terminal,
            argv: vec![muse.clone()],
            env: BTreeMap::new(),
            description: Some("Muse Code, found on PATH; runs in a terminal tab".into()),
            fallback: None,
            family: Some("muse".into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        };
        if !agents.contains_key("muse") {
            agents.insert(
                "muse".to_owned(),
                HarnessProfile {
                    kind: HarnessKind::Acp,
                    argv: vec![muse.clone(), "acp".into()],
                    env: BTreeMap::from([("MUSE_EXPERIMENTAL_ACP".to_owned(), "1".to_owned())]),
                    description: Some("Muse Code through its native ACP server".into()),
                    ..terminal.clone()
                },
            );
        }
        // Native ACP and the legacy adapter both leave a terminal fallback.
        if agents.get("muse").is_some_and(|p| p.kind == HarnessKind::Acp) {
            agents.entry(MUSE_TERMINAL.to_owned()).or_insert(terminal);
        }
    }
    // Codex through `codex app-server`, bridged in process (cmux-codex-acp,
    // `codex_app_server.rs`), is `codex` whenever codex is installed; an ACP
    // adapter on PATH stays as `codex-acp`. A profile's (or the family's)
    // CODEX_PATH picks the codex binary it runs (`agent.rs`), and a `prefer`
    // list still picks among the family's profiles. Without an adapter on
    // PATH no npx adapter package is offered: it reads the account through
    // codex's `account/read`, which a ChatGPT login behind a routing proxy
    // (subrouter) fails, so its chats never started; the bridge does not.
    if !codex_imported
        && let Some(codex) = which("codex").or_else(|| {
            crate::managed_codex::configured_path().map(|p| p.to_string_lossy().into_owned())
        })
    {
        if let Some(adapter) = agents.remove("codex") {
            agents.entry(CODEX_ACP.to_owned()).or_insert(adapter);
        }
        let bridge = |description: &str| HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![codex.clone(), "app-server".into()],
            env: BTreeMap::new(),
            description: Some(description.into()),
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        };
        // Names the bridge stands in for, so sessions, presets and model picks
        // that recorded them run it: its name before it became `codex`, and
        // `codex-acp` when no adapter is on PATH.
        let alias = "Codex through codex app-server, in process (same as codex)";
        agents.entry(CODEX_APP_SERVER.to_owned()).or_insert_with(|| bridge(alias));
        agents.entry(CODEX_ACP.to_owned()).or_insert_with(|| bridge(alias));
        agents.insert("codex".to_owned(), bridge("Codex through codex app-server, in process"));
    }
    add_codex_sr2(&mut agents, which);
    agents
}

/// The profile name of Codex through the sr2 gateway: `sr2 codex app-server`.
pub const CODEX_SR2: &str = "codex-sr2";

/// Adds `codex-sr2` when `sr2` is on PATH and `codex` is here: the same in-process bridge
/// as `codex`, launched by sr2's CLI (`codex_app_server::is_launcher`), which picks the codex
/// binary and the gateway route itself, so no route is kept in a profile or in the person's
/// own `~/.codex/config.toml`. It joins the `codex` family but is never its default: without
/// `acpmux defaults codex prefer=codex-sr2,codex`, `-m codex` still runs the plain bridge
/// (`Config::resolve_harness`), so a stock Codex setup stays stock. A profile file of that
/// name wins.
fn add_codex_sr2(
    agents: &mut BTreeMap<String, HarnessProfile>,
    which: &dyn Fn(&str) -> Option<String>,
) {
    if agents.contains_key(CODEX_SR2) || !agents.contains_key("codex") {
        return;
    }
    let Some(sr2) = which("sr2") else { return };
    agents.insert(
        CODEX_SR2.to_owned(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![sr2, "codex".into(), "app-server".into()],
            env: BTreeMap::new(),
            description: Some("Codex through the sr2 gateway (sr2 codex app-server)".into()),
            fallback: None,
            family: Some("codex".into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
}

/// The harness name of the Codex ACP adapter once `codex` is the bridge.
pub const CODEX_ACP: &str = "codex-acp";

/// The bridge's name before the flip (kept for what recorded it).
pub const CODEX_APP_SERVER: &str = "codex-app-server";

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_uniichat_tests.rs"]
mod uniichat_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_chief_tests.rs"]
mod chief_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_cloud_v2_tests.rs"]
mod cloud_v2_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_cmux_models_tests.rs"]
mod cmux_models_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_acpx_codex_tests.rs"]
mod acpx_codex_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_muse_tests.rs"]
mod muse_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_hermes_tests.rs"]
mod hermes_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_antigravity_tests.rs"]
mod antigravity_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_ollama_tests.rs"]
mod ollama_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_kiro_tests.rs"]
mod kiro_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_discoverable_tests.rs"]
mod discoverable_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "discover_pi_tests.rs"]
mod pi_tests;
