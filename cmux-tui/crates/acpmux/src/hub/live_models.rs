//! Part of `Hub`; see `hub/mod.rs`. Live model lists from Claude Code's and
//! Codex's own CLIs (`crate::live_models`): which harnesses get one, the
//! cached lists served at startup, and the probes, all at once.
//!
//! Stale while revalidating: a cached list (its program unchanged) is served
//! from the first `_acpmux/models` on; every probe runs in the background and
//! replaces it. A list that changed is kept on disk and announced to
//! `_acpmux/watch` connections as `_acpmux/harnesses_changed`. Nothing waits
//! on a probe except `_acpmux/models {refresh: true}`.

use super::Hub;
use crate::config::{Config, HarnessKind, HarnessProfile};
use crate::live_models::{Cache, CacheKey, Cli, LiveModel, PROBE_TIMEOUT};
use serde_json::json;
use std::collections::BTreeMap;
use std::sync::{Arc, PoisonError};

/// One live probe: the harness it fills, the CLI, and how to start it.
struct Target {
    harness: String,
    cli: Cli,
    argv: Vec<String>,
    env: BTreeMap<String, String>,
}

pub(super) fn live_cli(name: &str, profile: &HarnessProfile) -> Option<Cli> {
    match profile.kind {
        HarnessKind::ClaudeStdio if !profile.argv.is_empty() => Some(Cli::Claude),
        HarnessKind::Acp if runs_codex(name, profile) => Some(Cli::Codex),
        _ => None,
    }
}

/// Whether an ACP profile runs Codex: its family is `codex`, or it launches `codex app-server`
/// under a family of its own (a gateway wrapper such as `jarvis-codex.sh app-server`).
fn runs_codex(name: &str, profile: &HarnessProfile) -> bool {
    profile.kind == HarnessKind::Acp
        && (crate::config::derive_family(name, profile) == "codex"
            || crate::codex_app_server::is_profile_launch(&profile.argv))
}

/// The program a live list is read from, without resolving a profile launch's credentials
/// (`target` may consult the credential store): Claude Code's own argv, a profile launch's own
/// program (a wrapper such as `jarvis-codex.sh`), else the real `codex`.
fn live_program(cfg: &Config, name: &str, profile: &HarnessProfile) -> Option<String> {
    match live_cli(name, profile)? {
        Cli::Claude => profile.argv.first().cloned(),
        Cli::Codex if crate::codex_app_server::is_profile_launch(&profile.argv) => {
            crate::harness_login::catalog_program(cfg, name, profile)
        }
        Cli::Codex => {
            profile.env.get("CODEX_PATH").cloned().or_else(crate::managed_codex::codex_binary)
        }
    }
}

fn target(cfg: &Config, name: &str, cli: Cli) -> anyhow::Result<Target> {
    let profile =
        cfg.harnesses.get(name).ok_or_else(|| anyhow::anyhow!("no harness named {name}"))?;
    let (argv, env) = match cli {
        Cli::Claude => (profile.argv.clone(), profile.env.clone()),
        Cli::Codex if crate::codex_app_server::is_profile_launch(&profile.argv) => {
            crate::harness_login::catalog_launch(cfg, name, profile)?
        }
        Cli::Codex => {
            let bin = profile
                .env
                .get("CODEX_PATH")
                .cloned()
                .or_else(crate::managed_codex::codex_binary)
                .ok_or_else(|| anyhow::anyhow!("no Codex CLI available"))?;
            (vec![bin], profile.env.clone())
        }
    };
    Ok(Target { harness: name.to_owned(), cli, argv, env })
}

impl Hub {
    /// Limits the model probes to `names` (None: every harness), so a
    /// client that uses a few harnesses (the Chief) never starts the others'
    /// agents at daemon start. Set before `begin_startup`.
    pub fn set_probe_only(&self, names: Option<std::collections::BTreeSet<String>>) {
        *self.probe_only.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = names;
    }

    /// A client now uses `names` too (the Chief's engine set): they join the
    /// probe list and are probed now, in the background, so their model
    /// lists arrive without a daemon restart.
    pub async fn allow_probes(self: &Arc<Self>, names: std::collections::BTreeSet<String>) {
        if let Some(list) =
            self.probe_only.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_mut()
        {
            list.extend(names.iter().cloned());
        }
        let hub = self.clone();
        tokio::spawn(async move { hub.probe_models_with(false, false, Some(names)).await });
    }

    /// Whether the model probes may start harness `name`: never a capture
    /// fixture's (`harness_fixture.rs`), which names no installed program.
    pub(super) fn probes(&self, name: &str) -> bool {
        self.probes_when(name, false)
    }

    /// [`Self::probes`], or for `asked` (a person's Refresh models, `refresh_models`) every
    /// harness but a capture fixture's. The start-time list (`ACPMUX_PROBE_HARNESSES`) only
    /// keeps a client's daemon from starting agents nobody asked for: a Chief daemon listed
    /// Claude alone, so its picker's Antigravity tab read "No models yet" after every refresh
    /// while `agy acp` listed 20 models (2026-12-16).
    pub(super) fn probes_when(&self, name: &str, asked: bool) -> bool {
        !crate::harness_fixture::active().is_some_and(|fixture| fixture.names(name))
            && (asked
                || self
                    .probe_only
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .as_ref()
                    .is_none_or(|names| names.contains(name)))
    }

    /// `ACPMUX_PROBE_HARNESSES`: comma-separated harness names; unset, every harness.
    pub fn probe_only_from_env(value: Option<&str>) -> Option<std::collections::BTreeSet<String>> {
        value.map(|v| {
            v.split(',').map(str::trim).filter(|n| !n.is_empty()).map(str::to_owned).collect()
        })
    }

    /// The live list for `harness`, when one arrived or was cached, fresh or stale
    /// (`model_lists`).
    pub(super) fn live_models_for(&self, harness: &str) -> Option<Vec<LiveModel>> {
        self.model_lists.live(harness)
    }

    /// A Codex chat of `harness` reported its model choices. When they name a model
    /// its live list lacks, Codex changed under an unchanged
    /// program: an update behind a launcher or wrapper script (npm's `codex.js`, whose size and
    /// mtime stay the same, or a `cmux-codex` that execs the real binary), which keeps the cache
    /// key, or a new server catalog. The list is probed again in the background, so a stale
    /// list (GPT-6.1 Sol under Legacy beside GPT-5.6 as current, #38044) lasts until the next
    /// Codex chat starts, not until the daemon restarts. Each missing id causes one probe at
    /// most: the bridge also lists a session's own model when `model/list` hides it, which no
    /// probe will ever add. Claude Code's chats report a fixed list, so only Codex rechecks.
    pub(super) fn recheck_live_models(&self, harness: &str, listed: &[(String, String)]) {
        let Some(live) = self.live_models_for(harness) else { return };
        let missing: Vec<String> = listed
            .iter()
            .map(|(id, _)| id)
            .filter(|id| !id.is_empty() && *id != "default" && !live.iter().any(|m| &m.id == *id))
            .cloned()
            .collect();
        if missing.is_empty() {
            return;
        }
        // Only an ACP profile that runs Codex has a Codex live list (`targets`). A config being
        // written now is skipped; the next report rechecks.
        let codex = self.config.try_read().is_ok_and(|cfg| {
            cfg.harnesses.get(harness).is_some_and(|profile| runs_codex(harness, profile))
        });
        if !codex {
            return;
        }
        {
            let mut seen = self.live_rechecks.lock().unwrap_or_else(PoisonError::into_inner);
            let probed = seen.entry(harness.to_owned()).or_default();
            if missing.iter().all(|id| probed.contains(id)) {
                return;
            }
            probed.extend(missing);
        }
        let (Some(hub), Ok(runtime)) = (
            self.hub_ref.get().and_then(std::sync::Weak::upgrade),
            tokio::runtime::Handle::try_current(),
        ) else {
            return;
        };
        tracing::info!(agent = %harness, "a Codex chat lists models the live list lacks; probing again");
        let name = harness.to_owned();
        runtime.spawn(async move {
            let before = hub.live_models_for(&name);
            let only = std::collections::BTreeSet::from([name.clone()]);
            hub.probe_live_models(true, Some(only)).await;
            let after = hub.live_models_for(&name);
            // Codex changed: pooled sessions still run the Codex that was there before (a
            // spare outlives an update), so none of them is served (as on a config reload).
            if after.is_some() && after != before {
                hub.drain_pool();
            }
        });
    }

    /// The live-list harnesses whose last probe started `LIVE_MAX_AGE` or more
    /// before `now`, claimed so concurrent reads start one probe each.
    pub(super) async fn stale_live_probes(
        &self,
        now: std::time::Instant,
    ) -> std::collections::BTreeSet<String> {
        let names: Vec<String> = {
            let cfg = self.config.read().await;
            cfg.harnesses
                .iter()
                .filter(|(name, p)| live_cli(name, p).is_some())
                .map(|(name, _)| name.clone())
                .collect()
        };
        let names = names.iter().filter(|name| self.probes(name)).map(String::as_str);
        let failed = self.probe_failures_to_reprobe();
        let max_age = super::probe_retry::reprobe_age(&failed);
        self.live_ages
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .claim_due_by(names, now, max_age)
    }

    /// Stale while revalidating, by age: a read of `_acpmux/models` probes each
    /// live list `LIVE_MAX_AGE` old again in the background. A model the CLI
    /// learned since (a new release on the account or the gateway) reaches
    /// open pickers through `_acpmux/harnesses_changed`, with no daemon restart.
    /// And by program, in the same background task, one check at a time: a CLI updated on disk
    /// since its list was read turns that list stale (`changed_live_binaries`) and is probed
    /// again. Neither ever holds the read.
    pub(crate) async fn revalidate_live_models(self: &Arc<Self>) {
        use std::sync::atomic::Ordering;
        let due = self.stale_live_probes(std::time::Instant::now()).await;
        let check = self
            .live_binary_check
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok();
        if due.is_empty() && !check {
            return;
        }
        if !due.is_empty() {
            tracing::info!(agents = ?due, "live model lists are old; probing again");
        }
        let hub = self.clone();
        tokio::spawn(async move {
            let mut due = due;
            if check {
                let changed = hub.changed_live_binaries().await;
                hub.live_binary_check.store(false, Ordering::Release);
                if !changed.is_empty() {
                    tracing::info!(agents = ?changed, "a CLI changed under its live model list; probing again");
                }
                due.extend(changed);
            }
            if !due.is_empty() {
                hub.probe_live_models(false, Some(due)).await;
            }
        });
    }

    /// The live-list harnesses whose program is not the one their list was read from, each
    /// list's program tag invalidated; each update is named once (`claim_binary_change`). A
    /// list whose program had no identity (not a path) is left to the age rule.
    pub(super) async fn changed_live_binaries(&self) -> std::collections::BTreeSet<String> {
        let recorded: Vec<(String, crate::live_models::CacheKey, std::path::PathBuf)> = {
            let cfg = self.config.read().await;
            cfg.harnesses
                .iter()
                .filter(|(name, _)| self.probes(name))
                .filter_map(|(name, profile)| {
                    let program = std::path::PathBuf::from(live_program(&cfg, name, profile)?);
                    let read_from = self.model_lists.live_binary(name)??;
                    Some((name.clone(), read_from, program))
                })
                .collect()
        };
        if recorded.is_empty() {
            return Default::default();
        }
        let now = tokio::task::spawn_blocking(move || {
            recorded
                .into_iter()
                .map(|(harness, read_from, program)| {
                    let current = CacheKey::of(&program);
                    (harness, read_from, current)
                })
                .collect::<Vec<_>>()
        })
        .await
        .unwrap_or_default();
        let mut changed = std::collections::BTreeSet::new();
        for (harness, read_from, current) in now {
            if self.model_lists.claim_binary_change(&harness, &read_from, current) {
                changed.insert(harness);
            }
        }
        changed
    }

    /// Serves the cached lists whose programs are unchanged, stale until their probes answer.
    /// Daemon start, before the login environment and the probes.
    pub(super) async fn load_live_cache(&self) {
        // A capture fixture's harnesses show no list of this host's (`harness_fixture.rs`).
        if crate::harness_fixture::active().is_some() {
            return;
        }
        let cached = tokio::task::spawn_blocking(|| Cache::new(Cache::default_dir()).load_all())
            .await
            .unwrap_or_default();
        self.model_lists.serve_live_from_disk(
            cached.into_iter().map(|(harness, (models, key))| (harness, models, Some(key))),
        );
    }

    /// Probes every live-list harness; with `wait` (someone waits) all at once, returning when
    /// all have answered or timed out; without, through the background CLI gate.
    pub(super) async fn probe_live_models(
        self: &Arc<Self>,
        wait: bool,
        only: Option<std::collections::BTreeSet<String>>,
    ) {
        self.probe_live_models_from(wait, only, None).await;
    }

    /// [`Self::probe_live_models`]; `retry`: the token of the retry it runs (`probe_retry.rs`).
    pub(super) async fn probe_live_models_from(
        self: &Arc<Self>,
        wait: bool,
        only: Option<std::collections::BTreeSet<String>>,
        retry: Option<u64>,
    ) {
        // A live list starts the CLI with its credentials: none while
        // launches are off (cx-9ettq).
        if crate::launch_policy::agent_launch_disabled() {
            tracing::info!("agent launch is disabled; live model probes skipped");
            if let Some(token) = retry
                && let Some(only) = only.as_ref()
            {
                for name in only {
                    self.cancel_probe_retry(name, super::probe_retry::ProbeKind::Live, token).await;
                }
            }
            return;
        }
        // Nor for a capture fixture (`harness_fixture.rs`): its harnesses run nothing,
        // and finding the CLIs would read this host's PATH.
        if crate::harness_fixture::active().is_some() {
            if let Some(token) = retry
                && let Some(only) = only.as_ref()
            {
                for name in only {
                    self.cancel_probe_retry(name, super::probe_retry::ProbeKind::Live, token).await;
                }
            }
            return;
        }
        self.wait_startup().await;
        let cfg = Arc::new(self.config.read().await.clone());
        let scheduled: Vec<_> = cfg
            .harnesses
            .iter()
            .filter(|(name, _)| {
                // A refresh someone waits on (`refresh_models`: `wait`, every harness) lists
                // every harness's models, not only the start-time list's (`probes_when`).
                self.probes_when(name, wait && only.is_none())
                    && only.as_ref().is_none_or(|o| o.contains(*name))
            })
            .filter_map(|(name, profile)| Some((name.clone(), live_cli(name, profile)?)))
            .collect::<Vec<_>>();
        if let Some(token) = retry
            && let Some(only) = only.as_ref()
        {
            for name in only {
                if !scheduled.iter().any(|(scheduled, _)| scheduled == name) {
                    self.cancel_probe_retry(name, super::probe_retry::ProbeKind::Live, token).await;
                }
            }
        }
        let handles: Vec<_> = scheduled
            .into_iter()
            .map(|(name, cli)| {
                let hub = self.clone();
                let cfg = cfg.clone();
                tokio::spawn(async move {
                    hub.live_ages
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .started(&name, std::time::Instant::now());
                    // ProbeStarted, whichever entry point began it (`probe_retry.rs`).
                    let origin = retry.map_or(
                        super::probe_retry::ProbeOrigin::Fresh,
                        super::probe_retry::ProbeOrigin::Retry,
                    );
                    let run =
                        hub.probe_started(&name, super::probe_retry::ProbeKind::Live, origin).await;
                    // Nobody waits on it: one of the daemon's background CLI slots
                    // (`background_cli`), shared with the ACP probes, the harness check and
                    // auto-update; its CLI then runs at background priority.
                    let asker = super::model_probe::asker(wait);
                    let _slot = crate::background_cli::GATE.slot(asker).await;
                    let id = name.clone();
                    // Resolving a profile can consult its credential store. Only do it for a scheduled probe.
                    match tokio::task::spawn_blocking(move || target(&cfg, &id, cli)).await {
                        Ok(Ok(target)) => hub.probe_live(target, asker, run).await,
                        _ => {
                            hub.probe_failed(
                                &name,
                                "could not resolve the harness model probe".into(),
                                super::probe_retry::ProbeKind::Live,
                                run.generation(),
                            )
                            .await;
                        }
                    }
                })
            })
            .collect();
        if wait {
            for handle in handles {
                let _ = handle.await;
            }
        }
    }

    /// The model ids harness `name`'s CLI lists when it runs with `var` (`CLAUDE_CONFIG_DIR`,
    /// `CODEX_HOME`) set to an account's own `home`: what that account's plan offers
    /// (`_acpmux/accounts/models`). None when the harness has no live list (an ACP agent other
    /// than Codex). Read at background priority, under the same MDM bound as the harness's own
    /// list, and kept nowhere here: the caller keeps it.
    pub(crate) async fn probe_account_models(
        self: &Arc<Self>,
        name: &str,
        var: &str,
        home: &std::path::Path,
    ) -> anyhow::Result<Option<Vec<String>>> {
        // As the harness's own lists: nothing while launches are off, nor for a capture fixture.
        if crate::launch_policy::agent_launch_disabled()
            || crate::harness_fixture::active().is_some()
        {
            return Ok(None);
        }
        let target = {
            let cfg = self.config.read().await;
            let Some(profile) = cfg.harnesses.get(name) else { return Ok(None) };
            let Some(cli) = live_cli(name, profile) else { return Ok(None) };
            target(&cfg, name, cli)?
        };
        let mut env = target.env.clone();
        env.insert(var.to_owned(), home.display().to_string());
        let latch = self.off_latch();
        let cwd = tokio::task::spawn_blocking(crate::protected_folders::unattended_cwd)
            .await
            .unwrap_or_else(|_| std::env::temp_dir());
        let listed = match self.probe_bound(&latch, &target.argv) {
            Err(e) => Err(e),
            Ok(mut bound) => {
                let probe = crate::live_models::probe_as(
                    target.cli,
                    &target.argv,
                    &env,
                    &cwd,
                    PROBE_TIMEOUT,
                    crate::background_cli::Asker::Background,
                );
                tokio::select! {
                    listed = probe => listed,
                    () = super::full_access_bound::full_access_forced_off(bound.as_mut()) => {
                        Err(anyhow::anyhow!("MDM forced full access off, which its profile pins"))
                    }
                }
            }
        };
        let folder = cwd.clone();
        let _ = tokio::task::spawn_blocking(move || {
            crate::probe_cleanup::remove_probe_transcripts(&folder)
        })
        .await;
        Ok(Some(listed?.into_iter().map(|m| m.id).collect()))
    }

    async fn probe_live(
        self: &Arc<Self>,
        target: Target,
        asker: crate::background_cli::Asker,
        run: super::probe_retry::ProbeRun,
    ) {
        // MDM's off as the list starts: its one read, taken first (review 120 of #23322).
        let latch = self.off_latch();
        let program = target.argv.first().map(std::path::PathBuf::from);
        // The cache clock and the program's identity before the CLI is asked: a refresh, a
        // profile change or an update while it runs leaves what it read stale (`model_lists`).
        let written = self.model_lists.stamp();
        let binary = match program.clone() {
            Some(program) => {
                tokio::task::spawn_blocking(move || CacheKey::of(&program)).await.ok().flatten()
            }
            None => None,
        };
        // Never the home folder: the agent scans its folder at start (LAUNCH-NO-TCC-PROMPTS).
        let cwd = tokio::task::spawn_blocking(crate::protected_folders::unattended_cwd)
            .await
            .unwrap_or_else(|_| std::env::temp_dir());
        let started = std::time::Instant::now();
        // MDM forces full access off (#23322): a profile pinning it is never started to list its
        // models, and a list that runs when the off lands ends then (`probe_bound`).
        let listed = match self.probe_bound(&latch, &target.argv) {
            Err(e) => Err(e),
            Ok(mut bound) => {
                let probe = crate::live_models::probe_as(
                    target.cli,
                    &target.argv,
                    &target.env,
                    &cwd,
                    PROBE_TIMEOUT,
                    asker,
                );
                tokio::select! {
                    listed = probe => listed,
                    () = super::full_access_bound::full_access_forced_off(bound.as_mut()) => {
                        Err(anyhow::anyhow!("MDM forced full access off, which its profile pins"))
                    }
                }
            }
        };
        // A list call that started a session leaves no transcript behind.
        let folder = cwd.clone();
        let _ = tokio::task::spawn_blocking(move || {
            crate::probe_cleanup::remove_probe_transcripts(&folder)
        })
        .await;
        let harness = target.harness;
        let models = match listed {
            Ok(models) => models,
            Err(e) => {
                tracing::warn!(agent = %harness, error = %format!("{e:#}"), "live model list failed");
                // A cached or reported list stays; retried before the reason shows beside it.
                self.probe_failed(
                    &harness,
                    format!("{e:#}"),
                    super::probe_retry::ProbeKind::Live,
                    run.generation(),
                )
                .await;
                return;
            }
        };
        tracing::info!(agent = %harness, models = models.len(), ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX), "live model list");
        if !self.probe_run_is_current(
            &harness,
            super::probe_retry::ProbeKind::Live,
            run.generation(),
        ) {
            return;
        }
        if let Some(key) = binary.clone() {
            let (name, list) = (harness.clone(), models.clone());
            let version = self
                .health
                .rows()
                .into_iter()
                .find(|row| row.id == harness)
                .and_then(|row| row.version);
            let _ = tokio::task::spawn_blocking(move || {
                Cache::new(Cache::default_dir()).store_with_version(
                    &name,
                    &key,
                    &list,
                    version.as_deref(),
                )
            })
            .await;
        }
        let changed = self.model_lists.put_live(&harness, models, binary, written);
        let state_changed = self.probe_answered_for_generation(
            &harness,
            super::probe_retry::ProbeKind::Live,
            run.generation(),
        );
        let launcher_removed = self.config.write().await.unavailable.remove(&harness).is_some();
        if changed || state_changed || launcher_removed {
            self.announce_harnesses().await;
        }
    }

    /// `_acpmux/harnesses_changed` with the current harness names: a model
    /// list changed, so watchers read `_acpmux/models` again.
    pub(super) async fn announce_harnesses(&self) {
        let cfg = self.config.read().await;
        let names: Vec<&String> = cfg.harnesses.keys().collect();
        self.send_harness_change(
            json!({"harnesses": names, "diagnostics": cfg.profile_diagnostics}),
        );
    }
}
