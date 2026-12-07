//! The hub's startup: hold spawns until the login environment, the catalog,
//! the launcher checks and the vault are ready (`prepare_spawns`), apart from the
//! chats' logs and adoption, then finish the rest (`finish_startup`).
//!
//! Leo, 2026-11-12: "it took well over 90 seconds to start anything... everything waits on
//! everything". A new chat waited for every agent host's adoption and every hosted chat's log;
//! now it waits for what an agent start needs, and a chat's own start for its own adoption
//! (cmuxterm-hq `docs/design/acpmux-per-chat-startup.md`).

use super::Hub;
use crate::config::Config;
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// How long a new session waits for an agent start to be ready ([`Hub::wait_spawn_ready_within`]):
/// the login shell (at most two `login_env::TIMEOUT` reads, only with no cache), the launcher
/// checks (at most 20 s each, at once) and a first vault pull. Not adoption, which no new session
/// waits for; a preparation still not done by then is stuck, and the caller hears where.
// timeout: a create must answer; a wedged startup otherwise held every new session forever.
pub(crate) const NEW_SESSION_STARTUP_WAIT: std::time::Duration =
    std::time::Duration::from_secs(180);

/// What the startup is doing in `phase` (`Hub::loading_status`), for the error a waiter gets.
fn phase_doing(phase: &str) -> &'static str {
    match phase {
        "loading-store" => "reading the session index",
        "adopting" => "reattaching the agent hosts that outlived the previous daemon",
        "loading-logs" | "starting-agents" => {
            "importing the login environment and checking harness launchers"
        }
        _ => "starting",
    }
}

/// The error of a wait for startup that ran past `wait` while in `phase`.
pub(crate) fn startup_wait_error(phase: &str, wait: std::time::Duration) -> crate::rpc::RpcError {
    let mut error = crate::rpc::RpcError::deadline_exceeded(
        &format!("daemon startup (phase {phase}: {})", phase_doing(phase)),
        wait,
    );
    error.message.push_str(
        "; no session was created. `acpmux --json daemon status` shows the phase \
         (`loading.phase`); sessions start once it reads ready",
    );
    if let Some(data) = error.data.as_mut().and_then(serde_json::Value::as_object_mut) {
        data.insert("phase".into(), serde_json::json!(phase));
    }
    error
}

impl Hub {
    /// Hold session creation and agent spawns until `finish_startup`.
    pub fn begin_startup(&self, login_env: bool) {
        self.login_env_requested.store(login_env, Ordering::SeqCst);
        self.startup_ready.send_replace(false);
        self.kept_list_probes.send_replace(false);
        self.spawn_ready.send_replace(false);
        self.catalog_ready.send_replace(false);
        self.model_caches_ready.send_replace(false);
    }

    /// The daemon's work once startup is done: chats start (after the login env import: it names
    /// harness homes), startup is marked done, then the opt-in artifacts sync runs
    /// (`artifacts_sync.rs`). It returns only when the sync is off; the daemon aborts it at shutdown.
    pub async fn run_after_startup(self: &Arc<Self>) {
        let sources = crate::chats::ChatSources::daemon(&*self.config.read().await);
        if let Some(sources) = sources
            && let Err(e) = self.start_chats(sources).await
        {
            tracing::warn!("{e}");
        }
        // Startup's work is done here (`loading.startupDone`); the sync after it is not startup.
        self.end_startup_work();
        let config = self.config.read().await.clone();
        // A joined daemon runs them once: here, or after a join taken live first
        // (`server/machine_enroll.rs` `join_apply`), which then holds them. Joined is what the
        // syncs read: the join's meshRelay, or the machine credential the memory sync uses.
        let joined = config.mesh_relay.is_some()
            || matches!(crate::cli::cloud_join::machine_credential(), Ok(Some(_)));
        if joined && self.join_syncs.swap(true, Ordering::SeqCst) {
            return;
        }
        Self::join_syncs(config, &self.shutdown).await;
    }

    /// The opt-in artifacts sync and the fleet memory mount (`memory_mount.rs`) on `config`'s
    /// join, until `shutdown`; each returns at once when off or unjoined.
    async fn join_syncs(config: Config, shutdown: &tokio::sync::Notify) {
        tokio::join!(
            crate::artifacts_sync::run_background(config.clone(), shutdown),
            crate::memory_mount::run_background(config, shutdown),
        );
    }

    /// The syncs ([`Self::join_syncs`]) on a join taken live (`join_apply`), unless this daemon
    /// already runs them on a join: a daemon that started unjoined found them off and returned.
    /// True when it starts them.
    pub(crate) fn start_join_syncs(self: &Arc<Self>) -> bool {
        if self.join_syncs.swap(true, Ordering::SeqCst) {
            return false;
        }
        let hub = Arc::clone(self);
        // task-owner: the syncs, until shutdown, as `run_after_startup`'s; each returns when off.
        tokio::spawn(async move {
            let config = hub.config.read().await.clone();
            Self::join_syncs(config, &hub.shutdown).await;
        });
        true
    }

    /// What an agent start needs, run beside the chats' logs and adoption (`daemon.rs`): the
    /// last model lists, the login environment (when requested), the catalog reloaded so PATH
    /// discovery sees it, the launcher checks and the vault. Then agents may start
    /// (`spawn_ready`). Returns whether the catalog was reloaded (its probes already started).
    pub async fn prepare_spawns(self: &Arc<Self>) -> bool {
        let gauges = crate::gauges::global();
        // The last live model lists and the ACP agents' last probed lists (OpenCode, Gemini),
        // before anything slow; `_acpmux/models` waits for them.
        {
            let _phase = gauges.phase("model caches");
            self.load_model_caches().await;
        }
        let login_phase = gauges.phase("login environment");
        let login_env = self.login_env_requested.load(Ordering::SeqCst);
        let mut reloaded = false;
        if login_env {
            // A cache whose fingerprint matches applies at once; the shell
            // runs only when needed, and agent spawns wait for it (at most
            // two `login_env::TIMEOUT` reads) only when nothing else can stand in.
            let plan = tokio::task::spawn_blocking(crate::login_env::begin)
                .await
                .unwrap_or(crate::login_env::Plan { run_shell: true, wait: true });
            // An edit to a startup file reads the shell again (D26).
            crate::login_env::watch_startup_files();
            let cached = crate::login_env::outcome() == crate::login_env::Outcome::Cached;
            if cached {
                reloaded = self.after_login_env().await;
            }
            // A read slower than `login_env::TIMEOUT` is read again in the background with
            // longer limits (`login_env::settle`), never waited on by a spawn: the daemon caches
            // the login environment even when no agent starts to ask for it.
            if plan.run_shell && plan.wait && crate::login_env::import().await {
                reloaded = self.after_login_env().await || reloaded;
            }
            if plan.run_shell {
                // Awaited above, only `settle` runs here (free when that read answered).
                let read = !plan.wait;
                let hub = self.clone();
                tokio::spawn(async move {
                    let changed = read && crate::login_env::import().await;
                    if crate::login_env::settle().await || changed {
                        hub.after_login_env().await;
                    }
                });
            }
        }
        drop(login_phase);
        self.catalog_ready.send_replace(true);
        {
            let _phase = gauges.phase("verify launchers");
            self.verify_launchers().await;
        }
        // The person's vault (`crate::vault`): a joined machine with no vault
        // state pulls it before the first agent spawns (at most a few seconds),
        // then every 15 minutes; its env goes to every local agent.
        {
            let _phase = gauges.phase("vault");
            crate::vault::start_worker().await;
        }
        self.spawn_ready.send_replace(true);
        gauges.mark("agents may spawn");
        tracing::info!("agents may start");
        reloaded
    }

    /// The rest of startup, once the chats' logs, adoption and policy holds are done and
    /// [`Self::prepare_spawns`] returned `reloaded`: queues resume, startup is marked done, the
    /// warm pool and model probes start.
    pub async fn finish_startup(self: &Arc<Self>) {
        let reloaded = self.prepare_spawns().await;
        self.finish_startup_after_prepare(reloaded).await;
    }

    /// Completes startup after the independent spawn preparation has finished. The daemon uses
    /// this form so agent starts can proceed while chat logs and remote adoption continue.
    pub async fn finish_startup_after_prepare(self: &Arc<Self>, reloaded: bool) {
        // deny-all or review as the default policy in config.json, a lockdown (`policy_mode.rs`):
        // every chat without a policy of its own follows it. A stopped chat's saved mode is
        // written now; an adopted agent is reached once startup is done (`child_for` waits for it).
        if matches!(
            self.config.read().await.permission_policy,
            crate::config::PermissionPolicy::DenyAll | crate::config::PermissionPolicy::Review
        ) {
            let hub = self.clone();
            tokio::spawn(async move { hub.follow_default_policy().await });
        }
        // Prompts queued under the previous daemon, after any adopted turn (`queue.rs`).
        {
            let _phase = crate::gauges::global().phase("resume queues");
            self.resume_queues();
        }
        self.startup_ready.send_replace(true);
        self.open_kept_list_probes_after(super::model_probe::KEPT_LIST_PROBE_DEFER);
        self.care_worker();
        // Keeps a locked Mac from idle sleep while a turn runs (`lock_bridge.rs`): opt-in.
        self.lock_bridge_worker();
        // A spare for each harness this machine used (`pool/spare.rs`).
        {
            let hub = self.clone();
            tokio::spawn(async move { hub.restore_spares().await });
        }
        tracing::info!("startup complete");
        // Probes and one-shots of earlier runs left files behind: remove them.
        let _ = tokio::task::spawn_blocking(|| {
            crate::qos::background(crate::probe_cleanup::at_daemon_start)
        })
        .await;
        // Chats that start no task again keep their folders as they are: each comes back to the
        // kept bound once here (`bg_tasks.rs` `bg_prune_ended`), off the start's path.
        {
            let hub = self.clone();
            drop(tokio::task::spawn_blocking(move || {
                crate::qos::background(|| hub.bg_prune_every_folder())
            }));
        }
        // A catalog reload already started fresh probes.
        if !reloaded {
            self.probe_models().await;
        }
    }

    /// The login environment changed: `CLAUDE_CONFIG_DIR` / `CODEX_HOME`
    /// and harnesses on the login PATH may come from it only. Watchers hear
    /// the new catalog, so a client that listed the old one catches up.
    async fn after_login_env(self: &Arc<Self>) -> bool {
        self.set_harness_homes(crate::adopt::HarnessHomes::from_env());
        self.reload_and_announce().await
    }

    pub fn startup_complete(&self) -> bool {
        *self.startup_ready.borrow()
    }

    /// Whether the chat logs are read (`load_logs`; always outside a deferred start).
    pub fn logs_loaded(&self) -> bool {
        *self.logs_ready.borrow()
    }

    /// Wait until background startup has finished (immediate outside a daemon).
    pub(crate) async fn wait_startup(&self) {
        let mut rx = self.startup_ready.subscribe();
        let _ = rx.wait_for(|ready| *ready).await;
    }

    /// Wait until an agent may start ([`Self::prepare_spawns`]; immediate outside a daemon). A
    /// chat's own start waits for its own adoption too (`wait_adopted`), not for this.
    pub(crate) async fn wait_spawn_ready(&self) {
        let mut rx = self.spawn_ready.subscribe();
        let _ = rx.wait_for(|ready| *ready).await;
    }

    /// [`Hub::wait_spawn_ready`] for a request that must answer: past `wait` it fails with a
    /// retryable `deadline_exceeded` that names the startup phase it waited on.
    pub(crate) async fn wait_spawn_ready_within(
        &self,
        wait: std::time::Duration,
    ) -> Result<(), crate::rpc::RpcError> {
        if tokio::time::timeout(wait, self.wait_spawn_ready()).await.is_ok() {
            return Ok(());
        }
        let phase = self.loading_status()["phase"].as_str().unwrap_or("unknown").to_owned();
        Err(startup_wait_error(&phase, wait))
    }

    /// Run `--version` on proxy launchers off the executor and mark the ones
    /// that fail unavailable (and drop fallbacks that point at them).
    async fn verify_launchers(&self) {
        let mut probe = self.config.read().await.clone();
        let before = probe.harnesses.clone();
        let Ok(probe) = tokio::task::spawn_blocking(move || {
            crate::config::verify_launchers(&mut probe);
            probe
        })
        .await
        else {
            return;
        };
        let mut cfg = self.config.write().await;
        // Launchers the probe rerouted (claude-sr through the subrouter server), unless a
        // reload changed them meanwhile.
        for (name, routed) in &probe.harnesses {
            let unchanged =
                cfg.harnesses.get(name).map(|p| &p.argv) == before.get(name).map(|p| &p.argv);
            if unchanged
                && before.get(name).map(|p| &p.argv) != Some(&routed.argv)
                && before.contains_key(name)
            {
                cfg.harnesses.insert(name.clone(), routed.clone());
            }
        }
        for (name, reason) in &probe.unavailable {
            let argv = |c: &Config| c.harnesses.get(name).map(|p| p.argv.clone());
            if argv(&cfg) != argv(&probe) || cfg.unavailable.contains_key(name) {
                continue;
            }
            for p in cfg.harnesses.values_mut() {
                if p.fallback.as_deref() == Some(name.as_str()) {
                    p.fallback = None;
                }
            }
            cfg.unavailable.insert(name.clone(), reason.clone());
        }
    }
}
