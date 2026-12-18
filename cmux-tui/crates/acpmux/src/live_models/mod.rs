//! Live model lists from Claude Code's and Codex's own CLIs (Lawrence
//! 2026-10-08: "copy monocode's live model list"). The curated catalog names a
//! model only after a catalog update; the CLIs know theirs the day they ship.
//!
//! - **Claude Code**: the harness's own `claude` in stream-json mode, the SDK's
//!   `initialize` control request, then `list_models` ([`claude`]).
//! - **Codex**: `codex app-server`, `initialize`, then paged `model/list`
//!   ([`codex`]). The `codex` harness itself runs through the codex-acp
//!   adapter, which reports bare ids without efforts or speed tiers.
//!
//! Each probe is one short-lived child, killed as soon as the list arrives,
//! under its own deadline ([`PROBE_TIMEOUT`]), which this daemon keeps. The
//! child runs in a process group of its own that dies with this daemon
//! however the daemon ends ([`Probe`]). The hub runs every probe at
//! once beside the ACP probes (`hub/live_models.rs`). The last good list per
//! harness is kept under `$ACPMUX_HOME/live-models/` ([`Cache`]), keyed by the
//! program's real path, size and modification time, so a restarted daemon
//! serves it before any probe runs and a CLI update discards it.
//!
//! The protocol knowledge (the requests, their reply shapes, how efforts and
//! speed tiers map) follows MonoCode's catalog probes
//! (src/integrations/harness/providers/claude/claudeCatalog.ts and
//! codex/codexCatalog.ts, https://github.com/hardbeat920/monocode).
//! Portions adapted from MonoCode, Copyright (c) 2026 Nick, MIT License
//! (see THIRD_PARTY_LICENSES.md).

pub mod claude;
pub mod codex;

use crate::harness_health::agent_files::AuthFingerprint;
use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::Command;
#[cfg(not(unix))]
use tokio::process::{Child, ChildStdin, ChildStdout};

/// One probe's deadline, start to list. The CLIs answer in well under a second
/// once they run; this bounds a hung or interactive one.
pub const PROBE_TIMEOUT: Duration = Duration::from_secs(15);

/// A model as the CLI lists it, in `_acpmux/models` terms.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveModel {
    /// The id the harness takes (`--model`, `set_model`).
    pub id: String,
    pub name: String,
    /// Reasoning efforts the model takes; empty when the CLI names none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    /// Whether the model has a fast mode (Claude) or a faster service tier
    /// (Codex); unset when the CLI does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast: Option<bool>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub service_tiers: Vec<Value>,
    /// The CLI's default model.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_default: bool,
    /// The model the CLI's own catalog moves this one to (Codex's `upgrade`): set, the model is
    /// a legacy one, listed but not among the harness's current models (`topModels`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upgrade: Option<String>,
}

/// Which CLI a harness's live list comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cli {
    Claude,
    Codex,
}

/// Runs the probe for `cli`: `argv` starts the CLI (for Codex, through
/// `app-server`), `env` is the harness's own. Errors carry the CLI's message
/// (a Codex that is not signed in says so).
pub async fn probe(
    cli: Cli,
    argv: &[String],
    env: &BTreeMap<String, String>,
    cwd: &Path,
    timeout: Duration,
) -> Result<Vec<LiveModel>> {
    probe_as(cli, argv, env, cwd, timeout, crate::background_cli::Asker::Person).await
}

/// `probe` for `asker`: a `Background` one's CLI starts at background priority
/// (`background_cli::lower_at_exec`).
pub async fn probe_as(
    cli: Cli,
    argv: &[String],
    env: &BTreeMap<String, String>,
    cwd: &Path,
    timeout: Duration,
    asker: crate::background_cli::Asker,
) -> Result<Vec<LiveModel>> {
    let mut child = Probe::spawn(cli, argv, env, cwd, asker).await?;
    let listed = tokio::time::timeout(timeout, async {
        match cli {
            Cli::Claude => claude::list(&mut child).await,
            Cli::Codex => codex::list(&mut child).await,
        }
    })
    .await;
    child.kill().await;
    listed.map_err(|_| anyhow!("the model list did not arrive within {} s", timeout.as_secs()))?
}

/// Codex's plan usage limits at rest (`account/rateLimits/read`) from one
/// short-lived `codex app-server` started with `argv` and `env`, killed once it
/// answers or `timeout` passes (`_acpmux/account/usage`).
pub async fn codex_rate_limits(
    argv: &[String],
    env: &BTreeMap<String, String>,
    cwd: &Path,
    timeout: Duration,
) -> Result<Value> {
    let mut child =
        Probe::spawn(Cli::Codex, argv, env, cwd, crate::background_cli::Asker::Person).await?;
    let read = tokio::time::timeout(timeout, codex::rate_limits(&mut child)).await;
    child.kill().await;
    read.map_err(|_| anyhow!("the usage limits did not arrive within {} s", timeout.as_secs()))?
}

/// A probe child: line-oriented JSON on stdin and stdout, stderr dropped.
///
/// Unix: the child and whatever it starts run in a process group of their own
/// (`cmux_process::ChildGroup`). Its watchdog kills the group when this daemon
/// ends by any path: its `process::exit` after "stopped", a panic, a crash or
/// SIGKILL, none of which drops the probe, so `kill_on_drop` never fires. Its
/// deadline lives in this daemon (`probe_as`), so nothing else ended an orphan:
/// on 2026-12-01 a daemon in a restart loop left ~97 `claude` probes (~12 GB)
/// running. The kill takes the whole group too: a wrapper's `claude` (a
/// launcher that runs it as a child) outlived a kill of the direct child.
pub(crate) struct Probe {
    #[cfg(unix)]
    child: crate::async_spawn::AsyncChild,
    #[cfg(not(unix))]
    child: Child,
    #[cfg(unix)]
    stdin: tokio::net::unix::pipe::Sender,
    #[cfg(not(unix))]
    stdin: ChildStdin,
    #[cfg(unix)]
    lines: Lines<BufReader<tokio::net::unix::pipe::Receiver>>,
    #[cfg(not(unix))]
    lines: Lines<BufReader<ChildStdout>>,
    #[cfg(unix)]
    group: cmux_process::ChildGroup,
}

impl Probe {
    async fn spawn(
        cli: Cli,
        argv: &[String],
        env: &BTreeMap<String, String>,
        cwd: &Path,
        asker: crate::background_cli::Asker,
    ) -> Result<Self> {
        let (program, rest) = argv.split_first().ok_or_else(|| anyhow!("no program to run"))?;
        // A list is no sign-in: no Touch ID or keychain credential helper (LAUNCH-NO-CREDENTIAL-PROMPTS).
        let env = &crate::unattended_credentials::guarded(env);
        let family = match cli {
            Cli::Claude => "claude",
            Cli::Codex => "codex",
        };
        let build = || {
            let mut cmd = Command::new(program);
            // The daemon starter's turn values are not this command's (config::TURN_SCOPED_ENV).
            for k in crate::config::inherited_caller_scoped_keys() {
                cmd.env_remove(k);
            }
            crate::login_env::apply_tokio_for(&mut cmd, Some(family), Some(env));
            crate::config::scrub_nested_claude_env_tokio_for(&mut cmd, Some(family));
            // Never another harness's login (`agent/foreign_login.rs`).
            let runs = crate::agent::foreign_login::Runs::Agent(family.to_owned());
            crate::agent::foreign_login::remove_foreign(&runs, Some(env), |key| {
                cmd.env_remove(key);
            });
            // A probe Claude Code joins no peer list, as an agent's does not (`agent/command.rs`,
            // `hub/native_messaging.rs`); the profile's own value, set below, wins.
            if matches!(cli, Cli::Claude) {
                cmd.env(crate::claude_stdio::native_messaging::SWITCH_ENV, "0");
            }
            cmd.args(rest)
                .args(match cli {
                    Cli::Claude => claude::args(),
                    Cli::Codex => codex::args(),
                })
                .envs(env)
                .current_dir(cwd)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null())
                .kill_on_drop(true);
            cmd
        };
        // As an agent spawn: the login values this probe's env plan takes (`login_env::ChildEnv`).
        let mut plan = crate::login_env::ChildEnv {
            family,
            profile: Some(env),
            remote: false,
            explicit: None,
        };
        #[cfg_attr(unix, allow(unused_mut))]
        let mut cmd = crate::login_env::build_ready(
            &mut plan,
            || Ok(build()),
            |cmd| crate::agent::explicit_env(cmd.as_std()),
            |e| anyhow!(e),
        )
        .await?;
        // Its watchdog starts first, so the child never runs without one.
        #[cfg(unix)]
        let group = cmux_process::ChildGroup::new().context("a process group for the probe")?;
        #[cfg(unix)]
        let mut child = {
            let mut cmux_cmd = crate::async_spawn::from_std(cmd.as_std(), false);
            cmux_cmd
                .stdin(cmux_process::Stdio::piped())
                .stdout(cmux_process::Stdio::piped())
                .stderr(cmux_process::Stdio::null())
                .process_group(group.id());
            if asker == crate::background_cli::Asker::Background {
                crate::background_cli::lower_at_exec(&mut cmux_cmd);
            }
            crate::async_spawn::AsyncChild::spawn(&mut cmux_cmd, true, "live models probe")
                .with_context(|| format!("cannot start {program}"))?
        };
        #[cfg(not(unix))]
        let mut child = cmd.spawn().with_context(|| format!("cannot start {program}"))?;
        let stdin = child.stdin.take().ok_or_else(|| anyhow!("{program} has no stdin"))?;
        let stdout = child.stdout.take().ok_or_else(|| anyhow!("{program} has no stdout"))?;
        Ok(Self {
            child,
            stdin,
            lines: BufReader::new(stdout).lines(),
            #[cfg(unix)]
            group,
        })
    }

    /// Writes one JSON line.
    pub(crate) async fn send(&mut self, message: &Value) -> Result<()> {
        let mut line = serde_json::to_vec(message)?;
        line.push(b'\n');
        self.stdin.write_all(&line).await?;
        self.stdin.flush().await?;
        Ok(())
    }

    /// The next JSON object the child writes; other lines are skipped.
    pub(crate) async fn next(&mut self) -> Result<Value> {
        loop {
            let line = self.lines.next_line().await?.ok_or_else(|| anyhow!("the CLI exited"))?;
            if let Ok(v @ Value::Object(_)) = serde_json::from_str::<Value>(&line) {
                return Ok(v);
            }
        }
    }

    /// Ends the child and, on Unix, every process left in its group; the drop
    /// reaps the group's watchdog.
    async fn kill(mut self) {
        #[cfg(unix)]
        let _ = self.group.signal(libc::SIGKILL);
        let _ = self.child.kill().await;
    }
}

/// A string field, when present and not empty.
pub(crate) fn text<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

/// The program's identity for the cache: its real path, size and
/// modification time. Unset when the program cannot be read.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CacheKey {
    pub program: PathBuf,
    pub len: u64,
    pub modified_ns: u64,
}

impl CacheKey {
    pub fn of(program: &Path) -> Option<Self> {
        let resolved = if let Ok(p) = std::fs::canonicalize(program) {
            p
        } else if program.components().count() == 1 {
            let name = program.to_str()?;
            let on_path = crate::config::which(name)?;
            std::fs::canonicalize(on_path).ok()?
        } else {
            return None;
        };
        let meta = std::fs::metadata(&resolved).ok()?;
        let since = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
        let modified_ns = u64::try_from(since.as_nanos()).ok()?;
        Some(Self { program: resolved, len: meta.len(), modified_ns })
    }
}

#[derive(Serialize, Deserialize)]
struct CacheFile<M> {
    key: CacheKey,
    models: M,
    /// The list's format ([`CACHE_FORMAT`]); an older file is probed again.
    #[serde(default)]
    format: u32,
    /// The CLI version reported by `harness_health` when this list was probed, so an upgrade
    /// behind a wrapper script (whose file size and mtime stay unchanged) invalidates the cache.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    version: Option<String>,
}

/// The live list format: 1 marks Claude Code's default model (`is_default`), which a
/// list cached before it does not, so that list is probed again.
const CACHE_FORMAT: u32 = 1;

/// The last good live list per harness, one file each.
pub struct Cache {
    dir: PathBuf,
}

impl Cache {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir }
    }

    /// `$ACPMUX_HOME/live-models`.
    pub fn default_dir() -> PathBuf {
        crate::config::home().join("live-models")
    }

    fn path(&self, harness: &str) -> PathBuf {
        cache_path(&self.dir, harness)
    }

    /// Every cached list whose program is unchanged, by harness, with that program's identity.
    pub fn load_all(&self) -> BTreeMap<String, (Vec<LiveModel>, CacheKey)> {
        let mut out = BTreeMap::new();
        let Ok(entries) = std::fs::read_dir(&self.dir) else { return out };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(harness) = path
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|_| path.extension().is_some_and(|e| e == "json"))
            else {
                continue;
            };
            if let Some(listed) = self.load(harness, None) {
                out.insert(harness.to_owned(), listed);
            }
        }
        out
    }

    /// The cached list for `harness` when its program is unchanged (and is
    /// `program`, when given), with the identity it was read under.
    pub fn load(
        &self,
        harness: &str,
        program: Option<&Path>,
    ) -> Option<(Vec<LiveModel>, CacheKey)> {
        let file: CacheFile<Vec<LiveModel>> =
            serde_json::from_slice(&std::fs::read(self.path(harness)).ok()?).ok()?;
        let current = CacheKey::of(program.unwrap_or(&file.key.program))?;
        // An older list that marks no default (Claude Code's, before CACHE_FORMAT 1) is
        // probed again; Codex lists always marked theirs.
        let marked = file.format >= CACHE_FORMAT || file.models.iter().any(|m| m.is_default);
        (current == file.key && marked && !file.models.is_empty()).then_some((file.models, current))
    }

    /// The CLI version recorded alongside `harness`'s cached list, if any.
    pub fn recorded_version(&self, harness: &str) -> Option<String> {
        #[derive(Deserialize)]
        struct VersionOnly {
            #[serde(default)]
            version: Option<String>,
        }
        let file: VersionOnly =
            serde_json::from_slice(&std::fs::read(self.path(harness)).ok()?).ok()?;
        file.version
    }

    /// Keeps `models` for `harness` (write to a temporary file, then rename).
    pub fn store(
        &self,
        harness: &str,
        key: &CacheKey,
        models: &[LiveModel],
    ) -> std::io::Result<()> {
        self.store_with_version(harness, key, models, None)
    }

    /// Keeps `models` and the optional CLI `version` for `harness` (write to a temporary file,
    /// then rename).
    pub fn store_with_version(
        &self,
        harness: &str,
        key: &CacheKey,
        models: &[LiveModel],
        version: Option<&str>,
    ) -> std::io::Result<()> {
        // A probe that ends after the home was lost never makes it again (`config::mark_home_lost`).
        // Through the folder this daemon holds (`home_fs`): a home replaced after the check never
        // gets the list.
        crate::config::refuse_lost_home(&self.dir).map_err(std::io::Error::other)?;
        crate::home_fs::create_dir_all(&self.dir, 0o777)?;
        let path = self.path(harness);
        let tmp = path.with_extension("json.tmp");
        let body = serde_json::to_vec(&CacheFile {
            key: key.clone(),
            models,
            format: CACHE_FORMAT,
            version: version.map(str::to_owned),
        })?;
        crate::home_fs::write_synced(&tmp, &body)?;
        crate::home_fs::rename(&tmp, &path)
    }
}

/// `<dir>/<harness>.json`. Profile ids are `[a-z0-9-]`; anything else is kept out of the path.
fn cache_path(dir: &Path, harness: &str) -> PathBuf {
    let safe: String = harness
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' })
        .collect();
    dir.join(format!("{safe}.json"))
}

/// A cached ACP list's file: the profile it was probed under, its `(id, name)` pairs,
/// its reasoning effort levels (when any), and the binary and sign-in fingerprints.
#[derive(Serialize, Deserialize)]
struct AcpCacheFile {
    profile: String,
    models: Vec<AcpModel>,
    #[serde(default, skip_serializing_if = "std::collections::HashMap::is_empty")]
    efforts: std::collections::HashMap<String, Vec<String>>,
    #[serde(default, skip_serializing_if = "std::collections::HashMap::is_empty")]
    fast: std::collections::HashMap<String, bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    binary: Option<CacheKey>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    auth: Option<AuthFingerprint>,
    // Older files never recorded the source. A fresh model option can upgrade them.
    #[serde(default)]
    from_model_option: bool,
}

/// One loaded entry from [`AcpCache`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AcpCachedEntry {
    pub profile: String,
    pub list: AcpModelList,
}

/// A list from an ACP answer, kept together with its reasoning levels and source.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AcpModelList {
    pub models: Vec<(String, String)>,
    pub efforts: std::collections::HashMap<String, Vec<String>>,
    /// Whether each model offers a Speed (Fast) switch, where the agent says so per model
    /// (Grok's `_meta.modelOptions`, `hub/meta_fast.rs`). Empty: the agent said nothing.
    pub fast: std::collections::HashMap<String, bool>,
    pub binary: Option<CacheKey>,
    pub(crate) auth: Option<AuthFingerprint>,
    pub from_model_option: bool,
}

#[derive(Serialize, Deserialize)]
struct AcpModel {
    id: String,
    name: String,
}

/// The last list each ACP harness's model probe reported (OpenCode, Gemini, any ACP agent;
/// `hub/model_probe.rs`), one file per harness under `$ACPMUX_HOME/acp-models/`. Those agents
/// name their models only in a live `session/new`, which waits for the login environment, so
/// until it answered the picker showed only "default" (Leo, 2026-11-08: "we know what the
/// models are"). A list is keyed by its profile ([`AcpCache::profile_key`]): one probed under
/// another argv, env or family is never served. A stale list (the agent updated under the same
/// profile) lasts only until the fresh probe replaces it.
pub struct AcpCache {
    dir: PathBuf,
}

impl AcpCache {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir }
    }

    /// `$ACPMUX_HOME/acp-models`.
    pub fn default_dir() -> PathBuf {
        crate::config::home().join("acp-models")
    }

    /// The profile's identity in a cache file: the SHA-256 of its JSON, so the file names no
    /// env value (an API key) of the profile's.
    pub fn profile_key(profile: &crate::config::HarnessProfile) -> String {
        crate::sha256::sha256_hex(&serde_json::to_vec(profile).unwrap_or_default())
    }

    /// Every cached list, by harness. Matched to the profiles later
    /// ([`AcpCache::profile_key`]), since a profile may appear only after the login environment.
    pub fn load_all(&self) -> BTreeMap<String, AcpCachedEntry> {
        let mut out = BTreeMap::new();
        let Ok(entries) = std::fs::read_dir(&self.dir) else { return out };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(harness) = path
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|_| path.extension().is_some_and(|e| e == "json"))
            else {
                continue;
            };
            let Some(file) = std::fs::read(&path)
                .ok()
                .and_then(|body| serde_json::from_slice::<AcpCacheFile>(&body).ok())
            else {
                continue;
            };
            if file.models.is_empty() {
                continue;
            }
            let models = file.models.into_iter().map(|m| (m.id, m.name)).collect();
            out.insert(
                harness.to_owned(),
                AcpCachedEntry {
                    profile: file.profile,
                    list: AcpModelList {
                        models,
                        efforts: file.efforts,
                        fast: file.fast,
                        binary: file.binary,
                        auth: file.auth,
                        from_model_option: file.from_model_option,
                    },
                },
            );
        }
        out
    }

    /// Keeps `models` for `harness`, probed under the profile `profile_key` (write to a
    /// temporary file, then rename).
    pub fn store(
        &self,
        harness: &str,
        profile_key: &str,
        models: &[(String, String)],
    ) -> std::io::Result<()> {
        self.store_entry(
            harness,
            &AcpCachedEntry {
                profile: profile_key.to_owned(),
                list: AcpModelList { models: models.to_vec(), ..Default::default() },
            },
        )
    }

    /// Keeps `entry` for `harness` (models, efforts, and fingerprints; write to a temporary
    /// file, then rename).
    pub fn store_entry(&self, harness: &str, entry: &AcpCachedEntry) -> std::io::Result<()> {
        // A probe that ends after the home was lost never makes it again (`config::mark_home_lost`).
        // Through the folder this daemon holds (`home_fs`), as `Cache::store`.
        crate::config::refuse_lost_home(&self.dir).map_err(std::io::Error::other)?;
        crate::home_fs::create_dir_all(&self.dir, 0o777)?;
        let path = cache_path(&self.dir, harness);
        let tmp = path.with_extension("json.tmp");
        let file = AcpCacheFile {
            profile: entry.profile.clone(),
            models: entry
                .list
                .models
                .iter()
                .map(|(id, name)| AcpModel { id: id.clone(), name: name.clone() })
                .collect(),
            efforts: entry.list.efforts.clone(),
            fast: entry.list.fast.clone(),
            binary: entry.list.binary.clone(),
            auth: entry.list.auth.clone(),
            from_model_option: entry.list.from_model_option,
        };
        crate::home_fs::write_synced(&tmp, &serde_json::to_vec(&file)?)?;
        crate::home_fs::rename(&tmp, &path)
    }
}

/// The live fields of `live` over the `_acpmux/models` entries with the same
/// id or alias: efforts, default effort and fast mode come from the CLI, which knows
/// the version it runs. The CLI's default model moves first (after Claude
/// Code's own "default" choice).
pub fn overlay(models: &mut [Value], live: &[LiveModel]) {
    for entry in models.iter_mut() {
        // By id, or by an alias the curated entry lists (`opus` for `claude-opus-5-5`).
        let names = |m: &LiveModel| {
            entry["id"] == m.id.as_str()
                || entry["aliases"].as_array().is_some_and(|a| a.iter().any(|x| x == m.id.as_str()))
        };
        let Some(model) = live.iter().find(|m| names(m)) else {
            continue;
        };
        if model.is_default {
            entry["isDefault"] = json!(true);
        }
        if !model.efforts.is_empty() {
            entry["efforts"] = json!(model.efforts);
        }
        if let Some(effort) = &model.default_effort {
            entry["defaultEffort"] = json!(effort);
        }
        // An inherited default may have disappeared from this account's menu.
        if let Some(level) = entry["defaultEffort"].as_str()
            && let Some(options) = entry["efforts"].as_array()
            && !options.iter().any(|o| o == level)
            && let Some(row) = entry.as_object_mut()
        {
            row.remove("defaultEffort");
        }
        if let Some(fast) = model.fast {
            entry["fast"] = json!(fast);
        }
        if !model.service_tiers.is_empty()
            || (model.fast == Some(false) && entry.get("serviceTiers").is_some())
        {
            entry["serviceTiers"] = json!(model.service_tiers);
        }
    }
    // Claude Code's own "default" choice names the release it runs, so a picker
    // can show that release ("Opus 5.5") where it would say "Default".
    if let Some(default) = live.iter().find(|m| m.is_default)
        && let Some(choice) = models.iter_mut().find(|m| m["id"] == "default")
        && choice.get("resolvedModel").and_then(Value::as_str).is_none_or(str::is_empty)
    {
        choice["resolvedModel"] = json!(default.id);
    }
    if let Some(default) = live.iter().find(|m| m.is_default)
        && let Some(at) = models.iter().position(|m| m["id"] == default.id.as_str())
    {
        let first = usize::from(models.first().is_some_and(|m| m["id"] == "default"));
        if at > first {
            models[first..=at].rotate_right(1);
        }
    }
}
