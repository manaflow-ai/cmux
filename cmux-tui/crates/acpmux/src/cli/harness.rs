//! `cmux harness …` (also `acpmux harness …`): add, list, check and reload
//! harness profile files (BRING-YOUR-OWN-HARNESS H2). The commands work
//! without a running daemon; `add` and `reload` tell a running one to read
//! the files again.
//!
//! `doctor` starts the harness in a fresh private temp folder, runs the ACP
//! handshake (`initialize`, `session/new`) and one prompt, and prints each
//! step with an exact fix. An id the catalog lacks may be a folder profile
//! (`--folder DIR` or the current folder, or their nearest parent): an
//! enabled one starts with its folder as the working folder, because its
//! relative arguments and PATH entries (and the bytes `enable` hashed) are
//! relative to that folder and a session may use it only inside it; one that
//! is not enabled fails with the exact next step. It never prints an env value: every resolved env
//! value is masked in all output, harness stderr included.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Result, anyhow, bail};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

use crate::byo_endpoint;
use crate::cli::command::{CodexRuntimeCmd, HarnessCmd, SecretCmd};
use crate::config::folder_profiles;
use crate::config::profiles::{self, ProfileSources, Severity};
use crate::config::{Config, HarnessKind, HarnessProfile, ProfileSource};
use crate::stderr::clean_stderr_lines;
use cmux_json::JsonSet as _;

mod claude_turn;
mod program;
pub(crate) mod wire;
use wire::{TempFolder, Wire};

/// Example profiles shipped with acpmux, by id (`harness add --example`).
pub const EXAMPLES: &[(&str, &str)] = &[
    ("claude", include_str!("../../harnesses/claude.toml")),
    ("codex", include_str!("../../harnesses/codex.toml")),
    ("opencode", include_str!("../../harnesses/opencode.toml")),
    ("cursor", include_str!("../../harnesses/cursor.toml")),
    ("pi", include_str!("../../harnesses/pi.toml")),
    ("gemini", include_str!("../../harnesses/gemini.toml")),
    ("antigravity", include_str!("../../harnesses/antigravity.toml")),
    ("aider", include_str!("../../harnesses/aider.toml")),
    ("muse", include_str!("../../harnesses/muse.toml")),
    ("muse-terminal", include_str!("../../harnesses/muse-terminal.toml")),
    ("unii", include_str!("../../harnesses/unii.toml")),
    ("hermes", include_str!("../../harnesses/hermes.toml")),
    ("openclaw", include_str!("../../harnesses/openclaw.toml")),
];

/// The guide an agent follows to integrate a harness (`cmux harness guide`).
pub const GUIDE: &str = include_str!("../../skills/integrate-harness/SKILL.md");

/// The prompt doctor sends.
pub const DOCTOR_PROMPT: &str = "Reply with the single word OK.";

/// An example by id or by its longer name (`claude-code`, `gemini-cli`).
pub fn example(name: &str) -> Option<&'static str> {
    let id = match name {
        "claude-code" => "claude",
        "gemini-cli" => "gemini",
        "agy" | "antigravity-cli" => "antigravity",
        "muse-code" => "muse",
        "hermes-agent" => "hermes",
        "cursor-agent" | "cursor-cli" => "cursor",
        "aider-terminal" | "terminal" => "aider",
        other => other,
    };
    EXAMPLES.iter().find(|(e, _)| *e == id).map(|(_, text)| *text)
}

pub async fn run(cmd: HarnessCmd, json_out: bool) -> Result<()> {
    match cmd {
        HarnessCmd::Install { id } => {
            let installed = crate::harness_install::install(&id, |step, state, detail| {
                if json_out {
                    println!("{}", json!({"step": step, "state": state, "detail": detail}));
                } else {
                    println!("{step}: {state} {detail}");
                }
            })
            .await?;
            // A running daemon finds the new CLI without a restart, as after `codex-runtime install`.
            let value = with_daemon_reloaded(installed, reload_daemon().await);
            println!(
                "{}",
                if json_out { value.to_string() } else { serde_json::to_string_pretty(&value)? }
            );
            Ok(())
        }
        HarnessCmd::CodexRuntime { action } => {
            let value = match action {
                // A running daemon read its harness profiles before the runtime existed: it
                // reads them again, so the managed Codex is offered without a restart.
                CodexRuntimeCmd::Install => {
                    let installed = crate::managed_codex::install().await?;
                    with_daemon_reloaded(installed, reload_daemon().await)
                }
                CodexRuntimeCmd::Status => crate::managed_codex::status(),
            };
            println!("{}", serde_json::to_string_pretty(&value)?);
            Ok(())
        }
        HarnessCmd::Route { id } => {
            println!("{}", crate::joined_model_plane::route_word(&id));
            Ok(())
        }
        HarnessCmd::List { folder: None } => list(json_out),
        HarnessCmd::List { folder: Some(dir) } => super::harness_folder::list(&dir, json_out),
        HarnessCmd::Enable { id, folder, yes } => {
            super::harness_folder::enable_cmd(&id, &folder, yes, json_out)
        }
        HarnessCmd::Disable { id, folder } => super::harness_folder::disable_cmd(&id, &folder),
        HarnessCmd::Run { tab: true, .. } => {
            bail!("--tab opens a cmux tab: run `cmux harness run ID --tab`")
        }
        HarnessCmd::Run { id, cwd, model, tab: false } => {
            super::harness_run::run_cmd(&id, cwd, model)
        }
        HarnessCmd::Secret(SecretCmd::Set { id, key }) => {
            super::harness_secret::set_cmd(&id, &key).await
        }
        HarnessCmd::Login { id, method, list, status } => {
            super::harness_login::run_cmd(&id, method, list, status, json_out).await
        }
        HarnessCmd::Registry { refresh } => {
            super::harness_registry::list_cmd(refresh, json_out).await
        }
        HarnessCmd::Add { id: Some(id), registry: true, force, icon, args, env, home, .. } => {
            if !args.is_empty() || !env.is_empty() || home.is_some() {
                bail!("--arg, --env and --home go with --command or --example, not --registry");
            }
            check_icon_arg(icon.as_deref())?;
            super::harness_registry::add_cmd(&id, force, json_out).await?;
            if let Some(icon) = icon {
                let id = crate::registry::harness_id(&id).unwrap_or(id);
                set_icon_quiet(&id, &icon)?;
                reload_daemon().await;
            }
            Ok(())
        }
        HarnessCmd::Icon { id, value, clear } => icon_cmd(&id, value, clear, json_out).await,
        HarnessCmd::Add { registry: true, .. } => {
            bail!(
                "give the registry agent id: `cmux harness add <id> --registry` (see `cmux harness registry`)"
            )
        }
        HarnessCmd::Add {
            id,
            command,
            protocol,
            example,
            force,
            registry: false,
            base_url,
            model,
            keychain_item,
            key,
            name,
            icon,
            args,
            env,
            home,
        } if example.as_deref().is_some_and(|e| byo_endpoint::Kind::from_example(e).is_some())
            || base_url.is_some()
            || !model.is_empty()
            || keychain_item.is_some()
            || key
            || name.is_some() =>
        {
            if !args.is_empty() || !env.is_empty() || home.is_some() {
                bail!(
                    "--arg, --env and --home go with --command or an agent --example; an endpoint \
                     profile sets its own env"
                );
            }
            let p = crate::harness_admin::AddParams {
                id,
                display_name: name,
                command,
                protocol: (protocol != "acp").then_some(protocol),
                example,
                base_url,
                models: model,
                keychain_item,
                replace: force,
                ..Default::default()
            };
            check_icon_arg(icon.as_deref())?;
            add_endpoint_cmd(&p, key, icon.as_deref(), json_out).await
        }
        HarnessCmd::Add {
            id,
            command,
            protocol,
            example,
            force,
            registry: false,
            icon,
            args,
            env,
            home,
            ..
        } => {
            check_icon_arg(icon.as_deref())?;
            let sources = ProfileSources::current();
            let launch = LaunchEdits { args, env: parse_env_args(&env)?, home };
            let req = AddRequest { id, command, protocol, example, force, launch };
            let added = add(&req, &sources)?;
            if let Some(icon) = &icon {
                set_icon_quiet(&added.id, icon)?;
            }
            let reloaded = reload_daemon().await;
            if json_out {
                println!(
                    "{}",
                    json!({"id": added.id, "path": added.path, "diagnostics": added.diagnostics,
                        "daemonReloaded": reloaded})
                );
            } else {
                println!("wrote {}", added.path.display());
                for d in &added.diagnostics {
                    print_diagnostic(d);
                }
                println!("next: edit the file, then run `cmux harness doctor {}`", added.id);
            }
            Ok(())
        }
        HarnessCmd::Doctor { id, folder, no_prompt, timeout } => {
            let cfg = Config::load()?;
            let here = std::env::current_dir()?;
            let opts = DoctorOptions {
                folder: Some(folder.map(|f| here.join(f)).unwrap_or(here)),
                prompt: !no_prompt,
                timeout: Duration::from_secs(timeout.max(5)),
                lookup_env: Box::new(|var| std::env::var(var).ok()),
                lookup_keychain: Box::new(profiles::keychain_lookup),
                extra_env: BTreeMap::new(),
            };
            let report = doctor(&cfg, &id, &opts).await;
            if json_out {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{}", report.text());
            }
            let failed = report.steps.iter().filter(|s| s.status == StepStatus::Fail).count();
            if failed > 0 {
                bail!("doctor: {failed} step(s) failed for {id}");
            }
            Ok(())
        }
        HarnessCmd::Guide => {
            print!("{GUIDE}");
            Ok(())
        }
        HarnessCmd::Remove { id, forget_key } => {
            let cfg = Config::load()?;
            let forget: &dyn Fn(&_) -> _ = &super::harness_secret::run_delete;
            let removed = crate::harness_admin::remove(
                &id,
                &cfg,
                &ProfileSources::current(),
                &crate::config::home(),
                forget_key.then_some(forget),
            )?;
            let reloaded = reload_daemon().await;
            if json_out {
                let answer = json!({
                    "id": removed.id,
                    "backup": removed.backup,
                    "daemonReloaded": reloaded,
                    "keyError": removed.key_error,
                });
                println!("{answer}");
            } else if removed.key_error.is_none() {
                println!("removed {id}; undo with `cmux harness restore {}`", removed.backup);
            }
            // The profile is gone but its key is not: say so and fail, never claim success.
            if let Some(warning) = removed.key_warning() {
                bail!("{warning}; undo with `cmux harness restore {}`", removed.backup);
            }
            Ok(())
        }
        HarnessCmd::Restore { backup } => {
            let restored = crate::harness_admin::restore(
                &backup,
                &ProfileSources::current(),
                &crate::config::home(),
            )?;
            let reloaded = reload_daemon().await;
            if json_out {
                println!(
                    "{}",
                    json!({"id": restored.id, "path": restored.path, "daemonReloaded": reloaded})
                );
            } else {
                println!("restored {} to {}", restored.id, restored.path.display());
            }
            Ok(())
        }
        HarnessCmd::Reload => {
            let daemon_reloaded = reload_daemon().await;
            if json_out {
                println!("{}", json!({"daemonReloaded": daemon_reloaded}));
            } else if daemon_reloaded {
                println!("the daemon read the harness profiles again");
            } else {
                println!("no daemon is running; it reads the profiles when it starts");
            }
            Ok(())
        }
    }
}

/// `cmux harness add ID --example anthropic-endpoint|openai-endpoint …`:
/// the daemon's own add (`harness_admin`), then the next steps.
async fn add_endpoint_cmd(
    p: &crate::harness_admin::AddParams,
    with_key: bool,
    icon: Option<&str>,
    json_out: bool,
) -> Result<()> {
    let Some(kind) = p.example.as_deref().and_then(byo_endpoint::Kind::from_example) else {
        bail!(
            "--base-url, --model, --keychain-item, --key and --name go with --example anthropic-endpoint or openai-endpoint"
        );
    };
    // `--key`: read before anything else (the models read uses it), never from argv. It goes to
    // the daemon's one locked add path, which stores it in an item of this profile only.
    let value = if with_key {
        Some(crate::cli::harness_secret::read_value(kind.secret_key())?)
    } else {
        None
    };
    let mut p = p.clone();
    let sources = ProfileSources::current();
    crate::harness_admin::resolve_cmux_models(
        &mut p,
        value.is_some(),
        crate::agent_tools::cmux_cli(),
        |cmux| async move { crate::hosted_mcp::signed_in_platform(cmux.as_os_str()).await },
    )
    .await
    .map_err(|e| anyhow!("{e}"))?;
    crate::harness_admin::fetch_endpoint_models(
        &mut p,
        value.as_ref().map(|v| v.as_str()),
        &sources,
        profiles::keychain_lookup,
    )
    .await
    .map_err(|e| anyhow!("{e}"))?;
    let p = &p;
    // Without `--key` or `--keychain-item` the profile names no item, so a keyless endpoint never
    // fails on one. An id another source has (a built-in, managed or cmux.json harness) is
    // refused, as the daemon does.
    let cfg = Config::load()?;
    let taken = crate::harness_admin::taken_elsewhere(&cfg, &sources);
    let added = crate::harness_admin::add_endpoint_keyed(
        p,
        &sources,
        &crate::harness_admin::EndpointKey {
            taken: &taken,
            // Stores the key (`--key`); deletes a new item whose publish failed, and the item of
            // the profile a replace no longer names.
            store: &|cmd| {
                if cmd.stdin.is_empty() {
                    crate::cli::harness_secret::run_delete(cmd)
                } else {
                    crate::cli::harness_secret::run_store(cmd)
                }
            },
            value: value.as_ref().map(|v| v.as_str()),
        },
    )
    .map_err(|e| anyhow!("{e}"))?;
    drop(value);
    if let Some(icon) = icon {
        set_icon_quiet(&added.id, icon)?;
    }
    let reloaded = reload_daemon().await;
    if json_out {
        println!(
            "{}",
            json!({"id": added.id, "path": added.path, "diagnostics": added.diagnostics,
                "secret": added.secret, "daemonReloaded": reloaded})
        );
        return Ok(());
    }
    println!("wrote {}", added.path.display());
    for d in &added.diagnostics {
        println!("warning: {d}");
    }
    if let Some(slot) = &added.secret {
        let id = &added.id;
        if p.keychain_item.is_some() {
            println!("the key is read from your Keychain item {}", slot.keychain_item);
        } else if with_key {
            println!(
                "stored the key in the Keychain item {}, for this endpoint only",
                slot.keychain_item
            );
        } else {
            println!(
                "no key: if {id} needs one ({}), add it again with --key --force (the key is read hidden, or from stdin)",
                slot.key
            );
        }
    }
    println!("then check it with one real turn: `cmux harness doctor {}`", added.id);
    Ok(())
}

/// `cmux harness add --help`'s closing text, in the locale's language
/// (LC_ALL, LC_MESSAGES, LANG; English unless it starts with `ja`).
pub fn add_help() -> &'static str {
    let locale = ["LC_ALL", "LC_MESSAGES", "LANG"]
        .iter()
        .find_map(|k| std::env::var(k).ok().filter(|v| !v.is_empty()))
        .unwrap_or_default();
    if locale.to_ascii_lowercase().starts_with("ja") { ADD_HELP_JA } else { ADD_HELP_EN }
}

const ADD_HELP_EN: &str = "\
Your own model endpoint:
  cmux harness add acme --example anthropic-endpoint --base-url https://llm.example.com \\
      --model acme-large [--key | --keychain-item ITEM] [--name \"Acme\"]
      Claude Code (acpmux's own adapter) on an Anthropic Messages API endpoint:
      ANTHROPIC_BASE_URL, ANTHROPIC_MODEL, and ANTHROPIC_AUTH_TOKEN from the Keychain.
  cmux harness add local --example openai-endpoint --base-url http://127.0.0.1:11434/v1 \\
      --model my-model,my-coder [--key | --keychain-item ITEM]
      OpenCode (`opencode acp`) on an OpenAI Chat Completions endpoint (provider byo).
  Several models: repeat --model or separate ids with commas; the first is the default (and
  Claude Code's Opus slot; the second its Sonnet slot, the third its Haiku slot). --model '*'
  adds every model the endpoint lists at <base URL>/models.
  The base URL is https (plain http only to localhost or 127.0.0.1). The key never goes on the
  command line or into the profile: pass --key (it is read hidden, or from stdin, and stored in
  the Keychain for this endpoint only; a new key: add again with --key --force), or name a
  Keychain item of your own that holds it with --keychain-item. Then `cmux harness doctor ID` sends one real prompt and names the fix:
  the key, the base URL or the model.";

const ADD_HELP_JA: &str = "\
自分のモデルエンドポイント:
  cmux harness add acme --example anthropic-endpoint --base-url https://llm.example.com \\
      --model acme-large [--key | --keychain-item ITEM] [--name \"Acme\"]
      Anthropic Messages API 互換のエンドポイントで Claude Code (acpmux のアダプター) を使います:
      ANTHROPIC_BASE_URL、ANTHROPIC_MODEL、キーチェーンから ANTHROPIC_AUTH_TOKEN。
  cmux harness add local --example openai-endpoint --base-url http://127.0.0.1:11434/v1 \\
      --model my-model,my-coder [--key | --keychain-item ITEM]
      OpenAI Chat Completions 互換のエンドポイントで OpenCode (`opencode acp`、プロバイダー byo) を使います。
  複数のモデル: --model を繰り返すか、カンマで区切ります。最初のものが既定です (Claude Code の
  Opus 枠。2 番目は Sonnet 枠、3 番目は Haiku 枠)。--model '*' はエンドポイントの
  <ベース URL>/models にあるすべてのモデルを加えます。
  ベース URL は https です (http は localhost と 127.0.0.1 だけ)。キーはコマンドラインにも
  プロファイルにも書きません: --key を付けると (非表示の入力か標準入力から読み) このエンドポイント
  専用にキーチェーンへ保存します (新しいキーは --key --force で追加し直します)。または
  --keychain-item で自分のキーチェーン項目を指定します。
  そのあと `cmux harness doctor ID` が実際のプロンプトを 1 回送り、直す点 (キー、ベース URL、
  モデル) を示します。";

/// `--icon`'s value is one an icon takes, checked before anything is written.
fn check_icon_arg(icon: Option<&str>) -> Result<()> {
    if let Some(icon) = icon {
        crate::config::harness_icon::IconValue::parse(icon).map_err(|e| anyhow!("--icon: {e}"))?;
    }
    Ok(())
}

/// Sets `id`'s icon in its user profile (`harness_icon_set`).
fn set_icon_quiet(id: &str, icon: &str) -> Result<crate::harness_icon_set::IconSet> {
    crate::harness_icon_set::set_icon(
        id,
        crate::harness_icon_set::IconChange::Value(icon.to_owned()),
        &ProfileSources::current(),
    )
    .map_err(|e| anyhow!("{e}"))
}

/// `cmux harness icon ID [VALUE | --clear]`.
async fn icon_cmd(id: &str, value: Option<String>, clear: bool, json_out: bool) -> Result<()> {
    use crate::harness_icon_set::{IconChange, set_icon};
    let change = match (value, clear) {
        (_, true) => Some(IconChange::Clear),
        (Some(v), false) => Some(IconChange::Value(v)),
        (None, false) => None,
    };
    if let Some(change) = change {
        let set = set_icon(id, change, &ProfileSources::current()).map_err(|e| anyhow!("{e}"))?;
        let reloaded = reload_daemon().await;
        if json_out {
            println!(
                "{}",
                json!({"id": set.id, "path": set.path, "icon": set.icon, "daemonReloaded": reloaded})
            );
        } else {
            match &set.icon {
                Some(icon) => println!("{id}: icon = {icon} ({})", set.path.display()),
                None => println!("{id}: icon removed; cmux picks it ({})", set.path.display()),
            }
        }
        return Ok(());
    }
    let cfg = Config::load()?;
    let profile = cfg.profile(id).ok_or_else(|| anyhow!("unknown harness {id:?}"))?;
    let meta = cfg.profile_meta.get(id);
    let spec = crate::config::harness_icon::resolve(
        id,
        meta.and_then(|m| m.display_name.as_deref()),
        profile,
        &crate::config::derive_family(id, profile),
        meta.map(|m| &m.loaded_icon),
    );
    let mut v = serde_json::to_value(&spec)?;
    if let Some(o) = v.as_object_mut() {
        // An image's bytes are no use in a terminal: its file instead.
        if o.remove("data").is_some()
            && let Some(file) = meta.and_then(|m| m.icon.clone())
        {
            o.insert("file".into(), json!(file));
        }
    }
    if json_out {
        println!("{v}");
    } else {
        let what = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        let why = match what("source").as_str() {
            "profile" => "set in the profile".to_owned(),
            "id" => "from the harness id".into(),
            "command" => "from the program it runs".into(),
            "family" => "from its family".into(),
            _ => "nothing names an agent".into(),
        };
        let shown = match what("kind").as_str() {
            "brand" => format!("the {} mark", what("brand")),
            "emoji" => what("text"),
            "symbol" | "glyph" => format!("the {} symbol", what("name")),
            "image" => format!("the image {}", what("file")),
            _ => format!("the monogram {} (hue {})", what("text"), v["hue"]),
        };
        println!("{id}: {shown}, {why}");
        println!(
            "set it with `cmux harness icon {id} VALUE` (an emoji, an SF Symbol name, an agent mark or an .svg/.png file)"
        );
    }
    Ok(())
}

/// An install's result with whether a running daemon reloaded after it.
fn with_daemon_reloaded(mut installed: serde_json::Value, reloaded: bool) -> serde_json::Value {
    if let Some(fields) = installed.as_object_mut() {
        fields.insert("daemonReloaded".to_owned(), json!(reloaded));
    }
    installed
}

/// Ask a running daemon to reload its catalog; false when none runs.
pub(crate) async fn reload_daemon() -> bool {
    match crate::daemon::connect(false).await {
        Ok(client) => {
            client.request(crate::rpc::method::MUX_RELOAD_CONFIG, json!({})).await.is_ok()
        }
        Err(_) => false,
    }
}

// ------------------------------------------------------------------ list

fn list(json_out: bool) -> Result<()> {
    let cfg = Config::load()?;
    let rows = list_rows(&cfg);
    if json_out {
        println!(
            "{}",
            serde_json::to_string_pretty(
                &json!({"harnesses": rows, "diagnostics": cfg.profile_diagnostics})
            )?
        );
        return Ok(());
    }
    for r in &rows {
        println!("{:<16} {:<12} {:<14} {}", r.id, r.kind, r.source, r.name);
        if let Some(path) = &r.path {
            println!("{:<16} {path}", "");
        }
    }
    for d in &cfg.profile_diagnostics {
        print_diagnostic(d);
    }
    if rows.is_empty() {
        println!("no harnesses. Add one with `cmux harness add`.");
    }
    Ok(())
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ListRow {
    pub id: String,
    pub name: String,
    pub kind: String,
    /// managed, user-file, cmux-json, acpmux-config or discovered.
    pub source: String,
    pub path: Option<String>,
    /// Its chats call no model (`Config::runs_no_model`): they spend nothing. Always written, so a
    /// reader tells a daemon that knows the field (the key is there) from one that does not.
    pub no_model: bool,
}

pub fn list_rows(cfg: &Config) -> Vec<ListRow> {
    cfg.harnesses
        .iter()
        .map(|(id, p)| {
            let meta = cfg.profile_meta.get(id);
            let source = match meta.map(|m| m.source) {
                Some(ProfileSource::Managed) => "managed",
                Some(ProfileSource::UserFile) => "user-file",
                Some(ProfileSource::CmuxJson) => "cmux-json",
                None if cfg.discovered.contains(id) => "discovered",
                None => "acpmux-config",
            };
            ListRow {
                id: id.clone(),
                name: meta
                    .and_then(|m| m.display_name.clone())
                    .unwrap_or_else(|| p.description.clone().unwrap_or_default()),
                kind: kind_name(p.kind).into(),
                source: source.into(),
                path: meta.map(|m| m.source_path.clone()),
                no_model: cfg.runs_no_model(id),
            }
        })
        .collect()
}

fn kind_name(kind: HarnessKind) -> &'static str {
    match kind {
        HarnessKind::Acp => "acp",
        HarnessKind::ClaudeStdio => "claude-stdio",
        HarnessKind::Terminal => "terminal",
    }
}

fn print_diagnostic(d: &profiles::Diagnostic) {
    let level = match d.severity {
        Severity::Error => "error",
        Severity::Warning => "warning",
    };
    println!("{level}: {}: {}", d.path, d.message);
    if let Some(fix) = &d.fix {
        println!("  fix: {fix}");
    }
}

// ------------------------------------------------------------------- add

pub struct AddRequest {
    pub id: Option<String>,
    pub command: Option<String>,
    pub protocol: String,
    pub example: Option<String>,
    pub force: bool,
    /// Args, env and home written into the profile (`--arg`, `--env`, `--home`).
    pub launch: LaunchEdits,
}

/// What `cmux harness add --arg/--env/--home` adds to the profile it writes.
#[derive(Default)]
pub struct LaunchEdits {
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub home: Option<String>,
}

impl LaunchEdits {
    fn is_empty(&self) -> bool {
        self.args.is_empty() && self.env.is_empty() && self.home.is_none()
    }
}

/// `--env KEY=VALUE` values, checked: a valid name, and never a literal under a secret-looking
/// one (that goes in the Keychain: `cmux harness secret set`).
pub fn parse_env_args(values: &[String]) -> Result<Vec<(String, String)>> {
    values
        .iter()
        .map(|item| {
            let (key, value) =
                item.split_once('=').ok_or_else(|| anyhow!("--env {item:?}: write KEY=VALUE"))?;
            let key = key.trim();
            if !profiles::valid_env_key(key) {
                bail!("--env {key:?} is not a valid variable name");
            }
            if profiles::secret_looking(key) && !value.is_empty() {
                bail!(
                    "--env {key}: a secret never goes on the command line; add the profile, then \
                     `cmux harness secret set ID {key}` stores it in the Keychain"
                );
            }
            Ok((key.to_owned(), value.to_owned()))
        })
        .collect()
}

/// `text` (a profile) with `command` (when given) as its program and `launch` added: args
/// after its own, env entries over its own, and the home folder as the agent's own variable.
/// Comments and order stay (`toml_edit`).
fn with_launch(text: &str, command: Option<&str>, launch: &LaunchEdits) -> Result<String> {
    if command.is_none() && launch.is_empty() {
        return Ok(text.to_owned());
    }
    let mut doc: toml_edit::DocumentMut =
        text.parse().map_err(|e| anyhow!("the profile does not parse: {e}"))?;
    if let Some(command) = command {
        doc.insert("command", toml_edit::value(command));
    }
    if !launch.args.is_empty() {
        let mut args =
            doc.get("args").and_then(toml_edit::Item::as_array).cloned().unwrap_or_default();
        for a in &launch.args {
            args.push(a.as_str());
        }
        doc.insert("args", toml_edit::value(args));
    }
    let mut env = launch.env.clone();
    if let Some(home) = &launch.home {
        let program = doc.get("command").and_then(toml_edit::Item::as_str).unwrap_or("");
        let protocol = doc.get("protocol").and_then(toml_edit::Item::as_str).unwrap_or("acp");
        let stem = Path::new(program).file_stem().and_then(|s| s.to_str()).unwrap_or("");
        let provider = if protocol == "claude-stdio" || stem == "claude" {
            crate::provider_settings::Provider::Claude
        } else if stem.contains("codex") {
            crate::provider_settings::Provider::Codex
        } else {
            bail!(
                "--home knows Claude Code (CLAUDE_CONFIG_DIR) and Codex (CODEX_HOME); for \
                 {program:?} name its own variable: --env ITS_HOME_VAR={home}"
            );
        };
        env.push((provider.home_env().to_owned(), home.clone()));
    }
    if !env.is_empty() {
        if !doc.contains_table("env") {
            doc.insert("env", toml_edit::table());
        }
        let table = doc
            .get_mut("env")
            .and_then(toml_edit::Item::as_table_mut)
            .ok_or_else(|| anyhow!("env is not a table"))?;
        for (k, v) in env {
            table.insert(&k, toml_edit::value(v));
        }
    }
    Ok(doc.to_string())
}

pub struct Added {
    pub id: String,
    pub path: PathBuf,
    pub diagnostics: Vec<profiles::Diagnostic>,
}

/// Write a new profile file into the user's harness folder and check it.
pub fn add(req: &AddRequest, sources: &ProfileSources) -> Result<Added> {
    let dir = sources
        .user_dir
        .clone()
        .ok_or_else(|| anyhow!("no harness folder: set HOME or XDG_CONFIG_HOME"))?;
    if !matches!(req.protocol.as_str(), "acp" | "terminal") {
        bail!("--protocol must be acp or terminal, got {:?}", req.protocol);
    }
    let example = match &req.example {
        Some(name) => Some(example(name).ok_or_else(|| {
            let names: Vec<&str> = EXAMPLES.iter().map(|(id, _)| *id).collect();
            anyhow!("no example {name:?}; examples: {}", names.join(", "))
        })?),
        None => None,
    };
    let command_stem = req.command.as_deref().map(|c| {
        Path::new(c).file_name().map(|f| f.to_string_lossy().into_owned()).unwrap_or_default()
    });
    let id = req
        .id
        .clone()
        .or_else(|| req.example.as_deref().and_then(example_id))
        .or(command_stem.map(|s| s.to_ascii_lowercase()))
        .ok_or_else(|| anyhow!("give an id: `cmux harness add <id> --command <program>`"))?;
    if !profiles::valid_id(&id) {
        bail!("id {id:?} must be 1-40 lowercase letters, digits or '-'");
    }
    let text = match example {
        // An example with --command runs that program (a Claude Code at another path).
        Some(text) => with_launch(&with_id(text, &id), req.command.as_deref(), &req.launch)?,
        None => {
            let command = req.command.clone().ok_or_else(|| {
                anyhow!(
                    "give the program: `cmux harness add {id} --command <program>`, or --example"
                )
            })?;
            with_launch(&scaffold(&id, &command, &req.protocol), None, &req.launch)?
        }
    };
    let path = dir.join(format!("{id}.toml"));
    if path.exists() && !req.force {
        bail!(
            "{} exists; edit it and run `cmux harness doctor {id}`, or pass --force",
            path.display()
        );
    }
    #[cfg(unix)]
    {
        crate::home_fs::create_dir_all(&dir, 0o700)?;
    }
    #[cfg(windows)]
    crate::owner_only::create_dir_all(&dir)?;
    crate::config::write_atomic(&path, text.as_bytes())?;
    let diagnostics =
        match profiles::parse_profile_toml(&text, &path, Some(&id), ProfileSource::UserFile) {
            Ok((_, _, _, warnings)) => warnings,
            Err(errors) => errors,
        };
    Ok(Added { id, path, diagnostics })
}

pub(crate) fn example_id(name: &str) -> Option<String> {
    let text = example(name)?;
    text.lines()
        .find_map(|l| l.strip_prefix("id = \""))
        .and_then(|rest| rest.strip_suffix('"'))
        .map(str::to_owned)
}

/// An example's text with its `id = "…"` line set to `id`.
fn with_id(text: &str, id: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for line in text.lines() {
        if line.starts_with("id = \"") {
            out.push_str(&format!("id = \"{id}\""));
        } else {
            out.push_str(line);
        }
        out.push('\n');
    }
    out
}

/// A commented profile for `command`.
pub fn scaffold(id: &str, command: &str, protocol: &str) -> String {
    let mut name: Vec<char> = id.replace('-', " ").chars().collect();
    if let Some(first) = name.first_mut() {
        *first = first.to_ascii_uppercase();
    }
    let name: String = name.into_iter().collect();
    let command = command.replace('\\', "\\\\").replace('"', "\\\"");
    format!(
        r#"# cmux harness profile. Guide: docs/add-your-harness.md
# Check it with: cmux harness doctor {id}
schema = 1
id = "{id}"
name = "{name}"
# icon = "{id}.svg"       # a file next to this one, an emoji, an SF Symbol (hammer.fill) or an agent mark (claude, goose, ...); unset: cmux picks one
protocol = "{protocol}"   # "acp" (Agent Client Protocol over stdio) or "terminal" (a CLI/TUI without ACP)
command = "{command}"     # a program on your PATH, or an absolute path
args = []                 # for example ["acp"]; "${{model}}" becomes the chosen model

[env]
# PLAIN = "value"
# API_KEY = {{ keychain = "cmux-harness/{id}/API_KEY" }}   # never write a secret in this file
# SOME_DIR = {{ env = "SOME_DIR" }}                         # copied from your login shell

# [defaults]
# model = "model-id"
# effort = "medium"
# policy = "ask"          # ask, approve-reads, approve-edits, approve-all, deny-all, review

# [models]
# list = [{{ id = "model-id", name = "Model Name", short_name = "Short" }}]

# [auth]
# login = "{command} login"
# docs = "https://example.com/setup"
"#
    )
}

// ---------------------------------------------------------------- doctor

pub struct DoctorOptions {
    /// Where to look for a folder profile (it and its parents) when the
    /// catalog has no harness of that id. None: catalog harnesses only.
    pub folder: Option<PathBuf>,
    /// Send one prompt after the handshake.
    pub prompt: bool,
    /// Time limit for each step that waits on the harness.
    pub timeout: Duration,
    pub lookup_env: Box<dyn Fn(&str) -> Option<String> + Send + Sync>,
    pub lookup_keychain: Box<dyn Fn(&str, Option<&str>) -> Result<String, String> + Send + Sync>,
    /// Env the check's harness gets on top of its profile's, after the references resolve:
    /// a Chief brain check's own brain home (`chief_builtins::brain_check_env`).
    pub extra_env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum StepStatus {
    Pass,
    Warn,
    Fail,
    Skip,
}

#[derive(Debug, Clone, Serialize)]
pub struct Step {
    pub step: &'static str,
    pub status: StepStatus,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<serde_json::Value>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DoctorReport {
    pub id: String,
    pub ok: bool,
    pub steps: Vec<Step>,
    /// The harness's reply to the doctor prompt, masked.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply: Option<String>,
}

impl DoctorReport {
    pub fn text(&self) -> String {
        let mut out = format!("cmux harness doctor {}\n", self.id);
        for s in &self.steps {
            let tag = match s.status {
                StepStatus::Pass => "PASS",
                StepStatus::Warn => "WARN",
                StepStatus::Fail => "FAIL",
                StepStatus::Skip => "SKIP",
            };
            out.push_str(&format!("{tag}  {:<10} {}\n", s.step, s.detail));
            if let Some(fix) = &s.fix {
                out.push_str(&format!("      fix: {fix}\n"));
            }
        }
        if let Some(reply) = &self.reply {
            out.push_str(&format!("reply: {reply}\n"));
        }
        out.push_str(if self.ok { "ready\n" } else { "not ready\n" });
        out
    }
}

struct Report {
    id: String,
    steps: Vec<Step>,
    reply: Option<String>,
    masks: Vec<String>,
}

impl Report {
    fn mask(&self, text: &str) -> String {
        let mut out = text.to_owned();
        for m in &self.masks {
            out = out.replace(m.as_str(), "***");
        }
        out
    }
    fn push(&mut self, step: &'static str, status: StepStatus, detail: &str, fix: Option<String>) {
        let detail = self.mask(detail);
        let fix = fix.map(|f| self.mask(&f));
        self.steps.push(Step { step, status, detail, fix, reason: None, data: None });
    }
    fn done(self) -> DoctorReport {
        let ok = self.steps.iter().all(|s| s.status != StepStatus::Fail);
        let reply = self.reply.as_deref().map(|r| self.mask(r));
        DoctorReport { id: self.id, ok, steps: self.steps, reply }
    }
}

/// Check one harness end to end. Never returns an env value in any field.
pub async fn doctor(cfg: &Config, id: &str, opts: &DoctorOptions) -> DoctorReport {
    let mut r = Report { id: id.to_owned(), steps: Vec::new(), reply: None, masks: Vec::new() };
    // 1. The profile.
    let problems: Vec<&profiles::Diagnostic> =
        cfg.profile_diagnostics.iter().filter(|d| d.id.as_deref() == Some(id)).collect();
    let catalog_error = problems.iter().find(|d| d.severity == Severity::Error);
    // An id the catalog lacks may be a folder profile (H4): only an enabled
    // one runs, inside its folder.
    let folder_target = match (cfg.harnesses.get(id), catalog_error) {
        (None, None) => opts
            .folder
            .as_deref()
            .and_then(|start| super::harness_folder::doctor_target(cfg, id, start)),
        _ => None,
    };
    let (profile, workdir, source) = match (cfg.harnesses.get(id), &folder_target) {
        (Some(profile), _) => {
            let source = cfg
                .profile_meta
                .get(id)
                .map(|m| m.source_path.clone())
                .unwrap_or_else(|| "acpmux config or PATH discovery".into());
            (profile, None, source)
        }
        (None, Some(Ok(target))) => (
            &target.profile,
            Some(target.folder.as_path()),
            format!("{} (folder profile, enabled)", target.path),
        ),
        (None, Some(Err((detail, fix)))) => {
            r.push("profile", StepStatus::Fail, detail, fix.clone());
            return r.done();
        }
        (None, None) => {
            match catalog_error {
                Some(d) => r.push(
                    "profile",
                    StepStatus::Fail,
                    &format!("{}: {}", d.path, d.message),
                    d.fix.clone(),
                ),
                None => r.push(
                    "profile",
                    StepStatus::Fail,
                    &format!("no harness {id:?}"),
                    Some(format!("create it: cmux harness add {id} --command <program>")),
                ),
            }
            return r.done();
        }
    };
    r.push(
        "profile",
        StepStatus::Pass,
        &format!("{} harness from {source}", kind_name(profile.kind)),
        None,
    );
    for d in problems {
        r.push("profile", StepStatus::Warn, &d.message, d.fix.clone());
    }
    // 2. The program.
    let program = profile.argv.first().cloned().unwrap_or_default();
    match folder_profiles::resolve_program(profile, workdir) {
        Some(path) => r.push("command", StepStatus::Pass, &path.to_string_lossy(), None),
        None => {
            let file = match &folder_target {
                Some(Ok(target)) => Some(target.path.as_str()),
                _ => None,
            };
            let (detail, fix) = program::problem(cfg, id, &program, workdir, file);
            r.push("command", StepStatus::Fail, &detail, Some(fix));
            return r.done();
        }
    }
    // 3. Env references. Every value goes into the masks before anything prints.
    let mut env = profile.env.clone();
    let kinds: Vec<String> = env
        .iter()
        .map(|(k, v)| {
            let kind = if v.contains("${keychain:") {
                "keychain"
            } else if v.contains("${env:") {
                "login env"
            } else {
                "plain"
            };
            format!("{k} ({kind})")
        })
        .collect();
    let resolved = profiles::resolve_env_refs(&mut env, &*opts.lookup_env, &*opts.lookup_keychain);
    env.extend(opts.extra_env.clone());
    #[cfg(unix)]
    if crate::config::derive_family(id, profile) == "github-copilot"
        && !env.contains_key(crate::agent_credentials::COPILOT_TOKEN)
        && let Err(code) = crate::subscriptions::standalone_copilot_env(cfg, &mut env).await
    {
        let text = if code == "keychain_locked" {
            "Unlock your Mac's keychain to use GitHub Copilot."
        } else {
            // retry-prompt-ok: only the person can sign in to GitHub Copilot again
            "Reconnect GitHub Copilot in Settings > Models."
        };
        r.push("auth", StepStatus::Fail, text, None);
        return r.done();
    }
    r.masks = env.values().filter(|v| v.len() >= 6).cloned().collect();
    r.masks.sort_by_key(|m| std::cmp::Reverse(m.len()));
    match resolved {
        Ok(()) if kinds.is_empty() => r.push("env", StepStatus::Pass, "no env", None),
        Ok(()) => r.push("env", StepStatus::Pass, &kinds.join(", "), None),
        Err(e) => {
            let key = e.split(':').next().unwrap_or("").trim_start_matches("env ").to_owned();
            // An endpoint's key comes only with its add (`secret set` refuses an endpoint).
            let fix = match byo_endpoint::Kind::of_env(&profile.env) {
                Some(_) => format!(
                    "add {id} again with its key: `cmux harness add {id} ... --key --force`"
                ),
                None => format!(
                    "cmux harness secret set {id} {key}  (or export it in your login shell)"
                ),
            };
            r.push("env", StepStatus::Fail, &e, Some(fix));
            return r.done();
        }
    }
    // Never pass the Copilot grant to a profile's external login check.
    let mut auth_env = env.clone();
    auth_env.remove(crate::agent_credentials::COPILOT_TOKEN);
    // 4. The login check, when the profile has one.
    let meta = cfg.profile_meta.get(id);
    if let Some(check) =
        meta.and_then(|m| m.auth.as_ref()).map(|a| a.check.clone()).filter(|c| !c.is_empty())
    {
        match run_short(&check, &auth_env, Duration::from_secs(30)).await {
            Ok(_) => r.push("auth", StepStatus::Pass, &check.join(" "), None),
            Err(e) => {
                let fix = meta.and_then(|m| m.auth.as_ref()).and_then(|a| a.login.clone());
                r.push("auth", StepStatus::Fail, &e, fix.map(|l| format!("log in: {l}")));
                return r.done();
            }
        }
    }
    match profile.kind {
        HarnessKind::Acp => acp_steps(&mut r, cfg, id, profile, env, opts, workdir).await,
        HarnessKind::Terminal | HarnessKind::ClaudeStdio => {
            let argv = vec![program.clone(), "--version".to_owned()];
            match run_short(&argv, &env, Duration::from_secs(20)).await {
                Ok(out) => r.push(
                    "launch",
                    StepStatus::Pass,
                    out.lines().next().unwrap_or("started"),
                    None,
                ),
                Err(e) => r.push(
                    "launch",
                    StepStatus::Warn,
                    &format!("`{program} --version`: {e}"),
                    Some("some programs have no --version; start it once by hand".into()),
                ),
            }
            if profile.kind == HarnessKind::Terminal {
                let note =
                    format!("terminal harness: no ACP steps; open it with `cmux harness run {id}`");
                r.push("acp", StepStatus::Skip, &note, None);
            } else if opts.prompt {
                // acpmux's own Claude Code adapter: one real turn (u2586).
                claude_turn::run(&mut r, id, profile, env, opts).await;
            } else {
                r.push("prompt", StepStatus::Skip, "--no-prompt", None);
            }
        }
    }
    r.done()
}

fn install_hint(cfg: &Config, id: &str, program: &str) -> String {
    let path = cfg.profile_meta.get(id).map(|m| m.source_path.clone());
    let docs = cfg.profile_meta.get(id).and_then(|m| m.auth.as_ref()).and_then(|a| a.docs.clone());
    let mut hint = format!("install `{program}`");
    if let Some(docs) = docs {
        hint.push_str(&format!(" ({docs})"));
    }
    match path {
        Some(p) => hint.push_str(&format!(", or set command to its absolute path in {p}")),
        None => hint.push_str(", or set command to its absolute path"),
    }
    hint
}

/// Run a short command with the profile env; Ok(stdout) on exit 0.
async fn run_short(
    argv: &[String],
    env: &BTreeMap<String, String>,
    limit: Duration,
) -> Result<String, String> {
    let (program, args) = argv.split_first().ok_or("empty command")?;
    let mut cmd = tokio::process::Command::new(program);
    cmd.args(args)
        .envs(env.iter())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let out = tokio::time::timeout(limit, cmd.output())
        .await
        .map_err(|_| format!("did not finish in {} s", limit.as_secs()))?
        .map_err(|e| e.to_string())?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    } else {
        let err = String::from_utf8_lossy(&out.stderr);
        let detail = clean_stderr_lines(&err).into_iter().rev().find(|line| !line.is_empty());
        Err(format!("{}: {}", out.status, detail.unwrap_or_default()))
    }
}

/// The ACP steps: spawn in `workdir` (a folder profile's folder) or a temp
/// folder, initialize, session/new, prompt.
async fn acp_steps(
    r: &mut Report,
    cfg: &Config,
    id: &str,
    profile: &HarnessProfile,
    env: BTreeMap<String, String>,
    opts: &DoctorOptions,
    workdir: Option<&Path>,
) {
    let temp;
    let folder: &Path = match workdir {
        Some(dir) => dir,
        None => match TempFolder::new(id) {
            Ok(f) => {
                temp = f;
                &temp.path
            }
            Err(e) => {
                r.push("launch", StepStatus::Fail, &format!("temp folder: {e}"), None);
                return;
            }
        },
    };
    let home = dirs::home_dir().unwrap_or_default();
    let model = profile.model.clone().unwrap_or_default();
    let mut spawn = profile.clone();
    spawn.env = env;
    for v in spawn.env.values_mut() {
        *v = crate::hub::expand_env_value(v, folder, &home, &model);
    }
    for a in spawn.argv.iter_mut() {
        *a = crate::hub::expand_env_value(a, folder, &home, &model);
    }
    // As the hub's launch does (`hub/spawn.rs`): Antigravity gets a key saved in ~/.gemini/.env.
    crate::acp_key_auth::fill_key_from_gemini_dotenv(
        &mut spawn.env,
        &crate::config::derive_family(id, profile),
        |k| std::env::var(k).ok(),
    );
    if let Some(key) = spawn.env.get(crate::acp_key_auth::GEMINI_API_KEY_ENV)
        && !key.is_empty()
        && !r.masks.contains(key)
    {
        r.masks.push(key.clone());
        r.masks.sort_by_key(|m| std::cmp::Reverse(m.len()));
    }
    let (mut cmd, _scratch) =
        match crate::agent::harness_command_ready(id, &spawn, folder, None, None).await {
            Ok(prepared) => prepared,
            Err(e) => {
                r.push("launch", StepStatus::Fail, &e.to_string(), None);
                return;
            }
        };
    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(e) => {
            r.push(
                "launch",
                StepStatus::Fail,
                &e.to_string(),
                Some(install_hint(cfg, id, &spawn.argv[0])),
            );
            return;
        }
    };
    let pid = child.id();
    let (Some(stdin), Some(stdout), Some(stderr)) =
        (child.stdin.take(), child.stdout.take(), child.stderr.take())
    else {
        r.push("launch", StepStatus::Fail, "no stdio pipes", None);
        return;
    };
    let stderr_tail = std::sync::Arc::new(std::sync::Mutex::new(StderrTail::default()));
    let tail = stderr_tail.clone();
    let mut drain = tokio::spawn(async move {
        let mut stderr = stderr;
        let mut buf = [0u8; 4096];
        while let Ok(n) = stderr.read(&mut buf).await {
            if n == 0 {
                break;
            }
            if let Ok(mut t) = tail.lock() {
                t.push(buf.get(..n).unwrap_or_default());
            }
        }
    });
    r.push(
        "launch",
        StepStatus::Pass,
        &format!("pid {} in {}", pid.unwrap_or(0), folder.display()),
        None,
    );
    let mut wire = Wire {
        stdin,
        lines: BufReader::new(stdout).lines(),
        next: 1,
        reply: String::new(),
        noise: 0,
    };
    let endpoint = crate::byo_endpoint::Kind::of_env(&profile.env);
    // An endpoint's first turn may install its provider package first.
    let prompt_limit = match endpoint {
        Some(_) => opts.timeout.max(Duration::from_secs(60)),
        None => opts.timeout,
    };
    let outcome = handshake(
        r,
        &mut wire,
        folder,
        opts,
        prompt_limit,
        crate::config::derive_family(id, profile) == "codex",
        id,
        &spawn.env,
        &crate::config::derive_family(id, profile),
    )
    .await;
    // Stop the harness and everything it started (its own process group),
    // then read the rest of its stderr: the pipe closes when it exits.
    #[cfg(unix)]
    if let Some(pid) = pid {
        unsafe {
            libc::killpg(pid as libc::pid_t, libc::SIGKILL);
        }
    }
    let _ = tokio::time::timeout(Duration::from_secs(5), child.wait()).await;
    if tokio::time::timeout(Duration::from_secs(2), &mut drain).await.is_err() {
        drain.abort();
    }
    let text = stderr_tail.lock().map(|t| t.text()).unwrap_or_default();
    let lines: Vec<String> =
        clean_stderr_lines(&text).into_iter().filter(|line| !line.is_empty()).collect();
    let last = lines[lines.len().saturating_sub(15)..].join("\n");
    let silent = opts.prompt && wire.reply.trim().is_empty();
    if let Some(kind) = endpoint
        && (!outcome || silent)
    {
        endpoint_prompt_verdict(r, id, kind, &last);
    }
    if (!outcome || (endpoint.is_some() && silent)) && !last.trim().is_empty() {
        r.push("stderr", StepStatus::Warn, &format!("last harness output:\n{last}"), None);
    }
    if wire.noise > 0 {
        r.push(
            "stdout",
            StepStatus::Warn,
            &format!("{} line(s) on stdout were not JSON-RPC", wire.noise),
            Some(
                "an ACP agent may write only JSON-RPC messages to stdout; send logs to stderr"
                    .into(),
            ),
        );
    }
    if !wire.reply.trim().is_empty() {
        r.reply = Some(wire.reply.trim().to_owned());
    }
}

/// An endpoint harness whose prompt failed or came back empty: the prompt
/// step fails with the fix its error names (the key, the base URL or the
/// model), read from the step's detail and the harness's last output.
fn endpoint_prompt_verdict(
    r: &mut Report,
    id: &str,
    kind: crate::byo_endpoint::Kind,
    stderr: &str,
) {
    let at = r.steps.iter().rposition(|s| s.step == "prompt");
    let detail = at.map(|i| r.steps[i].detail.clone()).unwrap_or_default();
    let problem = crate::byo_endpoint::classify(&format!("{detail}\n{stderr}"));
    let fix = r.mask(&crate::byo_endpoint::fix(problem, kind, id));
    // No prompt step: the handshake stopped before it, and that step has the fix.
    if let Some(i) = at.or_else(|| {
        (problem == crate::byo_endpoint::Problem::UpdateOpenCode)
            .then(|| r.steps.iter().rposition(|step| step.status == StepStatus::Fail))
            .flatten()
    }) {
        r.steps[i].status = StepStatus::Fail;
        r.steps[i].fix = Some(fix);
    }
}

/// initialize, session/new and the prompt; false at the first failure.
async fn handshake(
    r: &mut Report,
    wire: &mut Wire,
    folder: &Path,
    opts: &DoctorOptions,
    prompt_limit: Duration,
    codex: bool,
    harness_id: &str,
    env: &std::collections::BTreeMap<String, String>,
    env_family: &str,
) -> bool {
    let init = json!({
        "protocolVersion": 1,
        "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false},
        "clientInfo": {"name": "cmux harness doctor", "version": env!("CARGO_PKG_VERSION")},
    });
    let result = match wire.call("initialize", init, opts.timeout).await {
        Ok(v) => v,
        Err(e) => {
            r.push(
                "initialize",
                StepStatus::Fail,
                &e,
                Some("the command must speak ACP on stdin/stdout; check args (many agents need an `acp` argument or flag)".into()),
            );
            return false;
        }
    };
    let version = result.get("protocolVersion").cloned().unwrap_or(Value::Null);
    let agent = result
        .pointer("/agentInfo/name")
        .and_then(Value::as_str)
        .map(|n| format!(", agent {n}"))
        .unwrap_or_default();
    if version == json!(1) {
        r.push("initialize", StepStatus::Pass, &format!("ACP protocol 1{agent}"), None);
    } else {
        r.push(
            "initialize",
            StepStatus::Warn,
            &format!("protocolVersion {version}{agent}; cmux speaks ACP protocol 1"),
            None,
        );
    }
    // An agent signed in by its key says so before its session, as the hub's start does
    // (`acp_key_auth.rs`).
    let family = env_family;
    if let Some(params) = crate::acp_key_auth::authenticate_params(family, &result, |k| {
        crate::acp_key_auth::launch_var(env, family, k)
    }) {
        match wire.call("authenticate", params, opts.timeout).await {
            Ok(_) => r.push(
                "authenticate",
                StepStatus::Pass,
                crate::acp_key_auth::GEMINI_API_KEY_METHOD,
                None,
            ),
            Err(e) => {
                r.push(
                    "authenticate",
                    StepStatus::Fail,
                    &e,
                    Some(format!(
                        "check {}, or sign in with `acpmux harness login {harness_id}`",
                        crate::acp_key_auth::GEMINI_API_KEY_ENV
                    )),
                );
                return false;
            }
        }
    }
    let new = json!({"cwd": folder.to_string_lossy(), "mcpServers": []});
    let session = match wire.call("session/new", new, opts.timeout).await {
        Ok(v) => v,
        Err(e) => {
            let lower = e.to_ascii_lowercase();
            let protocol_mismatch = (lower.contains("unknown variant")
                && lower.contains("session/new"))
                || lower.contains("method not found");
            let auth = !protocol_mismatch
                && (e.contains("auth") || e.contains("-32000") || e.contains("login"));
            r.push(
                "session",
                StepStatus::Fail,
                &e,
                Some(if protocol_mismatch && codex {
                    "this command is a Codex app-server, not the acpmux bridge; verify readiness with `acpmux daemon harnesses`, then start a real session with `acpmux new --machine MACHINE -m codex -d`".into()
                } else if protocol_mismatch {
                    format!("the configured command did not speak ACP session/new; check its ACP mode, then run `acpmux harness doctor {harness_id}` again")
                } else if auth {
                    "the harness needs a login: run its login command once, then doctor again"
                        .into()
                } else {
                    "session/new failed; see the harness output below".into()
                }),
            );
            if protocol_mismatch && let Some(step) = r.steps.last_mut() {
                step.reason = Some("harness_protocol_mismatch");
                let mut data = json!({"try": "acpmux daemon harnesses"});
                if codex {
                    data.set("next", json!("acpmux new --machine MACHINE -m codex -d"));
                }
                step.data = Some(data);
            }
            return false;
        }
    };
    let Some(session_id) = session.get("sessionId").and_then(Value::as_str).map(str::to_owned)
    else {
        r.push("session", StepStatus::Fail, "session/new returned no sessionId", None);
        return false;
    };
    r.push("session", StepStatus::Pass, &format!("session {session_id}"), None);
    if !opts.prompt {
        r.push("prompt", StepStatus::Skip, "--no-prompt", None);
        return true;
    }
    let prompt =
        json!({"sessionId": session_id, "prompt": [{"type": "text", "text": DOCTOR_PROMPT}]});
    match wire.call("session/prompt", prompt, prompt_limit).await {
        Ok(v) => {
            let stop = v.get("stopReason").and_then(Value::as_str).unwrap_or("?").to_owned();
            if wire.reply.trim().is_empty() {
                r.push(
                    "prompt",
                    StepStatus::Warn,
                    &format!("turn ended ({stop}) with no reply text"),
                    Some(
                        "check the model and its login; the agent sent no agent_message_chunk"
                            .into(),
                    ),
                );
            } else {
                r.push("prompt", StepStatus::Pass, &format!("turn ended ({stop})"), None);
            }
            true
        }
        Err(e) => {
            r.push(
                "prompt",
                StepStatus::Fail,
                &e,
                Some("check the model, its login and quota".into()),
            );
            false
        }
    }
}

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "harness_tests.rs"]
mod tests;

/// The last 64 KiB of a harness's cleaned stderr, for the doctor's "last harness output". Bytes
/// are cleaned a whole line at a time through one [`StderrStream`](crate::stderr::StderrStream),
/// so a string control's payload stays hidden wherever the 64 KiB cut falls.
#[derive(Default)]
struct StderrTail {
    stream: crate::stderr::StderrStream,
    /// The current line, not yet ended by a newline.
    pending: Vec<u8>,
    lines: std::collections::VecDeque<String>,
    bytes: usize,
}

impl StderrTail {
    const CAP: usize = 64 * 1024;

    fn push(&mut self, chunk: &[u8]) {
        self.pending.extend_from_slice(chunk);
        while let Some(end) = self.pending.iter().position(|&b| b == b'\n') {
            let mut line: Vec<u8> = self.pending.drain(..=end).collect();
            line.pop();
            self.take(&line);
        }
        // A line longer than the cap goes on in pieces. A piece never ends inside a UTF-8
        // character or right after an ESC, so no sequence's start is split from its rest.
        if self.pending.len() > Self::CAP {
            let mut cut = match std::str::from_utf8(&self.pending) {
                Ok(_) => self.pending.len(),
                Err(error) if error.error_len().is_none() => error.valid_up_to(),
                Err(_) => self.pending.len(),
            };
            // Never back up to the very start: the piece must take something, or the pending
            // bytes would grow without bound (an ESC at byte 0 is then cut after its sequence).
            let head = self.pending.get(..cut).unwrap_or_default();
            if let Some(esc) = head.iter().rposition(|&b| b == 0x1b)
                && esc > 0
                && cut.saturating_sub(esc) <= 64
            {
                cut = esc;
            }
            if cut == 0 {
                cut = self.pending.len();
            }
            let piece: Vec<u8> = self.pending.drain(..cut).collect();
            self.take(&piece);
        }
    }

    fn take(&mut self, line: &[u8]) {
        let clean = self.stream.clean_line(&String::from_utf8_lossy(line));
        if clean.is_empty() {
            return;
        }
        self.bytes = self.bytes.saturating_add(clean.len().saturating_add(1));
        self.lines.push_back(clean);
        while self.bytes > Self::CAP
            && let Some(old) = self.lines.pop_front()
        {
            self.bytes = self.bytes.saturating_sub(old.len().saturating_add(1));
        }
    }

    /// The kept lines, the unfinished one last, within the cap: the oldest go first.
    fn text(&self) -> String {
        let mut stream = self.stream.clone();
        let rest = stream.clean_line(&String::from_utf8_lossy(&self.pending));
        let mut text: std::collections::VecDeque<&str> =
            self.lines.iter().map(String::as_str).collect();
        let mut bytes = self.bytes;
        if !rest.is_empty() {
            text.push_back(&rest);
            bytes = bytes.saturating_add(rest.len().saturating_add(1));
        }
        while bytes > Self::CAP
            && let Some(old) = text.pop_front()
        {
            bytes = bytes.saturating_sub(old.len().saturating_add(1));
        }
        text.into_iter().collect::<Vec<_>>().join("\n")
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "harness_stderr_tail_tests.rs"]
mod stderr_tail_tests;
