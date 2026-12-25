//! Part of `Hub`; see `hub/mod.rs`. Agent CLI health (`harness_health`):
//! `_acpmux/harness/health` and the daemon's periodic check.

use super::*;

use crate::harness_health::{REFRESH_EVERY, Subject, probe::advanced};
use cmux_json::JsonSet as _;

// The model picker's rule over the daemon RPC, declared here: `hub/mod.rs` is past its size bound.
#[path = "pick_view.rs"]
mod pick_view;

impl Hub {
    pub(super) async fn harness_turn(
        &self,
        session: &Session,
    ) -> crate::harness_health::turns::Turn {
        let gate = session.read_meta(|m| {
            let argv = m.spawn_argv.as_ref().unwrap_or(&m.harness_argv);
            self.health.turns.program(argv.first().unwrap_or(&m.harness))
        });
        gate.turn().await
    }

    /// Every configured harness as the health check sees it.
    pub async fn health_subjects(&self) -> Vec<Subject> {
        let cfg = self.config.read().await;
        let probe_errors = self.probe_failures_raw();
        // GitHub Copilot (OpenCode) and OpenRouter launch on a cmux connection when one serves
        // them (`route_switch.rs`): that connection signs them in (`harness_health/logins.rs`).
        let (routes, state) = crate::routes::places(&cfg);
        let bindings = crate::routes::bindings(&state);
        cfg.harnesses
            .iter()
            .filter_map(|(id, p)| {
                let auth = cfg.profile_meta.get(id).and_then(|m| m.auth.as_ref());
                let probe_error = probe_errors.get(id).cloned();
                Subject::of(id, p, auth).map(|s| {
                    let connection = crate::harness_health::served_by_connection(&s.family)
                        .then(|| {
                            crate::routes::automatic_connection(
                                routes.as_deref(),
                                &bindings,
                                &s.family,
                            )
                        })
                        .flatten();
                    Subject { probe_error, connection, ..s }
                })
            })
            .collect()
    }

    /// `_acpmux/harness/health {refresh?, checkLatest?, autoUpdate?}`: the last
    /// check, or a new one with `refresh` (after an update) or when none ran
    /// yet; `checkLatest` also asks every channel for its newest version again.
    /// `autoUpdate: {id, on}` turns auto-update on or off for a configured
    /// harness first (`harness_health/auto.rs`). Turning it on, `refresh` and
    /// `checkLatest` then run auto-update in the background.
    pub async fn harness_health(self: &Arc<Self>, params: &Value) -> Result<Value, RpcError> {
        let flag = |key: &str| params.get(key).and_then(Value::as_bool).unwrap_or(false);
        let check_latest = flag("checkLatest");
        // `rescan`: look for harnesses again (profiles and PATH) first, after an
        // install from the Harnesses page, and tell the watchers
        // (`_acpmux/harnesses_changed`): the page reads its list again only then, so a
        // reload alone left a fresh install's row on "can't find" until a restart. A
        // daemon without a config file refuses the reload; the check still runs.
        if flag("rescan") {
            self.reload_and_announce().await;
        }
        let mut update = flag("refresh") || check_latest;
        if let Some(choice) = params.get("autoUpdate") {
            let id = choice.get("id").and_then(Value::as_str).unwrap_or("");
            let on = choice.get("on").and_then(Value::as_bool);
            let (Some(on), true) = (on, self.config.read().await.harnesses.contains_key(id)) else {
                return Err(RpcError::invalid_params(
                    "autoUpdate needs a configured harness id and on",
                ));
            };
            self.health.set_auto_update(id, on).map_err(RpcError::internal)?;
            update |= on;
        }
        let rows;
        if flag("refresh") || check_latest {
            // Before the login environment is read, PATH may miss harnesses
            // and a sign-in the login shell exports is not seen: a check
            // waits for startup, as the daemon's own does (`run_health`).
            self.wait_startup().await;
            rows = self.health.check(self.health_subjects().await, check_latest).await;
        } else {
            // Even a persisted health snapshot needs the current profile's login command:
            // account-home changes are not reflected in the cached row.
            self.wait_startup().await;
            rows = self.health.first_check(self.health_subjects().await).await;
        }
        self.refresh_for_version_changes(&rows, None).await;
        if update {
            self.refresh_for_sign_in_changes(&rows).await;
            self.announce_harnesses().await;
            let hub = self.clone();
            tokio::spawn(async move { hub.auto_update_harnesses().await });
        }
        // Each row with its one verdict, which the picker, Settings and onboarding read.
        // A check can predate the model probe: a sign-in refusal the probe met since is the
        // evidence (Cursor read ready and unknown while its probe said "Authentication required").
        let rows =
            crate::harness_health::verdict::with_probe_refusals(rows, &self.probe_failures_raw());
        Ok(json!({"harnesses": crate::harness_health::verdict::with_verdicts(&rows)}))
    }

    /// `_acpmux/harness/update {ids?}` (Update Everything, cx-1mbnu): checks
    /// this machine's harnesses again (newest versions as last read), runs
    /// now the updater of each named one (every outdated one without `ids`)
    /// that needs no sudo (`harness_health::auto::run_updates`), waits for
    /// them and checks again. Answers `{results: [{id, ok, version?,
    /// error?}]}`; a harness already current is `ok` without a run. The
    /// caller names only harness ids, never a command. Pooled sessions end
    /// and live ones restart once quiet (`move_to_installed`), as after an
    /// auto-update.
    pub async fn update_harnesses(self: &Arc<Self>, params: &Value) -> Result<Value, RpcError> {
        let ids = match params.get("ids") {
            None | Some(Value::Null) => None,
            Some(Value::Array(list)) => Some(
                list.iter()
                    .map(|v| v.as_str().map(str::to_owned))
                    .collect::<Option<std::collections::BTreeSet<String>>>()
                    .ok_or_else(|| RpcError::invalid_params("ids must be harness ids"))?,
            ),
            Some(_) => return Err(RpcError::invalid_params("ids must be harness ids")),
        };
        let check = async { self.health.check(self.health_subjects().await, false).await };
        let (rows, ran) = self.health.run_updates(check, ids.as_ref()).await;
        use crate::harness_health::auto::Requested;
        let any_ran = ran.iter().any(|(_, r)| matches!(r, Requested::Ran { .. }));
        let before = rows;
        let rows = if any_ran {
            self.health.check(self.health_subjects().await, false).await
        } else {
            before.clone()
        };
        // A zero exit can mean the updater changed another copy on PATH.
        // Only restart sessions after the running install has advanced.
        let updated: std::collections::BTreeSet<_> = ran
            .iter()
            .filter(|(_, r)| matches!(r, Requested::Ran { ok: true, .. }))
            .filter_map(|(id, _)| {
                let old = before.iter().find(|r| r.id == *id)?;
                let new = rows.iter().find(|r| r.id == *id)?;
                (!new.outdated && advanced(old.version.as_deref(), new.version.as_deref()))
                    .then(|| id.clone())
            })
            .collect();
        if !updated.is_empty() {
            self.move_to_installed(&updated);
            self.probe_live_models(false, Some(updated.clone())).await;
        }
        if any_ran {
            self.refresh_for_version_changes(&rows, Some(&updated)).await;
        }
        let row = |id: &str| rows.iter().find(|r| r.id == id);
        let version = |id: &str| row(id).and_then(|r| r.version.clone());
        let results: Vec<Value> = ran
            .into_iter()
            .map(|(id, requested)| {
                let (ok, error) = match requested {
                    // An updater that exits 0 but leaves the old version on PATH (an npm
                    // prefix other than the one PATH finds) did not update it.
                    Requested::Ran { ok: true, .. } if !updated.contains(&id) => (
                        false,
                        Some(format!(
                            "the update ran, but {} still reports {}",
                            row(&id).map_or(id.as_str(), |r| r.program.as_str()),
                            version(&id).unwrap_or_else(|| "no version".into())
                        )),
                    ),
                    Requested::Ran { ok: true, .. } | Requested::Current => (true, None),
                    Requested::Ran { ok: false, detail } if detail.is_empty() => {
                        (false, Some("the update failed".to_owned()))
                    }
                    Requested::Ran { ok: false, detail } => (false, Some(detail)),
                    Requested::Refused(why) => (false, Some(why)),
                };
                let mut out = json!({"id": id, "ok": ok});
                if let Some(v) = version(&id) {
                    out.set("version", json!(v));
                }
                if let Some(e) = error {
                    out.set("error", json!(e));
                }
                out
            })
            .collect();
        Ok(json!({"results": results}))
    }

    /// An update of `updated` landed (auto-update, or Update / Update all): pooled spares end, so
    /// new chats start the new version, and every live session of those harnesses restarts once
    /// quiet. A between-turn harness can still have unreported descendants, so the idle reaper
    /// checks its gates and census before hibernating it; its next wake runs the installed
    /// version. A manual update moved only the pool before, leaving other chats of that agent on
    /// the old binary until they hibernated on their own.
    fn move_to_installed(self: &Arc<Self>, updated: &std::collections::BTreeSet<String>) {
        self.drain_pool();
        for session in self.live_session_handles() {
            if session.read_meta(|meta| {
                matches!(
                    meta.status,
                    SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting
                ) && updated.contains(&meta.harness)
                    && !super::route_switch::is_chief(meta)
            }) {
                self.respawn_when_quiet(&session);
            }
        }
    }

    /// Runs auto-update for the harnesses that want it, and checks again after any ran.
    pub async fn auto_update_harnesses(self: &Arc<Self>) -> Vec<String> {
        let ran = self.health.run_auto_updates().await;
        if !ran.is_empty() {
            let rows = self.health.check_in_background(self.health_subjects().await).await;
            let changed: std::collections::BTreeSet<_> = rows
                .iter()
                .filter(|row| {
                    ran.contains(&row.id)
                        && row.last_auto_update.as_ref().is_some_and(|update| {
                            update.ok
                                && !row.outdated
                                && advanced(update.version.as_deref(), row.version.as_deref())
                        })
                })
                .map(|row| row.id.clone())
                .collect();
            if !changed.is_empty() {
                self.move_to_installed(&changed);
                self.probe_live_models(false, Some(changed.clone())).await;
            }
            self.refresh_for_version_changes(&rows, Some(&changed)).await;
        }
        ran
    }

    /// The daemon's background harness checks.
    ///
    /// The ACP Registry (`registry.rs`): fetched once per daemon start; a copy
    /// that changes which installed agents are harnesses reloads them (and
    /// only then: a reload restarts pooled sessions).
    /// `ACPMUX_REGISTRY_FETCH=0` keeps the cached copy.
    ///
    /// Agent CLI health: checked once startup has read the login environment
    /// (call after `begin_startup`), then every `REFRESH_EVERY`.
    /// `ACPMUX_HEALTH_FETCH=0` or `ACPMUX_CATALOG_FETCH=0` keeps newest-version
    /// lookups off (the local checks still run).
    ///
    /// A capture fixture (`ACPMUX_HARNESS_FIXTURE`, `harness_fixture.rs`)
    /// replaces all of it: its rows are the check, and neither the registry
    /// nor a newest version is fetched, nor a copy saved.
    pub fn start_harness_checks(self: &Arc<Self>) {
        if let Some(fixture) = crate::harness_fixture::active() {
            self.health.attach(crate::harness_health::Settings {
                home: dirs::home_dir().unwrap_or_default(),
                fixture: Some(fixture.health.clone()),
                ..Default::default()
            });
            return;
        }
        if !std::env::var("ACPMUX_REGISTRY_FETCH").is_ok_and(|v| v == "0") {
            let hub = self.clone();
            tokio::spawn(async move {
                let installed = || {
                    tokio::task::spawn_blocking(|| {
                        crate::registry::installed(&crate::config::home())
                    })
                };
                let before = installed().await.ok();
                match crate::registry::refresh(&crate::config::home()).await {
                    Ok(true) if installed().await.ok() != before => {
                        if let Err(e) = hub.reload_catalog().await {
                            tracing::warn!(error = %e.message, "harness reload after the ACP Registry refresh");
                        }
                    }
                    Ok(_) => {}
                    Err(e) => tracing::info!(error = %e, "ACP Registry not refreshed"),
                }
            });
        }
        let fetch_latest = !["ACPMUX_HEALTH_FETCH", "ACPMUX_CATALOG_FETCH"]
            .iter()
            .any(|key| std::env::var(key).is_ok_and(|v| v == "0"));
        self.health.attach(crate::harness_health::Settings {
            sources: fetch_latest.then(crate::harness_health::latest::Sources::public),
            cache: Some(crate::config::home().join("harness-health.json")),
            auto_update: Some(crate::config::home().join("harness-auto-update.json")),
            home: dirs::home_dir().unwrap_or_default(),
            fixture: None,
        });
        tokio::spawn(self.clone().run_health());
    }

    /// The health check: after startup, then every `REFRESH_EVERY`. Before
    /// the login environment is read, PATH may miss the harnesses.
    async fn run_health(self: Arc<Self>) {
        self.wait_startup().await;
        let mut every = tokio::time::interval(REFRESH_EVERY);
        every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            every.tick().await;
            // Nobody waits on it: its CLIs go through the background CLI slots (`background_cli`).
            let rows = self.health.check_in_background(self.health_subjects().await).await;
            self.refresh_for_version_changes(&rows, None).await;
            self.refresh_for_sign_in_changes(&rows).await;
            self.announce_harnesses().await;
            self.auto_update_harnesses().await;
        }
    }

    /// An external CLI upgrade (for example `codex update` run in a terminal, or an upgrade
    /// behind a wrapper script whose own file metadata stays unchanged) shows up as a new
    /// `version` in a health check. Drain stale pooled sessions and re-probe those harnesses'
    /// live model lists in the background once per `(harness, version)` so pickers pick up new
    /// models without waiting for the age TTL or a daemon restart.
    async fn refresh_for_version_changes(
        self: &Arc<Self>,
        rows: &[crate::harness_health::HarnessHealth],
        already_refreshed: Option<&std::collections::BTreeSet<String>>,
    ) {
        if self.health.fixed() {
            return;
        }
        let live_candidates: Vec<(String, String)> = rows
            .iter()
            .filter_map(|row| {
                let version = row.version.as_ref()?;
                (self.live_models_for(&row.id).is_some()
                    && !already_refreshed.is_some_and(|done| done.contains(&row.id)))
                .then(|| (row.id.clone(), version.clone()))
            })
            .collect();
        let stale_cached = if live_candidates.is_empty() {
            Vec::new()
        } else {
            tokio::task::spawn_blocking(move || {
                let cache =
                    crate::live_models::Cache::new(crate::live_models::Cache::default_dir());
                live_candidates
                    .into_iter()
                    .filter(|(id, current)| {
                        cache.recorded_version(id).is_some_and(|recorded| recorded != *current)
                    })
                    .collect::<Vec<_>>()
            })
            .await
            .unwrap_or_default()
        };
        let mut changed = self.health.claim_version_refreshes(stale_cached);
        if let Some(done) = already_refreshed {
            for id in done {
                changed.remove(id);
            }
        }
        if changed.is_empty() {
            return;
        }
        self.move_to_installed(&changed);
        let hub = self.clone();
        self.scope.spawn_named("version-change-live-models", async move {
            hub.probe_live_models(false, Some(changed)).await;
        });
    }

    /// A health refresh (for example `followLogin` watching a sign-in terminal) saw
    /// `row.auth == Auth::SignedIn` while the harness still holds a pre-login sign-in refusal or
    /// has no cached ACP models yet. Evict any pre-login pooled spare and re-probe immediately in
    /// the background (skipping any harness already checking) so models populate right away
    /// instead of waiting for `FAILED_REPROBE_AGE` (60 s) or `LIVE_MAX_AGE` (especially for
    /// Keychain-backed CLIs whose sign-in changes no watched file).
    pub(super) async fn refresh_for_sign_in_changes(
        self: &Arc<Self>,
        rows: &[crate::harness_health::HarnessHealth],
    ) {
        let mut to_probe = std::collections::BTreeSet::new();
        let failed = self.probe_failures_raw();
        for row in rows {
            let ollama = row.id == crate::ollama::PROFILE;
            if row.auth != crate::harness_health::Auth::SignedIn || !self.probes(&row.id) {
                if ollama {
                    self.model_lists.claim_ollama_sign_in(&row.id, false);
                }
                continue;
            }
            let (_, _, checking) = self.probe_view(&row.id);
            if checking {
                continue;
            }
            let stale_sign_in_refusal = failed.get(&row.id).is_some_and(|err| {
                crate::harness_health::names_sign_in(err)
                    || crate::recovery::probe_wants_sign_in(err)
            });
            let missing_acp_without_error = !failed.contains_key(&row.id)
                && self.live_models_for(&row.id).is_none()
                && self.model_lists.acp_list(&row.id).is_none();
            let signed_in_now = ollama && self.model_lists.claim_ollama_sign_in(&row.id, true);
            if stale_sign_in_refusal || missing_acp_without_error || signed_in_now {
                to_probe.insert(row.id.clone());
            }
        }
        if to_probe.is_empty() {
            return;
        }
        tracing::info!(
            agents = ?to_probe,
            "harness health read signed in after a sign-in refusal or empty model list; probing again"
        );
        for id in &to_probe {
            self.pool_evict_harness(id);
        }
        let hub = self.clone();
        self.scope.spawn_named("health-sign-in-reprobe", async move {
            hub.probe_models_with(true, false, Some(to_probe)).await;
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "health_connection_tests.rs"]
mod connection_tests;
