//! Part of `Hub`; see `hub/mod.rs`. The model catalog of each harness: the ids a profile can
//! run, the lists agents report (`model_lists`), and the probe that asks every ACP harness for
//! its models without creating a session.

use super::model_lists::{AcpFingerprint, AcpListUpdate, Freshness, ListTag};
use super::probe_retry::ProbeOrigin;
use super::*;
use crate::live_models::{AcpCache, AcpCachedEntry, AcpModelList};
use std::sync::PoisonError;

#[derive(Default)]
struct ModelReport {
    reported: usize,
    update: Option<AcpListUpdate>,
}

impl ModelReport {
    fn changed(&self) -> bool {
        self.update.as_ref().is_some_and(|update| update.changed)
    }
}

impl Hub {
    /// Every model id a profile can run: declared in config, then reported
    /// (Claude's static list for the stdio backend).
    pub async fn catalog_ids(&self, profile: &str) -> Vec<String> {
        // A chat's start reads the list: deferred probes may start (`wait_kept_list_probe`).
        self.open_kept_list_probes();
        let cfg = self.config.read().await;
        let Some(p) = cfg.harnesses.get(profile) else { return vec![] };
        let mut ids: Vec<String> = p.models.iter().map(|m| m.id().to_owned()).collect();
        match p.kind {
            crate::config::HarnessKind::ClaudeStdio => {
                ids.extend(crate::claude_stdio::models().iter().map(|(id, _)| id.to_string()))
            }
            crate::config::HarnessKind::Acp => {
                ids.extend(self.model_lists.acp(profile).into_iter().flatten().map(|(id, _)| id))
            }
            crate::config::HarnessKind::Terminal => {}
        }
        ids.extend(super::models_view::curated_ids(&self.catalog, profile, p));
        ids.dedup();
        ids
    }

    /// Remember the models an agent lists so the picker can show them for
    /// harnesses without a live session. When a live session reports a changed
    /// list or effort set (e.g. after a harness upgrade or account sign-in),
    /// persists the update to disk and announces `_acpmux/harnesses_changed`.
    pub(super) fn remember_models(&self, agent: &str, meta: &SessionMeta) {
        let now = self.model_lists.stamp();
        // The binary this chat's agent runs: a report from an updated harness is that binary's,
        // never the kept list's, so its models and levels replace the old ones at once and the
        // fallback guard compares real identities (it read every report as the kept binary's).
        let fingerprint = self.report_fingerprint(agent, &meta.harness_argv);
        let report = self.remember_models_from_with(
            agent,
            meta.config_options.as_deref(),
            meta.models.as_ref(),
            fingerprint,
            now,
        );
        if report.update.as_ref().is_some_and(|update| update.changed || update.upgraded)
            && let (Some(hub), Ok(runtime)) = (
                self.hub_ref.get().and_then(std::sync::Weak::upgrade),
                tokio::runtime::Handle::try_current(),
            )
        {
            let changed = report.changed();
            let name = agent.to_owned();
            runtime.spawn(async move {
                let profile = { hub.config.read().await.harnesses.get(&name).cloned() };
                if let Some(profile) = profile
                    && profile.kind == crate::config::HarnessKind::Acp
                {
                    hub.keep_probed_models(&name, &profile, changed).await;
                }
            });
        }
    }

    /// The fingerprint a chat's report of `agent` is kept under: the binary its `argv` runs now,
    /// with the kept list's sign-in fingerprint (a chat's report says nothing new of the sign-in).
    /// None, so the kept fingerprint stays, when the program cannot be read or is the kept one.
    fn report_fingerprint(&self, agent: &str, argv: &[String]) -> Option<AcpFingerprint> {
        let resolved = self.resolved_launcher_argv(argv.to_vec());
        let binary = crate::live_models::CacheKey::of(std::path::Path::new(resolved.first()?))?;
        let (kept_binary, kept_auth) = self.model_lists.acp_fingerprint(agent)?;
        (kept_binary.as_ref() != Some(&binary)).then_some((Some(binary), kept_auth))
    }

    /// Whether the list `agent` reported is not the one served before (none, the disk copy, or
    /// an earlier report): only then do watchers hear of it (`keep_probed_models`). `written`:
    /// the cache clock (`model_lists`) when the report was asked for, so a refresh or a profile
    /// change since leaves the list stale.
    #[cfg(all(test, acpmux_tests_hub))]
    fn remember_models_from(
        &self,
        agent: &str,
        config_options: Option<&Value>,
        models: Option<&Value>,
        written: cmux_tag_cache::Stamp,
    ) -> bool {
        self.remember_models_from_with(agent, config_options, models, Some((None, None)), written)
            .changed()
    }

    fn remember_models_from_with(
        &self,
        agent: &str,
        config_options: Option<&Value>,
        models: Option<&Value>,
        fingerprint: Option<AcpFingerprint>,
        written: cmux_tag_cache::Stamp,
    ) -> ModelReport {
        self.remember_models_from_walked(
            agent,
            config_options,
            models,
            Default::default(),
            Default::default(),
            fingerprint,
            written,
        )
    }

    /// `walked`: the levels a probe learned by selecting each model (`model_probe_efforts`),
    /// kept beside the ones the answer named.
    fn remember_models_from_walked(
        &self,
        agent: &str,
        config_options: Option<&Value>,
        models: Option<&Value>,
        walked: std::collections::HashMap<String, Vec<String>>,
        walked_fast: std::collections::HashMap<String, bool>,
        fingerprint: Option<AcpFingerprint>,
        written: cmux_tag_cache::Stamp,
    ) -> ModelReport {
        let options = config_options.and_then(Value::as_array);
        let mut list = options
            .and_then(|opts| {
                opts.iter().find(|o| o.get("id").and_then(Value::as_str) == Some("model"))
            })
            .map(crate::model_catalog::choices)
            .unwrap_or_default();
        let from_model_option = !list.is_empty();
        let available = models.and_then(|m| m.get("availableModels")).and_then(Value::as_array);
        if !from_model_option && let Some(available) = available {
            for m in available {
                let v = m.get("modelId").and_then(Value::as_str).unwrap_or("").to_owned();
                let n = m.get("name").and_then(Value::as_str).unwrap_or(&v).to_owned();
                list.push((v, n));
            }
        }
        if list.is_empty() {
            return ModelReport::default();
        }
        self.recheck_live_models(agent, &list);
        let reported = list.len();
        // Fallback ids stay as the agent listed them: each is selectable as it is.
        let mut efforts = if from_model_option {
            crate::model_catalog::variant_efforts(&list, models)
        } else {
            Default::default()
        };
        if let Some((model, levels)) =
            options.and_then(|opts| crate::model_catalog::option_efforts(opts, models))
        {
            efforts.entry(model).or_insert(levels);
        }
        for (model, levels) in walked {
            efforts.entry(model).or_insert(levels);
        }
        // Grok lists each model's levels on the model itself (`meta_effort.rs`).
        for (model, levels) in super::meta_effort::catalog_efforts(models) {
            efforts.entry(model).or_insert(levels);
        }
        let mut fast = super::meta_fast::catalog_fast(models);
        walked_fast.into_iter().for_each(|(m, h)| {
            fast.entry(m).or_insert(h);
        });
        // A resumed chat can omit availableModels. Keep the levels it did not report.
        let update = self.model_lists.put_acp_with(
            agent,
            AcpModelList { models: list, efforts, fast, from_model_option, ..Default::default() },
            fingerprint,
            reported,
            available.is_some(),
            written,
        );
        ModelReport { reported, update }
    }

    /// Startup's model lists from disk: the live lists, then the ACP probes'. A models read
    /// waits for them (`wait_model_caches`): answered first it named only "default", and the
    /// list served after it announced nothing, so a pane with no copy of its own stayed empty.
    pub(super) async fn load_model_caches(&self) {
        self.load_live_cache().await;
        self.load_acp_cache().await;
        self.model_caches_ready.send_replace(true);
    }

    #[cfg(test)]
    pub(super) async fn load_model_caches_from(&self, dir: std::path::PathBuf) {
        self.load_acp_cache_from(dir).await;
        self.model_caches_ready.send_replace(true);
    }

    /// Until startup has served the disk lists (`load_model_caches`), a few file reads at most.
    pub(crate) async fn wait_model_caches(&self) {
        let _ = self.model_caches_ready.subscribe().wait_for(|ready| *ready).await;
    }

    /// Reads the ACP lists earlier probes kept (`live_models::AcpCache`) and serves each whose
    /// profile is unchanged. Daemon start, before the login environment and the probes, so the
    /// first `_acpmux/models` names OpenCode's or Gemini's models, not only "default"; the
    /// probe still runs and replaces the list.
    pub(super) async fn load_acp_cache(&self) {
        self.load_acp_cache_from(AcpCache::default_dir()).await;
    }

    pub(super) async fn load_acp_cache_from(&self, dir: std::path::PathBuf) {
        // A capture fixture's harnesses show no list of this host's (`harness_fixture.rs`).
        if crate::harness_fixture::active().is_some() {
            return;
        }
        // The sign-in refusals a start skips are kept beside the lists (`probe_start_skip.rs`).
        let signed_out_dir = dir.clone();
        let (cached, signed_out) = tokio::task::spawn_blocking(move || {
            let signed_out = probe_start_skip::load(&dir);
            (AcpCache::new(dir).load_all(), signed_out)
        })
        .await
        .unwrap_or_default();
        self.keep_signed_out(signed_out_dir, signed_out);
        // Disk entries carry no effort option, so keep their model ids as saved.
        *self.acp_cached.lock().unwrap_or_else(PoisonError::into_inner) =
            cached.into_iter().collect();
        let cfg = self.config.read().await;
        self.serve_acp_cache(&cfg.harnesses);
    }

    /// Serves the disk copy (`model_lists`, stale) for each ACP profile that has no list yet and
    /// was probed under the same profile. Also after a catalog reload: a profile found on the
    /// login PATH appears only then. Restores cached reasoning efforts so the picker never shows
    /// "None" before the background probe finishes.
    pub(super) fn serve_acp_cache(
        &self,
        harnesses: &std::collections::BTreeMap<String, HarnessProfile>,
    ) {
        let cached = self.acp_cached.lock().unwrap_or_else(PoisonError::into_inner);
        if cached.is_empty() {
            return;
        }
        let lists: Vec<_> = harnesses
            .iter()
            .filter_map(|(name, profile)| {
                if profile.kind != crate::config::HarnessKind::Acp {
                    return None;
                }
                let entry = cached.get(name)?;
                if entry.profile != AcpCache::profile_key(profile) {
                    return None;
                }
                Some((name.clone(), entry.list.clone()))
            })
            .collect();
        drop(cached);
        self.model_lists.serve_acp_from_disk_with(lists);
    }

    /// A probe of `name` under `profile` answered: its list goes to disk when the disk copy is
    /// not the same, and watchers hear `_acpmux/harnesses_changed` only when the served list
    /// `changed`, so a probe that confirms the cached list, or a repeat probe, announces nothing.
    async fn keep_probed_models(
        self: &Arc<Self>,
        name: &str,
        profile: &HarnessProfile,
        changed: bool,
    ) {
        let dir = AcpCache::default_dir();
        self.keep_probed_models_in(dir, name, profile, changed).await;
    }

    pub(super) async fn keep_probed_models_in(
        self: &Arc<Self>,
        dir: std::path::PathBuf,
        name: &str,
        profile: &HarnessProfile,
        changed: bool,
    ) {
        let hub = self.clone();
        let (harness, profile) = (name.to_owned(), profile.clone());
        let stored = tokio::task::spawn_blocking(move || -> std::io::Result<()> {
            let _write = hub.acp_cache_write.lock().unwrap_or_else(PoisonError::into_inner);
            let list = {
                let cfg = hub.config.blocking_read();
                if cfg.harnesses.get(&harness) != Some(&profile) {
                    return Ok(());
                }
                hub.model_lists.acp_list(&harness)
            };
            let Some(list) = list else { return Ok(()) };
            let entry = AcpCachedEntry { profile: AcpCache::profile_key(&profile), list };
            if hub.acp_cached.lock().unwrap_or_else(PoisonError::into_inner).get(&harness)
                != Some(&entry)
            {
                AcpCache::new(dir).store_entry(&harness, &entry)?;
                hub.acp_cached
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .insert(harness, entry);
            }
            Ok(())
        })
        .await;
        if let Ok(Err(e)) = stored {
            tracing::warn!(agent = %name, error = %e, "model list not kept");
        }
        if changed {
            self.announce_harnesses().await;
        }
    }

    /// Ask every ACP harness for its model list once, without creating an
    /// acpmux session: spawn, `initialize`, `session/new`, read the models,
    /// kill. Codex, OpenCode and Gemini only reveal models this way. Runs in
    /// the background at daemon start so the picker is full before the first
    /// session exists.
    pub async fn probe_models(self: &Arc<Self>) {
        self.probe_models_with(false, false, None).await;
    }

    /// `daemon models --refresh` (the picker's Refresh models): every list turns stale (one
    /// invalidation, `model_lists`), every harness is probed again, and this caller waits for the
    /// answers (bounded). Nothing is forgotten: every other read meanwhile (a picker open, a start
    /// default, a model hint) is served the lists it had until each probe answers.
    pub async fn refresh_models(self: &Arc<Self>) {
        self.model_lists.invalidate(ListTag::Every);
        self.probe_models_with(true, true, None).await;
    }

    /// [`Self::refresh_models`] of `harnesses` alone (`_acpmux/models {refresh: true,
    /// harnesses}`): a picker that refreshes the tab it shows asks that harness again, as a
    /// person (no background slot), and starts no other harness's CLI.
    pub async fn refresh_models_of(
        self: &Arc<Self>,
        harnesses: std::collections::BTreeSet<String>,
    ) {
        if harnesses.is_empty() {
            return;
        }
        for name in &harnesses {
            self.model_lists.invalidate(ListTag::Profile(name.clone()));
        }
        self.probe_models_with(true, true, Some(harnesses)).await;
    }

    /// `only`: probe these harnesses alone (`allow_probes`); None: every
    /// harness the probe list allows.
    pub(super) async fn probe_models_with(
        self: &Arc<Self>,
        force: bool,
        wait: bool,
        only: Option<std::collections::BTreeSet<String>>,
    ) {
        self.probe_models_kinds(force, wait, only, true, None).await;
    }

    /// [`Self::probe_models_with`] without Claude Code's and Codex's live lists: an ACP probe's
    /// retry (`probe_retry.rs`) runs its own kind alone.
    pub(super) async fn probe_acp_models(
        self: &Arc<Self>,
        force: bool,
        wait: bool,
        only: Option<std::collections::BTreeSet<String>>,
        retry: Option<u64>,
    ) {
        self.probe_models_kinds(force, wait, only, false, retry).await;
    }

    async fn probe_models_kinds(
        self: &Arc<Self>,
        force: bool,
        wait: bool,
        only: Option<std::collections::BTreeSet<String>>,
        with_live: bool,
        retry: Option<u64>,
    ) {
        // A probe starts the agent: none while launches are off (cx-9ettq).
        if crate::launch_policy::agent_launch_disabled() {
            tracing::info!("agent launch is disabled; model probes skipped");
            if let Some(token) = retry
                && let Some(only) = only.as_ref()
            {
                for name in only {
                    self.cancel_probe_retry(name, super::probe_retry::ProbeKind::Acp, token).await;
                }
            }
            return;
        }
        let picked = |n: &str| only.as_ref().is_none_or(|o| o.contains(n));
        // A person's Refresh models (waited on: `refresh_models`, every harness, or
        // `refresh_models_of`, the ones they named) probes them, those a client's start-time list
        // left out included (`probes_when`).
        let asked = wait;
        let (agents, default): (Vec<(String, HarnessProfile)>, Option<String>) = {
            let cfg = self.config.read().await;
            // A stale list (served from disk, its profile changed) is probed again all the same
            // (stale while revalidating); a fresh one only when forced.
            let agents = cfg
                .harnesses
                .iter()
                .filter(|(n, p)| {
                    p.kind == crate::config::HarnessKind::Acp
                        && (force || self.model_lists.acp_freshness(n) != Freshness::Fresh)
                        && self.probes_when(n, asked)
                        && picked(n)
                })
                .map(|(n, p)| (n.clone(), p.clone()))
                .collect();
            (agents, cfg.default_harness.clone())
        };
        // Nobody waits on it: no probe that cannot answer (`probe_start_skip.rs`), and the
        // person's own harnesses take the gate first (`probe_order.rs`).
        let agents = self.probes_to_run(agents, default.as_deref(), wait, only.is_none()).await;
        if let Some(token) = retry
            && let Some(only) = only.as_ref()
        {
            for name in only {
                if !agents.iter().any(|(scheduled, _)| scheduled == name) {
                    self.cancel_probe_retry(name, super::probe_retry::ProbeKind::Acp, token).await;
                }
            }
        }
        // Claude Code's and Codex's own lists, beside the ACP probes.
        let mut handles = Vec::new();
        if with_live {
            let hub = self.clone();
            let only = only.clone();
            handles.push(tokio::spawn(async move { hub.probe_live_models(wait, only).await }));
        }
        // Each probe joins the gate's queue after the one before it in `agents`' order.
        let mut turns = probe_order::Turns::default();
        for (name, profile) in agents {
            let hub = self.clone();
            let turn = turns.next();
            handles.push(tokio::spawn(async move {
                // ProbeStarted, whichever entry point began it (`probe_retry.rs`): Checking until
                // this task ends, and a fresh episode unless it is a retry's own.
                let origin = retry.map_or(ProbeOrigin::Fresh, ProbeOrigin::Retry);
                let run = hub.probe_started(&name, super::probe_retry::ProbeKind::Acp, origin).await;
                // Probes spawn agents: wait for the login environment.
                hub.wait_startup().await;
                // Waits for the lists' first read, or the startup bound (`wait_kept_list_probe`).
                hub.wait_kept_list_probe(wait).await;
                // Nobody waits on it: one of the daemon's background CLI slots, shared with the
                // live lists, the harness check and auto-update (`background_cli`); its 60 s
                // bound starts then. A refresh someone waits on takes none.
                let _slot = turn.slot(asker(wait)).await;
                // Resolved here, once, so neither this probe nor a later
                // session spawn launches through npx.
                hub.resolve_launcher(&profile.argv).await;
                match tokio::time::timeout(
                    std::time::Duration::from_secs(60),
                    hub.probe_one_at(&name, &profile, !wait, Some(run.generation())),
                )
                .await
                {
                    Ok(Ok((reported_models, kept_models))) => {
                        tracing::info!(agent = %name, reported_models, kept_models, "model probe done");
                        let family = profile.family.as_deref().unwrap_or(&name);
                        hub.record_probe_sign_in(&name, family, reported_models);
                        hub.clear_probe_error_for_run(
                            &name,
                            super::probe_retry::ProbeKind::Acp,
                            run.generation(),
                        )
                        .await;
                    }
                    Ok(Err(e)) => {
                        tracing::warn!(agent = %name, error = %e, "model probe failed");
                        let reason = hub.explain_probe_failure(&name, format!("{e:#}"));
                        // Retried before it stands: one failed try is no unavailable harness.
                        hub.probe_failed(
                            &name,
                            reason,
                            super::probe_retry::ProbeKind::Acp,
                            run.generation(),
                        )
                        .await;
                    }
                    Err(_) => {
                        tracing::warn!(agent = %name, "model probe timed out");
                        let reason = hub.explain_probe_failure(
                            &name,
                            "the model probe timed out after 60 s".into(),
                        );
                        hub.probe_failed(
                            &name,
                            reason,
                            super::probe_retry::ProbeKind::Acp,
                            run.generation(),
                        )
                        .await;
                    }
                }
            }));
        }
        if wait {
            for h in handles {
                let _ = h.await;
            }
        }
    }

    /// A background probe waits until the model list is first read (`models_catalog`: a picker,
    /// a completion; `catalog_ids`: a chat's start) or `KEPT_LIST_PROBE_DEFER` after startup,
    /// whichever is first, whether its list is kept (on disk from an earlier run, or probed
    /// already) or missing. A fresh Cloud VM's daemon started two `opencode acp` probes at once in
    /// its first 25 s, at 75 to 88% of a core each, while the machine's first commands ran; the
    /// kept lists were served all along. A new 2-CPU VM has no kept list: its `gemini` probe ran
    /// at once and held a whole core 19 s into the machine's life, while its first network
    /// answers waited on the guest. A missing list shows "default" until the probe answers, as
    /// for a failed probe; the read that wants it is the event that starts the probe, so a read
    /// never waits behind this. A probe someone waits on (`refresh_models`) starts at once.
    pub(super) async fn wait_kept_list_probe(&self, wait: bool) {
        if wait {
            return;
        }
        let mut open = self.kept_list_probes.subscribe();
        loop {
            if *open.borrow_and_update() {
                return;
            }
            let bound = *self.kept_list_probe_bound.lock().unwrap_or_else(|e| e.into_inner());
            match bound {
                Some(at) => tokio::select! {
                    changed = open.changed() => if changed.is_err() { return },
                    () = tokio::time::sleep_until(at) => {
                        self.open_kept_list_probes();
                        return;
                    }
                },
                None => {
                    if open.changed().await.is_err() {
                        return;
                    }
                }
            }
        }
    }

    /// The model list was read, or the startup bound passed: kept lists' probes may start.
    pub(super) fn open_kept_list_probes(&self) {
        self.kept_list_probes.send_if_modified(|open| !std::mem::replace(open, true));
    }

    /// Startup is done: open kept lists' probes after `after` at the latest. A deadline that only
    /// waiting probes sleep to: a task that slept it out woke an idle daemon with no kept list
    /// (daemon_idle, 2026-11-29). Probes waiting already are woken to take it.
    pub(super) fn open_kept_list_probes_after(self: &Arc<Self>, after: std::time::Duration) {
        *self.kept_list_probe_bound.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(tokio::time::Instant::now() + after);
        self.kept_list_probes.send_modify(|_| {});
    }

    #[cfg(test)]
    pub(super) async fn probe_one(
        self: &Arc<Self>,
        name: &str,
        profile: &HarnessProfile,
    ) -> anyhow::Result<(usize, usize)> {
        self.probe_one_at(name, profile, false, None).await
    }

    /// `quiet`: nobody waits on this probe, so its agent runs in the background class
    /// (`CpuClass::Background`: Linux's agent nice, macOS's background class) from its spawn.
    async fn probe_one_at(
        self: &Arc<Self>,
        name: &str,
        profile: &HarnessProfile,
        quiet: bool,
        generation: Option<u64>,
    ) -> anyhow::Result<(usize, usize)> {
        self.acp_ages
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .started(name, std::time::Instant::now());
        // MDM's off as the probe starts: its one read, taken first (review 120). An off that holds
        // or begins while it runs ends it once its harness reported full access, an unset after it
        // too (reviews 71 and 73 of #23322).
        let latch = self.off_latch();
        // The cache clock before the agent is asked: a refresh or a profile change while it runs
        // leaves what it read stale (`model_lists`).
        let written = self.model_lists.stamp();
        let (tx, mut rx) = tokio::sync::mpsc::channel(64);
        // What the harness reports while its session starts (`StartReports`, reviews 41 and 46 of
        // #23322). The tap sees each line before its answer is handed back, so none sent before
        // that answer is missed.
        let reports =
            Arc::new(std::sync::Mutex::new(super::full_access_bound::StartReports::default()));
        // Notified on each report of full access: a probe ends on one under MDM's off (review 71).
        let reported = Arc::new(tokio::sync::Notify::new());
        let (seen, notify) = (reports.clone(), reported.clone());
        // Options an agent names only in an update before its answer (Kiro's models).
        let early = early_options::EarlyOptions::default();
        let early_seen = early.clone();
        let tap: crate::agent::Tap = Arc::new(move |dir, msg, _| {
            if let (Direction::In, Message::Notification { method: m, params: Some(params) }) =
                (dir, msg)
                && m == method::SESSION_UPDATE
            {
                early_seen.note(params);
                seen.lock().unwrap_or_else(|e| e.into_inner()).note(params);
                if super::full_access_bound::StartReports::reports_full_access(params) {
                    notify.notify_one();
                }
            }
            true
        });
        // Never the home folder: the agent scans its folder at start (LAUNCH-NO-TCC-PROMPTS).
        let cwd = tokio::task::spawn_blocking(crate::protected_folders::unattended_cwd)
            .await
            .unwrap_or_else(|_| std::env::temp_dir());
        // MDM forces full access off (#23322): a profile pinning it is never started to probe,
        // and a probe that runs when the off lands ends then (`probe_bound`).
        let mut bound =
            self.probe_bound(&latch, &profile.argv).map_err(|e| anyhow::anyhow!("{name}: {e}"))?;
        let mut resolved = profile.clone();
        resolved.argv = self.resolved_launcher_argv(resolved.argv);
        // Nobody asked it to sign in: no Touch ID or keychain credential helper (LAUNCH-NO-CREDENTIAL-PROMPTS).
        resolved.env = crate::unattended_credentials::guarded(&resolved.env);
        // Snapshot the binary and auth-file identities before spawning: an upgrade or sign-in
        // after this point will be detected on the next `_acpmux/models` read.
        let program = resolved.argv.first().map(std::path::PathBuf::from);
        let family = crate::config::derive_family(name, profile);
        let probed_family = family.clone();
        let walks = efforts::probe_walks(name, profile);
        let mut env = profile.env.clone();
        let places = matches!(probed_family.as_str(), "antigravity" | "openrouter")
            .then_some(crate::routes::places(&*self.config.read().await));
        let probe_places = places.clone();
        let (binary, auth, owed, signed_in_on_file) = tokio::task::spawn_blocking(move || {
            if family == "antigravity"
                && let Some((dir, state)) = &probe_places
            {
                early_options::apply_antigravity_route_env(dir.as_deref(), state, &mut env);
            }
            let binary = program.as_deref().and_then(crate::live_models::CacheKey::of);
            let auth = crate::harness_health::agent_files::auth_fingerprint(&family, &env);
            let owed = efforts::setup_owed_refusal(&family, program.as_deref(), &env);
            (binary, auth, owed, efforts::signed_in_on_file(&family, program.as_deref(), &env))
        })
        .await
        .unwrap_or((None, None, None, None));
        self.remember_probe_stamps(name, binary.as_ref(), auth.as_ref());
        // Watched above: once its setup writes the file, the next read probes it again.
        if let Some(refusal) = owed {
            anyhow::bail!(refusal);
        }
        if let Some((dir, state)) = places {
            let mut probe_env = resolved.env.clone();
            let family = probed_family.clone();
            if let Ok(updated) = tokio::task::spawn_blocking(move || {
                early_options::apply_probe_route_env(
                    &family,
                    dir.as_deref(),
                    &state,
                    &mut probe_env,
                );
                probe_env
            })
            .await
            {
                resolved.env = updated;
            }
        }
        let child = crate::agent::ChildAgent::spawn(name, &resolved, &cwd, tx, tap).await?;
        if quiet && let Some(pid) = child.pid {
            crate::cpu_class::CpuClass::Background.enter(pid);
        }
        // A probe dropped before its end below (the 60 s bound in `probe_models`, a stopping
        // daemon's runtime) would leave its agent running for good: the agent's exit watcher
        // holds it, so its child's `kill_on_drop` never fires. The group ends on that drop.
        #[cfg(unix)]
        let mut group = EndGroupOnDrop(child.pid.and_then(|p| i32::try_from(p).ok()));
        // Drain anything the agent sends so its writer never blocks.
        let drain = tokio::spawn(async move { while rx.recv().await.is_some() {} });
        let listed = tokio::time::timeout(std::time::Duration::from_secs(50), async {
            child
                .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientCapabilities": {"_meta": {"parameterizedModelPicker": true}}, "clientInfo": {"name": "acpmux", "version": env!("CARGO_PKG_VERSION")}}))
                .await
                .map_err(|e| anyhow::anyhow!(e.to_string()))?;
            let res = child
                .request(method::SESSION_NEW, json!({"cwd": cwd, "mcpServers": []}))
                .await
                .map_err(|e| {
                    let message = e.to_string();
                    // Gemini CLI signed out names a key; its own Google sign-in clears it.
                    anyhow::anyhow!(
                        efforts::signed_out_refusal(&probed_family, &message, signed_in_on_file)
                            .unwrap_or(message)
                    )
                })?;
            let res = early.into_answer(res);
            // oh-my-pi or Hermes with no model provider lists no model at all, Prime Agent only Prime
            // Inference's default: a sign-in owed.
            if let Some(refusal) =
                efforts::no_provider_refusal(&probed_family, &res, signed_in_on_file)
            {
                anyhow::bail!(refusal);
            }
            if let Some(retryable) =
                efforts::antigravity_empty_retryable(&probed_family, &res, signed_in_on_file)
            {
                anyhow::bail!(retryable);
            }
            // MDM forces full access off (#23322, review 32): a session that came up in it (its
            // mode or a config option, a profile that pins nothing included) keeps nothing. Read
            // once it answered, so an off that landed during the handshake counts.
            let mut view =
                super::full_access_bound::FullAccessView::of_session_new(&profile.argv, Some(&res));
            view.reported = reports.lock().unwrap_or_else(|e| e.into_inner()).of_answer(Some(&res));
            if latch.off() && super::full_access_bound::runs_full_access(&view).is_some() {
                anyhow::bail!("{name}: its session came up in full access, which MDM forces off");
            }
            let (walked, walked_fast) = efforts::collect(&probed_family, walks, &child, &res).await;
            // Whether this run's answer ended its episode as its list landed.
            let mut answered = false;
            // The config read ends before the announcement, which reads it again.
            let remembered = {
                let cfg = self.config.read().await;
                (cfg.harnesses.get(name) == Some(profile)
                    && generation.is_none_or(|generation| {
                        self.probe_run_is_current(
                            name,
                            super::probe_retry::ProbeKind::Acp,
                            generation,
                        )
                    }))
                .then(|| {
                    let report = self.remember_models_from_walked(
                        name,
                        res.get("configOptions").filter(|v| !v.is_null()),
                        res.get("models").filter(|v| !v.is_null()),
                        walked,
                        walked_fast,
                        Some((binary, auth)),
                        written,
                    );
                    // The run's refusal ends in the step its list lands, with no await between:
                    // a reader that saw the list never reads the refusal it answered.
                    answered = generation.is_some_and(|generation| {
                        self.probe_answered_for_generation(
                            name,
                            super::probe_retry::ProbeKind::Acp,
                            generation,
                        )
                    });
                    report
                })
            };
            // The answer's modes and option definitions: a new chat's choices before any chat of
            // the harness reports them (`reported_options`). Only for the profile it probed.
            let choices = remembered.is_some().then(|| {
                let field = |key: &str| res.get(key).filter(|v| !v.is_null()).cloned();
                let mut modes = field("modes");
                if let Some(m) = modes.as_mut() {
                    let family = crate::config::derive_family(name, profile);
                    super::start_mode::augment_standin_modes(&family, m);
                }
                let choices = (modes, field("configOptions"));
                let mut kept = self.probed_choices.lock().unwrap_or_else(PoisonError::into_inner);
                kept.insert(name.to_owned(), choices.clone()) != Some(choices)
            });
            if let Some(report) = &remembered {
                self.keep_probed_models(name, profile, report.changed() || choices == Some(true))
                    .await;
            }
            if answered {
                self.announce_harnesses().await;
            }
            let reported_models = remembered.map_or(0, |report| report.reported);
            let kept_models = self.model_lists.acp(name).map_or(0, |list| list.len());
            Ok((reported_models, kept_models))
        });
        let result = tokio::select! {
            listed = listed => listed,
            () = super::full_access_bound::full_access_forced_off(bound.as_mut()) => {
                Ok(Err(anyhow::anyhow!("{name}: MDM forced full access off, which its profile pins")))
            }
            () = latch.reported_under_off(&reported, || {
                reports.lock().unwrap_or_else(|e| e.into_inner()).of(None)
            }) => {
                Ok(Err(anyhow::anyhow!("{name}: its harness reported full access, which MDM forces off")))
            }
        };
        child.kill().await;
        #[cfg(unix)]
        group.disarm();
        drain.abort();
        // The probe's session leaves no transcript behind (it listed as an empty chat).
        let folder = cwd.clone();
        let _ = tokio::task::spawn_blocking(move || {
            crate::probe_cleanup::remove_probe_transcripts(&folder)
        })
        .await;
        result.map_err(|_| anyhow::anyhow!("model probe timed out"))?
    }

    /// ACP harnesses (not already covered by `live_models`) whose last probe started
    /// `LIVE_MAX_AGE` or more before `now`, claimed so concurrent reads start one probe each.
    pub(super) async fn stale_acp_probes(
        &self,
        now: std::time::Instant,
    ) -> std::collections::BTreeSet<String> {
        let names: Vec<String> = {
            let cfg = self.config.read().await;
            cfg.harnesses
                .iter()
                .filter(|(name, p)| {
                    p.kind == crate::config::HarnessKind::Acp
                        && super::live_models::live_cli(name, p).is_none()
                })
                .map(|(name, _)| name.clone())
                .collect()
        };
        let names = names.iter().filter(|name| self.probes(name)).map(String::as_str);
        let failed = self.probe_failures_to_reprobe();
        let max_age = super::probe_retry::reprobe_age(&failed);
        self.acp_ages
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .claim_due_by(names, now, max_age)
    }

    /// ACP harnesses whose executable binary or auth files changed on disk since their model list
    /// was probed, each list marked stale while still served and claimed once per new state.
    pub(super) async fn changed_acp_fingerprints(&self) -> std::collections::BTreeSet<String> {
        let (routes_dir, routes_state, recorded): (_, _, Vec<_>) = {
            let cfg = self.config.read().await;
            let (routes_dir, routes_state) = crate::routes::places(&cfg);
            let recorded = cfg
                .harnesses
                .iter()
                .filter(|(name, p)| {
                    p.kind == crate::config::HarnessKind::Acp
                        && super::live_models::live_cli(name, p).is_none()
                        && self.probes(name)
                })
                .filter_map(|(name, profile)| {
                    let (read_binary, read_auth) = match self.model_lists.acp_fingerprint(name) {
                        Some(read) => read,
                        // No list: its last probe failed or listed nothing (an `agy` older than
                        // 1.5.0 has no `agy acp`; a signed-out one lists no models). The binary
                        // that probe ran is the one an update replaces.
                        // The auth files it saw stand in too: a sign-in after it is seen at once.
                        None => self.probed_stamps(name),
                    };
                    if read_binary.is_none() && read_auth.is_none() {
                        return None;
                    }
                    let resolved_argv = self.resolved_launcher_argv(profile.argv.clone());
                    let program = resolved_argv.first().map(std::path::PathBuf::from);
                    let family = crate::config::derive_family(name, profile);
                    Some((
                        name.clone(),
                        read_binary,
                        read_auth,
                        program,
                        family,
                        profile.env.clone(),
                    ))
                })
                .collect();
            (routes_dir, routes_state, recorded)
        };
        if recorded.is_empty() {
            return Default::default();
        }
        let now = tokio::task::spawn_blocking(move || {
            recorded
                .into_iter()
                .map(|(harness, read_binary, read_auth, program, family, env)| {
                    let current_binary =
                        program.as_deref().and_then(crate::live_models::CacheKey::of);
                    let current_auth = early_options::probe_auth_fingerprint(
                        &family,
                        routes_dir.as_deref(),
                        &routes_state,
                        &env,
                    );
                    (harness, read_binary, current_binary, read_auth, current_auth)
                })
                .collect::<Vec<_>>()
        })
        .await
        .unwrap_or_default();
        let mut changed = std::collections::BTreeSet::new();
        for (harness, read_binary, current_binary, read_auth, current_auth) in now {
            if self.model_lists.acp_fingerprint(&harness).is_none() {
                // No list to mark stale: claim a new binary or a sign-in here, once per change.
                let binaries = (read_binary, current_binary);
                if self.claim_unlisted_change(&harness, binaries, (read_auth, current_auth)) {
                    changed.insert(harness);
                }
                continue;
            }
            if self.model_lists.claim_acp_change(
                &harness,
                read_binary.as_ref(),
                current_binary,
                read_auth.as_ref(),
                current_auth,
            ) {
                changed.insert(harness);
            }
        }
        changed
    }

    /// Why the probe of `name` failed, as the picker shows it: an Antigravity CLI older than
    /// [`AGY_ACP_SINCE`] has no `agy acp` at all, so the reason is the version and the update,
    /// not the error its missing subcommand gave. The Antigravity tab otherwise falls back to the
    /// legacy Gemini CLI route (Default / Auto Edit / YOLO modes, no reasoning level) with nothing
    /// saying why (#74400).
    pub(super) fn explain_probe_failure(&self, name: &str, error: String) -> String {
        let row = self.health.rows().into_iter().find(|row| row.id == name);
        match row.as_ref().and_then(|row| agy_too_old(name, row.version.as_deref())) {
            Some(hint) => format!("{hint} ({error})"),
            None => error,
        }
    }

    /// Stale-while-revalidate for ACP harnesses (Antigravity/Gemini, Gemini CLI, OpenCode, Grok,
    /// etc.), mirroring `revalidate_live_models`:
    /// - by age (`LIVE_MAX_AGE`): catches server-side model rollouts and keychain sign-ins;
    /// - by binary & auth-file metadata: immediately detects harness upgrades and on-disk
    ///   sign-ins/account switches without waiting for `LIVE_MAX_AGE` or a daemon restart.
    ///
    /// Never blocks the `_acpmux/models` reply.
    pub(crate) async fn revalidate_acp_models(self: &Arc<Self>) {
        use std::sync::atomic::Ordering;
        let due = self.stale_acp_probes(std::time::Instant::now()).await;
        let check = self
            .acp_fingerprint_check
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok();
        if due.is_empty() && !check {
            return;
        }
        if !due.is_empty() {
            tracing::info!(agents = ?due, "ACP model lists are old; probing again");
        }
        let hub = self.clone();
        // Owned by the hub's scope: its close ends a revalidation still running (check-spawn-owner).
        self.scope.spawn_named("acp-model-revalidate", async move {
            let mut due = due;
            if check {
                let changed = hub.changed_acp_fingerprints().await;
                hub.acp_fingerprint_check.store(false, Ordering::Release);
                if !changed.is_empty() {
                    tracing::info!(
                        agents = ?changed,
                        "an ACP harness binary or sign-in changed; probing again"
                    );
                    // Evict pooled entries and advance invalidation epochs only for changed
                    // harnesses, keeping unrelated harnesses' warm spares intact.
                    for harness in &changed {
                        hub.pool_evict_harness(harness);
                    }
                }
                due.extend(changed);
            }
            if !due.is_empty() {
                hub.probe_models_with(true, false, Some(due)).await;
            }
        });
    }
}

#[cfg(unix)]
pub(super) use early_options::EndGroupOnDrop;

/// Who a probe is for: `wait` (a refresh someone waits on) is a person's.
pub(super) fn asker(wait: bool) -> crate::background_cli::Asker {
    if wait {
        crate::background_cli::Asker::Person
    } else {
        crate::background_cli::Asker::Background
    }
}

/// The first Antigravity CLI with `agy acp`, the ACP server acpmux runs (its changelog, 1.5.0:
/// "Added `acp` to `agy --help`"). An older `agy` cannot list models or start a chat.
pub(super) const AGY_ACP_SINCE: &str = "1.5.0";

/// The hint for an Antigravity harness (`antigravity`) whose installed `agy` (`version`, as its
/// `--version` printed it) predates [`AGY_ACP_SINCE`].
pub(super) fn agy_too_old(harness: &str, version: Option<&str>) -> Option<String> {
    if harness != "antigravity" {
        return None;
    }
    let version = version?.split_whitespace().next()?;
    (crate::harness_health::probe::compare_versions(version, AGY_ACP_SINCE)
        == Some(std::cmp::Ordering::Less))
    .then(|| {
        format!(
            "Antigravity CLI {version} is too old for cmux: `agy acp` needs {AGY_ACP_SINCE} or newer. Update it with `agy update`"
        )
    })
}

/// The longest a kept list's background probe waits after startup for the list's first read
/// (`wait_kept_list_probe`).
pub(super) const KEPT_LIST_PROBE_DEFER: std::time::Duration = std::time::Duration::from_secs(60);

#[path = "probe_early_options.rs"]
mod early_options;
#[path = "model_probe_efforts.rs"]
mod efforts;
#[path = "probe_errors.rs"]
mod errors;
#[path = "probe_order.rs"]
mod probe_order;
#[path = "probe_stamps.rs"]
pub(super) mod probe_stamps;
#[path = "probe_start_skip.rs"]
mod probe_start_skip;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_probe_parity_tests.rs"]
mod parity_tests;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_probe_tests.rs"]
mod tests;
